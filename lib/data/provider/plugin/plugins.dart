import 'dart:async';

import 'package:fl_lib/fl_lib.dart' show Loggers;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_bundled.dart';
import 'package:server_box/core/plugin/plugin_dev_server.dart';
import 'package:server_box/core/plugin/plugin_image_cache.dart';
import 'package:server_box/core/plugin/plugin_permissions.dart';
import 'package:server_box/core/plugin/plugin_web_preview.dart';
import 'package:server_box/data/model/server/transport.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/plugin/metrics.dart';
import 'package:server_box/data/provider/plugin/plugin_hooks.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Increments the persisted open count for [pluginId] so the plugin picker
/// sheet's "Frequent" sort adapts to actual usage.
void recordPluginUsage(String pluginId) {
  if (pluginId.isEmpty || !getIt.isRegistered<SettingStore>()) return;
  try {
    final prop = Stores.setting.pluginUsageCounts;
    final next = Map<String, int>.from(prop.fetch());
    next[pluginId] = (next[pluginId] ?? 0) + 1;
    prop.put(next);
  } catch (e, s) {
    Loggers.app.warning('Record plugin usage failed', e, s);
  }
}

/// Appends any unseen [pluginIds] to `pluginInstallOrder` while preserving the
/// order of previously recorded IDs and deduplicating any legacy duplicates.
void syncPluginInstallOrder(Iterable<String> pluginIds) {
  if (!getIt.isRegistered<SettingStore>()) return;
  try {
    final prop = Stores.setting.pluginInstallOrder;
    final current = prop.fetch();
    final seen = <String>{};
    final next = <String>[];
    var changed = false;
    for (final id in current) {
      if (id.isNotEmpty && seen.add(id)) {
        next.add(id);
      } else {
        changed = true;
      }
    }
    for (final id in pluginIds) {
      if (id.isNotEmpty && seen.add(id)) {
        next.add(id);
        changed = true;
      }
    }
    if (changed) {
      prop.put(next);
    }
  } catch (e, s) {
    Loggers.app.warning('Sync plugin install order failed', e, s);
  }
}

/// Removes persisted install-order and usage-count records for an uninstalled
/// plugin.
void clearPluginTracking(String pluginId) {
  if (pluginId.isEmpty || !getIt.isRegistered<SettingStore>()) return;
  try {
    final orderProp = Stores.setting.pluginInstallOrder;
    final order = orderProp.fetch();
    if (order.contains(pluginId)) {
      orderProp.put([
        for (final id in order)
          if (id != pluginId) id,
      ]);
    }
    final usageProp = Stores.setting.pluginUsageCounts;
    final usage = usageProp.fetch();
    if (usage.containsKey(pluginId)) {
      final next = Map<String, int>.from(usage)..remove(pluginId);
      usageProp.put(next);
    }
  } catch (e, s) {
    Loggers.app.warning('Clear plugin tracking failed', e, s);
  }
}

