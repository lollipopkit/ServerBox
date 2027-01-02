import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:server_box/core/plugin/plugin_bundled.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/plugin/plugin_store.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/data/store/local_sync_state.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

final _log = Logger('PluginBackup');

/// Result returned when restoring a [BackupV2.plugins] section.
final class PluginRestoreReport {
  final List<String> missingPlugins;
  final List<String> appliedEnabled;
  final Set<String> changedDataPlugins;

  const PluginRestoreReport({
    this.missingPlugins = const [],
    this.appliedEnabled = const [],
    this.changedDataPlugins = const {},
  });
}

/// Callback record bridging an active [PluginService] into [PluginBackup]
/// without creating a circular import.
typedef PluginBackupBinding = ({
  Object owner,
  Directory? Function() rootDir,
  PluginStore? Function() store,
  Future<List<ffi.PluginInfo>> Function() list,
  Future<void> Function(
    String id, {
    required bool enabled,
    required bool touchBackup,
  })
  setEnabled,
  Future<void> Function() scrubRestoredSettings,
});

/// Optional last-call hook invoked before a restored backup disables a plugin.
typedef PluginDisablingHandler = Future<void> Function(String pluginId);

/// Encrypted backup and cross-device sync codec for plugin metadata, card
/// placement, custom catalog URL, and non-sensitive [PluginStore] KV data.
///
/// Security boundary: `approvedPermissions` (especially `process` / `root`),
/// dev mount paths, and `.wasm` binaries are never exported or auto-granted.
abstract final class PluginBackup {
  static const schemaVersion = 1;

  /// Log-sync collection name mapped to `SyncCategory.plugins`.
  static const syncCollection = 'plugin';

  /// Canonical log-sync record id carrying what the user set about plugins:
  /// everything of the snapshot but the plugins' own data.
  static const syncRecordId = 'state';

  /// What the id of a record with one plugin's own data starts with; the
  /// plugin's id follows.
  ///
  /// Apart from [syncRecordId], whose newest op wins as a whole: a plugin
  /// writes when it likes, every few seconds while its page is open, and each
  /// write would put back what another device set meanwhile.
  static const syncDataPrefix = 'data/';

  static const _validPlacements = {'inline', 'card', 'hidden'};
  static PluginBackupBinding? _attachedBinding;
  static PluginDisablingHandler? _onPluginDisabling;

  /// Optional plugin root directory override for log-sync tests so each
  /// simulated device uses its own isolated directory.
  @visibleForTesting
  static Directory? syncRootDirForTest;

  /// Incremented synchronously whenever [restoreSnapshot] updates
  /// `pluginCustomCatalogUrls` or `pluginAutoUpdate`.
  static final catalogSettingsVersion = ValueNotifier<int>(0);

  /// [SyncKind] definition backing log-sync replication of plugin metadata and
  /// non-sensitive [PluginStore] KV data.
  static const syncKind = SyncKind(
    read: readSyncRecord,
    stamp: stamp,
    install: installSyncOps,
  );

  static void attachBinding(PluginBackupBinding binding) {
    _attachedBinding = binding;
  }

  static void detachBinding(Object owner) {
    if (identical(_attachedBinding?.owner, owner)) {
      _attachedBinding = null;
    }
  }

  static void setOnPluginDisabling(PluginDisablingHandler? handler) {
    _onPluginDisabling = handler;
  }

  /// How many data writes of a plugin start a sync within [_dataWakeWindow].
  /// The others, such as what a page writes at each poll, go out with the
  /// next sync there is.
  static const _dataWakes = 5;
  static const _dataWakeWindow = Duration(minutes: 25);
  static final _dataWoken = <String, List<DateTime>>{};

  /// [pluginId] wrote data of its own.
  static void touchData(String pluginId) {
    _bumpDataUpdatedAt();
    if (!_recordsSync) return;
    final now = DateTime.now();
    _dataWoken.removeWhere((_, times) {
      times.removeWhere((at) => now.difference(at).abs() >= _dataWakeWindow);
      return times.isEmpty;
    });
    final woken = _dataWoken[pluginId];
    final wake = (woken?.length ?? 0) < _dataWakes;
    if (wake) (_dataWoken[pluginId] ??= []).add(now);
    SyncRecorder.record(syncCollection, '$syncDataPrefix$pluginId', notify: wake);
  }

