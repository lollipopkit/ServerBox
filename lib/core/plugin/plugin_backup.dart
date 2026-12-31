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

  const PluginRestoreReport({
    this.missingPlugins = const [],
    this.appliedEnabled = const [],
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

  /// Canonical log-sync record id carrying the synced plugin state snapshot.
  static const syncRecordId = 'state';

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
    if (id != syncRecordId) return SyncRecords.silent;
    try {
      return await exportSnapshot(rootDir: syncRootDirForTest);
    } catch (e, s) {
      _log.warning('Sync read plugin state failed', e, s);
      return SyncRecords.unread;
    }
  }

  /// Aligns log-sync [SyncRecorder] state after [BackupV2] restores a plugin
  /// snapshot.
  ///
  /// - `force: true` (explicit user restore) advances `pluginStateUpdatedAtMs`
  ///   and stamps a fresh outgoing op so even restoring an older archive syncs
  ///   to peer devices.
  /// - `force: false` (snapshot sync merge) records the merged timestamp under
  ///   `SyncRecorder.applying` so remote state does not echo back as a local
  ///   edit.
  static void syncAfterBackupRestore({required bool force}) {
    if (force) {
      touchUpdatedAt();
      return;
    }
    if (!FlRust.ready ||
        !SqliteDb.isOpen ||
        !getIt.isRegistered<SettingStore>() ||
        !SyncRecords.kinds.containsKey(syncCollection)) {
      return;
    }
    final ts = Stores.setting.pluginStateUpdatedAtMs.fetch();
    SyncRecorder.see(syncCollection, syncRecordId, ts > 0 ? '$ts' : null);
    if (ts > 0) {
      SyncRecorder.applying(
        () => SyncRecorder.record(syncCollection, syncRecordId),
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
    final key = '$_retryPrefix$syncRecordId';
    final raw = LocalSyncState.readString(key);
    if (raw == null) return;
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
      final current = SyncRecorder.stampsOf([(syncCollection, syncRecordId)]);
      final had = current[(syncCollection, syncRecordId)];
      if (had != null && had.compareTo(h) >= 0) {
        LocalSyncState.delete(key);
        return;
      }
      if (n >= _retryMax) {
        _log.warning('Sync gave up on plugin state $syncRecordId');
        LocalSyncState.delete(key);
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - t < _retryAfter(n).inMilliseconds) return;
      await installSyncOps([(c: syncCollection, id: syncRecordId, h: h, d: d)]);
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

    int? remoteUpdatedAt(
      Object? remoteScopeMap,
      String bucket,
      String key,
    ) {
      if (remoteScopeMap is! Map) return null;
      final remoteBucket = remoteScopeMap[bucket];
      if (remoteBucket is! Map) return null;
      return entryTimestamp(remoteBucket[key]);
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
          final remoteTs = remoteUpdatedAt(remoteBuckets, bucket, key);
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
  /// failed installs pending for [retry], and publishes a single merged stamp
  /// when local-only or newer KV entries survive the merge so peers converge.
  static Future<void> installSyncOps(List<SyncOp> ops) async {
    for (final op in ops) {
      if (op.id != syncRecordId) continue;
      final d = op.d;
      if (d is! Map) continue;
      try {
        final raw = <String, Object?>{
          for (final entry in d.entries)
            if (entry.key is String) entry.key as String: entry.value,
        };
        final hasSettingStore = getIt.isRegistered<SettingStore>();
        final beforeTs = hasSettingStore
            ? Stores.setting.pluginStateUpdatedAtMs.fetch()
            : 0;
        final remoteAt = raw['updatedAtMs'] is int
            ? raw['updatedAtMs'] as int
            : 0;
        final expectedTs = remoteAt > beforeTs ? remoteAt : beforeTs;

        await restoreSnapshot(
          raw,
          force: false,
          applyMetadata: true,
          rootDir: syncRootDirForTest,
        );
        _dropFailedOp(op.id);

        final afterTs = hasSettingStore
            ? Stores.setting.pluginStateUpdatedAtMs.fetch()
            : 0;
        final editedConcurrently = afterTs > expectedTs;

        final remoteStoreRaw = raw['store'];
        final remoteStore = remoteStoreRaw is Map
            ? <String, Object?>{
                for (final e in remoteStoreRaw.entries)
                  if (e.key is String) e.key as String: e.value,
              }
            : const <String, Object?>{};
        final target = _resolveTarget(
          rootDir: syncRootDirForTest,
          activeBinding: _attachedBinding,
        );
        final localStoreAfter = await target.store.exportSnapshot();
        final hasLocalOnlyOrNewer = _storeHasLocalOnlyOrNewer(
          localStoreAfter,
          remoteStore,
        );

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

        if (editedConcurrently) {
          stamp(notify: true);
        } else if (hasLocalOnlyOrNewer) {
          touchUpdatedAt();
        }
      } catch (e, s) {
        _log.warning('Sync skipped plugin state ${op.id}', e, s);
        _keepFailedOp(op);
      }
    }
  }

  static bool lacksLocal(Map<String, Object?> remote) {
    if (!getIt.isRegistered<SettingStore>()) return false;
    final localAt = Stores.setting.pluginStateUpdatedAtMs.fetch();
    final remoteAt = remote['updatedAtMs'];
    if (localAt <= 0) return false;
    if (remoteAt is! int) return true;
    return localAt > remoteAt;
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

  /// Exports plugin metadata and non-sensitive store entries from disk and
  /// `Stores.setting`.
  static Future<Map<String, Object?>> exportSnapshot({
    Directory? rootDir,
    PluginBackupBinding? binding,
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
    Map<String, String> cardPlacements = const {};
    Map<String, Map<String, Object?>> settings = const {};
    if (getIt.isRegistered<SettingStore>()) {
      customCatalogUrls = normalizeCatalogUrls(
        Stores.setting.pluginCustomCatalogUrls.fetch(),
      );
      autoUpdate = Stores.setting.pluginAutoUpdate.fetch();
      updatedAtMs = Stores.setting.pluginStateUpdatedAtMs.fetch();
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

    final storeData = await store.exportSnapshot();
    return {
      'schema': schemaVersion,
      'updatedAtMs': updatedAtMs,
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
      await store.importSnapshot(
        filtered,
        force: force,
        scopeHashMap: scopeHashMap,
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

    if (missing.isNotEmpty) {
      _log.info('Plugins missing on this device after restore: $missing');
    }
    return PluginRestoreReport(
      missingPlugins: missing,
      appliedEnabled: appliedEnabled,
    );
  }
}