void _bindServerLifecycleToPlugins(Ref ref, ServerLifecycle lifecycle) {
  final disposers = <void Function()>[
    lifecycle.onServersChanged(({required added, required removed}) {
      if (!ref.mounted) return;
      unawaited(
        ref.read(pluginHookDispatcherProvider).onServersChanged(
          container: ref.container,
          added: added,
          removed: removed,
        ),
      );
    }),
    lifecycle.onServerDataMigrate((oldId, newId) {
      if (!ref.mounted) return Future<void>.value();
      final pluginSvc = ref.read(pluginServiceProvider);
      try {
        pluginSvc.renameAllowedServer(oldId, newId);
      } catch (e, s) {
        Loggers.app.warning('Rename allowed server $oldId -> $newId', e, s);
      }
      return pluginSvc
          .renameServerStore(oldId, newId)
          .catchError(
            (Object e, StackTrace s) => Loggers.app.warning(
              'Move plugin store $oldId -> $newId',
              e,
              s,
            ),
          );
    }),
    lifecycle.onServerRouteChanged((serverId, {required clearFocus}) {
      if (!ref.mounted) return;
      try {
        ref.read(pluginMetricsRevisionsProvider.notifier).removeTarget(serverId);
      } catch (e, s) {
        Loggers.app.warning('Clear plugin metrics for server $serverId', e, s);
      }
      final pluginSvc = ref.read(pluginServiceProvider);
      pluginSvc.invalidateUiSpecCache(serverId: serverId);
      unawaited(
        pluginSvc
            .removeProbeTarget(serverId, clearFocus: clearFocus)
            .catchError(
              (Object e, StackTrace s) => Loggers.app.warning(
                'Remove probe target for server $serverId',
                e,
                s,
              ),
            ),
      );
    }),
    lifecycle.onServerDeleted((id) {
      if (!ref.mounted) return;
      try {
        ref.read(pluginMetricsRevisionsProvider.notifier).removeTarget(id);
      } catch (e, s) {
        Loggers.app.warning('Clear plugin metrics for server $id', e, s);
      }
      unawaited(
        ref.read(pluginHookDispatcherProvider).onServersChanged(
          container: ref.container,
          removed: [id],
        ),
      );
      final pluginSvc = ref.read(pluginServiceProvider);
      pluginSvc.invalidateUiSpecCache(serverId: id);
      try {
        pluginSvc.removeAllowedServer(id);
      } catch (e, s) {
        Loggers.app.warning('Remove allowed server for server $id', e, s);
      }
      unawaited(
        pluginSvc
            .removeProbeTarget(id, clearFocus: true)
            .catchError(
              (Object e, StackTrace s) => Loggers.app.warning(
                'Remove probe target for server $id',
                e,
                s,
              ),
            ),
      );
      unawaited(
        pluginSvc
            .deleteServerStore(id)
            .catchError(
              (Object e, StackTrace s) => Loggers.app.warning(
                'Delete plugin store for server $id',
                e,
                s,
              ),
            ),
      );
    }),
    lifecycle.onServerRefreshed(({
      required serverId,
      required justConnected,
      required transport,
      targetOs,
      sshExec,
    }) {
      if (!ref.mounted) return;
      unawaited(
        ref.read(pluginHookDispatcherProvider).onServerRefreshed(
          container: ref.container,
          serverId: serverId,
          justConnected: justConnected,
          transport: transport.name,
        ),
      );
      if (transport == ServerTransport.ssh &&
          sshExec != null &&
          targetOs != null) {
        unawaited(
          ref.read(pluginServiceProvider).runScheduledSshProbes(
            container: ref.container,
            serverId: serverId,
            targetOs: targetOs,
            exec: sshExec,
          ),
        );
      } else if (transport == ServerTransport.local &&
          targetOs != null &&
          LocalDevice.isOffered) {
        unawaited(
          ref.read(pluginServiceProvider).runScheduledLocalProbes(
            container: ref.container,
            serverId: serverId,
            targetOs: targetOs,
          ),
        );
      }
    }),
    lifecycle.onServerMetrics(({
      required serverId,
      required status,
      required serverName,
      required isLocal,
    }) {
      if (!ref.mounted) return;
      publishCoreServerMetrics(
        ref,
        serverId,
        status,
        serverName: serverName,
        isLocal: isLocal,
      );
    }),
    lifecycle.onServerFailed(({required serverId, required error}) {
      if (!ref.mounted) return;
      publishCoreServerOffline(ref, serverId);
      unawaited(
        ref.read(pluginHookDispatcherProvider).onServerFailed(
          container: ref.container,
          serverId: serverId,
          error: error,
        ),
      );
    }),
    lifecycle.onServerClosed(({required serverId, required reason}) {
      if (!ref.mounted) return;
      if (reason == ServerCloseReason.closed) {
        publishCoreServerOffline(ref, serverId);
      }
      unawaited(
        ref.read(pluginHookDispatcherProvider).onServerClosed(
          container: ref.container,
          serverId: serverId,
          reason: switch (reason) {
            ServerCloseReason.closed => ffi.PluginDisconnectReason.closed,
            ServerCloseReason.edited => ffi.PluginDisconnectReason.edited,
          },
        ),
      );
    }),
    lifecycle.onDependenciesInvalidated((serverId) {
      if (!ref.mounted) return;
      try {
        ref
            .read(pluginServiceProvider)
            .invalidateDependenciesCache(serverId: serverId);
      } catch (_) {}
    }),
  ];
  ref.onDispose(() {
    for (final dispose in disposers) {
      dispose();
    }
  });
}

/// Installs the process-wide plugin host bridges ([PluginBackup] and
/// [ServerLifecycle] plugin binder) deterministically at startup so early
/// sync/restore/server lifecycle events are never dropped before plugin
/// providers are first read.
void installPluginBridges() {
  PluginBackup.setOnPluginDisabling((pluginId) async {
    final container = AppContainer.maybeContainer;
    if (container == null) return;
    try {
      await container
          .read(pluginHookDispatcherProvider)
          .onPluginDisabling(container: container, pluginId: pluginId);
    } on StateError {
      // Container was disposed before the last-call hook ran.
    }
  });
  ServerLifecycle.registerBinder(_bindServerLifecycleToPlugins);
  TerminalSession.onSessionOpened = (serverId) =>
      tellPlugins(ffi.PluginHookEvent.sessionOpened(serverId: serverId));
  TerminalSession.onSessionClosed = (serverId) =>
      tellPlugins(ffi.PluginHookEvent.sessionClosed(serverId: serverId));
  TerminalSession.onCommandFinished = ({
    required serverId,
    required exitCode,
    required durationMs,
  }) => tellPlugins(
    ffi.PluginHookEvent.commandFinished(
      serverId: serverId,
      exitCode: exitCode,
      durationMs: durationMs,
    ),
  );
}

/// Singleton [PluginService] exposed via Riverpod so tests can override it.
final pluginServiceProvider = Provider<PluginService>((ref) {
  final svc = PluginService();
  ref.onDispose(svc.dispose);
  return svc;
});

