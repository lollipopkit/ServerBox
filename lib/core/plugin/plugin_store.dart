import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:fl_lib/fl_lib.dart' show Loggers;
import 'package:flutter/foundation.dart' show visibleForTesting;

/// Thrown when a plugin's store exceeds [PluginStore.maxStoreBytes] or
/// [PluginStore.maxValueBytes].
final class PluginStorageFullException implements Exception {
  final int limitBytes;
  const PluginStorageFullException(this.limitBytes);

  @override
  String toString() => 'Plugin storage limit exceeded ($limitBytes bytes)';
}

/// Thrown when a plugin supplies an invalid plugin ID, bucket, key, prefix,
/// or TTL to [PluginStore].
final class PluginInvalidArgumentException implements Exception {
  final String field;
  final String detail;

  const PluginInvalidArgumentException(this.field, [this.detail = '']);

  @override
  String toString() => detail.isEmpty ? 'invalid$field' : '$field: $detail';
}

/// Single key-value entry returned by [PluginStore.listEntries].
final class PluginStoreEntryData {
  final String key;
  final Uint8List value;
  final int updatedAtMs;
  final int? expiresAtMs;

  const PluginStoreEntryData({
    required this.key,
    required this.value,
    required this.updatedAtMs,
    this.expiresAtMs,
  });
}

/// Current byte usage and hard quota for a plugin store.
final class PluginStoreUsageData {
  final int usedBytes;
  final int maxBytes;

  const PluginStoreUsageData({
    required this.usedBytes,
    required this.maxBytes,
  });
}

final class _StoredValue {
  final Uint8List value;
  final int updatedAtMs;
  final int? expiresAtMs;
  final int? deletedAtMs;

  const _StoredValue({
    required this.value,
    required this.updatedAtMs,
    this.expiresAtMs,
  }) : deletedAtMs = null;

  _StoredValue.tombstone(int atMs)
    : value = Uint8List(0),
      updatedAtMs = atMs,
      expiresAtMs = null,
      deletedAtMs = atMs;

  bool get isTombstone => deletedAtMs != null;

  bool isExpired(int nowMs) =>
      !isTombstone && expiresAtMs != null && expiresAtMs! <= nowMs;

  bool isExpiredTombstone(int nowMs, int maxAgeMs) =>
      isTombstone && nowMs - deletedAtMs! > maxAgeMs;

  Map<String, Object?> toJson() => isTombstone
      ? {'t': deletedAtMs}
      : {
          'v': base64Encode(value),
          'u': updatedAtMs,
          if (expiresAtMs != null) 'e': expiresAtMs,
        };

  static _StoredValue? fromJson(Object? raw) {
    if (raw is! Map<String, Object?>) return null;
    if (raw.containsKey('t') && !raw.containsKey('v')) {
      final deleted = raw['t'];
      if (deleted is! int ||
          deleted < 0 ||
          deleted >= PluginStore._maxInt64) {
        return null;
      }
      return _StoredValue.tombstone(deleted);
    }
    final encoded = raw['v'];
    final updated = raw['u'];
    final expires = raw['e'];
    if (encoded is! String ||
        updated is! int ||
        updated < 0 ||
        updated >= PluginStore._maxInt64) {
      return null;
    }
    if (expires != null && (expires is! int || expires < 0)) return null;
    try {
      return _StoredValue(
        value: base64Decode(encoded),
        updatedAtMs: updated,
        expiresAtMs: expires as int?,
      );
    } on FormatException {
      return null;
    }
  }
}

typedef _PosixChmodDarwinNative = ffi.Int32 Function(
  ffi.Pointer<Utf8> path,
  ffi.Uint16 mode,
);
typedef _PosixChmodUnixNative = ffi.Int32 Function(
  ffi.Pointer<Utf8> path,
  ffi.Uint32 mode,
);
typedef _PosixChmodDart = int Function(ffi.Pointer<Utf8> path, int mode);

final _PosixChmodDart? _posixChmod = _loadPosixChmod();

_PosixChmodDart? _loadPosixChmod() {
  if (!(Platform.isLinux ||
      Platform.isMacOS ||
      Platform.isAndroid ||
      Platform.isIOS)) {
    return null;
  }
  try {
    final lib = ffi.DynamicLibrary.process();
    if (Platform.isMacOS || Platform.isIOS) {
      return lib.lookupFunction<_PosixChmodDarwinNative, _PosixChmodDart>(
        'chmod',
      );
    }
    return lib.lookupFunction<_PosixChmodUnixNative, _PosixChmodDart>('chmod');
  } catch (e, s) {
    Loggers.app.warning('Failed to resolve libc chmod', e, s);
    return null;
  }
}

/// Per-plugin isolated bucket/key-value store rooted under `<pluginRoot>/store/`.
///
/// Mirrors Monitor's `sbm:app/store` KV semantics (bucket namespaces, arbitrary
/// byte blobs, optional relative TTLs, prefix listing, and hard byte quotas).
/// Server-bound calls pass `scope: serverId` and isolate storage under
/// `<pluginRoot>/store/<pluginId>/<sha256(scope)>.json`, while unscoped calls
/// use `<pluginRoot>/store/<pluginId>.json`.
///
/// Operations on the same `(pluginId, scope)` file are serialized in FIFO order
/// to prevent concurrent load split-brain, torn `.part` rewrites, or stale
/// rollbacks.
final class PluginStore {
  static const defaultBucket = 'default';
  static const maxBucketBytes = 128;
  static const maxKeyBytes = 256;
  static const maxValueBytes = 2 * 1024 * 1024;
  static const defaultMaxStoreBytes = 4 * 1024 * 1024;
  static const maxTtlSecs = 0xFFFFFFFF;
  static const _maxInt64 = 0x7fffffffffffffff;
  static const maxListLimit = 256;
  static const maxListTotalBytes = 4 * 1024 * 1024;
  static const defaultReadTimeout = Duration(seconds: 2);
  static const defaultWriteTimeout = Duration(seconds: 2);
  static const defaultMaxCachedSlots = 32;
  static const maxTombstoneAgeMs = 90 * 24 * 60 * 60 * 1000;
  static const maxTombstonesPerSlot = 1024;
  static const maxFutureClockSkewMs = 24 * 60 * 60 * 1000;
  static const _isolateEncodeThresholdBytes = 32 * 1024;

  final Directory root;
  final Directory _dir;
  final int maxStoreBytes;
  final int maxEncodedBytes;
  final int maxCachedSlots;
  final Duration readTimeout;
  final Duration writeTimeout;
  final DateTime Function() _now;
  final void Function(String pluginId)? onNonSensitiveChanged;
  final Map<String, Map<String, Map<String, _StoredValue>>> _cache = {};
  final Map<String, Future<void>> _queues = {};
  final Map<String, Future<void>> _deleting = {};
  final Map<String, Future<void>> _scopeBarriers = {};
  int _tmpSeq = 0;

  @visibleForTesting
  Future<void> Function(String pluginId)? debugBeforeDeletePluginFiles;