  static void _bumpDataUpdatedAt() {
    if (!getIt.isRegistered<SettingStore>()) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final prev = Stores.setting.pluginDataUpdatedAtMs.fetch();
    Stores.setting.pluginDataUpdatedAtMs.put(now > prev ? now : prev + 1);
  }

  static void _advanceDataUpdatedAt(int remoteDataAt) {
    if (remoteDataAt <= 0 || !getIt.isRegistered<SettingStore>()) return;
    final prev = Stores.setting.pluginDataUpdatedAtMs.fetch();
    if (remoteDataAt > prev) {
      Stores.setting.pluginDataUpdatedAtMs.put(remoteDataAt);
    }
  }

  static int _remoteDataUpdatedAt(Map<String, Object?> remote) {
    final explicit = remote['dataUpdatedAtMs'];
    var maxTs = explicit is int && explicit > 0 ? explicit : 0;
    final store = remote['store'];
    if (store is Map) {
      void scanBuckets(Object? buckets) {
        if (buckets is! Map) return;
        for (final keys in buckets.values) {
          if (keys is! Map) continue;
          for (final entry in keys.values) {
            if (entry is! Map) continue;
            final ts = entry['u'] is int
                ? entry['u'] as int
                : (entry['t'] is int ? entry['t'] as int : null);
            if (ts != null && ts > maxTs) maxTs = ts;
          }
        }
      }

      for (final plugin in store.values) {
        if (plugin is! Map) continue;
        scanBuckets(plugin['global']);
        final scoped = plugin['scoped'];
        if (scoped is Map) {
          for (final scopeBuckets in scoped.values) {
            scanBuckets(scopeBuckets);
          }
        }
      }
    }
    return maxTs;
  }

  /// Clears process-wide plugin data sync rate-limit state between tests.
  @visibleForTesting
  static void resetForTest() => _dataWoken.clear();

  static bool get _recordsSync =>
      FlRust.ready &&
      SqliteDb.isOpen &&
      getIt.isRegistered<SettingStore>() &&
      SyncRecords.kinds.containsKey(syncCollection);

  /// Records the data of each plugin that has none yet: written before data
  /// had records of its own. What it is merged with is compared key by key, so
  /// the time of the record does not decide anything.
  static Future<void> seedData() async {
    if (!_recordsSync) return;
    final target = _resolveTarget(
      rootDir: syncRootDirForTest,
      activeBinding: _attachedBinding,
    );
    final candidates = await target.store.listPluginIdsOnDisk();
    if (candidates.isEmpty || !_recordsSync) return;
    final pendingRetries = LocalSyncState.readStrings(_retryPrefix).keys.toSet();
    final known = SyncRecorder.stampsOf([
      for (final id in candidates) (syncCollection, '$syncDataPrefix$id'),
    ]);
    for (final id in candidates) {
      final recordId = '$syncDataPrefix$id';
      if (known.containsKey((syncCollection, recordId))) continue;
      if (pendingRetries.contains(recordId)) continue;
      if (!await target.store.hasSyncableData(id)) continue;
      if (!_recordsSync) return;
      // Re-check after async I/O so an op or retry installed concurrently is
      // never overwritten with a fresh local stamp.
      if (LocalSyncState.readString('$_retryPrefix$recordId') != null) continue;
      if (SyncRecorder.stampsOf([(syncCollection, recordId)]).isNotEmpty) {
        continue;
      }
      SyncRecorder.record(syncCollection, recordId, notify: false);
    }
  }

  static void touchUpdatedAt() {
    if (!getIt.isRegistered<SettingStore>()) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final prev = Stores.setting.pluginStateUpdatedAtMs.fetch();
    Stores.setting.pluginStateUpdatedAtMs.put(now > prev ? now : prev + 1);
    if (SyncRecords.kinds.containsKey(syncCollection)) {
      stamp(notify: true);
    }
  }

  /// Stamps the log-sync plugin record when [Stores.setting.pluginStateUpdatedAtMs]
  /// has advanced since the last seen value.
  static void stamp({bool notify = false}) {
    if (!FlRust.ready ||
        !SqliteDb.isOpen ||
        !getIt.isRegistered<SettingStore>()) {
      return;
    }
    final updatedAtMs = Stores.setting.pluginStateUpdatedAtMs.fetch();
    if (updatedAtMs <= 0) return;
    SyncRecorder.stampChanged(
      syncCollection,
      {syncRecordId: '$updatedAtMs'},
      notify: notify,
    );
  }