/// Rebuilds watchers whenever any plugin's local server-scope allowlist changes.
final pluginAllowedServersVersionProvider = Provider.autoDispose<int>((ref) {
  final svc = ref.watch(pluginServiceProvider);
  void onChanged() => ref.invalidateSelf();
  svc.allowedServersVersion.addListener(onChanged);
  ref.onDispose(() => svc.allowedServersVersion.removeListener(onChanged));
  return svc.allowedServersVersion.value;
});

/// Container-scoped lifecycle hook dispatcher tied to the host container.
final pluginHookDispatcherProvider = Provider<PluginHookDispatcher>((ref) {
  final dispatcher = PluginHookDispatcher(
    readPlugins: (container) {
      try {
        if (!container.read(pluginsProvider.exists)) return const [];
        return container.read(pluginsProvider).asData?.value.plugins ??
            const [];
      } on StateError {
        return const [];
      }
    },
    readExcludedPlugins: (container, serverId) {
      try {
        return container
            .read(pluginServiceProvider)
            .excludedPluginsForServer(serverId);
      } on StateError {
        return null;
      }
    },
    dispatchHook: ({
      required container,
      required event,
      only,
      excludedPlugins,
    }) => container
        .read(pluginServiceProvider)
        .dispatchHook(
          container: container,
          event: event,
          only: only,
          excludedPlugins: excludedPlugins,
        ),
    tellMetricChanges: ({required container, required serverId}) => container
        .read(pluginServiceProvider)
        .tellMetricChanges(container: container, serverId: serverId),
  );
  ref.onDispose(dispatcher.dispose);
  return dispatcher;
});

/// Tells the plugins of [event] from code that holds no `ref`. Nothing where
/// the app's providers are not up.
void tellPlugins(ffi.PluginHookEvent event) {
  final container = AppContainer.maybeContainer;
  if (container == null) return;
  try {
    unawaited(
      container
          .read(pluginHookDispatcherProvider)
          .tell(container: container, event: event),
    );
  } on StateError {
    // Container was disposed before the event could be dispatched.
  }
}

/// Ephemeral LAN/loopback dev hot-reload server for mobile plugin iteration.
final pluginDevServerProvider = Provider<PluginDevServer>((ref) {
  final server = PluginDevServer();
  ref.onDispose(server.dispose);
  return server;
});

/// Ephemeral loopback server for opening legacy `ui/index.html` web bundles.
final pluginWebPreviewProvider = Provider<PluginWebPreviewServer>((ref) {
  final server = PluginWebPreviewServer();
  ref.onDispose(server.stop);
  return server;
});

bool _pluginInfoListEquals(List<ffi.PluginInfo> a, List<ffi.PluginInfo> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final x = a[i];
    final y = b[i];
    if (x.id != y.id ||
        x.version != y.version ||
        x.title != y.title ||
        x.glyph != y.glyph ||
        x.tone != y.tone ||
        x.icon != y.icon ||
        x.generation != y.generation ||
        x.enabled != y.enabled ||
        x.tripped != y.tripped ||
        x.revoked != y.revoked ||
        x.previousVersion != y.previousVersion ||
        x.rolledBackFrom != y.rolledBackFrom ||
        x.isDev != y.isDev ||
        x.hasNativeUi != y.hasNativeUi ||
        x.hasServerCard != y.hasServerCard ||
        x.hasProbes != y.hasProbes ||
        x.hasHooks != y.hasHooks ||
        x.hasWebUi != y.hasWebUi ||
        x.hasSettings != y.hasSettings ||
        x.cardSlot != y.cardSlot ||
        x.signer != y.signer ||
        x.publisherKey != y.publisherKey ||
        x.wasmDigest != y.wasmDigest ||
        x.sourcePath != y.sourcePath ||
        !listEquals(x.os, y.os) ||
        !listEquals(x.subscribedHooks, y.subscribedHooks) ||
        !listEquals(x.permissions, y.permissions) ||
        !listEquals(x.approvedPermissions, y.approvedPermissions) ||
        !listEquals(x.pendingPermissions, y.pendingPermissions) ||
        !_pluginMethodsEquals(x.methods, y.methods) ||
        !_pluginCommandsEquals(x.commands, y.commands)) {
      return false;
    }
  }
  return true;
}

bool _pluginCommandsEquals(
  List<ffi.PluginCommand> a,
  List<ffi.PluginCommand> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final x = a[i];
    final y = b[i];
    if (x.id != y.id ||
        x.title != y.title ||
        x.description != y.description ||
        x.icon != y.icon ||
        x.destructive != y.destructive ||
        x.shortcut != y.shortcut ||
        x.tool != y.tool ||
        !listEquals(x.contexts, y.contexts) ||
        !_pluginSettingsEquals(x.args, y.args)) {
      return false;
    }
  }
  return true;
}

bool _pluginSettingsEquals(
  List<ffi.PluginSetting> a,
  List<ffi.PluginSetting> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final x = a[i];
    final y = b[i];
    if (x.key != y.key ||
        x.title != y.title ||
        x.description != y.description ||
        x.required_ != y.required_ ||
        x.value != y.value ||
        !_pluginSettingKindEquals(x.kind, y.kind)) {
      return false;
    }
  }
  return true;
}