  PluginStore(
    Directory root, {
    this.maxStoreBytes = defaultMaxStoreBytes,
    int? maxEncodedBytes,
    this.maxCachedSlots = defaultMaxCachedSlots,
    this.readTimeout = defaultReadTimeout,
    this.writeTimeout = defaultWriteTimeout,
    DateTime Function()? now,
    this.onNonSensitiveChanged,
  }) : root = root,
       _dir = Directory('${root.path}/store'),
       maxEncodedBytes = maxEncodedBytes ?? maxStoreBytes * 2,
       _now = now ?? DateTime.now;

  static bool _validPluginId(String id) =>
      id.isNotEmpty &&
      id.length <= 64 &&
      RegExp(r'^[a-z0-9_]+(\.[a-z0-9_]+)+$').hasMatch(id);

  static bool _hasControlChar(String s) {
    for (var i = 0; i < s.length; i++) {
      final code = s.codeUnitAt(i);
      if (code < 0x20 || (code >= 0x7f && code <= 0x9f)) return true;
    }
    return false;
  }

  static void _validateIdent(String label, String value, int maxBytes) {
    if (value.isEmpty ||
        utf8.encode(value).length > maxBytes ||
        _hasControlChar(value)) {
      throw PluginInvalidArgumentException(label);
    }
  }

  static void _validatePrefix(String prefix) {
    if (utf8.encode(prefix).length > maxKeyBytes || _hasControlChar(prefix)) {
      throw const PluginInvalidArgumentException('Prefix');
    }
  }

  static String? scopeHashFor(String? scope) => _normalizeScope(scope);

  static String? _normalizeScope(String? scope) {
    if (scope == null || scope.isEmpty) return null;
    return sha256.convert(utf8.encode(scope)).toString();
  }

  static String _slotKey(String pluginId, String? scopeHash) =>
      scopeHash == null ? pluginId : '$pluginId/$scopeHash';

  File _fileFor(String pluginId, String? scopeHash) {
    if (!_validPluginId(pluginId)) {
      throw PluginInvalidArgumentException('pluginId', 'Invalid plugin id: $pluginId');
    }
    if (scopeHash == null) {
      return File('${_dir.path}/$pluginId.json');
    }
    return File('${_dir.path}/$pluginId/$scopeHash.json');
  }

  int _nowMs() {
    final ms = _now().millisecondsSinceEpoch;
    return ms < 0 ? 0 : ms;
  }