  /// Reads the plugin state record for log sync.
  static Future<Object?> readSyncRecord(String id) async {
    final isData = id.startsWith(syncDataPrefix);
    if (id != syncRecordId && !isData) return SyncRecords.silent;
    try {
      if (!isData) {
        return await exportSnapshot(
          rootDir: syncRootDirForTest,
          includeStore: false,
        );
      }
      final target = _resolveTarget(
        rootDir: syncRootDirForTest,
        activeBinding: _attachedBinding,
      );
      final pluginId = id.substring(syncDataPrefix.length);
      final data = (await target.store.exportSnapshot(pluginId: pluginId))[pluginId];
      return data == null ? SyncRecords.silent : {pluginId: data};
    } catch (e, s) {
      _log.warning('Sync read plugin state failed', e, s);
      return SyncRecords.unread;
    }
  }

  /// Aligns log-sync [SyncRecorder] state after [BackupV2] restores a plugin
  /// snapshot.
  ///
  /// - `force: true` (explicit user restore) advances `pluginStateUpdatedAtMs`
  ///   (and `pluginDataUpdatedAtMs` when [restoredDataIds] is non-empty) and
  ///   stamps fresh outgoing ops for both plugin settings and each restored
  ///   plugin's data record so even restoring an older archive syncs to peer
  ///   devices.
  /// - `force: false` (snapshot sync merge) records the merged metadata
  ///   timestamp under `SyncRecorder.applying` so remote settings do not echo
  ///   back as a local edit. At its own time, [restoredAt]: recorded as of now,
  ///   a change made on another device before the merge would count as the
  ///   older one. State here that is newer than the backup's stays as it was
  ///   recorded. Any plugin IDs in [restoredDataIds] whose KV data actually
  ///   changed during the merge get a fresh outgoing `data/<pluginId>` record.
  static void syncAfterBackupRestore({
    required bool force,
    int? restoredAt,
    Iterable<String> restoredDataIds = const [],
  }) {
    final dataIds = {
      for (final pluginId in restoredDataIds)
        if (pluginId.isNotEmpty) pluginId,
    };
    if (force) {
      touchUpdatedAt();
      if (dataIds.isNotEmpty) _bumpDataUpdatedAt();
      if (_recordsSync) {
        for (final pluginId in dataIds) {
          SyncRecorder.record(
            syncCollection,
            '$syncDataPrefix$pluginId',
            notify: true,
          );
        }
      }
      return;
    }
    if (!_recordsSync) {
      return;
    }
    final ts = Stores.setting.pluginStateUpdatedAtMs.fetch();
    if (restoredAt == null || restoredAt >= ts) {
      SyncRecorder.see(syncCollection, syncRecordId, ts > 0 ? '$ts' : null);
      if (ts > 0) {
        SyncRecorder.applying(
          () => SyncRecorder.record(syncCollection, syncRecordId, at: ts),
        );
      }
    }
    for (final pluginId in dataIds) {
      SyncRecorder.record(
        syncCollection,
        '$syncDataPrefix$pluginId',
        notify: false,
      );
    }
  }

  static const _retryPrefix = 'retry:$syncCollection:';
  static const _retryMax = 10;
  static Future<void>? _retrying;

  static Duration _retryAfter(int tries) {
    final wait = const Duration(minutes: 10) * (1 << (tries - 1).clamp(0, 8));
    return wait < const Duration(days: 1) ? wait : const Duration(days: 1);
  }

  /// Retries plugin state log-sync ops whose previous [installSyncOps] attempt
  /// threw before completing, matching `SyncThemes.retry`.
  static Future<void> retry() =>
      _retrying ??= _retry()
          .catchError((Object e, StackTrace s) {
            _log.warning('Sync retried plugin state', e, s);
          })
          .whenComplete(() => _retrying = null);

  static Future<void> _retry() async {
    if (!SqliteDb.isOpen) return;
    final kept = LocalSyncState.readStrings(_retryPrefix);
    for (final MapEntry(key: id, value: raw) in kept.entries) {
      await _retryOp(id, raw);
    }
  }

