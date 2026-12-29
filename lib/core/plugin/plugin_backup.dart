import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:server_box/core/plugin/plugin_bundled.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/plugin/plugin_store.dart';
import 'package:server_box/data/res/url.dart';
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
  Directory Function() rootDir,
  PluginStore Function() store,
  Future<List<ffi.PluginInfo>> Function() list,
  Future<void> Function(
    String id, {
    required bool enabled,
    required bool touchBackup,
  })
  setEnabled,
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
  static const _validPlacements = {'inline', 'card', 'hidden'};
  static PluginBackupBinding? _attachedBinding;
  static PluginDisablingHandler? _onPluginDisabling;

  /// Incremented synchronously whenever [restoreSnapshot] updates
  /// `pluginCustomCatalogUrls` or `pluginAutoUpdate`.
  static final catalogSettingsVersion = ValueNotifier<int>(0);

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
      Directory? svcDir;
      PluginStore? svcStore;
      try {
        svcDir = activeBinding.rootDir();
        svcStore = activeBinding.store();
      } on StateError {
        // Service is not initialized yet; fall back to a standalone store.
      }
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
    if (getIt.isRegistered<SettingStore>()) {
      customCatalogUrls = normalizeCatalogUrls(
        Stores.setting.pluginCustomCatalogUrls.fetch(),
      );
      autoUpdate = Stores.setting.pluginAutoUpdate.fetch();
      updatedAtMs = Stores.setting.pluginStateUpdatedAtMs.fetch();
      cardPlacements = Map<String, String>.from(
        Stores.setting.pluginCardPlacements.fetch(),
      );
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
    final applyMeta = force || isRemoteNewer;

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