bool _pluginSettingKindEquals(
  ffi.PluginSettingKind a,
  ffi.PluginSettingKind b,
) => switch ((a, b)) {
  (
    ffi.PluginSettingKind_Select(options: final ao),
    ffi.PluginSettingKind_Select(options: final bo),
  ) =>
    listEquals(ao, bo),
  _ => a == b,
};

int _pluginSettingKindHash(ffi.PluginSettingKind kind) => switch (kind) {
  ffi.PluginSettingKind_Select(:final options) => Object.hashAll(options),
  _ => kind.hashCode,
};

bool _pluginMethodsEquals(
  List<ffi.PluginMethodInfo> a,
  List<ffi.PluginMethodInfo> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].kind != b[i].kind ||
        a[i].name != b[i].name ||
        !listEquals(a[i].params, b[i].params)) {
      return false;
    }
  }
  return true;
}

int _pluginInfoListHash(List<ffi.PluginInfo> list) => Object.hashAll(
  list.map(
    (p) => Object.hashAll([
      p.id,
      p.version,
      p.title,
      p.glyph,
      p.tone,
      p.icon,
      p.generation,
      p.enabled,
      p.tripped,
      p.revoked,
      p.previousVersion,
      p.rolledBackFrom,
      p.isDev,
      p.hasNativeUi,
      p.hasServerCard,
      p.hasProbes,
      p.hasHooks,
      p.hasWebUi,
      p.hasSettings,
      p.cardSlot,
      p.signer,
      p.publisherKey,
      p.wasmDigest,
      p.sourcePath,
      Object.hashAll(p.os),
      Object.hashAll(p.subscribedHooks),
      Object.hashAll(p.permissions),
      Object.hashAll(p.approvedPermissions),
      Object.hashAll(p.pendingPermissions),
      Object.hashAll(
        p.methods.map((m) => Object.hash(m.kind, m.name, Object.hashAll(m.params))),
      ),
      Object.hashAll(
        p.commands.map(
          (c) => Object.hash(
            c.id,
            c.title,
            c.description,
            c.icon,
            c.destructive,
            c.shortcut,
            c.tool,
            Object.hashAll(c.contexts),
            Object.hashAll(
              c.args.map(
                (a) => Object.hash(
                  a.key,
                  a.title,
                  a.description,
                  a.required_,
                  a.value,
                  _pluginSettingKindHash(a.kind),
                ),
              ),
            ),
          ),
        ),
      ),
    ]),
  ),
);

/// Mirrors Rust `TargetOs::from_str_lossy` (crates/sbm_app_runtime/src/lib.rs).
String _targetOsFamily(String raw) => switch (raw.trim().toLowerCase()) {
  'linux' => 'linux',
  'darwin' || 'macos' => 'darwin',
  'windows' => 'windows',
  'freebsd' => 'freebsd',
  _ => 'other',
};

/// Mirrors Rust `TargetOs::matches_str` so UI filtering agrees with the
/// probe and background schedulers.
@visibleForTesting
bool pluginOsMatches(List<String> declared, String targetOs) {
  if (declared.isEmpty) return true;
  final families = {for (final d in declared) _targetOsFamily(d)};
  if (targetOs.trim().toLowerCase() == 'bsd') {
    return families.contains('freebsd') || families.contains('other');
  }
  return families.contains(_targetOsFamily(targetOs));
}

/// Named host detail-card slots a plugin's `ui.card` can blend into.
enum PluginHostSlot {
  compute,
  storage,
  network,
  hardware,
  system;

  static PluginHostSlot? tryParse(String? raw) => switch (raw?.trim()) {
    'compute' => PluginHostSlot.compute,
    'storage' => PluginHostSlot.storage,
    'network' => PluginHostSlot.network,
    'hardware' => PluginHostSlot.hardware,
    'system' => PluginHostSlot.system,
    _ => null,
  };
}

/// How a plugin's `ui.card` is rendered on the server detail page.
enum PluginCardPlacement {
  /// Embedded inside the declared host card without an outer card border.
  inline,

  /// Rendered as a standalone server-detail card.
  card,

  /// Omitted from the server detail page (still reachable from tools/plugins).
  hidden;

  static PluginCardPlacement? tryParse(String? raw) => switch (raw?.trim()) {
    'inline' => PluginCardPlacement.inline,
    'card' => PluginCardPlacement.card,
    'hidden' => PluginCardPlacement.hidden,
    _ => null,
  };
}

/// Persisted per-plugin card placement overrides (`pluginId -> placement`).
class PluginCardPlacementsNotifier extends Notifier<Map<String, String>> {
  bool _writing = false;

  static Map<String, String> _read() {
    try {
      return Map<String, String>.unmodifiable(
        Stores.setting.pluginCardPlacements.fetch(),
      );
    } catch (_) {
      return const {};
    }
  }

  @override
  Map<String, String> build() {
    try {
      final listenable = Stores.setting.pluginCardPlacements.listenable();
      void onChanged() {
        if (_writing || !ref.mounted) return;
        state = _read();
      }

      listenable.addListener(onChanged);
      ref.onDispose(() => listenable.removeListener(onChanged));
    } catch (_) {
      // Tests without an initialized SettingStore keep in-memory state only.
    }
    return _read();
  }