  /// Runs [action] exclusively for [slotKey] after any active [deletePlugin]
  /// barrier for [pluginId] and all prior operations on [slotKey] finish.
  Future<T> _serialized<T>(
    String pluginId,
    String slotKey,
    Future<T> Function(DateTime? deadline) action, {
    Duration? timeout,
  }) async {
    final deadline = timeout == null ? null : DateTime.now().add(timeout);
    final scopeHash = slotKey.contains('/')
        ? slotKey.substring(slotKey.indexOf('/') + 1)
        : null;
    while (true) {
      final deleting =
          _deleting[pluginId] ??
          (scopeHash != null ? _scopeBarriers[scopeHash] : null);
      if (deleting == null) break;
      if (deadline != null) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          throw TimeoutException(
            'Plugin store operation timed out waiting for delete',
            timeout,
          );
        }
        await deleting.catchError((_) {}).timeout(remaining);
      } else {
        await deleting.catchError((_) {});
      }
    }

    final remaining = deadline?.difference(DateTime.now());
    if (remaining != null && remaining <= Duration.zero) {
      throw TimeoutException('Plugin store operation timed out in queue', timeout);
    }

    final prev = _queues[slotKey] ?? Future<void>.value();
    final completer = Completer<T>();
    final next = prev.catchError((_) {}).then((_) async {
      if (deadline != null && !DateTime.now().isBefore(deadline)) {
        if (!completer.isCompleted) {
          completer.completeError(
            TimeoutException('Plugin store operation timed out in queue', timeout),
          );
        }
        return;
      }
      try {
        final result = await action(deadline);
        if (!completer.isCompleted) completer.complete(result);
      } catch (e, s) {
        if (!completer.isCompleted) completer.completeError(e, s);
      }
    });
    _queues[slotKey] = next;
    unawaited(
      next.whenComplete(() {
        if (identical(_queues[slotKey], next)) {
          _queues.remove(slotKey);
        }
      }),
    );
    return remaining == null
        ? completer.future
        : completer.future.timeout(remaining);
  }

  Map<String, Map<String, _StoredValue>> _putCache(
    String slot,
    Map<String, Map<String, _StoredValue>> value,
  ) {
    _cache.remove(slot);
    _cache[slot] = value;
    while (_cache.length > maxCachedSlots) {
      final oldest = _cache.keys.first;
      if (oldest == slot) break;
      _cache.remove(oldest);
    }
    return value;
  }

  Future<Map<String, Map<String, _StoredValue>>> _load(
    String pluginId,
    String? scopeHash,
  ) async {
    final slot = _slotKey(pluginId, scopeHash);
    final cached = _cache.remove(slot);
    if (cached != null) {
      _cache[slot] = cached;
      return cached;
    }
    final file = _fileFor(pluginId, scopeHash);
    try {
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.notFound) {
        return _putCache(slot, <String, Map<String, _StoredValue>>{});
      }
      if (stat.size > maxEncodedBytes) {
        Loggers.app.warning(
          'Plugin store exceeds limit ($pluginId: ${stat.size} > $maxEncodedBytes); moving aside before reset',
        );
        await _moveCorruptFileAside(file);
        return _putCache(slot, <String, Map<String, _StoredValue>>{});
      }
      final raw = await file.readAsBytes();
      final buckets = raw.length >= _isolateEncodeThresholdBytes
          ? await _decodeInIsolate(raw)
          : _decodeBuckets(raw);
      return _putCache(slot, buckets);
    } on FormatException catch (e, s) {
      Loggers.app.warning('Corrupt plugin store ($pluginId); moving aside before reset', e, s);
      await _moveCorruptFileAside(file);
      return _putCache(slot, <String, Map<String, _StoredValue>>{});
    } on PathNotFoundException {
      return _putCache(slot, <String, Map<String, _StoredValue>>{});
    }
  }

  Future<void> _moveCorruptFileAside(File file) async {
    final backupPath = '${file.path}.corrupt';
    try {
      await file.rename(backupPath);
      await _restrictMode(backupPath);
    } catch (e, s) {
      Loggers.app.warning('Failed to move corrupt plugin store ${file.path}', e, s);
    }
  }

  Future<void> _restrictMode(String path) async {
    final chmod = _posixChmod;
    if (chmod != null) {
      final ptr = path.toNativeUtf8();
      try {
        final rc = chmod(ptr, 0x180); // 0o600
        if (rc != 0) {
          Loggers.app.warning('libc chmod 0600 failed for $path (rc=$rc)');
        }
        return;
      } finally {
        malloc.free(ptr);
      }
    }
    if (!(Platform.isLinux || Platform.isMacOS)) return;
    try {
      final res = await Process.run('chmod', ['600', '--', path]);
      if (res.exitCode != 0) {
        Loggers.app.warning('chmod 600 failed for $path: ${res.stderr}');
      }
    } catch (e, s) {
      Loggers.app.warning('Failed to chmod plugin store $path', e, s);
    }
  }

  static Future<Map<String, Map<String, _StoredValue>>> _decodeInIsolate(
    Uint8List raw,
  ) => Isolate.run(() => _decodeBuckets(raw));

  static Map<String, Map<String, _StoredValue>> _decodeBuckets(Uint8List raw) {
    final decoded = jsonDecode(utf8.decode(raw));
    final buckets = <String, Map<String, _StoredValue>>{};
    if (decoded is! Map<String, Object?>) return buckets;
    final rawBuckets = decoded['buckets'];
    if (rawBuckets is! Map<String, Object?>) return buckets;
    for (final bucketEntry in rawBuckets.entries) {
      if (bucketEntry.value is! Map<String, Object?>) continue;
      final rawKeys = bucketEntry.value! as Map<String, Object?>;
      final entries = <String, _StoredValue>{};
      for (final kv in rawKeys.entries) {
        final parsed = _StoredValue.fromJson(kv.value);
        if (parsed != null) entries[kv.key] = parsed;
      }
      if (entries.isNotEmpty) buckets[bucketEntry.key] = entries;
    }
    return buckets;
  }

  static Map<String, Map<String, _StoredValue>> _cloneBuckets(
    Map<String, Map<String, _StoredValue>> buckets,
  ) => {
    for (final e in buckets.entries)
      e.key: Map<String, _StoredValue>.from(e.value),
  };

  static int _nextTimestamp(int? prevUpdatedAtMs, int nowMs) {
    final safeNow = nowMs < 0 ? 0 : nowMs;
    final clampedNow = safeNow >= _maxInt64 ? _maxInt64 - 1 : safeNow;
    if (prevUpdatedAtMs != null && prevUpdatedAtMs >= clampedNow) {
      return prevUpdatedAtMs >= _maxInt64 - 1
          ? _maxInt64 - 1
          : prevUpdatedAtMs + 1;
    }
    return clampedNow;
  }

  static int _dropOldestTombstones(
    Map<String, Map<String, _StoredValue>> buckets, {
    int? maxKeep,
    int dropCount = 0,
  }) {
    final tombstones = <(String, String, int)>[];
    for (final entry in buckets.entries) {
      for (final kv in entry.value.entries) {
        if (kv.value.isTombstone) {
          tombstones.add((entry.key, kv.key, kv.value.deletedAtMs!));
        }
      }
    }
    final targetDrop = maxKeep != null
        ? tombstones.length - maxKeep
        : dropCount;
    if (targetDrop <= 0 || tombstones.isEmpty) return 0;
    tombstones.sort((a, b) => a.$3.compareTo(b.$3));
    final actualDrop = targetDrop < tombstones.length
        ? targetDrop
        : tombstones.length;
    for (var i = 0; i < actualDrop; i++) {
      final (b, k, _) = tombstones[i];
      final bm = buckets[b];
      if (bm == null) continue;
      bm.remove(k);
      if (bm.isEmpty) buckets.remove(b);
    }
    return actualDrop;
  }

  static void _purgeExpired(
    Map<String, Map<String, _StoredValue>> buckets,
    int nowMs,
  ) {
    final emptyBuckets = <String>[];
    for (final entry in buckets.entries) {
      entry.value.removeWhere(
        (_, v) =>
            v.isExpired(nowMs) ||
            v.isExpiredTombstone(nowMs, maxTombstoneAgeMs),
      );
      if (entry.value.isEmpty) emptyBuckets.add(entry.key);
    }
    for (final b in emptyBuckets) {
      buckets.remove(b);
    }
    _dropOldestTombstones(buckets, maxKeep: maxTombstonesPerSlot);
  }

  static Uint8List _encodeBuckets(
    Map<String, Map<String, _StoredValue>> buckets,
  ) => utf8.encode(
    jsonEncode({
      'v': 1,
      'buckets': {
        for (final bEntry in buckets.entries)
          if (bEntry.value.isNotEmpty)
            bEntry.key: {
              for (final kEntry in bEntry.value.entries)
                kEntry.key: kEntry.value.toJson(),
            },
      },
    }),
  );

  // Static so the closure captures only [buckets], never `this`.
  static Future<Uint8List> _encodeInIsolate(
    Map<String, Map<String, _StoredValue>> buckets,
  ) => Isolate.run(() => _encodeBuckets(buckets));

  static int _entryBytes(String bucket, String key, Uint8List value) =>
      utf8.encode(bucket).length + utf8.encode(key).length + value.length;

  static int _logicalUsedBytes(
    Map<String, Map<String, _StoredValue>> buckets,
    int nowMs,
  ) {
    var total = 0;
    for (final bEntry in buckets.entries) {
      final bLen = utf8.encode(bEntry.key).length;
      for (final kEntry in bEntry.value.entries) {
        if (kEntry.value.isTombstone || kEntry.value.isExpired(nowMs)) continue;
        total += bLen + utf8.encode(kEntry.key).length + kEntry.value.value.length;
      }
    }
    return total;
  }

  static void _throwIfPastDeadline(DateTime? deadline, Duration? timeout) {
    if (deadline != null && !DateTime.now().isBefore(deadline)) {
      throw TimeoutException('Plugin store write timed out before commit', timeout);
    }
  }

  Future<void> _save(
    String pluginId,
    String? scopeHash,
    Map<String, Map<String, _StoredValue>> buckets, {
    int? logicalBytes,
    DateTime? deadline,
    Duration? timeout,
  }) async {
    _throwIfPastDeadline(deadline, timeout);
    final used = logicalBytes ?? _logicalUsedBytes(buckets, _nowMs());
    final encoded = used >= _isolateEncodeThresholdBytes
        ? await _encodeInIsolate(buckets)
        : _encodeBuckets(buckets);
    if (encoded.length > maxEncodedBytes) {
      throw PluginStorageFullException(maxStoreBytes);
    }
    _throwIfPastDeadline(deadline, timeout);
    final file = _fileFor(pluginId, scopeHash);
    await file.parent.create(recursive: true);
    final seq = _tmpSeq++;
    final tmp = File('${file.path}.$pid.$seq.part');
    try {
      await tmp.create(exclusive: true);
      await _restrictMode(tmp.path);
      await tmp.writeAsBytes(encoded, flush: true);
      _throwIfPastDeadline(deadline, timeout);
      await tmp.rename(file.path);
    } catch (_) {
      if (await tmp.exists()) {
        await tmp.delete();
      }
      rethrow;
    }
  }

  Future<void> _saveCompactingTombstones(
    String pluginId,
    String? scopeHash,
    Map<String, Map<String, _StoredValue>> buckets, {
    int? logicalBytes,
    DateTime? deadline,
    Duration? timeout,
  }) async {
    var batch = 16;
    while (true) {
      try {
        await _save(
          pluginId,
          scopeHash,
          buckets,
          logicalBytes: logicalBytes,
          deadline: deadline,
          timeout: timeout,
        );
        return;
      } on PluginStorageFullException {
        final dropped = _dropOldestTombstones(buckets, dropCount: batch);
        if (dropped == 0) rethrow;
        if (batch < maxTombstonesPerSlot) batch *= 2;
      }
    }
  }

  Future<Uint8List?> get(
    String pluginId,
    String bucket,
    String key, {
    String? scope,
  }) {
    if (!_validPluginId(pluginId)) {
      return Future.error(
        PluginInvalidArgumentException('pluginId', 'Invalid plugin id: $pluginId'),
      );
    }
    try {
      _validateIdent('Bucket', bucket, maxBucketBytes);
      _validateIdent('Key', key, maxKeyBytes);
    } catch (e) {
      return Future.error(e);
    }
    final scopeHash = _normalizeScope(scope);
    final slot = _slotKey(pluginId, scopeHash);
    return _serialized(
      pluginId,
      slot,
      (_) async {
        final buckets = await _load(pluginId, scopeHash);
        final entry = buckets[bucket]?[key];
        if (entry == null || entry.isTombstone || entry.isExpired(_nowMs())) {
          return null;
        }
        return Uint8List.fromList(entry.value);
      },
      timeout: readTimeout,
    );
  }

  Future<void> set(
    String pluginId,
    String bucket,
    String key,
    Uint8List value, {
    int? ttlSecs,
    String? scope,
  }) {
    if (!_validPluginId(pluginId)) {
      return Future.error(
        PluginInvalidArgumentException('pluginId', 'Invalid plugin id: $pluginId'),
      );
    }
    try {
      _validateIdent('Bucket', bucket, maxBucketBytes);
      _validateIdent('Key', key, maxKeyBytes);
    } catch (e) {
      return Future.error(e);
    }
    if (ttlSecs != null && (ttlSecs < 0 || ttlSecs > maxTtlSecs)) {
      return Future.error(const PluginInvalidArgumentException('Ttl'));
    }
    if (value.length > maxValueBytes) {
      return Future.error(const PluginStorageFullException(maxValueBytes));
    }
    final scopeHash = _normalizeScope(scope);
    final slot = _slotKey(pluginId, scopeHash);
    final copy = Uint8List.fromList(value);
    return _serialized(
      pluginId,
      slot,
      (deadline) async {
        final nowMs = _nowMs();
        final buckets = await _load(pluginId, scopeHash);
        final nextBuckets = _cloneBuckets(buckets);
        final prevUpdatedAtMs = nextBuckets[bucket]?[key]?.updatedAtMs;
        _purgeExpired(nextBuckets, nowMs);

        final currentUsed = _logicalUsedBytes(nextBuckets, nowMs);
        final existing = nextBuckets[bucket]?[key];
        final liveExisting = existing != null && !existing.isTombstone
            ? existing
            : null;
        final existingBytes = liveExisting == null
            ? 0
            : _entryBytes(bucket, key, liveExisting.value);
        final incomingBytes = _entryBytes(bucket, key, copy);
        final projected = currentUsed - existingBytes + incomingBytes;
        if (projected > maxStoreBytes) {
          throw PluginStorageFullException(maxStoreBytes);
        }

        int? expiresAtMs;
        if (ttlSecs != null) {
          final ttlMs = ttlSecs * 1000;
          expiresAtMs = ttlMs > _maxInt64 - nowMs ? _maxInt64 : nowMs + ttlMs;
        }
        final updatedAtMs = _nextTimestamp(prevUpdatedAtMs, nowMs);
        final bucketMap = nextBuckets.putIfAbsent(bucket, () => {});
        bucketMap[key] = _StoredValue(
          value: copy,
          updatedAtMs: updatedAtMs,
          expiresAtMs: expiresAtMs,
        );
        final valueChanged =
            liveExisting == null ||
            liveExisting.expiresAtMs != expiresAtMs ||
            !_bytesEqual(liveExisting.value, copy);
        await _saveCompactingTombstones(
          pluginId,
          scopeHash,
          nextBuckets,
          logicalBytes: projected,
          deadline: deadline,
          timeout: writeTimeout,
        );
        _putCache(slot, nextBuckets);
        final clearedNonTtl =
            liveExisting != null && liveExisting.expiresAtMs == null;
        if (valueChanged &&
            (ttlSecs == null || clearedNonTtl) &&
            !isSensitiveKey(bucket, key)) {
          onNonSensitiveChanged?.call(pluginId);
        }
      },
      timeout: writeTimeout,
    );
  }

  Future<void> delete(
    String pluginId,
    String bucket,
    String key, {
    String? scope,
  }) {
    if (!_validPluginId(pluginId)) {
      return Future.error(
        PluginInvalidArgumentException('pluginId', 'Invalid plugin id: $pluginId'),
      );
    }
    try {
      _validateIdent('Bucket', bucket, maxBucketBytes);
      _validateIdent('Key', key, maxKeyBytes);
    } catch (e) {
      return Future.error(e);
    }
    final scopeHash = _normalizeScope(scope);
    final slot = _slotKey(pluginId, scopeHash);
    return _serialized(
      pluginId,
      slot,
      (deadline) async {
        final nowMs = _nowMs();
        final buckets = await _load(pluginId, scopeHash);
        final prev = buckets[bucket]?[key];
        if (prev == null || prev.isTombstone) return;
        final nextBuckets = _cloneBuckets(buckets);
        final bucketMap = nextBuckets[bucket]!;
        final sensitive = isSensitiveKey(bucket, key);
        final shouldTombstone =
            !sensitive && !prev.isExpired(nowMs) && prev.expiresAtMs == null;
        if (!shouldTombstone) {
          bucketMap.remove(key);
          if (bucketMap.isEmpty) nextBuckets.remove(bucket);
        } else {
          final deletedAtMs = _nextTimestamp(prev.updatedAtMs, nowMs);
          bucketMap[key] = _StoredValue.tombstone(deletedAtMs);
        }
        _purgeExpired(nextBuckets, nowMs);
        await _saveCompactingTombstones(
          pluginId,
          scopeHash,
          nextBuckets,
          deadline: deadline,
          timeout: writeTimeout,
        );
        _putCache(slot, nextBuckets);
        if (shouldTombstone) {
          onNonSensitiveChanged?.call(pluginId);
        }
      },
      timeout: writeTimeout,
    );
  }

  Future<int> clearBucket(
    String pluginId,
    String bucket, {
    String? scope,
  }) {
    if (!_validPluginId(pluginId)) {
      return Future.error(
        PluginInvalidArgumentException('pluginId', 'Invalid plugin id: $pluginId'),
      );
    }
    try {
      _validateIdent('Bucket', bucket, maxBucketBytes);
    } catch (e) {
      return Future.error(e);
    }
    final scopeHash = _normalizeScope(scope);
    final slot = _slotKey(pluginId, scopeHash);
    return _serialized(
      pluginId,
      slot,
      (deadline) async {
        final nowMs = _nowMs();
        final buckets = await _load(pluginId, scopeHash);
        final prev = buckets[bucket];
        if (prev == null) return 0;
        final liveCount = prev.values
            .where((v) => !v.isTombstone && !v.isExpired(nowMs))
            .length;
        if (liveCount == 0) return 0;
        final nextBuckets = _cloneBuckets(buckets);
        var hadNonSensitive = false;
        final nextBucket = <String, _StoredValue>{};
        for (final entry in prev.entries) {
          if (entry.value.isTombstone) {
            nextBucket[entry.key] = entry.value;
            continue;
          }
          if (isSensitiveKey(bucket, entry.key) ||
              entry.value.isExpired(nowMs) ||
              entry.value.expiresAtMs != null) {
            continue;
          }
          hadNonSensitive = true;
          final deletedAtMs = _nextTimestamp(entry.value.updatedAtMs, nowMs);
          nextBucket[entry.key] = _StoredValue.tombstone(deletedAtMs);
        }
        if (nextBucket.isEmpty) {
          nextBuckets.remove(bucket);
        } else {
          nextBuckets[bucket] = nextBucket;
        }
        _purgeExpired(nextBuckets, nowMs);
        await _saveCompactingTombstones(
          pluginId,
          scopeHash,
          nextBuckets,
          deadline: deadline,
          timeout: writeTimeout,
        );
        _putCache(slot, nextBuckets);
        if (hadNonSensitive) {
          onNonSensitiveChanged?.call(pluginId);
        }
        return liveCount;
      },
      timeout: writeTimeout,
    );
  }

  Future<List<PluginStoreEntryData>> listEntries(
    String pluginId,
    String bucket, {
    String? prefix,
    int limit = maxListLimit,
    String? scope,
  }) {
    if (!_validPluginId(pluginId)) {
      return Future.error(
        PluginInvalidArgumentException('pluginId', 'Invalid plugin id: $pluginId'),
      );
    }
    try {
      _validateIdent('Bucket', bucket, maxBucketBytes);
      if (prefix != null) _validatePrefix(prefix);
    } catch (e) {
      return Future.error(e);
    }
    final capped = limit <= 0
        ? maxListLimit
        : (limit > maxListLimit ? maxListLimit : limit);
    final scopeHash = _normalizeScope(scope);
    final slot = _slotKey(pluginId, scopeHash);
    return _serialized(
      pluginId,
      slot,
      (_) async {
        final nowMs = _nowMs();
        final buckets = await _load(pluginId, scopeHash);
        final bucketMap = buckets[bucket];
        if (bucketMap == null || bucketMap.isEmpty) return const [];
        final keys = bucketMap.keys.where((k) {
          if (prefix != null && !k.startsWith(prefix)) return false;
          final v = bucketMap[k];
          return v != null && !v.isTombstone && !v.isExpired(nowMs);
        }).toList()..sort();

        final result = <PluginStoreEntryData>[];
        var totalBytes = 0;
        for (final key in keys) {
          if (result.length >= capped) break;
          final entry = bucketMap[key]!;
          final entryLen = utf8.encode(key).length + entry.value.length;
          if (result.isNotEmpty && totalBytes + entryLen > maxListTotalBytes) {
            break;
          }
          totalBytes += entryLen;
          result.add(
            PluginStoreEntryData(
              key: key,
              value: Uint8List.fromList(entry.value),
              updatedAtMs: entry.updatedAtMs,
              expiresAtMs: entry.expiresAtMs,
            ),
          );
        }
        return result;
      },
      timeout: readTimeout,
    );
  }

  Future<PluginStoreUsageData> usage(String pluginId, {String? scope}) {
    if (!_validPluginId(pluginId)) {
      return Future.error(
        PluginInvalidArgumentException('pluginId', 'Invalid plugin id: $pluginId'),
      );
    }
    final scopeHash = _normalizeScope(scope);
    final slot = _slotKey(pluginId, scopeHash);
    return _serialized(
      pluginId,
      slot,
      (_) async {
        final buckets = await _load(pluginId, scopeHash);
        return PluginStoreUsageData(
          usedBytes: _logicalUsedBytes(buckets, _nowMs()),
          maxBytes: maxStoreBytes,
        );
      },
      timeout: readTimeout,
    );
  }

  static final _sensitiveKeyRe = RegExp(
    r'(?:token|secret|password|passwd|passphrase|credential|api[_-]?key|access[_-]?key|ssh[_-]?key|private[_-]?key|priv[_-]?key|bearer|jwt|cookie|session|oauth|authorization|auth[_-]?(?:header|code)|basic[_-]?auth|(?<![a-z])x[_-]?auth|(?:key|cert|tls|client)[_-]?pem|pem[_-]?(?:data|key|cert|file)|pem(?![a-z]))',
    caseSensitive: false,
  );
  static const _sensitiveKeyTokens = {
    'pwd',
    'pass',
    'cred',
    'creds',
    'privkey',
    'pem',
    'auth',
  };
  static final _camelBoundaryRe1 = RegExp(r'([a-z0-9])([A-Z])');
  static final _camelBoundaryRe2 = RegExp(r'([A-Z]+)([A-Z][a-z])');
  static final _tokenSplitRe = RegExp(r'[^a-zA-Z0-9]+');

  static bool _isSensitiveIdent(String ident) {
    if (_sensitiveKeyRe.hasMatch(ident)) return true;
    final normalized = ident
        .replaceAllMapped(_camelBoundaryRe2, (m) => '${m[1]} ${m[2]}')
        .replaceAllMapped(_camelBoundaryRe1, (m) => '${m[1]} ${m[2]}');
    for (final token in normalized.split(_tokenSplitRe)) {
      if (token.isNotEmpty &&
          _sensitiveKeyTokens.contains(token.toLowerCase())) {
        return true;
      }
    }
    return false;
  }

  /// Whether [key] or [bucket] looks sensitive and must be excluded from backups.
  static bool isSensitiveKey(String bucket, String key) =>
      _isSensitiveIdent(bucket) || _isSensitiveIdent(key);

  /// Exports non-sensitive, unexpired KV entries across all plugins (or only
  /// [pluginId] when provided) for encrypted backup/sync, bounded by
  /// [maxPluginBytes] and [maxTotalBytes].
  Future<Map<String, Object?>> exportSnapshot({
    int maxTotalBytes = 4 * 1024 * 1024,
    int maxPluginBytes = 512 * 1024,
    String? pluginId,
  }) async {
    final nowMs = _nowMs();
    final out = <String, Object?>{};
    var totalBytes = 0;
    if (pluginId != null && !_validPluginId(pluginId)) return out;
    if (!await _dir.exists()) return out;

    final entities = <FileSystemEntity>[];
    if (pluginId != null) {
      final globalFile = File('${_dir.path}/$pluginId.json');
      if (await globalFile.exists()) entities.add(globalFile);
      final scopedDir = Directory('${_dir.path}/$pluginId');
      if (await scopedDir.exists()) entities.add(scopedDir);
    } else {
      try {
        await for (final entity in _dir.list()) {
          entities.add(entity);
        }
      } on FileSystemException {
        return out;
      }
      entities.sort((a, b) => a.path.compareTo(b.path));
    }

    Future<Map<String, Object?>?> exportSlot(
      String pluginId,
      String? scopeHash,
      int budget,
    ) async {
      final slot = _slotKey(pluginId, scopeHash);
      return _serialized(
        pluginId,
        slot,
        (_) async {
          final buckets = await _load(pluginId, scopeHash);
          final slotOut = <String, Object?>{};
          var used = 0;
          for (final bEntry in buckets.entries) {
            final bucketOut = <String, Object?>{};
            for (final kEntry in bEntry.value.entries) {
              if (kEntry.value.isExpired(nowMs) ||
                  kEntry.value.isExpiredTombstone(nowMs, maxTombstoneAgeMs)) {
                continue;
              }
              if (isSensitiveKey(bEntry.key, kEntry.key)) continue;
              final encoded = kEntry.value.toJson();
              final valLen = encoded['v'] is String
                  ? (encoded['v']! as String).length
                  : 16;
              final approx =
                  utf8.encode(bEntry.key).length +
                  utf8.encode(kEntry.key).length +
                  valLen +
                  64;
              if (used + approx > budget || totalBytes + used + approx > maxTotalBytes) {
                continue;
              }
              used += approx;
              bucketOut[kEntry.key] = encoded;
            }
            if (bucketOut.isNotEmpty) {
              slotOut[bEntry.key] = bucketOut;
            }
          }
          totalBytes += used;
          return slotOut.isEmpty ? null : slotOut;
        },
        timeout: readTimeout,
      );
    }

    final pluginUsedById = <String, int>{};
    for (final entity in entities) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entity is File && name.endsWith('.json')) {
        final pluginId = name.substring(0, name.length - 5);
        if (!_validPluginId(pluginId)) continue;
        final remainingGlobal = maxTotalBytes - totalBytes;
        final remainingPlugin =
            maxPluginBytes - (pluginUsedById[pluginId] ?? 0);
        if (remainingGlobal <= 0 || remainingPlugin <= 0) continue;
        final before = totalBytes;
        final data = await exportSlot(
          pluginId,
          null,
          remainingGlobal < remainingPlugin ? remainingGlobal : remainingPlugin,
        );
        pluginUsedById[pluginId] =
            (pluginUsedById[pluginId] ?? 0) + (totalBytes - before);
        if (data != null) {
          final entry = (out[pluginId] as Map<String, Object?>?) ?? {};
          entry['global'] = data;
          out[pluginId] = entry;
        }
      } else if (entity is Directory && _validPluginId(name)) {
        final scopedOut = <String, Object?>{};
        final files = <File>[];
        try {
          await for (final f in entity.list()) {
            if (f is File) files.add(f);
          }
        } on FileSystemException {
          continue;
        }
        files.sort((a, b) => a.path.compareTo(b.path));
        for (final f in files) {
          final fname = f.uri.pathSegments.last;
          if (!fname.endsWith('.json')) continue;
          final hash = fname.substring(0, fname.length - 5);
          if (!_scopeHashRe.hasMatch(hash)) continue;
          final remainingGlobal = maxTotalBytes - totalBytes;
          final remainingPlugin = maxPluginBytes - (pluginUsedById[name] ?? 0);
          if (remainingGlobal <= 0 || remainingPlugin <= 0) break;
          final before = totalBytes;
          final data = await exportSlot(
            name,
            hash,
            remainingGlobal < remainingPlugin ? remainingGlobal : remainingPlugin,
          );
          pluginUsedById[name] =
              (pluginUsedById[name] ?? 0) + (totalBytes - before);
          if (data != null) {
            scopedOut[hash] = data;
          }
        }
        if (scopedOut.isNotEmpty) {
          final entry = (out[name] as Map<String, Object?>?) ?? {};
          entry['scoped'] = scopedOut;
          out[name] = entry;
        }
      }
    }
    return out;
  }

  /// Lists plugin IDs that have store files or scoped directories on disk
  /// without reading or decoding their contents.
  Future<List<String>> listPluginIdsOnDisk() async {
    if (!await _dir.exists()) return const [];
    final ids = <String>{};
    try {
      await for (final entity in _dir.list()) {
        final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
        if (entity is File && name.endsWith('.json')) {
          final id = name.substring(0, name.length - 5);
          if (_validPluginId(id)) ids.add(id);
        } else if (entity is Directory && _validPluginId(name)) {
          ids.add(name);
        }
      }
    } on FileSystemException {
      return const [];
    }
    return ids.toList()..sort();
  }

  /// Returns whether [pluginId] has at least one persistent, non-sensitive
  /// entry (or active tombstone) eligible to initiate cross-device sync.
  ///
  /// Short-circuits on the first matching entry without base64-encoding values
  /// or enforcing [exportSnapshot]'s total-snapshot byte cap.
  Future<bool> hasSyncableData(String pluginId) async {
    if (!_validPluginId(pluginId)) return false;
    if (!await _dir.exists()) return false;
    final nowMs = _nowMs();

    Future<bool> slotHasSyncable(String? scopeHash) {
      final slot = _slotKey(pluginId, scopeHash);
      return _serialized(
        pluginId,
        slot,
        (_) async {
          final buckets = await _load(pluginId, scopeHash);
          for (final bEntry in buckets.entries) {
            for (final kEntry in bEntry.value.entries) {
              final value = kEntry.value;
              if (value.expiresAtMs != null ||
                  value.isExpiredTombstone(nowMs, maxTombstoneAgeMs)) {
                continue;
              }
              if (isSensitiveKey(bEntry.key, kEntry.key)) continue;
              return true;
            }
          }
          return false;
        },
        timeout: readTimeout,
      );
    }

    final globalFile = File('${_dir.path}/$pluginId.json');
    if (await globalFile.exists() && await slotHasSyncable(null)) {
      return true;
    }

    final scopedDir = Directory('${_dir.path}/$pluginId');
    if (!await scopedDir.exists()) return false;
    final hashes = <String>[];
    try {
      await for (final f in scopedDir.list()) {
        if (f is! File) continue;
        final fname = f.uri.pathSegments.last;
        if (!fname.endsWith('.json')) continue;
        final hash = fname.substring(0, fname.length - 5);
        if (_scopeHashRe.hasMatch(hash)) hashes.add(hash);
      }
    } on FileSystemException {
      return false;
    }
    hashes.sort();
    for (final hash in hashes) {
      if (await slotHasSyncable(hash)) return true;
    }
    return false;
  }

  /// Imports a snapshot previously produced by [exportSnapshot]. Sensitive keys,
  /// invalid identifiers, malformed base64 values, and oversized entries are
  /// skipped without failing the rest of the restore.
  ///
  /// Returns the set of plugin IDs whose stored data was updated. When [force]
  /// is true, overwritten entries advance their timestamps to at least now (and
  /// past any newer local entry) so an explicit restore of an older archive
  /// propagates over peer LWW merges. When [onMaxWrittenTimestamp] is provided
  /// and at least one entry is persisted, it is invoked with the highest
  /// `updatedAtMs` written across all slots.
  Future<Set<String>> importSnapshot(
    Map<String, Object?> snapshot, {
    bool force = false,
    Map<String, String> scopeHashMap = const {},
    void Function(int maxUpdatedAtMs)? onMaxWrittenTimestamp,
  }) async {
    final nowMs = _nowMs();
    final changedPlugins = <String>{};
    var maxWrittenTs = 0;

    int forcedTimestamp(_StoredValue? existing, _StoredValue parsed) {
      final base = existing != null && existing.updatedAtMs >= nowMs
          ? _nextTimestamp(existing.updatedAtMs, nowMs)
          : _nextTimestamp(null, nowMs);
      return parsed.updatedAtMs > base ? parsed.updatedAtMs : base;
    }

    _StoredValue withTimestamp(_StoredValue parsed, int ts) => parsed.isTombstone
        ? _StoredValue.tombstone(ts)
        : _StoredValue(
            value: parsed.value,
            updatedAtMs: ts,
            expiresAtMs: parsed.expiresAtMs,
          );

    Future<bool> mergeSlot(
      String pluginId,
      String? scopeHash,
      List<Map<String, Object?>> incomingLayers,
    ) async {
      final slot = _slotKey(pluginId, scopeHash);
      return _serialized(
        pluginId,
        slot,
        (deadline) async {
          final buckets = await _load(pluginId, scopeHash);
          final maxExpiresAt = nowMs + maxTtlSecs * 1000;
          final maxTimestampAt = nowMs > _maxInt64 - maxFutureClockSkewMs
              ? _maxInt64 - 1
              : nowMs + maxFutureClockSkewMs;
          // Resolve collisions across layers targeting the same slot before
          // comparing against disk. Callers pass canonical layers first so
          // canonical entries win under `force: true` and on `force: false`
          // timestamp ties, and receive quota priority before alias-only keys.
          final merged = <(String, String), _StoredValue>{};
          for (final incoming in incomingLayers) {
            for (final bEntry in incoming.entries) {
              final bucket = bEntry.key;
              if (bucket.isEmpty ||
                  utf8.encode(bucket).length > maxBucketBytes ||
                  _hasControlChar(bucket)) {
                continue;
              }
              final rawKeys = bEntry.value;
              if (rawKeys is! Map) continue;
              for (final kEntry in rawKeys.entries) {
                final key = kEntry.key;
                if (key is! String ||
                    key.isEmpty ||
                    utf8.encode(key).length > maxKeyBytes ||
                    _hasControlChar(key) ||
                    isSensitiveKey(bucket, key)) {
                  continue;
                }
                final rawVal = kEntry.value;
                if (rawVal is! Map) continue;
                final valMap = <String, Object?>{
                  for (final e in rawVal.entries)
                    if (e.key is String) e.key as String: e.value,
                };
                final parsed = _StoredValue.fromJson(valMap);
                if (parsed == null ||
                    parsed.updatedAtMs > maxTimestampAt ||
                    parsed.isExpired(nowMs) ||
                    parsed.isExpiredTombstone(nowMs, maxTombstoneAgeMs) ||
                    (!parsed.isTombstone &&
                        ((parsed.expiresAtMs != null &&
                                parsed.expiresAtMs! > maxExpiresAt) ||
                            parsed.value.length > maxValueBytes))) {
                  continue;
                }
                final pair = (bucket, key);
                final prevMerged = merged[pair];
                if (prevMerged == null ||
                    (!force && parsed.updatedAtMs > prevMerged.updatedAtMs)) {
                  merged[pair] = parsed;
                }
              }
            }
          }
          final updates = <(String, String, _StoredValue)>[];
          for (final MapEntry(key: (bucket, key), value: parsed)
              in merged.entries) {
            final existing = buckets[bucket]?[key];
            if (force ||
                existing == null ||
                existing.isExpired(nowMs) ||
                parsed.updatedAtMs > existing.updatedAtMs) {
              final nextVal = force
                  ? withTimestamp(parsed, forcedTimestamp(existing, parsed))
                  : parsed;
              updates.add((bucket, key, nextVal));
            }
          }
          if (updates.isEmpty) return false;
          final nextBuckets = _cloneBuckets(buckets);
          _purgeExpired(nextBuckets, nowMs);
          var applied = false;
          var slotMaxWrittenTs = 0;
          for (final (bucket, key, value) in updates) {
            final bucketMap = nextBuckets.putIfAbsent(bucket, () => {});
            final prev = bucketMap[key];
            bucketMap[key] = value;
            if (_logicalUsedBytes(nextBuckets, nowMs) > maxStoreBytes) {
              if (prev == null) {
                bucketMap.remove(key);
                if (bucketMap.isEmpty) nextBuckets.remove(bucket);
              } else {
                bucketMap[key] = prev;
              }
              continue;
            }
            applied = true;
            if (value.updatedAtMs > slotMaxWrittenTs) {
              slotMaxWrittenTs = value.updatedAtMs;
            }
          }
          if (!applied) return false;
          _purgeExpired(nextBuckets, nowMs);
          await _saveCompactingTombstones(
            pluginId,
            scopeHash,
            nextBuckets,
            deadline: deadline,
            timeout: writeTimeout,
          );
          _putCache(slot, nextBuckets);
          if (slotMaxWrittenTs > maxWrittenTs) {
            maxWrittenTs = slotMaxWrittenTs;
          }
          return true;
        },
        timeout: writeTimeout,
      );
    }

    for (final entry in snapshot.entries) {
      final pluginId = entry.key;
      if (!_validPluginId(pluginId)) continue;
      final payload = entry.value;
      if (payload is! Map) continue;
      final global = payload['global'];
      if (global is Map) {
        final safeGlobal = <String, Object?>{
          for (final e in global.entries)
            if (e.key is String) e.key as String: e.value,
        };
        if (await mergeSlot(pluginId, null, [safeGlobal])) {
          changedPlugins.add(pluginId);
        }
      }
      final scoped = payload['scoped'];
      if (scoped is Map) {
        final canonicalByTarget = <String, Map<String, Object?>>{};
        final remappedByTarget = <String, List<Map<String, Object?>>>{};
        final targetHashes = <String>{};
        for (final sEntry in scoped.entries) {
          final hash = sEntry.key;
          if (hash is! String || !_scopeHashRe.hasMatch(hash)) continue;
          final sVal = sEntry.value;
          if (sVal is! Map) continue;
          final safeScoped = <String, Object?>{
            for (final e in sVal.entries)
              if (e.key is String) e.key as String: e.value,
          };
          final mapped = scopeHashMap[hash];
          if (mapped != null && mapped != hash && _scopeHashRe.hasMatch(mapped)) {
            targetHashes.add(mapped);
            (remappedByTarget[mapped] ??= []).add(safeScoped);
          } else {
            targetHashes.add(hash);
            canonicalByTarget[hash] = safeScoped;
          }
        }
        for (final targetHash in targetHashes) {
          final layers = <Map<String, Object?>>[
            ?canonicalByTarget[targetHash],
            ...?remappedByTarget[targetHash],
          ];
          if (await mergeSlot(pluginId, targetHash, layers)) {
            changedPlugins.add(pluginId);
          }
        }
      }
    }
    if (maxWrittenTs > 0) {
      onMaxWrittenTimestamp?.call(maxWrittenTs);
    }
    return changedPlugins;
  }

  static bool _bytesEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> _removePluginFilesUnlocked(String pluginId) async {
    final prefix = '$pluginId/';
    _cache.removeWhere((k, _) => k == pluginId || k.startsWith(prefix));
    try {
      final unscoped = File('${_dir.path}/$pluginId.json');
      if (await unscoped.exists()) await unscoped.delete();
    } on PathNotFoundException {
      // Concurrent removal already deleted this file.
    }
    try {
      final scopedDir = Directory('${_dir.path}/$pluginId');
      if (await scopedDir.exists()) await scopedDir.delete(recursive: true);
    } on PathNotFoundException {
      // Concurrent removal already deleted this directory.
    }
  }

  Future<void> deletePlugin(String pluginId) async {
    if (!_validPluginId(pluginId)) return;
    while (true) {
      final active = _deleting[pluginId] ?? _scopeBarriers.values.firstOrNull;
      if (active == null) break;
      await active.catchError((_) {});
    }
    final barrier = Completer<void>();
    _deleting[pluginId] = barrier.future;
    final prefix = '$pluginId/';
    try {
      while (true) {
        final pending = [
          for (final entry in _queues.entries)
            if (entry.key == pluginId || entry.key.startsWith(prefix))
              entry.value.catchError((_) {}),
        ];
        if (pending.isEmpty) break;
        await Future.wait(pending);
      }
      await debugBeforeDeletePluginFiles?.call(pluginId);
      await _removePluginFilesUnlocked(pluginId);
    } finally {
      if (identical(_deleting[pluginId], barrier.future)) {
        unawaited(_deleting.remove(pluginId));
      }
      barrier.complete();
    }
  }

  /// Removes all cached and on-disk store files scoped to [scope] (e.g. a
  /// deleted server ID) across every plugin.
  Future<void> deleteScope(String scope) async {
    final scopeHash = _normalizeScope(scope);
    if (scopeHash == null) return;
    await _withScopeBarriers([scopeHash], () async {
      for (final dir in await _pluginDirs()) {
        await _deleteIfExists(File('${dir.path}/$scopeHash.json'));
      }
    });
  }

  /// Moves every plugin's data scoped to [from] under [to] (server ID change).
  /// Existing data under [to] wins; the [from] copy is then dropped.
  Future<void> renameScope(String from, String to) async {
    final fromHash = _normalizeScope(from);
    final toHash = _normalizeScope(to);
    if (fromHash == null || toHash == null || fromHash == toHash) return;
    await _withScopeBarriers([fromHash, toHash], () async {
      for (final dir in await _pluginDirs()) {
        final src = File('${dir.path}/$fromHash.json');
        final dst = File('${dir.path}/$toHash.json');
        try {
          if (!await src.exists()) continue;
          if (await dst.exists()) {
            await src.delete();
          } else {
            await src.rename(dst.path);
          }
        } on FileSystemException catch (e) {
          if (e is! PathNotFoundException) rethrow;
        }
      }
    });
  }

  /// Deletes scoped files whose scope is not in [liveScopes], catching data
  /// left by deletions that bypassed [deleteScope] (sync, late writes).
  ///
  /// [liveScopes] is queried before scanning and re-queried after acquiring
  /// scope barriers so a concurrent add or [renameScope] is never pruned.
  /// Returning `null` aborts pruning cleanly (e.g. after caller disposal).
  Future<void> retainScopes(Iterable<String>? Function() liveScopes) async {
    final initial = liveScopes();
    if (initial == null) return;
    final initialKeep = {
      for (final s in initial) ?_normalizeScope(s),
    };
    final orphans = <String>{};
    for (final dir in await _pluginDirs()) {
      try {
        await for (final f in dir.list()) {
          if (f is! File) continue;
          final name = f.uri.pathSegments.last;
          if (!name.endsWith('.json')) continue;
          final hash = name.substring(0, name.length - 5);
          if (_scopeHashRe.hasMatch(hash) && !initialKeep.contains(hash)) {
            orphans.add(hash);
          }
        }
      } on FileSystemException {
        // Plugin directory removed concurrently.
      }
    }
    if (orphans.isEmpty) return;
    await _withScopeBarriers(orphans, () async {
      final fresh = liveScopes();
      if (fresh == null) return;
      final freshKeep = {
        for (final s in fresh) ?_normalizeScope(s),
      };
      final toDelete = orphans.difference(freshKeep);
      if (toDelete.isEmpty) return;
      for (final dir in await _pluginDirs()) {
        for (final hash in toDelete) {
          await _deleteIfExists(File('${dir.path}/$hash.json'));
        }
      }
    });
  }

  static final _scopeHashRe = RegExp(r'^[0-9a-f]{64}$');

  /// Per-plugin directories holding scoped files.
  Future<List<Directory>> _pluginDirs() async {
    final dirs = <Directory>[];
    try {
      await for (final entity in _dir.list()) {
        if (entity is Directory) dirs.add(entity);
      }
    } on FileSystemException {
      // Missing or concurrently removed root.
    }
    return dirs;
  }

  static Future<void> _deleteIfExists(File file) async {
    try {
      await file.delete();
    } on PathNotFoundException {
      // Already gone.
    }
  }

  @visibleForTesting
  Future<void> runWithScopeBarrierForTest(
    String scope,
    Future<void> Function() action,
  ) async {
    final hash = _normalizeScope(scope);
    if (hash == null) return;
    await _withScopeBarriers([hash], action);
  }

  /// Blocks new ops on [scopeHashes], drains queued ones, drops their cache
  /// entries, then runs [action].
  Future<void> _withScopeBarriers(
    Iterable<String> scopeHashes,
    Future<void> Function() action,
  ) async {
    final hashes = scopeHashes.toSet();
    while (true) {
      final active =
          hashes.map((h) => _scopeBarriers[h]).nonNulls.firstOrNull ??
          _deleting.values.firstOrNull;
      if (active == null) break;
      await active.catchError((_) {});
    }
    final barrier = Completer<void>();
    for (final h in hashes) {
      _scopeBarriers[h] = barrier.future;
    }
    bool inScope(String slot) {
      final i = slot.indexOf('/');
      return i >= 0 && hashes.contains(slot.substring(i + 1));
    }

    try {
      while (true) {
        final pending = [
          for (final entry in _queues.entries)
            if (inScope(entry.key)) entry.value.catchError((_) {}),
        ];
        if (pending.isEmpty) break;
        await Future.wait(pending);
      }
      _cache.removeWhere((k, _) => inScope(k));
      await action();
    } finally {
      for (final h in hashes) {
        if (identical(_scopeBarriers[h], barrier.future)) {
          unawaited(_scopeBarriers.remove(h));
        }
      }
      barrier.complete();
    }
  }
}
