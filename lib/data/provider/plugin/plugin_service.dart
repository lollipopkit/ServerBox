import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:dio/dio.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_bundled.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/plugin/plugin_diagnostics.dart';
import 'package:server_box/core/plugin/plugin_ffi_adapter.dart';
import 'package:server_box/core/plugin/plugin_http_fetch.dart';
import 'package:server_box/core/plugin/plugin_settings.dart';
import 'package:server_box/core/plugin/plugin_store.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/plugin/deps.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/plugin/metrics.dart';
import 'package:server_box/data/provider/plugin/plugin_capability_bridge.dart';
import 'package:server_box/data/provider/plugin/plugin_hooks.dart';
import 'package:server_box/data/provider/plugin/plugin_probes_deps.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

export 'package:server_box/core/plugin/plugin_ffi_adapter.dart'
    show
        PluginCancelHandle,
        PluginDevLogEntry,
        PluginFfiAdapter,
        PluginJobLineCallback,
        PluginSudoPrompt;
export 'package:server_box/core/plugin/plugin_http_fetch.dart'
    show PluginDownloadClient;

final _log = Logger('Plugin');

/// Coordinates the Rust Wasmtime plugin runtime with ServerBox's server
/// transports, status readings, isolated KV store, and bounded HTTP client.
final class PluginService implements PluginDownloadClient {
  static const maxPackageBytes = PluginHttpFetcher.maxPackageBytes;
  static const _kSpecCacheLimit = 24;

  final PluginFfiAdapter _ffi;
  final PluginHttpFetcher _http;
  final BundledAssetLoader _bundledLoader;
  final List<BundledPluginDef> _bundledDefs;
  final Directory? _defaultRootDir;
  final StreamController<PluginDevLogEntry> _devLogs =
      StreamController<PluginDevLogEntry>.broadcast();

  /// Monotonic counter bumped whenever any plugin's local server allowlist
  /// changes, so UI bars rebuild without waiting for plugin metadata changes.
  final ValueNotifier<int> allowedServersVersion = ValueNotifier<int>(0);
  var _disposed = false;
  final Map<
    (String, String, BigInt, String, String?, String),
    PluginUiSpec
  > _specCache = {};
  Directory? _rootDir;
  PluginStore? _store;
  BundledPluginTracker? _bundledTracker;
  Future<void>? _bundledSeedFuture;
  Future<void>? _initFuture;
  bool _initialized = false;
  final PluginDiagnostics diagnostics = PluginDiagnostics();
  late final PluginCapabilityBridge _capabilities;
  late final PluginProbesDepsRunner _probesDeps;

  PluginService({
    PluginFfiAdapter? ffiAdapter,
    Dio? dio,
    BundledAssetLoader? bundledLoader,
    List<BundledPluginDef>? bundledDefs,
    @visibleForTesting Directory? rootDir,
    @visibleForTesting bool Function()? isLocalOffered,
  }) : _ffi =
           ffiAdapter ??
           const RealPluginFfiAdapter(hostVersion: PluginCatalog.hostVersion),
       _http = PluginHttpFetcher(dio: dio),
       _bundledLoader = bundledLoader ?? defaultBundledAssetLoader,
       _bundledDefs = bundledDefs ?? kBundledPlugins,
       _defaultRootDir = rootDir {
    _capabilities = PluginCapabilityBridge(
      diagnostics: diagnostics,
      getStore: () => store,
      isServerAllowed: isServerAllowed,
      targetIdentityFor: targetIdentityFor,
      emitDevLog: _emitDevLog,
      log: _log,
    );
    _probesDeps = PluginProbesDepsRunner(
      ffi: _ffi,
      diagnostics: diagnostics,
      capabilities: _capabilities,
      isInitialized: () => _initialized,
      ensureInit: init,
      resolveLocale: resolveHostLocale,
      isServerAllowed: isServerAllowed,
      isLocalOffered:
          isLocalOffered ??
          () => getIt.isRegistered<SettingStore>() && LocalDevice.isOffered,
      deniedPluginsFor: _deniedPluginsFor,
      residentScopeFor: _residentScopeFor,
      syncMetricRevision: _syncMetricRevision,
      log: _log,
    );
  }

  @override
  Future<Uint8List> downloadFsba(String url) => _http.downloadFsba(url);

  @override
  Future<Uint8List> downloadBounded(String url, {required int maxBytes}) =>
      _http.downloadBounded(url, maxBytes: maxBytes);

  @override
  Future<({Uint8List bytes, Uri finalUri})> downloadBoundedWithUri(
    String url, {
    required int maxBytes,
    Duration timeout = const Duration(seconds: 30),
  }) => _http.downloadBoundedWithUri(
    url,
    maxBytes: maxBytes,
    timeout: timeout,
  );

  /// Callback record exposing this service to [PluginBackup] without a
  /// circular import.
  PluginBackupBinding get backupBinding => (
    owner: this,
    rootDir: () => _rootDir,
    store: () => _store,
    list: () => list(),
    setEnabled: (
      String id, {
      required bool enabled,
      required bool touchBackup,
    }) => setEnabled(id, enabled: enabled, touchBackup: touchBackup),
    scrubRestoredSettings: () => scrubAllInstalledSettings(touchBackup: false),
  );