  static Future<void> _retryOp(String id, String raw) async {
    final key = '$_retryPrefix$id';
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      LocalSyncState.delete(key);
      return;
    }
    if (decoded case {
      'h': final String h,
      't': final int t,
      'n': final int n,
      'd': final Object? d,
    }) {
      final current = SyncRecorder.stampsOf([(syncCollection, id)]);
      final had = current[(syncCollection, id)];
      if (had != null && had.compareTo(h) >= 0) {
        LocalSyncState.delete(key);
        return;
      }
      if (n >= _retryMax) {
        _log.warning('Sync gave up on plugin state $id');
        LocalSyncState.delete(key);
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - t < _retryAfter(n).inMilliseconds) return;
      await installSyncOps([(c: syncCollection, id: id, h: h, d: d)]);
    } else {
      LocalSyncState.delete(key);
    }
  }

  static void _keepFailedOp(SyncOp op) {
    if (!SqliteDb.isOpen) return;
    final key = '$_retryPrefix${op.id}';
    final prev = LocalSyncState.readString(key);
    var tries = 1;
    if (prev != null) {
      try {
        if (jsonDecode(prev) case {'h': final String h, 'n': final int n}
            when h == op.h) {
          tries = n + 1;
        }
      } catch (_) {}
    }
    LocalSyncState.writeString(
      key,
      jsonEncode({
        'h': op.h,
        'd': op.d,
        't': DateTime.now().millisecondsSinceEpoch,
        'n': tries,
      }),
    );
  }

  static void _dropFailedOp(String id) {
    if (!SqliteDb.isOpen) return;
    LocalSyncState.delete('$_retryPrefix$id');
  }

  /// Returns whether the local exported [PluginStore] snapshot contains any
  /// non-expired, non-sensitive entry absent from [remoteStore] or strictly
  /// newer (`updatedAtMs > remoteUpdatedAtMs`), so merging a winning peer op
  /// converges local-only KV data in one round-trip without looping.
  static bool _storeHasLocalOnlyOrNewer(
    Map<String, Object?> localStore,
    Map<String, Object?> remoteStore,
  ) {
    int? entryTimestamp(Object? entry) {
      if (entry is! Map) return null;
      final u = entry['u'];
      if (u is int) return u;
      final t = entry['t'];
      return t is int ? t : null;
    }

    bool isTtlEntry(Object? entry) => entry is Map && entry['e'] is int;
    bool isPersistentValue(Object? entry) =>
        entry is Map &&
        entry['v'] is String &&
        entry['u'] is int &&
        entry['e'] == null;

    Object? remoteEntry(
      Object? remoteScopeMap,
      String bucket,
      String key,
    ) {
      if (remoteScopeMap is! Map) return null;
      final remoteBucket = remoteScopeMap[bucket];
      if (remoteBucket is! Map) return null;
      return remoteBucket[key];
    }

    bool bucketsHaveExtra(Object? localBuckets, Object? remoteBuckets) {
      if (localBuckets is! Map) return false;
      for (final bEntry in localBuckets.entries) {
        final bucket = bEntry.key;
        final keys = bEntry.value;
        if (bucket is! String || keys is! Map) continue;
        for (final kEntry in keys.entries) {
          final key = kEntry.key;
          if (key is! String) continue;
          final localTs = entryTimestamp(kEntry.value);
          if (localTs == null) continue;
          final remote = remoteEntry(remoteBuckets, bucket, key);
          final remoteTs = entryTimestamp(remote);
          if (isTtlEntry(kEntry.value)) {
            // Pure local TTL cache entries never trigger sync on write; only
            // converge them when overwriting a peer's persistent entry
            // (matching `clearedNonTtl` in `PluginStore.set`).
            if (isPersistentValue(remote) &&
                remoteTs != null &&
                localTs > remoteTs) {
              return true;
            }
            continue;
          }
          if (remoteTs == null || localTs > remoteTs) return true;
        }
      }
      return false;
    }

    for (final pEntry in localStore.entries) {
      final pluginId = pEntry.key;
      final localPlugin = pEntry.value;
      if (localPlugin is! Map) continue;
      final remotePlugin = remoteStore[pluginId];
      final remoteGlobal = remotePlugin is Map ? remotePlugin['global'] : null;
      if (bucketsHaveExtra(localPlugin['global'], remoteGlobal)) return true;
      final localScoped = localPlugin['scoped'];
      if (localScoped is Map) {
        final remoteScoped =
            remotePlugin is Map && remotePlugin['scoped'] is Map
            ? remotePlugin['scoped'] as Map
            : null;
        for (final sEntry in localScoped.entries) {
          final scopeHash = sEntry.key;
          if (scopeHash is! String) continue;
          final remoteScopeBuckets = remoteScoped?[scopeHash];
          if (bucketsHaveExtra(sEntry.value, remoteScopeBuckets)) return true;
        }
      }
    }
    return false;
  }

  /// Installs winning log-sync ops for plugin state and records their stamps
  /// without echoing received state back to peers.
  ///
  /// Preserves concurrent local edits made during async restore I/O, keeps
  /// failed installs pending for [retry], and sends a plugin's data again when
  /// local-only or newer entries survive the merge so peers converge.
  static Future<void> installSyncOps(List<SyncOp> ops) async {
    for (final op in ops) {
      final isData = op.id.startsWith(syncDataPrefix);
      if (op.id != syncRecordId && !isData) continue;
      final d = op.d;
      if (d is! Map) continue;
      try {
        final sent = _stringKeyed(d);
        if (isData) {
          final pluginId = op.id.substring(syncDataPrefix.length);
          await _installData(op, {pluginId: sent[pluginId]});
          continue;
        }

        // What an older build sends has the plugins' data with it.
        // TODO(#2494): remove once every synced device gives data its own records.
        final withData = sent.remove('store');
        // Merge embedded data before restoreSnapshot writes pluginStateUpdatedAtMs
        // so a store I/O failure leaves state timestamps untouched and retryable.
        final newerHere = withData is Map
            ? await _mergeData(_stringKeyed(withData), stamp: false)
            : const <String>{};
        final hasSettingStore = getIt.isRegistered<SettingStore>();
        final beforeTs = hasSettingStore
            ? Stores.setting.pluginStateUpdatedAtMs.fetch()
            : 0;
        final remoteAt = sent['updatedAtMs'] is int
            ? sent['updatedAtMs'] as int
            : 0;
        final expectedTs = remoteAt > beforeTs ? remoteAt : beforeTs;

        await restoreSnapshot(
          sent,
          force: false,
          applyMetadata: true,
          rootDir: syncRootDirForTest,
        );
        final afterTs = hasSettingStore
            ? Stores.setting.pluginStateUpdatedAtMs.fetch()
            : 0;
        final editedConcurrently = afterTs > expectedTs;
        _dropFailedOp(op.id);

        final ackTs = editedConcurrently ? expectedTs : afterTs;
        SyncRecorder.see(
          syncCollection,
          op.id,
          ackTs > 0 ? '$ackTs' : null,
        );
        SyncRecorder.receiving(
          op.h,
          () => SyncRecorder.record(syncCollection, op.id),
        );
        if (editedConcurrently) stamp(notify: true);
        newerHere.forEach(touchData);
      } catch (e, s) {
        _log.warning('Sync skipped plugin state ${op.id}', e, s);
        _keepFailedOp(op);
      }
    }
  }

  static Map<String, Object?> _stringKeyed(Map<Object?, Object?> map) => {
    for (final MapEntry(:key, :value) in map.entries)
      if (key is String) key: value,
  };

  static Future<void> _installData(SyncOp op, Map<String, Object?> data) async {
    final pluginId = op.id.substring(syncDataPrefix.length);
    final stampBefore = SyncRecorder.stampsOf([
      (syncCollection, op.id),
    ])[(syncCollection, op.id)];
    final newerHere = await _mergeData(data, stamp: false);
    final stampAfter = SyncRecorder.stampsOf([
      (syncCollection, op.id),
    ])[(syncCollection, op.id)];
    final editedConcurrently = stampAfter != stampBefore;
    _dropFailedOp(op.id);
    SyncRecorder.receiving(
      op.h,
      () => SyncRecorder.record(syncCollection, op.id),
    );
    if (editedConcurrently || newerHere.contains(pluginId)) {
      touchData(pluginId);
    }
  }

  /// Merges plugins' [data] into what is here, the newer of each key. Answers
  /// the plugins of which something here is newer or not in [data], and sends
  /// theirs unless [stamp] is false.
  static Future<Set<String>> _mergeData(
    Map<String, Object?> data, {
    bool stamp = true,
  }) async {
    final target = _resolveTarget(
      rootDir: syncRootDirForTest,
      activeBinding: _attachedBinding,
    );
    final changed = await target.store.importSnapshot(data, force: false);
    if (changed.isNotEmpty) {
      _advanceDataUpdatedAt(_remoteDataUpdatedAt({'store': data}));
    }
    final newerHere = <String>{};
    for (final pluginId in data.keys) {
      final here = await target.store.exportSnapshot(pluginId: pluginId);
      if (_storeHasLocalOnlyOrNewer({pluginId: here[pluginId]}, data)) {
        newerHere.add(pluginId);
      }
    }
    if (stamp) newerHere.forEach(touchData);
    return newerHere;
  }

  static bool lacksLocal(Map<String, Object?> remote) {
    if (!getIt.isRegistered<SettingStore>()) return false;
    final localAt = Stores.setting.pluginStateUpdatedAtMs.fetch();
    if (localAt > 0) {
      final remoteAt = remote['updatedAtMs'];
      if (remoteAt is! int || localAt > remoteAt) return true;
    }
    final localDataAt = Stores.setting.pluginDataUpdatedAtMs.fetch();
    if (localDataAt > 0) {
      final remoteDataAt = _remoteDataUpdatedAt(remote);
      if (localDataAt > remoteDataAt) return true;
    }
    return false;
  }

  static Directory get _defaultRoot => Directory('${Paths.doc}/plugins');

  static bool _sameDir(Directory a, Directory b) {
    if (p.canonicalize(a.path) == p.canonicalize(b.path)) return true;
    return BundledPluginTracker.canonicalizeDirSync(a.path) ==
        BundledPluginTracker.canonicalizeDirSync(b.path);
  }

  static ({Directory dir, PluginStore store}) _resolveTarget({
    Directory? rootDir,
    PluginBackupBinding? activeBinding,
  }) {
    if (activeBinding != null) {
      final svcDir = activeBinding.rootDir();
      final svcStore = activeBinding.store();
      if (svcDir != null && svcStore != null) {
        if (rootDir == null || _sameDir(rootDir, svcDir)) {
          return (dir: svcDir, store: svcStore);
        }
      }
    }
    final dir = rootDir ?? _defaultRoot;
    return (dir: dir, store: PluginStore(dir));
  }

  /// Normalizes a user-supplied custom catalog URL; returns `null` for empty,
  /// non-HTTP(S), credential-bearing, or fragment-bearing values.
  static String? normalizeCatalogUrl(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase();
    final isDefaultPort =
        !uri.hasPort ||
        (scheme == 'http' && uri.port == 80) ||
        (scheme == 'https' && uri.port == 443);
    final canonical = Uri(
      scheme: scheme,
      host: host,
      port: isDefaultPort ? null : uri.port,
      path: uri.path,
      query: uri.hasQuery ? uri.query : null,
    );
    return canonical.toString();
  }

  /// Normalizes and deduplicates third-party catalog URLs, dropping official
  /// mirror URLs and capping at [PluginCatalog.maxCustomSources].
  static List<String> normalizeCatalogUrls(Iterable<Object?> raw) {
    final out = <String>[];
    final seen = <String>{
      for (final u in Urls.officialPluginCatalogUrls)
        ?normalizeCatalogUrl(u),
    };
    for (final item in raw) {
      if (out.length >= PluginCatalog.maxCustomSources) break;
      if (item is! String) continue;
      final normalized = normalizeCatalogUrl(item);
      if (normalized == null) continue;
      if (seen.add(normalized)) {
        out.add(normalized);
      }
    }
    return out;
  }

  /// Exports plugin metadata and (when [includeStore] is true) non-sensitive
  /// store entries from disk and `Stores.setting`.
  static Future<Map<String, Object?>> exportSnapshot({
    Directory? rootDir,
    PluginBackupBinding? binding,
    bool includeStore = true,
  }) async {
    final activeBinding = binding ?? _attachedBinding;
    final target = _resolveTarget(
      rootDir: rootDir,
      activeBinding: activeBinding,
    );
    final dir = target.dir;
    final store = target.store;
    final tracker = BundledPluginTracker(dir.path);

    List<String> customCatalogUrls = const [];
    var autoUpdate = false;
    var updatedAtMs = 0;
    var dataUpdatedAtMs = 0;
    Map<String, String> cardPlacements = const {};
    Map<String, Map<String, Object?>> settings = const {};
    if (getIt.isRegistered<SettingStore>()) {
      customCatalogUrls = normalizeCatalogUrls(
        Stores.setting.pluginCustomCatalogUrls.fetch(),
      );
      autoUpdate = Stores.setting.pluginAutoUpdate.fetch();
      updatedAtMs = Stores.setting.pluginStateUpdatedAtMs.fetch();
      if (includeStore) {
        dataUpdatedAtMs = Stores.setting.pluginDataUpdatedAtMs.fetch();
      }
      cardPlacements = Map<String, String>.from(
        Stores.setting.pluginCardPlacements.fetch(),
      );
      settings = Stores.setting.pluginSettings.fetch();
    }

    final dismissed = (await tracker.loadDismissed()).toList()..sort();
    final installed = <Map<String, Object?>>[];
    if (activeBinding != null) {
      try {
        final list = await activeBinding.list();
        for (final p in list) {
          if (p.isDev) continue;
          installed.add({
            'id': p.id,
            'version': p.version,
            if (p.revoked == null) 'enabled': p.enabled,
            if (p.signer != null) 'signer': p.signer,
          });
        }
        installed.sort(
          (a, b) => (a['id'] as String).compareTo(b['id'] as String),
        );
      } catch (e, s) {
        _log.warning('Failed to list plugins for backup', e, s);
      }
    }

    final storeData = includeStore ? await store.exportSnapshot() : const <String, Object?>{};
    return {
      'schema': schemaVersion,
      'updatedAtMs': updatedAtMs,
      if (includeStore && dataUpdatedAtMs > 0)
        'dataUpdatedAtMs': dataUpdatedAtMs,
      'customCatalogUrls': customCatalogUrls,
      'autoUpdate': autoUpdate,
      'cardPlacements': cardPlacements,
      'settings': settings,
      'dismissed': dismissed,
      if (installed.isNotEmpty) 'installed': installed,
      if (storeData.isNotEmpty) 'store': storeData,
    };
  }

  /// Restores a previously exported snapshot into local stores and existing
  /// installed plugins without touching permissions or auto-installing code.
  static Future<PluginRestoreReport> restoreSnapshot(
    Map<String, Object?> raw, {
    bool force = false,
    bool applyMetadata = false,
    Directory? rootDir,
    PluginBackupBinding? binding,
    Map<String, String> serverIds = const {},
  }) async {
    if (raw.isEmpty) return const PluginRestoreReport();
    final activeBinding = binding ?? _attachedBinding;
    final target = _resolveTarget(
      rootDir: rootDir,
      activeBinding: activeBinding,
    );
    final dir = target.dir;
    final store = target.store;
    final tracker = BundledPluginTracker(dir.path);

    final hasSettingStore = getIt.isRegistered<SettingStore>();
    final localAt = hasSettingStore
        ? Stores.setting.pluginStateUpdatedAtMs.fetch()
        : 0;
    final remoteAt = raw['updatedAtMs'];
    final isRemoteNewer = remoteAt is int && remoteAt > localAt;
    final applyMeta = force || applyMetadata || isRemoteNewer;

    if (hasSettingStore && applyMeta) {
      var catalogSettingsChanged = false;
      if (raw.containsKey('customCatalogUrls')) {
        final rawUrls = raw['customCatalogUrls'];
        if (rawUrls is List) {
          Stores.setting.pluginCustomCatalogUrls.put(
            normalizeCatalogUrls(rawUrls),
          );
          catalogSettingsChanged = true;
        }
      } else if (force) {
        Stores.setting.pluginCustomCatalogUrls.put(const <String>[]);
        catalogSettingsChanged = true;
      }
      if (raw.containsKey('autoUpdate')) {
        final rawAuto = raw['autoUpdate'];
        if (rawAuto is bool) {
          Stores.setting.pluginAutoUpdate.put(rawAuto);
          catalogSettingsChanged = true;
        }
      } else if (force) {
        Stores.setting.pluginAutoUpdate.put(false);
        catalogSettingsChanged = true;
      }
      // Notify synchronously before any await so an in-flight catalog refresh
      // is superseded immediately and reloads the restored settings.
      if (catalogSettingsChanged) {
        catalogSettingsVersion.value++;
      }
      if (!raw.containsKey('cardPlacements')) {
        if (force) {
          Stores.setting.pluginCardPlacements.put(const <String, String>{});
        }
      } else {
        final rawPlacements = raw['cardPlacements'];
        if (rawPlacements is Map) {
          final next = <String, String>{};
          for (final entry in rawPlacements.entries) {
            final k = entry.key?.toString() ?? '';
            final v = entry.value?.toString().trim() ?? '';
            if (k.isEmpty || !_validPlacements.contains(v)) continue;
            next[k] = v;
          }
          Stores.setting.pluginCardPlacements.put(next);
        }
      }
    }

    if (hasSettingStore && applyMeta) {
      if (!raw.containsKey('settings')) {
        if (force) {
          Stores.setting.pluginSettings.put(const {});
        }
      } else {
        final settings = raw['settings'];
        if (settings is Map) {
          Stores.setting.pluginSettings.put({
            for (final MapEntry(:key, :value) in settings.entries)
              if (key is String && value is Map)
                key: {
                  for (final MapEntry(:key, :value) in value.entries)
                    // As a plugin's own form keeps them; checked again as it
                    // reads one.
                    if (key is String &&
                        (value is String || value is num || value is bool))
                      key: value,
                },
          });
          if (activeBinding != null) {
            try {
              await activeBinding.scrubRestoredSettings();
            } catch (e, s) {
              _log.warning('Failed to scrub restored plugin settings', e, s);
            }
          }
        }
      }
    }

    if (applyMeta) {
      final rawDismissed = raw['dismissed'];
      if (!raw.containsKey('dismissed')) {
        if (force) {
          await tracker.replaceDismissed(const <String>{});
        }
      } else if (rawDismissed is List) {
        final nextDismissed = <String>{
          for (final item in rawDismissed)
            if (item is String && item.isNotEmpty) item,
        };
        await tracker.replaceDismissed(nextDismissed);
      }
    }

    var changedDataPlugins = const <String>{};
    var maxWrittenDataAt = 0;
    final rawStore = raw['store'];
    if (rawStore is Map) {
      final filtered = <String, Object?>{
        for (final entry in rawStore.entries)
          if (entry.key is String) entry.key as String: entry.value,
      };
      final scopeHashMap = <String, String>{};
      for (final entry in serverIds.entries) {
        if (entry.key == entry.value) continue;
        final fromHash = PluginStore.scopeHashFor(entry.key);
        final toHash = PluginStore.scopeHashFor(entry.value);
        if (fromHash != null && toHash != null && fromHash != toHash) {
          scopeHashMap[fromHash] = toHash;
        }
      }
      changedDataPlugins = await store.importSnapshot(
        filtered,
        force: force,
        scopeHashMap: scopeHashMap,
        onMaxWrittenTimestamp: (ts) {
          if (ts > maxWrittenDataAt) maxWrittenDataAt = ts;
        },
      );
    }

    final missing = <String>[];
    final appliedEnabled = <String>[];
    final rawInstalled = raw['installed'];
    if (rawInstalled is List && activeBinding != null) {
      try {
        final localById = {for (final p in await activeBinding.list()) p.id: p};
        for (final item in rawInstalled) {
          if (item is! Map) continue;
          final id = item['id'];
          final enabled = item['enabled'];
          if (id is! String || id.isEmpty) continue;
          final local = localById[id];
          if (local == null) {
            missing.add(id);
            continue;
          }
          if (enabled is bool &&
              applyMeta &&
              local.enabled != enabled &&
              !local.isDev) {
            try {
              if (!enabled) {
                await _onPluginDisabling?.call(id);
              }
              await activeBinding.setEnabled(
                id,
                enabled: enabled,
                touchBackup: false,
              );
              appliedEnabled.add(id);
            } on ffi.PluginBridgeError_Revoked {
              // Withdrawn since: it stays off, and the others are still applied.
              _log.info('$id is withdrawn, so not turned on');
            }
          }
        }
      } catch (e, s) {
        _log.warning('Failed to apply restored plugin enabled states', e, s);
      }
    }

    if (remoteAt is int && hasSettingStore) {
      final prev = Stores.setting.pluginStateUpdatedAtMs.fetch();
      if (remoteAt > prev) {
        Stores.setting.pluginStateUpdatedAtMs.put(remoteAt);
      }
    }
    final remoteDataAt = _remoteDataUpdatedAt(raw);
    _advanceDataUpdatedAt(
      maxWrittenDataAt > remoteDataAt ? maxWrittenDataAt : remoteDataAt,
    );

    if (missing.isNotEmpty) {
      _log.info('Plugins missing on this device after restore: $missing');
    }
    return PluginRestoreReport(
      missingPlugins: missing,
      appliedEnabled: appliedEnabled,
      changedDataPlugins: changedDataPlugins,
    );
  }
}