  void setPlacement(String pluginId, PluginCardPlacement? placement) {
    final next = Map<String, String>.from(state);
    if (placement == null) {
      next.remove(pluginId);
    } else {
      next[pluginId] = placement.name;
    }
    state = Map<String, String>.unmodifiable(next);
    _writing = true;
    try {
      Stores.setting.pluginCardPlacements.put(next);
      PluginBackup.touchUpdatedAt();
    } catch (_) {
      // Tests without an initialized SettingStore keep in-memory state only.
    } finally {
      _writing = false;
    }
  }
}

final pluginCardPlacementsProvider =
    NotifierProvider<PluginCardPlacementsNotifier, Map<String, String>>(
      PluginCardPlacementsNotifier.new,
    );

extension PluginInfoX on ffi.PluginInfo {
  /// Host detail card slot declared by this plugin's manifest, or `null` when
  /// it defaults to a standalone card.
  PluginHostSlot? get declaredHostSlot => PluginHostSlot.tryParse(cardSlot);

  /// Effective detail-page placement combining user [overrides] with manifest
  /// `cardSlot`.
  PluginCardPlacement effectiveCardPlacement(Map<String, String> overrides) {
    final override = PluginCardPlacement.tryParse(overrides[id]);
    if (override != null) {
      if (override == PluginCardPlacement.inline && declaredHostSlot == null) {
        return PluginCardPlacement.card;
      }
      return override;
    }
    return declaredHostSlot != null
        ? PluginCardPlacement.inline
        : PluginCardPlacement.card;
  }

  /// Whether this plugin supports [targetOs] (when declared in manifest `os`)
  /// and the server's shell capability (when it requires `process`, `exec-argv`,
  /// or `root`).
  bool supportsServer({
    String? targetOs,
    required bool hasShellAccess,
  }) {
    final needsShell = PluginPermissions.requiresShellExec(permissions);
    if (needsShell && !hasShellAccess) return false;
    if (targetOs == null || targetOs.isEmpty) return true;
    return pluginOsMatches(os, targetOs);
  }
}

/// Value-equal projection of enabled plugins exporting `ui.card`, so
/// `ServerDetailPage` only rebuilds when server-card plugins actually change.
final class ServerCardPlugins {
  final List<ffi.PluginInfo> items;

  const ServerCardPlugins([this.items = const []]);

  List<ffi.PluginInfo> forServer({
    String? targetOs,
    required bool hasShellAccess,
  }) => [
    for (final p in items)
      if (p.supportsServer(
        targetOs: targetOs,
        hasShellAccess: hasShellAccess,
      ))
        p,
  ];

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ServerCardPlugins && _pluginInfoListEquals(items, other.items);

  @override
  int get hashCode => _pluginInfoListHash(items);
}

/// Value-equal projection of enabled plugins exposing an interactive UI
/// (`sbm:app/ui.spec` or `ui/index.html`) for server quick-action bars.
final class RunnableUiPlugins {
  final List<ffi.PluginInfo> items;

  const RunnableUiPlugins([this.items = const []]);

  List<ffi.PluginInfo> forServer({
    String? targetOs,
    required bool hasShellAccess,
  }) => [
    for (final p in items)
      if (p.supportsServer(
        targetOs: targetOs,
        hasShellAccess: hasShellAccess,
      ))
        p,
  ];

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RunnableUiPlugins && _pluginInfoListEquals(items, other.items);

  @override
  int get hashCode => _pluginInfoListHash(items);
}

/// A command, and the plugin that runs it.
typedef OfferedCommand = ({ffi.PluginInfo plugin, ffi.PluginCommand command});

/// Immutable snapshot of installed/mounted plugins and the latest reload status.
final class PluginsState {
  final List<ffi.PluginInfo> plugins;
  final List<ffi.PluginUnresolvedGuard> unresolvedGuards;
  final String? lastReloadError;
  final String? lastReloadPluginId;

  /// Locale for which initial bundled-plugin seeding has finished, observed by
  /// `PluginCatalogNotifier` to schedule its due update check without a
  /// provider import cycle.
  final String? bundledSeededLocale;

  const PluginsState({
    this.plugins = const [],
    this.unresolvedGuards = const [],
    this.lastReloadError,
    this.lastReloadPluginId,
    this.bundledSeededLocale,
  });

  ServerCardPlugins get serverCards => ServerCardPlugins([
    for (final p in plugins)
      if (p.enabled && p.hasServerCard) p,
  ]);

  RunnableUiPlugins get runnableUi => RunnableUiPlugins([
    for (final p in plugins)
      if (p.enabled && (p.hasNativeUi || p.hasWebUi)) p,
  ]);

  /// The commands offered in any of [contexts], each plugin's in its own order.
  List<OfferedCommand> commandsIn(Set<ffi.PluginCommandContext> contexts) => [
    for (final p in plugins)
      if (p.enabled)
        for (final command in p.commands)
          if (command.contexts.any(contexts.contains))
            (plugin: p, command: command),
  ];