  /// Releases the dev log broadcast stream, cached UI specs, and internally
  /// owned HTTP client.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    invalidateUiSpecCache();
    _probesDeps.clearCache();
    PluginBackup.detachBinding(this);
    if (!_devLogs.isClosed) {
      unawaited(_devLogs.close());
    }
    allowedServersVersion.dispose();
    _http.close();
  }

  void _notifyAllowedServersChanged() {
    if (!_disposed) {
      allowedServersVersion.value++;
    }
  }

  /// Reads a cached reactive [PluginUiSpec] for the given plugin/target/locale
  /// tuple, promoting hits to most-recently-used.
  PluginUiSpec? readCachedUiSpec({
    required String pluginId,
    required String wasmDigest,
    required BigInt generation,
    required String locale,
    required String? serverId,
    required List<String> approvedPermissions,
  }) {
    if (serverId != null &&
        serverId.isNotEmpty &&
        !isServerAllowed(pluginId, serverId)) {
      return null;
    }
    final key = (
      pluginId,
      wasmDigest,
      generation,
      locale,
      serverId,
      approvedPermissions.join(','),
    );
    final hit = _specCache.remove(key);
    if (hit != null) _specCache[key] = hit;
    return hit;
  }

  /// Stores a reactive [PluginUiSpec] in the bounded 24-entry LRU cache.
  ///
  /// Non-reactive specs without `initAction` embed live data directly in
  /// `spec()` and are intentionally never cached.
  void cacheUiSpec({
    required String pluginId,
    required String wasmDigest,
    required BigInt generation,
    required String locale,
    required String? serverId,
    required List<String> approvedPermissions,
    required PluginUiSpec spec,
  }) {
    if (spec.initAction == null || spec.initAction!.isEmpty) return;
    final key = (
      pluginId,
      wasmDigest,
      generation,
      locale,
      serverId,
      approvedPermissions.join(','),
    );
    _specCache.remove(key);
    _specCache[key] = spec;
    if (_specCache.length > _kSpecCacheLimit) {
      _specCache.remove(_specCache.keys.first);
    }
  }

  /// Clears cached [PluginUiSpec] entries matching [pluginId] and/or
  /// [serverId], or all entries when both are omitted.
  void invalidateUiSpecCache({String? pluginId, String? serverId}) {
    if (pluginId == null && serverId == null) {
      _specCache.clear();
      return;
    }
    _specCache.removeWhere(
      (key, _) =>
          (pluginId == null || key.$1 == pluginId) &&
          (serverId == null || key.$5 == serverId),
    );
  }

  /// Broadcast stream of plugin host logs and invocation traps for dev tooling.
  Stream<PluginDevLogEntry> get devLogs => _devLogs.stream;

  void _emitDevLog(String pluginId, String level, String message) {
    if (!_devLogs.hasListener || _devLogs.isClosed) return;
    _devLogs.add(
      PluginDevLogEntry(
        timestamp: DateTime.now(),
        pluginId: pluginId,
        level: level,
        message: message,
      ),
    );
  }

  Directory get rootDir {
    final dir = _rootDir;
    if (dir == null) {
      throw StateError('PluginService.init() must be called first');
    }
    return dir;
  }

  PluginStore get store {
    final s = _store;
    if (s == null) {
      throw StateError('PluginService.init() must be called first');
    }
    return s;
  }

  /// Idempotent and concurrency-safe initialization.
  Future<void> init({Directory? rootDir}) {
    if (_initialized) return Future<void>.value();
    final existing = _initFuture;
    if (existing != null) return existing;
    final future = _doInit(rootDir: rootDir);
    _initFuture = future;
    future.catchError((_) {
      if (identical(_initFuture, future)) _initFuture = null;
    });
    return future;
  }

  /// Returns the shared [PluginStore] without eagerly initializing the
  /// Wasmtime FFI runtime.
  PluginStore _ensureStore({Directory? rootDir}) {
    final dir =
        rootDir ??
        _rootDir ??
        _defaultRootDir ??
        Directory('${Paths.doc}/plugins');
    final existing = _store;
    if (existing != null && existing.root.path == dir.path) {
      return existing;
    }
    final next = PluginStore(
      dir,
      onNonSensitiveChanged: PluginBackup.touchUpdatedAt,
    );
    _store = next;
    return next;
  }

  Future<void> _doInit({Directory? rootDir}) async {
    final dir =
        rootDir ?? _defaultRootDir ?? Directory('${Paths.doc}/plugins');
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    await _ffi.init(dir.path);
    _rootDir = dir;
    _ensureStore(rootDir: dir);
    _bundledTracker = BundledPluginTracker(dir.path);
    PluginBackup.attachBinding(backupBinding);
    _initialized = true;
  }

  Future<ffi.PluginEventCursor> subscribeEvents() async {
    if (!_initialized) await init();
    return _ffi.subscribeEvents();
  }

  Future<List<ffi.PluginInfo>> list({String? locale}) async {
    if (!_initialized) await init();
    return _ffi.list(resolveHostLocale(locale));
  }

  Future<List<ffi.PluginUnresolvedGuard>> unresolvedFailClosedGuards({
    String? locale,
  }) async {
    if (!_initialized) await init();
    return _ffi.unresolvedFailClosedGuards(resolveHostLocale(locale));
  }

  Future<ffi.PluginPreview> inspectFsba(
    List<int> bytes, {
    String? locale,
  }) async {
    if (!_initialized) await init();
    return _ffi.inspectFsba(bytes, resolveHostLocale(locale));
  }

  Future<ffi.PluginPreview> inspectDevDir(
    String dir, {
    String? locale,
  }) async {
    if (!_initialized) await init();
    return _ffi.inspectDevDir(dir, resolveHostLocale(locale));
  }

  Future<ffi.PluginAsset> readAsset(String pluginId, String path) async {
    if (!_initialized) await init();
    return _ffi.readAsset(pluginId, path);
  }

  Future<ffi.PluginInfo> installFsba(
    List<int> bytes, {
    String? locale,
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
    List<String>? preApprovedPermissions,
    bool? initialEnabled,
    ffi.PluginExpectedInstall? expectedState,
  }) async {
    if (!_initialized) await init();
    final resolvedLocale = resolveHostLocale(locale);
    final previousById = await _snapshotPluginsById(resolvedLocale);
    final info = await _ffi.installFsba(
      bytes,
      resolvedLocale,
      approvePermissions: approvePermissions,
      reviewedPermissions: reviewedPermissions,
      reviewedExecAllow: reviewedExecAllow,
      reviewedHttpAllow: reviewedHttpAllow,
      reviewedGuards: reviewedGuards,
      preApprovedPermissions: preApprovedPermissions,
      initialEnabled: initialEnabled,
      expectedState: expectedState,
    );
    await _reconcileSettingsAfterReplace(previousById[info.id], info);
    await _bundledTracker?.clearDismissed(info.id);
    if (_bundledDefs.any((d) => d.id == info.id)) {
      // Mark manual/dev-server installs so bundled migration logic never
      // silently grants permissions on a non-bundled package.
      await _bundledTracker?.markAutoGranted(info.id);
    }
    invalidateDependenciesCache(pluginId: info.id);
    invalidateUiSpecCache(pluginId: info.id);
    PluginBackup.touchUpdatedAt();
    return info;
  }

  /// Idempotently seeds bundled first-party `.fsba` plugins on first launch
  /// (or upgrades them when a newer bundled version ships), respecting explicit
  /// user removals and never overwriting locally mounted or temporarily
  /// unresolved dev plugins.
  Future<void> ensureBundledPlugins({String? locale}) {
    if (_bundledDefs.isEmpty) return Future<void>.value();
    final existing = _bundledSeedFuture;
    if (existing != null) return existing;
    final resolvedLocale = resolveHostLocale(locale);
    final future = _doEnsureBundledPlugins(locale: resolvedLocale);
    _bundledSeedFuture = future;
    future.catchError((_) {
      if (identical(_bundledSeedFuture, future)) _bundledSeedFuture = null;
    });
    return future;
  }

  Future<void> _doEnsureBundledPlugins({required String locale}) async {
    await init();
    final tracker = _bundledTracker;
    if (tracker == null) return;

    var hadTransientFailure = false;
    final dismissed = await tracker.loadDismissed();
    final existing = await _ffi.list(locale);
    final byId = {for (final p in existing) p.id: p};

    // Pre-filter candidates once before doing any async asset I/O.
    final candidates = <BundledPluginDef>[];
    for (final def in _bundledDefs) {
      final cur = byId[def.id];
      // Guard against clobbering an unresolved dev mount (e.g. unmounted volume)
      // that does not appear in `list()`, while still allowing recovery of
      // broken or WIT-incompatible installed `.fsba` records.
      if (cur == null && await _ffi.hasLiveOrUnresolvedDev(def.id)) {
        continue;
      }
      // Allow signed installs and same-version trust upgrades (unsigned or
      // retired first-party key) through the pre-check so we can inspect the
      // bundled archive's signer once loaded.
      final couldUpgradeTrust =
          cur != null &&
          !cur.isDev &&
          cur.rolledBackFrom != def.version &&
          (cur.signer == null ||
              PluginCatalog.retiredFirstPartyKeys.contains(cur.signer)) &&
          cur.version == def.version &&
          !dismissed.contains(def.id);
      if (!couldUpgradeTrust &&
          !BundledPluginTracker.shouldSeed(
            def: def,
            dismissed: dismissed,
            installedVersion: cur?.version,
            installedIsDev: cur?.isDev ?? false,
            rolledBackFrom: cur?.rolledBackFrom,
          )) {
        continue;
      }
      candidates.add(def);
    }

    if (candidates.isNotEmpty) {
      final loadedBytes = await Future.wait([
        for (final def in candidates) _bundledLoader(def.assetPath),
      ]);
      final latestAutoGranted = await tracker.loadAutoGranted();

      for (var i = 0; i < candidates.length; i++) {
        final def = candidates[i];
        final bytes = loadedBytes[i];
        if (bytes == null || bytes.isEmpty) {
          hadTransientFailure = true;
          continue;
        }
        // Re-read state right before each install so a concurrent remove(),
        // dev mount, or manual install of the same id is observed.
        final latestDismissed = await tracker.loadDismissed();
        final latestCur = (await _ffi.list(
          locale,
        )).where((p) => p.id == def.id).firstOrNull;
        if (latestCur == null && await _ffi.hasLiveOrUnresolvedDev(def.id)) {
          continue;
        }
        final installedSigner = latestCur?.signer;
        String? bundledSigner;
        final needsInspect =
            installedSigner != null ||
            (latestCur != null &&
                !latestCur.isDev &&
                latestCur.signer == null &&
                latestCur.version == def.version);
        if (needsInspect) {
          try {
            bundledSigner = (await _ffi.inspectFsba(bytes, locale)).signer;
          } catch (_) {
            hadTransientFailure = true;
            continue;
          }
        }
        if (!BundledPluginTracker.shouldSeed(
          def: def,
          dismissed: latestDismissed,
          installedVersion: latestCur?.version,
          installedIsDev: latestCur?.isDev ?? false,
          rolledBackFrom: latestCur?.rolledBackFrom,
          installedSigner: installedSigner,
          bundledSigner: bundledSigner,
        )) {
          continue;
        }
        try {
          // Only auto-approve on genuinely fresh bundled installations: not
          // currently loaded, not already tracked as an unresolved registry
          // record (which may come from a pre-ledger install whose prior
          // permission revocations must be preserved via `prev_approved ∩ declared`),
          // and not already in the auto-grant ledger.
          final hasExistingRecord =
              latestCur != null || await _ffi.hasKnownId(def.id);
          final shouldAutoApprove =
              !hasExistingRecord && !latestAutoGranted.contains(def.id);
          final installed = await _ffi.installFsba(
            bytes,
            locale,
            approvePermissions: shouldAutoApprove,
          );
          await _reconcileSettingsAfterReplace(latestCur, installed);
          invalidateDependenciesCache(pluginId: def.id);
          invalidateUiSpecCache(pluginId: def.id);
          if (shouldAutoApprove) {
            latestAutoGranted.add(def.id);
            await tracker.markAutoGranted(def.id);
          }
        } on ffi.PluginBridgeError catch (e) {
          if (e is! ffi.PluginBridgeError_PublisherChanged) {
            hadTransientFailure = true;
          }
          _log.warning('Failed to seed bundled plugin ${def.id}: $e');
        } catch (e) {
          hadTransientFailure = true;
          _log.warning('Failed to seed bundled plugin ${def.id}: $e');
        }
      }
    }
    if (hadTransientFailure) {
      _bundledSeedFuture = null;
    }
  }

  /// Returns whether [plugin] is an unmodified copy of a first-party `.fsba`
  /// shipped inside the signed App asset bundle.
  ///
  /// Compares the installed archive at [plugin.sourcePath] byte-for-byte
  /// against the matching asset in [_bundledDefs] so tampered manifests,
  /// third-party packages reusing a bundled ID, and dev mounts never match.
  Future<bool> isVerifiedBundled(ffi.PluginInfo plugin) async {
    if (plugin.isDev || plugin.sourcePath.isEmpty) return false;
    final def = _bundledDefs.where((d) => d.id == plugin.id).firstOrNull;
    if (def == null || def.version != plugin.version) return false;
    try {
      final bundledBytes = await _bundledLoader(def.assetPath);
      if (bundledBytes == null || bundledBytes.isEmpty) return false;
      final type = await FileSystemEntity.type(
        plugin.sourcePath,
        followLinks: false,
      );
      if (type != FileSystemEntityType.file) return false;
      final raf = await File(plugin.sourcePath).open();
      try {
        if (await raf.length() != bundledBytes.length) return false;
        final installedBytes = await raf.read(bundledBytes.length + 1);
        if (installedBytes.length != bundledBytes.length) return false;
        for (var i = 0; i < bundledBytes.length; i++) {
          if (installedBytes[i] != bundledBytes[i]) return false;
        }
        return true;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  Future<ffi.PluginInfo> mountDevDir(
    String dir, {
    String? locale,
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
  }) async {
    if (!_initialized) await init();
    final resolvedLocale = resolveHostLocale(locale);
    final previousById = await _snapshotPluginsById(resolvedLocale);
    final info = await _ffi.mountDevDir(
      dir,
      resolvedLocale,
      approvePermissions: approvePermissions,
      reviewedPermissions: reviewedPermissions,
      reviewedExecAllow: reviewedExecAllow,
      reviewedHttpAllow: reviewedHttpAllow,
      reviewedGuards: reviewedGuards,
    );
    await _reconcileSettingsAfterReplace(previousById[info.id], info);
    invalidateDependenciesCache(pluginId: info.id);
    invalidateUiSpecCache(pluginId: info.id);
    return info;
  }

  Future<ffi.PluginInfo> reload(String id, {String? locale}) async {
    if (!_initialized) await init();
    final resolvedLocale = resolveHostLocale(locale);
    final previousById = await _snapshotPluginsById(resolvedLocale);
    final info = await _ffi.reload(id, resolvedLocale);
    _reconcileAgentCommands(previousById[info.id], info, sameOrigin: true);
    await _scrubMismatchedSettings(info);
    invalidateDependenciesCache(pluginId: id);
    invalidateUiSpecCache(pluginId: id);
    return info;
  }

  Future<Map<String, ffi.PluginInfo>> _snapshotPluginsById(
    String locale,
  ) async {
    try {
      return {for (final p in await _ffi.list(locale)) p.id: p};
    } catch (_) {
      return const {};
    }
  }

  static bool _samePluginOrigin(ffi.PluginInfo prev, ffi.PluginInfo next) {
    if (prev.isDev != next.isDev) return false;
    if (prev.publisherKey != next.publisherKey) return false;
    if (prev.signer == next.signer) return true;
    final oldSigner = prev.signer;
    final newSigner = next.signer;
    if (oldSigner == null || newSigner == null) return false;
    return PluginCatalog.isInstalledFirstPartyKey(oldSigner) &&
        PluginCatalog.trustedFirstPartyKeys.contains(newSigner);
  }

  Future<void> _reconcileSettingsAfterReplace(
    ffi.PluginInfo? prev,
    ffi.PluginInfo next,
  ) async {
    final sameOrigin = prev == null || _samePluginOrigin(prev, next);
    _reconcileAgentCommands(prev, next, sameOrigin: sameOrigin);
    if (!sameOrigin) {
      if (await PluginSettings.remove(next.id)) {
        PluginBackup.touchUpdatedAt();
      }
      return;
    }
    await _scrubMismatchedSettings(next);
  }

  /// Reconciles stored agent command grants against a refreshed plugin list
  /// (covering startup and dev-watcher hot reloads that bypass `PluginService`
  /// mutation methods).
  void reconcileAgentCommandsSnapshot(
    List<ffi.PluginInfo>? prevPlugins,
    List<ffi.PluginInfo> nextPlugins,
  ) {
    if (!getIt.isRegistered<SettingStore>()) return;
    final prevById = prevPlugins == null
        ? null
        : {for (final p in prevPlugins) p.id: p};
    for (final next in nextPlugins) {
      final allowed = agentCommandsFor(next.id);
      if (allowed.isEmpty) continue;
      if (prevById != null) {
        final prev = prevById[next.id];
        final changed =
            prev == null ||
            prev.generation != next.generation ||
            prev.wasmDigest != next.wasmDigest ||
            prev.revoked != next.revoked ||
            prev.tripped != next.tripped ||
            !_stringListsEqual(prev.permissions, next.permissions) ||
            !_stringListsEqual(prev.approvedPermissions, next.approvedPermissions) ||
            !_stringListsEqual(prev.pendingPermissions, next.pendingPermissions) ||
            !_stringListsEqual(prev.execAllow, next.execAllow) ||
            !_stringListsEqual(prev.httpAllow, next.httpAllow) ||
            PluginCatalog.guardsWidened(prev.guards, next.guards);
        if (changed) {
          _reconcileAgentCommands(
            prev,
            next,
            sameOrigin: prev != null && _samePluginOrigin(prev, next),
          );
          continue;
        }
      }
      if (next.revoked != null) {
        setAgentCommands(next.id, const {});
        continue;
      }
      final valid = {
        for (final c in next.commands)
          if (c.tool != null) c.id,
      };
      final kept = allowed.where(valid.contains).toSet();
      if (kept.length != allowed.length) {
        setAgentCommands(next.id, kept);
      }
    }
  }

  static bool _stringListsEqual(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _execAllowWidened(List<String> prev, List<String> next) {
    final prevSet = prev.toSet();
    return next.any((entry) => !prevSet.contains(entry));
  }

  static bool _httpAllowWidened(List<String> prev, List<String> next) {
    if (prev.isEmpty) return next.isNotEmpty;
    if (next.isEmpty) return true;
    final prevSet = {for (final s in prev) s.toLowerCase()};
    return next.any((entry) => !prevSet.contains(entry.toLowerCase()));
  }

  /// Revokes per-command agent consent when a plugin changes origin, widens
  /// permissions/allowlists, is revoked, or alters a command's agent-consent
  /// contract.
  void _reconcileAgentCommands(
    ffi.PluginInfo? prev,
    ffi.PluginInfo next, {
    required bool sameOrigin,
  }) {
    final allowed = agentCommandsFor(next.id);
    if (allowed.isEmpty) return;
    if (!sameOrigin || prev == null || next.revoked != null) {
      setAgentCommands(next.id, const {});
      return;
    }
    final prevApproved = prev.approvedPermissions.toSet();
    final widened =
        next.pendingPermissions.isNotEmpty ||
        next.permissions.any((p) => !prevApproved.contains(p)) ||
        _execAllowWidened(prev.execAllow, next.execAllow) ||
        _httpAllowWidened(prev.httpAllow, next.httpAllow) ||
        PluginCatalog.guardsWidened(prev.guards, next.guards);
    if (widened) {
      setAgentCommands(next.id, const {});
      return;
    }
    final prevById = {for (final c in prev.commands) c.id: c};
    final nextById = {for (final c in next.commands) c.id: c};
    final kept = <String>{};
    for (final cmdId in allowed) {
      final oldCmd = prevById[cmdId];
      final newCmd = nextById[cmdId];
      if (oldCmd != null &&
          newCmd != null &&
          _sameAgentContract(oldCmd, newCmd)) {
        kept.add(cmdId);
      }
    }
    if (kept.length != allowed.length) {
      setAgentCommands(next.id, kept);
    }
  }

  static bool _sameAgentContract(ffi.PluginCommand a, ffi.PluginCommand b) {
    if (a.tool == null || b.tool == null || a.tool != b.tool) return false;
    if (a.id != b.id ||
        a.title != b.title ||
        a.description != b.description ||
        a.destructive != b.destructive ||
        a.contexts.length != b.contexts.length ||
        a.args.length != b.args.length) {
      return false;
    }
    for (var i = 0; i < a.contexts.length; i++) {
      if (a.contexts[i] != b.contexts[i]) return false;
    }
    for (var i = 0; i < a.args.length; i++) {
      final x = a.args[i];
      final y = b.args[i];
      if (x.key != y.key ||
          x.title != y.title ||
          x.description != y.description ||
          x.required_ != y.required_ ||
          x.value != y.value ||
          x.kind != y.kind) {
        return false;
      }
      if (x.kind case ffi.PluginSettingKind_Select(options: final ao)) {
        final bo = (y.kind as ffi.PluginSettingKind_Select).options;
        if (ao.length != bo.length) return false;
        for (var j = 0; j < ao.length; j++) {
          if (ao[j] != bo[j]) return false;
        }
      }
    }
    return true;
  }

  /// Scrubs stored settings/secrets for [info] against its live manifest schema.
  Future<void> scrubMismatchedSettings(
    ffi.PluginInfo info, {
    bool touchBackup = true,
  }) => _scrubMismatchedSettings(info, touchBackup: touchBackup);

  /// Scrubs stored settings/secrets for every currently installed plugin
  /// against its live manifest schema (e.g. after restoring a backup).
  Future<void> scrubAllInstalledSettings({bool touchBackup = false}) async {
    if (!_initialized) await init();
    final plugins = await _ffi.list('en');
    for (final info in plugins) {
      await _scrubMismatchedSettings(info, touchBackup: touchBackup);
    }
  }

  Future<void> _scrubMismatchedSettings(
    ffi.PluginInfo info, {
    bool touchBackup = true,
  }) async {
    if (!info.hasSettings) return;
    try {
      final changed = await PluginSettings.runSerialized(info.id, () async {
        final fields = await _ffi.settings(info.id, '{}', 'en');
        final secretKeys = <String>{};
        final valueKeys = <String>{};
        for (final field in fields) {
          if (field.kind is ffi.PluginSettingKind_Secret) {
            secretKeys.add(field.key);
          } else {
            valueKeys.add(field.key);
          }
        }
        return PluginSettings.scrubMismatchedUnlocked(
          info.id,
          secretKeys: secretKeys,
          valueKeys: valueKeys,
        );
      });
      if (changed && touchBackup) {
        PluginBackup.touchUpdatedAt();
      }
    } catch (_) {
      // Best-effort cleanup; ignore when runtime cannot query settings yet.
    }
  }

  /// Takes in the official catalog's list of withdrawn plugins ([raw], its
  /// JSON), which Rust checks: one that does not hold changes nothing.
  Future<void> applyRevocations(String raw) async {
    try {
      if (!_initialized) await init();
      final off = await _ffi.setRevocations(raw);
      if (off.isNotEmpty) {
        for (final id in off) {
          invalidateUiSpecCache(pluginId: id);
        }
        _log.warning('Withdrawn, turned off: $off');
      }
    } on ffi.PluginBridgeError catch (e) {
      _log.warning('Catalog revocations refused: $e');
    }
  }

  /// Puts back the version the last update of [id] replaced.
  Future<ffi.PluginInfo> rollback(
    String id, {
    String? locale,
    String? expectedVersion,
  }) async {
    if (!_initialized) await init();
    final resolvedLocale = resolveHostLocale(locale);
    final previousById = await _snapshotPluginsById(resolvedLocale);
    final info = await _ffi.rollback(
      id,
      resolvedLocale,
      expectedVersion: expectedVersion,
    );
    _reconcileAgentCommands(
      previousById[info.id],
      info,
      sameOrigin:
          previousById[info.id] != null &&
          _samePluginOrigin(previousById[info.id]!, info),
    );
    await _scrubMismatchedSettings(info);
    invalidateDependenciesCache(pluginId: id);
    invalidateDependenciesCache(pluginId: info.id);
    invalidateUiSpecCache(pluginId: id);
    invalidateUiSpecCache(pluginId: info.id);
    PluginBackup.touchUpdatedAt();
    return info;
  }

  Future<ffi.PluginInfo> approvePermissions(
    String id, {
    String? locale,
    List<String>? expectedPermissions,
    List<String>? expectedExecAllow,
    List<String>? expectedHttpAllow,
    BigInt? expectedGeneration,
    String? expectedWasmDigest,
    ffi.PluginGuardInfo? expectedGuards,
  }) async {
    if (!_initialized) await init();
    final info = await _ffi.approvePermissions(
      id,
      resolveHostLocale(locale),
      expectedPermissions: expectedPermissions,
      expectedExecAllow: expectedExecAllow,
      expectedHttpAllow: expectedHttpAllow,
      expectedGeneration: expectedGeneration,
      expectedWasmDigest: expectedWasmDigest,
      expectedGuards: expectedGuards,
    );
    invalidateUiSpecCache(pluginId: id);
    return info;
  }

  Future<void> setEnabled(
    String id, {
    required bool enabled,
    String? locale,
    bool touchBackup = true,
  }) async {
    if (!_initialized) await init();
    await _ffi.setEnabled(id, enabled, resolveHostLocale(locale));
    if (touchBackup) {
      PluginBackup.touchUpdatedAt();
    }
  }

  Future<void> remove(String id) async {
    await init();
    final isBundled = _bundledDefs.any((d) => d.id == id);
    var newlyDismissed = false;
    if (isBundled) {
      // Mark dismissed and wait for any in-flight bundled seed to finish so
      // removal cannot race with an active installFsba and get resurrected.
      newlyDismissed = await _bundledTracker?.markDismissed(id) ?? false;
      final inFlightSeed = _bundledSeedFuture;
      if (inFlightSeed != null) {
        await inFlightSeed.catchError((_) {});
      }
    }
    try {
      await _ffi.remove(id);
      invalidateDependenciesCache(pluginId: id);
      invalidateUiSpecCache(pluginId: id);
    } catch (_) {
      if (newlyDismissed) {
        await _bundledTracker?.clearDismissed(id);
      }
      rethrow;
    }
    await _store?.deletePlugin(id);
    await PluginSettings.remove(id);
    if (agentCommandsFor(id).isNotEmpty) setAgentCommands(id, const {});
    PluginBackup.touchUpdatedAt();
  }

  /// [id]'s settings form as it is filled in now, and the secrets that are set.
  Future<({List<ffi.PluginSetting> fields, Set<String> secrets})> settingsOf(
    String id, {
    String? locale,
  }) async {
    if (!_initialized) await init();
    final fields = await _ffi.settings(
      id,
      jsonEncode(PluginSettings.of(id)),
      resolveHostLocale(locale),
    );
    final secrets = fields.any((f) => f.kind is ffi.PluginSettingKind_Secret)
        ? (await PluginSettings.secretsOf(id)).keys.toSet()
        : const <String>{};
    return (fields: fields, secrets: secrets);
  }

  /// Keeps [values] as [id]'s settings, a null taking one back to its default:
  /// all of them, or none when any has a problem. Settings not in it stay.
  ///
  /// Validation and secret-key classification happen atomically under one
  /// manifest lock in Rust, rejecting superseded generations or secret-to-plain
  /// downgrades before writing anything.
  Future<({List<ffi.PluginSettingProblem> problems, List<String> changed})>
  saveSettings(
    String id,
    Map<String, Object?> values, {
    BigInt? expectedGeneration,
    List<String>? expectedSecretKeys,
  }) async {
    if (!_initialized) await init();
    return PluginSettings.runSerialized(id, () async {
      final checked = await _ffi.checkSettings(
        id,
        jsonEncode(values),
        expectedGeneration: expectedGeneration,
        expectedSecretKeys: expectedSecretKeys,
      );
      if (checked.problems.isNotEmpty) {
        return (problems: checked.problems, changed: const <String>[]);
      }
      final secret = checked.secretKeys.toSet();
      final saved = await PluginSettings.putUnlocked(
        id,
        values: {
          for (final MapEntry(:key, :value) in values.entries)
            if (!secret.contains(key))
              key: value is String && value.isEmpty ? null : value,
        },
        secrets: {
          for (final MapEntry(:key, :value) in values.entries)
            if (secret.contains(key))
              key: value is String && value.isNotEmpty ? value : null,
        },
      );
      if (saved.plainChanged) PluginBackup.touchUpdatedAt();
      return (problems: checked.problems, changed: saved.changed);
    });
  }

  /// Returns the allowed server IDs for [pluginId], or `null` when all servers
  /// are permitted on this device. An empty set denies all servers.
  Set<String>? allowedServersFor(String pluginId) {
    if (!getIt.isRegistered<SettingStore>()) return null;
    final map = Stores.setting.pluginAllowedServers.fetch();
    if (!map.containsKey(pluginId)) return null;
    final list = map[pluginId];
    if (list == null) return null;
    return list.toSet();
  }

  /// Whether [pluginId] may target [serverId] under the local server-scope policy.
  bool isServerAllowed(String pluginId, String? serverId) {
    if (serverId == null || serverId.isEmpty) return true;
    final allowed = allowedServersFor(pluginId);
    if (allowed == null) return true;
    return allowed.contains(serverId);
  }

  /// Restricts [pluginId] to [serverIds] (an empty iterable denies all servers),
  /// or permits all servers when [serverIds] is `null`.
  void setAllowedServers(String pluginId, Iterable<String>? serverIds) {
    if (!getIt.isRegistered<SettingStore>()) return;
    final prop = Stores.setting.pluginAllowedServers;
    final next = Map<String, List<String>>.from(prop.fetch());
    if (serverIds == null) {
      next.remove(pluginId);
    } else {
      final cleaned = {
        for (final id in serverIds)
          if (id.isNotEmpty) id,
      }.toList()
        ..sort();
      next[pluginId] = cleaned;
    }
    prop.put(next);
    invalidateUiSpecCache(pluginId: pluginId);
    _notifyAllowedServersChanged();
  }

  /// Rewrites [oldId] to [newId] across every plugin's local server allowlist.
  void renameAllowedServer(String oldId, String newId) {
    if (oldId.isEmpty ||
        newId.isEmpty ||
        oldId == newId ||
        !getIt.isRegistered<SettingStore>()) {
      return;
    }
    final prop = Stores.setting.pluginAllowedServers;
    final current = prop.fetch();
    Map<String, List<String>>? next;
    for (final entry in current.entries) {
      if (!entry.value.contains(oldId)) continue;
      final updated = {
        for (final id in entry.value)
          if (id.isNotEmpty) (id == oldId ? newId : id),
      }.toList()
        ..sort();
      next ??= Map<String, List<String>>.from(current);
      next[entry.key] = updated;
    }
    if (next != null) {
      prop.put(next);
      _notifyAllowedServersChanged();
    }
    invalidateUiSpecCache(serverId: oldId);
    invalidateUiSpecCache(serverId: newId);
  }

  /// Removes [serverId] from every plugin's local server allowlist while
  /// preserving explicit empty lists (deny-all) rather than deleting the key.
  void removeAllowedServer(String serverId) {
    if (serverId.isEmpty || !getIt.isRegistered<SettingStore>()) return;
    final prop = Stores.setting.pluginAllowedServers;
    final current = prop.fetch();
    Map<String, List<String>>? next;
    for (final entry in current.entries) {
      if (!entry.value.contains(serverId)) continue;
      final updated = {
        for (final id in entry.value)
          if (id.isNotEmpty && id != serverId) id,
      }.toList()
        ..sort();
      next ??= Map<String, List<String>>.from(current);
      next[entry.key] = updated;
    }
    if (next != null) {
      prop.put(next);
      _notifyAllowedServersChanged();
    }
    invalidateUiSpecCache(serverId: serverId);
  }

  /// Invokes an exported `api`, `job`, or `ui` function of [pluginId] bound to
  /// [serverId] (or this device when `serverId == LocalDevice.id`).
  Future<String> invoke({
    required ProviderContainer container,
    required String pluginId,
    required ffi.PluginExportKind kind,
    required String method,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
    bool unattended = false,
  }) => _recorded(
    container: container,
    pluginId: pluginId,
    serverId: serverId,
    entryPoint: '${kind.name}.$method',
    sudoPrompt: unattended ? null : sudoPrompt,
    unattended: unattended,
    call: (hostCall) => _ffi.invoke(
      ffi.PluginInvokeRequest(
        pluginId: pluginId,
        kind: kind,
        method: method,
        argsJson: jsonEncode(args),
        scope: _residentScopeFor(container, serverId),
        targetId: serverId,
        locale: resolveHostLocale(locale),
      ),
      hostCall,
    ),
  );

  PluginCancelHandle createCancelHandle() => _ffi.createCancelHandle();

  /// Runs [command] of [pluginId] on [target], of server [serverId] when it has
  /// one, until it answers or [cancel] is.
  Future<ffi.PluginCommandAnswer> runCommand({
    required ProviderContainer container,
    required String pluginId,
    required String command,
    required ffi.PluginCommandTarget target,
    required PluginCancelHandle cancel,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
    bool unattended = false,
  }) {
    final effectiveServerId = target is ffi.PluginCommandTarget_Global
        ? null
        : serverId;
    return _recorded(
      container: container,
      pluginId: pluginId,
      serverId: effectiveServerId,
      entryPoint: 'command.$command',
      sudoPrompt: unattended ? null : sudoPrompt,
      cancel: cancel,
      unattended: unattended,
      call: (hostCall) => _ffi.runCommand(
        pluginId,
        command,
        target,
        jsonEncode(args),
        cancel,
        hostCall,
        scope: _residentScopeFor(container, effectiveServerId),
        targetId: effectiveServerId,
        locale: resolveHostLocale(locale),
      ),
    );
  }

  /// What is wrong with [args] for [command] of [pluginId] on a server; nothing is
  /// run.
  Future<List<ffi.PluginSettingProblem>> checkCommand(
    String pluginId,
    String command,
    Map<String, Object?> args,
  ) async {
    if (!_initialized) await init();
    return _ffi.checkCommand(pluginId, command, jsonEncode(args));
  }

  /// Runs [command] of [pluginId] as an agent's [arguments], a JSON object, ask;
  /// what it answers. Atomically validates `agent: true`, permissions, and
  /// optional generation/digest in Rust under one registration snapshot, and
  /// always runs unattended with no sudo password or schedule mutation rights.
  Future<String> runAgentCommand({
    required ProviderContainer container,
    required String pluginId,
    required String command,
    required String arguments,
    required PluginCancelHandle cancel,
    String? serverId,
    String? locale,
    BigInt? expectedGeneration,
    String? expectedWasmDigest,
  }) async {
    // Asked again: what was allowed when the tools were listed may not be now.
    if (!agentCommandsFor(pluginId).contains(command)) {
      throw const ffi.PluginBridgeError.permissionDenied(permission: 'agent');
    }
    if (!_initialized) await init();
    final answer = await _recorded(
      container: container,
      pluginId: pluginId,
      serverId: serverId,
      entryPoint: 'command.$command',
      sudoPrompt: null,
      cancel: cancel,
      unattended: true,
      call: (hostCall) => _ffi.runAgentCommand(
        pluginId,
        command,
        arguments,
        cancel,
        hostCall,
        scope: _residentScopeFor(container, serverId),
        serverId: serverId,
        locale: resolveHostLocale(locale),
        expectedGeneration: expectedGeneration,
        expectedWasmDigest: expectedWasmDigest,
      ),
    );
    return switch (answer) {
      ffi.PluginCommandAnswer_Done(:final text) => text ?? 'Done.',
      ffi.PluginCommandAnswer_Refused(:final detail) =>
        throw ffi.PluginBridgeError.invalidArguments(detail: detail),
    };
  }

  /// The commands of [pluginId] the user lets agents run, on this device.
  Set<String> agentCommandsFor(String pluginId) {
    if (!getIt.isRegistered<SettingStore>()) return const {};
    return {...?Stores.setting.pluginAgentCommands.fetch()[pluginId]};
  }

  void setAgentCommands(String pluginId, Set<String> commands) {
    if (!getIt.isRegistered<SettingStore>()) return;
    final prop = Stores.setting.pluginAgentCommands;
    prop.put({
      for (final e in prop.fetch().entries)
        if (e.key != pluginId) e.key: e.value,
      if (commands.isNotEmpty) pluginId: commands.toList()..sort(),
    });
  }

  /// Makes [call], refused for a server [pluginId] is kept from, and records
  /// how it went.
  Future<T> _recorded<T>({
    required ProviderContainer container,
    required String pluginId,
    required String? serverId,
    required String entryPoint,
    required Future<T> Function(
      FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall,
    )
    call,
    PluginSudoPrompt? sudoPrompt,
    PluginCancelHandle? cancel,
    bool unattended = false,
  }) async {
    if (serverId != null &&
        serverId.isNotEmpty &&
        !isServerAllowed(pluginId, serverId)) {
      final err = ffi.PluginBridgeError.permissionDenied(
        permission: 'server:$serverId',
      );
      diagnostics.recordCall(
        pluginId: pluginId,
        serverId: serverId,
        entryPoint: entryPoint,
        durationMs: 0,
        errorKind: err.runtimeType.toString(),
      );
      throw err;
    }
    if (!_initialized) await init();
    final startTargetIdentity = targetIdentityFor(container, serverId);
    final sw = Stopwatch()..start();
    final hostCalls = <String, int>{};
    String? errorKind;
    try {
      return await call(
        (hostCall) => handleHostCall(
          container: container,
          pluginId: pluginId,
          serverId: serverId,
          call: hostCall,
          sudoPrompt: unattended ? null : sudoPrompt,
          cancel: cancel,
          hostCallCounts: hostCalls,
          expectedTargetIdentity: startTargetIdentity,
          unattended: unattended,
        ),
      );
    } catch (e) {
      errorKind = e.runtimeType.toString();
      _emitDevLog(pluginId, 'error', '$entryPoint failed: $e');
      rethrow;
    } finally {
      sw.stop();
      diagnostics.recordCall(
        pluginId: pluginId,
        serverId: serverId,
        entryPoint: entryPoint,
        durationMs: sw.elapsedMilliseconds,
        errorKind: errorKind,
        hostCalls: hostCalls,
      );
      _syncMetricRevision(container, serverId);
    }
  }

  static void _syncMetricRevision(
    ProviderContainer container,
    String? serverId,
  ) {
    if (serverId == null || serverId.isEmpty) return;
    try {
      container
          .read(pluginMetricsRevisionsProvider.notifier)
          .syncFromBackend(serverId);
    } catch (_) {
      // Container may already be disposed or uninitialized in bare tests.
    }
  }

  /// Error code emitted when a server's connection topology changes between
  /// dependency probing and execution.
  static const targetChangedErrorCode =
      PluginCapabilityBridge.targetChangedErrorCode;

  /// Computes a canonical connection-topology fingerprint for [spi] by reusing
  /// [SpiRouteQuery.routeSignatureOf] (covering `routes`, `dialMode`, and all
  /// reachable `Node`, `Credential`, `TailscaleAccount`, and pending refs as a
  /// deterministic BLAKE3 digest). Returns `null` when [spi] has no enabled
  /// routes.
  static String? targetIdentityOfSpi(Spi spi) {
    if (!spi.routes.any((r) => r.enabled)) return null;
    return SpiRouteQuery.routeSignatureOf(spi);
  }

  /// Target identity computed from a [ServersState] snapshot (suitable for
  /// `ref.watch(serversProvider.select(...))`).
  static String? targetIdentityForState(
    ServersState serversState,
    String? serverId,
  ) {
    if (serverId == null || serverId.isEmpty) return null;
    if (serverId == LocalDevice.id) return LocalDevice.id;
    final spi = serversState.servers[serverId];
    if (spi == null) return null;
    return targetIdentityOfSpi(spi);
  }

  /// Computes a target-bound resident isolation scope for [serverId].
  ///
  /// Binding the scope to the server's active destination endpoints ensures
  /// editing a saved server to point at a different host/port/user/Monitor URL
  /// immediately misses stale resident Stores from the previous target.
  static String? targetIdentityFor(
    ProviderContainer container,
    String? serverId,
  ) {
    if (serverId == null || serverId.isEmpty) return null;
    if (serverId == LocalDevice.id) return LocalDevice.id;
    final ServersState state;
    try {
      state = container.read(serversProvider);
    } catch (_) {
      return null;
    }
    return targetIdentityForState(state, serverId);
  }

  static String? _residentScopeFor(
    ProviderContainer container,
    String? serverId,
  ) => targetIdentityFor(container, serverId);

  /// Releases idle resident Wasmtime Stores older than [maxAge] (or all idle
  /// Stores when `maxAge == Duration.zero`) to reclaim memory on backgrounding
  /// or memory pressure.
  Future<int> trimIdleInstances([Duration maxAge = Duration.zero]) async {
    if (!_initialized) return 0;
    return _ffi.trimIdleInstances(maxAge);
  }

  /// Returns sorted plugin IDs explicitly blocked from targeting [serverId].
  List<String> _deniedPluginsFor(String? serverId) {
    if (serverId == null ||
        serverId.isEmpty ||
        !getIt.isRegistered<SettingStore>()) {
      return const [];
    }
    final map = Stores.setting.pluginAllowedServers.fetch();
    final denied = <String>[
      for (final e in map.entries)
        if (!e.value.contains(serverId)) e.key,
    ]..sort();
    return denied;
  }

  static String resolveHostLocale(String? explicit) {
    final trimmed = explicit?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    if (getIt.isRegistered<SettingStore>()) {
      final saved = Stores.setting.locale.fetch().trim();
      if (saved.isNotEmpty) return saved;
    }
    final platform = PlatformDispatcher.instance.locale.toLanguageTag().trim();
    return platform.isNotEmpty ? platform : 'en';
  }

  /// Snapshots plugin IDs excluded from [serverId] by per-server scope so
  /// queued lifecycle hooks observe the scope that existed when the event fired.
  List<String> excludedPluginsForServer(String? serverId) =>
      _deniedPluginsFor(serverId);

  /// Dispatches a typed lifecycle [event] to all enabled plugins subscribed to
  /// its kind and allowed on every server it names, or to [only] when it is
  /// that plugin's own affair.
  Future<List<String>> dispatchHook({
    required ProviderContainer container,
    required ffi.PluginHookEvent event,
    String? only,
    List<String>? excludedPlugins,
    String? locale,
  }) async {
    if (!_initialized) await init();
    final Iterable<String> denied =
        excludedPlugins ??
        {for (final id in event.servers) ..._deniedPluginsFor(id)};
    final serverId = event.servers.lastOrNull;
    // A removed server has no store or metrics left to write to.
    final targetId = event is ffi.PluginHookEvent_ServerRemoved ? null : serverId;
    // A command would dial: the server someone just disconnected, or one that
    // keeps failing, past its retry limit.
    final mayRun = switch (event) {
      ffi.PluginHookEvent_ServerConnected() ||
      ffi.PluginHookEvent_ServerStatus() => () => true,
      ffi.PluginHookEvent_ServerDisconnected() ||
      ffi.PluginHookEvent_ServerError() ||
      ffi.PluginHookEvent_ServerAdded() ||
      ffi.PluginHookEvent_ServerRemoved() ||
      ffi.PluginHookEvent_AppForeground() ||
      ffi.PluginHookEvent_AppBackground() ||
      ffi.PluginHookEvent_PluginEnabled() ||
      ffi.PluginHookEvent_PluginUpdated() ||
      ffi.PluginHookEvent_PluginDisabling() ||
      ffi.PluginHookEvent_SettingsChanged() => () => false,
      // A terminal or a transfer has a connection of its own, which says
      // nothing of the one commands go over.
      ffi.PluginHookEvent_SessionOpened() ||
      ffi.PluginHookEvent_SessionClosed() ||
      ffi.PluginHookEvent_CommandFinished() ||
      ffi.PluginHookEvent_TransferFinished() ||
      ffi.PluginHookEvent_ContainerChanged() => () =>
        targetId != null && _isConnected(container, targetId),
    };
    final expectedTargetIdentity = targetIdentityFor(container, targetId);
    try {
      return await _ffi.dispatchHook(
        event,
        (pluginId, call) async {
          if (_runsCommand(call) && !mayRun()) {
            return const ffi.PluginHostReply.unavailable(
              detail: 'serverNotConnected',
            );
          }
          return handleHostCall(
            container: container,
            pluginId: pluginId,
            serverId: targetId,
            call: call,
            expectedTargetIdentity: expectedTargetIdentity,
            unattended: true,
          );
        },
        only: only,
        scope: expectedTargetIdentity,
        targetId: targetId,
        excludedPlugins: denied.isEmpty ? null : (denied.toList()..sort()),
        locale: resolveHostLocale(locale),
      );
    } finally {
      _syncMetricRevision(container, targetId);
    }
  }

  /// What plugin [id]'s calls used since it was loaded; none before its first.
  Future<ffi.PluginUsage?> usageOf(String id) async {
    if (!_initialized) await init();
    return _ffi.usage(id);
  }

  /// Asks the plugins allowed on [serverId] that guard [action] whether it may be
  /// done there; those that object. Runs unattended with per-plugin shared
  /// cancellation deadlines bounded by each guard's declared `timeoutMs` so a
  /// timed-out guard never leaves an orphaned SSH command running on the server.
  Future<List<ffi.PluginObjection>> guard({
    required ProviderContainer container,
    required String serverId,
    required ffi.PluginGuardedAction action,
    Map<String, int> timeoutByPlugin = const {},
  }) async {
    if (!_initialized) await init();
    final denied = _deniedPluginsFor(serverId);
    final targetIdentity = targetIdentityFor(container, serverId);
    final startedAt = DateTime.now();
    final guardCancel = LocalPluginCancelHandle();
    final timers = <Timer>{};
    try {
      return await _ffi.guard(
        action,
        (pluginId, call) async {
          if (_runsCommand(call) && !_canRunGuardCommand(container, serverId)) {
            return const ffi.PluginHostReply.unavailable(
              detail: 'serverNotConnected',
            );
          }
          final timeoutMs = (timeoutByPlugin[pluginId] ?? 10000).clamp(
            100,
            10000,
          );
          final deadline = startedAt.add(Duration(milliseconds: timeoutMs));
          final remaining = deadline.difference(DateTime.now());
          if (guardCancel.isCancelled || remaining <= Duration.zero) {
            return const ffi.PluginHostReply.cancelled();
          }
          final callCancel = LocalPluginCancelHandle();
          unawaited(guardCancel.onCancel.then((_) => callCancel.cancel()));
          final timer = Timer(remaining, callCancel.cancel);
          timers.add(timer);
          try {
            return await handleHostCall(
              container: container,
              pluginId: pluginId,
              serverId: serverId,
              call: call,
              cancel: callCancel,
              expectedTargetIdentity: targetIdentity,
              unattended: true,
            );
          } finally {
            timer.cancel();
            timers.remove(timer);
            callCancel.dispose();
          }
        },
        targetId: serverId,
        scope: targetIdentity,
        excludedPlugins: denied.isEmpty ? null : denied,
        locale: resolveHostLocale(null),
      );
    } finally {
      for (final t in timers) {
        t.cancel();
      }
      timers.clear();
      guardCancel.cancel();
      guardCancel.dispose();
      _syncMetricRevision(container, serverId);
    }
  }

  /// Tells the plugins allowed on [serverId] that watch metrics of those that
  /// changed there.
  Future<void> tellMetricChanges({
    required ProviderContainer container,
    required String serverId,
  }) async {
    if (!_initialized) await init();
    final denied = _deniedPluginsFor(serverId);
    final targetIdentity = targetIdentityFor(container, serverId);
    try {
      await _ffi.tellMetricChanges(
        _whileConnected(
          container,
          serverId,
          expectedTargetIdentity: targetIdentity,
        ),
        targetId: serverId,
        scope: targetIdentity,
        excludedPlugins: denied.isEmpty ? null : denied,
        locale: resolveHostLocale(null),
      );
    } finally {
      _syncMetricRevision(container, serverId);
    }
  }

  /// Answers what a plugin asks of [serverId], commands only while it is
  /// connected: one would dial.
  Future<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
  _whileConnected(
    ProviderContainer container,
    String serverId, {
    String? expectedTargetIdentity,
  }) =>
      (pluginId, call) async {
        if (_runsCommand(call) && !_isConnected(container, serverId)) {
          return const ffi.PluginHostReply.unavailable(
            detail: 'serverNotConnected',
          );
        }
        return handleHostCall(
          container: container,
          pluginId: pluginId,
          serverId: serverId,
          call: call,
          expectedTargetIdentity: expectedTargetIdentity,
          unattended: true,
        );
      };

  /// Guards run right before an active user or MCP action on [serverId], where
  /// command execution may connect via `ensureExec`/Monitor without status
  /// polling having advanced `ServerConn` yet.
  static bool _canRunGuardCommand(
    ProviderContainer container,
    String serverId,
  ) {
    try {
      if (serverId == LocalDevice.id) return LocalDevice.isOffered;
      final spi = container.read(serversProvider).servers[serverId];
      if (spi == null) return false;
      if (SpiRouteQuery.isLocalServer(spi)) return LocalDevice.isOffered;
      return true;
    } on StateError {
      return false;
    }
  }
  static bool _isConnected(ProviderContainer container, String serverId) {
    try {
      if (serverId == LocalDevice.id) return LocalDevice.isOffered;
      return container.read(serversProvider).servers.containsKey(serverId) &&
          !(container.read(serverProvider(serverId)).conn <
              ServerConn.connected);
    } on StateError {
      return false;
    }
  }

  static bool _runsCommand(ffi.PluginHostCall call) => switch (call) {
    ffi.PluginHostCall_Exec() ||
    ffi.PluginHostCall_ExecArgv() ||
    ffi.PluginHostCall_ExecRoot() ||
    ffi.PluginHostCall_ExecRootStdin() ||
    ffi.PluginHostCall_JobRun() ||
    ffi.PluginHostCall_JobRunRoot() => true,
    _ => false,
  };

  /// Marks [serverId] as actively viewed (detail page open) so the probe
  /// scheduler uses focused cadence (`fast` = 3s) instead of background
  /// throttled cadence (`fast` = 10s).
  void acquireProbeFocus(String serverId) =>
      _probesDeps.acquireProbeFocus(serverId);

  /// Releases one active detail-page focus reference for [serverId].
  void releaseProbeFocus(String serverId) =>
      _probesDeps.releaseProbeFocus(serverId);

  bool isProbeFocused(String serverId) => _probesDeps.isProbeFocused(serverId);

  /// Plans and runs due declarative plugin probes over an already-connected
  /// SSH server using a single batched shell execution (one SSH channel RTT).
  Future<void> runScheduledSshProbes({
    required ProviderContainer container,
    required String serverId,
    required String targetOs,
    required CommandExec exec,
  }) => _probesDeps.runScheduledSshProbes(
    container: container,
    serverId: serverId,
    targetOs: targetOs,
    exec: exec,
  );

  /// Plans and runs due declarative plugin probes for the local host.
  Future<void> runScheduledLocalProbes({
    required ProviderContainer container,
    required String serverId,
    required String targetOs,
  }) => _probesDeps.runScheduledLocalProbes(
    container: container,
    serverId: serverId,
    targetOs: targetOs,
  );

  /// Releases probe scheduling state when a server is removed or reconfigured.
  Future<void> removeProbeTarget(
    String serverId, {
    bool clearFocus = false,
  }) => _probesDeps.removeProbeTarget(serverId, clearFocus: clearFocus);

  /// Deletes all server-scoped plugin store entries for a permanently removed
  /// server so deleted hosts do not leak store files or cache entries.
  Future<void> deleteServerStore(String serverId) =>
      _ensureStore().deleteScope(serverId);

  /// Carries server-scoped plugin store data over a server ID change.
  Future<void> renameServerStore(String oldId, String newId) =>
      _ensureStore().renameScope(oldId, newId);

  /// Drops server-scoped plugin store data for servers not in [liveServerIds]
  /// (removed via sync, or recreated by a late write after deletion).
  Future<void> pruneServerStores(
    Iterable<String>? Function() liveServerIds,
  ) => _ensureStore().retainScopes(() {
    final ids = liveServerIds();
    return ids == null ? null : [...ids, LocalDevice.id];
  });

  static const _isolateDecodeThresholdChars = 32 * 1024;

  static Future<Map<String, Object?>> _decodeJsonObject(String raw) async {
    Object? decoded;
    if (raw.length >= _isolateDecodeThresholdChars) {
      decoded = await Isolate.run<Object?>(() => jsonDecode(raw));
    } else {
      decoded = jsonDecode(raw);
    }
    if (decoded is String) {
      decoded = decoded.length >= _isolateDecodeThresholdChars
          ? await Isolate.run<Object?>(() => jsonDecode(decoded! as String))
          : jsonDecode(decoded);
    }
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Expected JSON object from plugin UI');
    }
    return decoded;
  }

  /// Invokes a plugin's declarative native UI function (`sbm:app/ui.card`).
  /// The Rust FFI layer already validates bounds inline in a single hop,
  /// avoiding a redundant second FFI roundtrip.
  Future<PluginUiNode> invokeUi({
    required ProviderContainer container,
    required String pluginId,
    required String method,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
  }) async {
    final raw = await invoke(
      container: container,
      pluginId: pluginId,
      kind: ffi.PluginExportKind.ui,
      method: method,
      args: args,
      serverId: serverId,
      locale: locale,
      sudoPrompt: sudoPrompt,
    );
    return PluginUiNode.fromMap(await _decodeJsonObject(raw));
  }

  /// Invokes a reactive plugin's `ui.spec` export once on mount or hot reload.
  Future<PluginUiSpec> invokeUiSpec({
    required ProviderContainer container,
    required String pluginId,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
  }) async {
    final raw = await invoke(
      container: container,
      pluginId: pluginId,
      kind: ffi.PluginExportKind.ui,
      method: 'spec',
      args: args,
      serverId: serverId,
      locale: locale,
      sudoPrompt: sudoPrompt,
    );
    return PluginUiSpec.fromMap(await _decodeJsonObject(raw));
  }

  /// Invokes a reactive plugin's `ui.action` export and returns the sparse
  /// state patch + host side effects (offloading large >32 KiB payloads to an
  /// isolate so 120Hz scrolling stays jitter-free).
  Future<PluginUiActionResult> invokeUiAction({
    required ProviderContainer container,
    required String pluginId,
    required Map<String, Object?> args,
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
  }) async {
    final raw = await invoke(
      container: container,
      pluginId: pluginId,
      kind: ffi.PluginExportKind.ui,
      method: 'action',
      args: args,
      serverId: serverId,
      locale: locale,
      sudoPrompt: sudoPrompt,
    );
    return PluginUiActionResult.fromMap(await _decodeJsonObject(raw));
  }

  /// Drops cached dependency probe results matching [pluginId] and/or [serverId].
  void invalidateDependenciesCache({String? pluginId, String? serverId}) =>
      _probesDeps.invalidateDependenciesCache(
        pluginId: pluginId,
        serverId: serverId,
      );

  /// Probes server-side CLI dependencies declared in [pluginId]'s manifest.
  ///
  /// Returns `null` strictly when the plugin declares no dependencies;
  /// transport, permission, drift, or parse failures throw typed
  /// [ffi.PluginBridgeError].
  Future<PluginDepCheckReport?> checkDependencies({
    required ProviderContainer container,
    required String pluginId,
    required String serverId,
    String? locale,
    bool forceRefresh = false,
  }) => _probesDeps.checkDependencies(
    container: container,
    pluginId: pluginId,
    serverId: serverId,
    locale: locale,
    forceRefresh: forceRefresh,
  );

  /// Plans a validated install command (and optional root script) for
  /// [selectedTools] via `sbm_app_runtime::deps`.
  Future<PluginDepInstallPlan> planDependencyInstall({
    required String pluginId,
    required PluginDepCheckReport report,
    required List<String> selectedTools,
    bool requireAuto = false,
    BigInt? expectedGeneration,
  }) => _probesDeps.planDependencyInstall(
    pluginId: pluginId,
    report: report,
    selectedTools: selectedTools,
    requireAuto: requireAuto,
    expectedGeneration: expectedGeneration,
  );

  /// Executes a host-mediated, manifest-validated package installation as root
  /// with live streamed stdout/stderr lines and cooperative cancellation.
  ({PluginCancelHandle cancel, Future<int> exitCode}) startInstallDependencies({
    required ProviderContainer container,
    required String pluginId,
    required String serverId,
    required PluginDepCheckReport report,
    required List<String> selectedTools,
    BigInt? expectedGeneration,
    String? expectedTargetIdentity,
    PluginSudoPrompt? sudoPrompt,
    PluginJobLineCallback? onLine,
  }) => _probesDeps.startInstallDependencies(
    container: container,
    pluginId: pluginId,
    serverId: serverId,
    report: report,
    selectedTools: selectedTools,
    expectedGeneration: expectedGeneration,
    expectedTargetIdentity: expectedTargetIdentity,
    sudoPrompt: sudoPrompt,
    onLine: onLine,
  );

  /// Starts a streaming `jobs.<method>` execution with cooperative cancellation
  /// and real-time line output from `job.line`, `job.run`, and `job.run_root`.
  ///
  /// The caller must call `cancel.dispose()` (or rely on the returned future
  /// completing, which does not auto-dispose until the handle is no longer needed).
  ({PluginCancelHandle cancel, Future<String> result}) startJob({
    required ProviderContainer container,
    required String pluginId,
    required String method,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
    PluginJobLineCallback? onLine,
  }) {
    final cancel = _ffi.createCancelHandle();
    final future = () async {
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      if (serverId != null &&
          serverId.isNotEmpty &&
          !isServerAllowed(pluginId, serverId)) {
        final err = ffi.PluginBridgeError.permissionDenied(
          permission: 'server:$serverId',
        );
        diagnostics.recordCall(
          pluginId: pluginId,
          serverId: serverId,
          entryPoint: 'job.$method',
          durationMs: 0,
          errorKind: err.runtimeType.toString(),
        );
        throw err;
      }
      await init();
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      final startTargetIdentity = targetIdentityFor(container, serverId);
      final sw = Stopwatch()..start();
      final hostCalls = <String, int>{};
      String? errorKind;
      try {
        return await _ffi.invokeCancellable(
          ffi.PluginInvokeRequest(
            pluginId: pluginId,
            kind: ffi.PluginExportKind.job,
            method: method,
            argsJson: jsonEncode(args),
            targetId: serverId,
            locale: resolveHostLocale(locale),
          ),
          cancel,
          (call) => handleHostCall(
            container: container,
            pluginId: pluginId,
            serverId: serverId,
            call: call,
            sudoPrompt: sudoPrompt,
            onJobLine: onLine,
            cancel: cancel,
            hostCallCounts: hostCalls,
            expectedTargetIdentity: startTargetIdentity,
          ),
        );
      } on ffi.PluginBridgeError catch (e) {
        errorKind = e.runtimeType.toString();
        _emitDevLog(pluginId, 'error', 'job.$method: $e');
        rethrow;
      } catch (e) {
        errorKind = e.runtimeType.toString();
        rethrow;
      } finally {
        sw.stop();
        diagnostics.recordCall(
          pluginId: pluginId,
          serverId: serverId,
          entryPoint: 'job.$method',
          durationMs: sw.elapsedMilliseconds,
          errorKind: errorKind,
          hostCalls: hostCalls,
        );
        _syncMetricRevision(container, serverId);
      }
    }();
    return (cancel: cancel, result: future);
  }

  /// Services a single host capability call from a running Wasm plugin.
  Future<ffi.PluginHostReply> handleHostCall({
    required ProviderContainer container,
    required String pluginId,
    required String? serverId,
    required ffi.PluginHostCall call,
    PluginSudoPrompt? sudoPrompt,
    PluginJobLineCallback? onJobLine,
    PluginCancelHandle? cancel,
    Map<String, int>? hostCallCounts,
    String? expectedTargetIdentity,
    bool unattended = false,
  }) => _capabilities.handleHostCall(
    container: container,
    pluginId: pluginId,
    serverId: serverId,
    call: call,
    sudoPrompt: sudoPrompt,
    onJobLine: onJobLine,
    cancel: cancel,
    hostCallCounts: hostCallCounts,
    expectedTargetIdentity: expectedTargetIdentity,
    unattended: unattended,
  );

  /// Maps Monitor's `/api/v1/apps/{id}/schedules*` HTTP response into the
  /// corresponding [`ffi.PluginHostReply`], preserving structured error codes.
  static ffi.PluginHostReply mapMonitorScheduleReply(
    MonitorPluginScheduleResponse resp, {
    bool unitReply = false,
  }) => PluginCapabilityBridge.mapMonitorScheduleReply(
    resp,
    unitReply: unitReply,
  );

  /// Delegates to [PluginCapabilityBridge.resolveExecIdentityForRoot].
  @visibleForTesting
  static Future<({bool isRoot, String? user})> resolveExecIdentityForRoot(
    CommandExec exec, {
    Spi? spi,
    Future<void>? cancel,
    Duration? probeTimeout,
  }) => PluginCapabilityBridge.resolveExecIdentityForRoot(
    exec,
    spi: spi,
    cancel: cancel,
    probeTimeout: probeTimeout,
  );

  /// Delegates to [PluginCapabilityBridge.argvCommand].
  @visibleForTesting
  static String argvCommand(List<String> argv) =>
      PluginCapabilityBridge.argvCommand(argv);
}