  /// The commands an agent may run: fit for one, approved, healthy, and
  /// allowed by the user.
  List<OfferedCommand> agentCommands(PluginService service) => [
    for (final p in plugins)
      if (p.enabled &&
          p.pendingPermissions.isEmpty &&
          p.revoked == null &&
          p.tripped == null)
        for (final command in p.commands)
          if (command.tool != null &&
              service.agentCommandsFor(p.id).contains(command.id))
            (plugin: p, command: command),
  ];

  ffi.PluginInfo? byId(String id) {
    for (final p in plugins) {
      if (p.id == id) return p;
    }
    return null;
  }

  PluginsState copyWith({
    List<ffi.PluginInfo>? plugins,
    List<ffi.PluginUnresolvedGuard>? unresolvedGuards,
    String? lastReloadError,
    String? lastReloadPluginId,
    String? bundledSeededLocale,
    bool clearReloadError = false,
  }) => PluginsState(
    plugins: plugins ?? this.plugins,
    unresolvedGuards: unresolvedGuards ?? this.unresolvedGuards,
    lastReloadError:
        clearReloadError ? null : (lastReloadError ?? this.lastReloadError),
    lastReloadPluginId: clearReloadError
        ? null
        : (lastReloadPluginId ?? this.lastReloadPluginId),
    bundledSeededLocale: bundledSeededLocale ?? this.bundledSeededLocale,
  );
}

final pluginsProvider = AsyncNotifierProvider<PluginsNotifier, PluginsState>(
  PluginsNotifier.new,
);

/// Manages the lifecycle of loaded plugins and reacts to live hot-reload events
/// emitted by Rust's `PluginManager`.
class PluginsNotifier extends AsyncNotifier<PluginsState> {
  bool _disposed = false;
  ffi.PluginEventCursor? _cursor;
  int _refreshSeq = 0;
  String? _pendingReloadError;
  String? _pendingReloadPluginId;

  String get _locale => l10n.localeName;

  @override
  Future<PluginsState> build() async {
    _disposed = false;
    _pendingReloadError = null;
    _pendingReloadPluginId = null;
    ref.onDispose(() {
      _disposed = true;
      final cursor = _cursor;
      _cursor = null;
      // Wake any blocked `nextEvent()` in Rust before dropping the handle.
      cursor?.close();
      cursor?.dispose();
    });

    final svc = ref.read(pluginServiceProvider);
    await svc.init();
    if (_disposed) {
      return const PluginsState();
    }
    unawaited(
      svc
          .pruneServerStores(() {
            if (_disposed) return null;
            try {
              return ref.read(serversProvider).servers.keys;
            } catch (_) {
              return null;
            }
          })
          .catchError(
            (Object e, StackTrace s) =>
                Loggers.app.warning('Prune orphan plugin stores', e, s),
          ),
    );
    // Subscribe BEFORE listing or background bundled seeding so no lifecycle
    // event is missed and the UI displays the Plugins trigger as soon as the
    // first plugin is ready.
    final cursor = await svc.subscribeEvents();
    if (_disposed) {
      cursor.close();
      cursor.dispose();
      return const PluginsState();
    }
    _cursor = cursor;
    final List<ffi.PluginInfo> initial;
    final List<ffi.PluginUnresolvedGuard> unresolvedGuards;
    try {
      initial = await svc.list(locale: _locale);
      unresolvedGuards = await svc.unresolvedFailClosedGuards(locale: _locale);
    } catch (_) {
      if (identical(_cursor, cursor)) {
        _cursor = null;
        cursor.close();
        cursor.dispose();
      }
      rethrow;
    }
    if (!_disposed) {
      svc.reconcileAgentCommandsSnapshot(null, initial);
      _syncCanonicalInstallOrder(initial);
      ref.read(pluginHookDispatcherProvider).onPluginsLoaded(initial);
      ref.read(pluginMetricsRevisionsProvider.notifier).syncAllFromBackend();
      final locale = _locale;
      scheduleMicrotask(() {
        if (_disposed) return;
        unawaited(_listenEvents(svc, cursor));
        unawaited(() async {
          for (final p in initial) {
            if (_disposed) return;
            await svc.scrubMismatchedSettings(p, touchBackup: false);
          }
        }());
        unawaited(
          svc
              .ensureBundledPlugins(locale: locale)
              .then((_) {
                if (_disposed || !ref.mounted) return;
                final cur = state.asData?.value;
                if (cur != null && cur.bundledSeededLocale != locale) {
                  state = AsyncData(cur.copyWith(bundledSeededLocale: locale));
                }
              })
              .catchError((Object e, StackTrace s) {
                Loggers.app.warning('Seed bundled plugins', e, s);
              }),
        );
      });
    }
    final reloadError = _pendingReloadError;
    final reloadPluginId = _pendingReloadPluginId;
    _pendingReloadError = null;
    _pendingReloadPluginId = null;
    return PluginsState(
      plugins: initial,
      unresolvedGuards: unresolvedGuards,
      lastReloadError: reloadError,
      lastReloadPluginId: reloadPluginId,
    );
  }

  void _syncCanonicalInstallOrder(List<ffi.PluginInfo> plugins) {
    final ids = {for (final p in plugins) p.id};
    syncPluginInstallOrder([
      for (final b in kBundledPlugins)
        if (ids.contains(b.id)) b.id,
      for (final p in plugins) p.id,
    ]);
  }

  Future<void> _listenEvents(
    PluginService svc,
    ffi.PluginEventCursor cursor,
  ) async {
    try {
      while (!_disposed) {
        final ev = await cursor.nextEvent();
        if (ev == null || _disposed) break;
        try {
          switch (ev) {
            case ffi.PluginWatchEvent_ReloadFailed(:final id, :final reason):
              if (_disposed) break;
              final cur = state.asData?.value;
              if (cur == null) {
                _pendingReloadPluginId = id;
                _pendingReloadError = reason;
              } else {
                state = AsyncData(
                  cur.copyWith(lastReloadPluginId: id, lastReloadError: reason),
                );
              }
            case ffi.PluginWatchEvent_Removed(:final id):
              PluginImageCache.evictPlugin(id);
              svc.invalidateUiSpecCache(pluginId: id);
              svc.invalidateDependenciesCache(pluginId: id);
              clearPluginTracking(id);
              if (_disposed) break;
              ref
                  .read(pluginMetricsRevisionsProvider.notifier)
                  .syncAllFromBackend();
              await _reloadList(svc, clearReloadError: true);
            case ffi.PluginWatchEvent_Installed(:final id) ||
                ffi.PluginWatchEvent_Reloaded(:final id):
              PluginImageCache.evictPlugin(id);
              svc.invalidateUiSpecCache(pluginId: id);
              svc.invalidateDependenciesCache(pluginId: id);
              if (_disposed) break;
              ref
                  .read(pluginMetricsRevisionsProvider.notifier)
                  .syncAllFromBackend();
              await _reloadList(svc, clearReloadError: true);
              if (_disposed) break;
              final reloaded = state.asData?.value.byId(id);
              if (reloaded != null) {
                await svc.scrubMismatchedSettings(reloaded);
              }
            case ffi.PluginWatchEvent_PermissionsChanged(:final id) ||
                ffi.PluginWatchEvent_Toggled(:final id):
              svc.invalidateUiSpecCache(pluginId: id);
              if (_disposed) break;
              ref
                  .read(pluginMetricsRevisionsProvider.notifier)
                  .syncAllFromBackend();
              await _reloadList(svc, clearReloadError: true);
          }
        } catch (e, s) {
          if (_disposed) break;
          Loggers.app.warning('Handle plugin watch event $ev', e, s);
        }
      }
    } catch (_) {
      // Event stream exits cleanly on dispose or runtime shutdown.
    }
  }

  Future<void> _reloadList(
    PluginService svc, {
    bool clearReloadError = false,
  }) async {
    final seq = ++_refreshSeq;
    final list = await svc.list(locale: _locale);
    final unresolvedGuards = await svc.unresolvedFailClosedGuards(
      locale: _locale,
    );
    if (_disposed || seq != _refreshSeq) return;
    final prevPlugins = state.asData?.value.plugins;
    svc.reconcileAgentCommandsSnapshot(prevPlugins, list);
    _syncCanonicalInstallOrder(list);
    final cur = state.asData?.value ?? const PluginsState();
    final reloadError = clearReloadError
        ? null
        : (cur.lastReloadError ?? _pendingReloadError);
    final reloadPluginId = clearReloadError
        ? null
        : (cur.lastReloadPluginId ?? _pendingReloadPluginId);
    if (clearReloadError || _pendingReloadError != null) {
      _pendingReloadError = null;
      _pendingReloadPluginId = null;
    }
    state = AsyncData(
      PluginsState(
        plugins: list,
        unresolvedGuards: unresolvedGuards,
        lastReloadError: reloadError,
        lastReloadPluginId: reloadPluginId,
        bundledSeededLocale: cur.bundledSeededLocale,
      ),
    );
    unawaited(
      ref
          .read(pluginHookDispatcherProvider)
          .onPluginsChanged(container: ref.container, plugins: list),
    );
  }

  Future<void> _lastCall(String id) => ref
      .read(pluginHookDispatcherProvider)
      .onPluginDisabling(container: ref.container, pluginId: id);

  Future<void> refresh() async {
    final svc = ref.read(pluginServiceProvider);
    await svc.init();
    if (_disposed) return;
    await _reloadList(svc);
  }

  /// Queries the runtime directly for the live installed registration of [id],
  /// bypassing any in-flight refresh or stale provider cache.
  Future<ffi.PluginInfo?> livePluginById(String id) async {
    final svc = ref.read(pluginServiceProvider);
    await svc.init();
    return (await svc.list(locale: _locale)).where((p) => p.id == id).firstOrNull;
  }

  Future<ffi.PluginPreview> inspectFsba(List<int> bytes) async {
    final svc = ref.read(pluginServiceProvider);
    await svc.init();
    return svc.inspectFsba(bytes, locale: _locale);
  }

  Future<ffi.PluginPreview> inspectDevDir(String dir) async {
    final svc = ref.read(pluginServiceProvider);
    await svc.init();
    return svc.inspectDevDir(dir, locale: _locale);
  }

  Future<ffi.PluginInfo> installFsba(
    List<int> bytes, {
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
    ffi.PluginExpectedInstall? expectedState,
  }) async {
    final svc = ref.read(pluginServiceProvider);
    await svc.init();
    final info = await svc.installFsba(
      bytes,
      locale: _locale,
      approvePermissions: approvePermissions,
      reviewedPermissions: reviewedPermissions,
      reviewedExecAllow: reviewedExecAllow,
      reviewedHttpAllow: reviewedHttpAllow,
      reviewedGuards: reviewedGuards,
      expectedState: expectedState,
    );
    PluginImageCache.evictPlugin(info.id);
    syncPluginInstallOrder([info.id]);
    if (!_disposed) await _reloadList(svc, clearReloadError: true);
    return info;
  }

  Future<ffi.PluginInfo> mountDevDir(
    String dir, {
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
  }) async {
    final svc = ref.read(pluginServiceProvider);
    await svc.init();
    final info = await svc.mountDevDir(
      dir,
      locale: _locale,
      approvePermissions: approvePermissions,
      reviewedPermissions: reviewedPermissions,
      reviewedExecAllow: reviewedExecAllow,
      reviewedHttpAllow: reviewedHttpAllow,
      reviewedGuards: reviewedGuards,
    );
    PluginImageCache.evictPlugin(info.id);
    syncPluginInstallOrder([info.id]);
    if (!_disposed) await _reloadList(svc, clearReloadError: true);
    return info;
  }

  Future<ffi.PluginInfo> reloadPlugin(String id) async {
    final svc = ref.read(pluginServiceProvider);
    final info = await svc.reload(id, locale: _locale);
    PluginImageCache.evictPlugin(id);
    if (!_disposed) await _reloadList(svc, clearReloadError: true);
    return info;
  }

  /// Puts back the version the last update of [id] replaced.
  Future<ffi.PluginInfo> rollback(String id, {String? expectedVersion}) async {
    final svc = ref.read(pluginServiceProvider);
    final info = await svc.rollback(
      id,
      locale: _locale,
      expectedVersion: expectedVersion,
    );
    PluginImageCache.evictPlugin(id);
    if (!_disposed) await _reloadList(svc, clearReloadError: true);
    return info;
  }

  Future<ffi.PluginInfo> approvePermissions(
    String id, {
    List<String>? expectedPermissions,
    List<String>? expectedExecAllow,
    List<String>? expectedHttpAllow,
    BigInt? expectedGeneration,
    String? expectedWasmDigest,
    ffi.PluginGuardInfo? expectedGuards,
  }) async {
    final svc = ref.read(pluginServiceProvider);
    final info = await svc.approvePermissions(
      id,
      locale: _locale,
      expectedPermissions: expectedPermissions,
      expectedExecAllow: expectedExecAllow,
      expectedHttpAllow: expectedHttpAllow,
      expectedGeneration: expectedGeneration,
      expectedWasmDigest: expectedWasmDigest,
      expectedGuards: expectedGuards,
    );
    if (!_disposed) await _reloadList(svc);
    return info;
  }

  Future<void> setEnabled(String id, {required bool enabled}) async {
    final svc = ref.read(pluginServiceProvider);
    if (!enabled) await _lastCall(id);
    await svc.setEnabled(id, enabled: enabled, locale: _locale);
    if (_disposed) return;
    if (!enabled) {
      ref.read(pluginMetricsRevisionsProvider.notifier).syncAllFromBackend();
    }
    await _reloadList(svc);
  }

  /// Keeps [values] as [id]'s settings and tells it which changed; what is
  /// wrong with them when they were not kept.
  Future<List<ffi.PluginSettingProblem>> saveSettings(
    String id,
    Map<String, Object?> values, {
    BigInt? expectedGeneration,
    List<String>? expectedSecretKeys,
  }) async {
    final saved = await ref
        .read(pluginServiceProvider)
        .saveSettings(
          id,
          values,
          expectedGeneration: expectedGeneration,
          expectedSecretKeys: expectedSecretKeys,
        );
    if (!_disposed && saved.changed.isNotEmpty) {
      unawaited(
        ref
            .read(pluginHookDispatcherProvider)
            .onPluginSettings(
              container: ref.container,
              pluginId: id,
              keys: saved.changed,
            ),
      );
    }
    return saved.problems;
  }

  Future<void> remove(String id) async {
    final svc = ref.read(pluginServiceProvider);
    await _lastCall(id);
    await svc.remove(id);
    PluginImageCache.evictPlugin(id);
    clearPluginTracking(id);
    if (_disposed) return;
    ref.read(pluginMetricsRevisionsProvider.notifier).syncAllFromBackend();
    await _reloadList(svc);
  }
}
