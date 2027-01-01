import 'package:fl_lib/fl_lib.dart' hide Provider;
import 'package:flutter/foundation.dart' show VoidCallback, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';

/// Why a server's connection was closed locally.
enum ServerCloseReason {
  /// Closed by the user or the app.
  closed,

  /// Closed because the server configuration was edited.
  edited,
}

typedef ServerLifecycleHook = Future<void> Function(String serverId);
typedef ServerRenameHook = Future<void> Function(String oldId, String newId);
typedef ServerRenamedSyncHook = void Function(String oldId, String newId);
typedef ServerClearDataHook = Future<void> Function(String serverId);
typedef TailscaleAccountDeletedHook =
    Future<void> Function(TailscaleAccount account);
typedef ServerRefreshHandler =
    Future<void> Function({Spi? spi, bool onlyFailed, bool approveCommands});
typedef ServerInventoryChangedHook =
    void Function({required List<String> added, required List<String> removed});
typedef ServerDataMigrateHook =
    Future<void> Function(String oldId, String newId);
typedef ServerRouteChangedHook =
    void Function(String serverId, {required bool clearFocus});
typedef ServerDeletedHook = void Function(String serverId);
typedef ServerRefreshedHook = void Function({
  required String serverId,
  required bool justConnected,
  required ServerTransport transport,
  String? targetOs,
  CommandExec? sshExec,
});
typedef ServerMetricsHook = void Function({
  required String serverId,
  required ServerStatus status,
  required String serverName,
  required bool isLocal,
});
typedef ServerFailedHook = void Function({
  required String serverId,
  required Err? error,
});
typedef ServerClosedHook = void Function({
  required String serverId,
  required ServerCloseReason reason,
});
typedef ServerDepsInvalidatedHook = void Function(String? serverId);
typedef ServerLifecycleBinder = void Function(
  Ref ref,
  ServerLifecycle lifecycle,
);

/// Container-scoped lifecycle hooks for server deletion, rename, refresh,
/// topology reloads, and connection state transitions.
///
/// Downstream providers register their teardown, topology reload, or hook
/// dispatchers here so `ServersNotifier` and `ServerNotifier` stay at the base
/// of the provider dependency DAG without importing feature providers.
final class ServerLifecycle {
  static final List<ServerLifecycleBinder> _binders = [];
  static final Map<ServerLifecycle, Ref> _activeLifecycles = {};

  /// Registers a container-level [binder] invoked for every active and future
  /// [serverLifecycleProvider] instance so feature providers can subscribe
  /// without being imported by server providers. Returns an unregister handle.
  static VoidCallback registerBinder(ServerLifecycleBinder binder) {
    if (!_binders.contains(binder)) {
      _binders.add(binder);
      for (final entry in _activeLifecycles.entries.toList()) {
        if (entry.value.mounted) {
          binder(entry.value, entry.key);
        }
      }
    }
    return () => _binders.remove(binder);
  }

  /// Clears process-wide registered binders between isolated tests.
  @visibleForTesting
  static void resetBindersForTesting() => _binders.clear();

  static void _attach(Ref ref, ServerLifecycle lifecycle) {
    _activeLifecycles[lifecycle] = ref;
    ref.onDispose(() {
      _activeLifecycles.remove(lifecycle);
      lifecycle._dispose();
    });
    for (final binder in List<ServerLifecycleBinder>.of(_binders)) {
      if (ref.mounted) {
        binder(ref, lifecycle);
      }
    }
  }

  final List<ServerLifecycleHook> _beforeDelete = [];
  final List<ServerRenameHook> _beforeRename = [];
  final List<VoidCallback> _onTopologyChanged = [];
  final List<VoidCallback> _onBmcChanged = [];
  final List<ServerRenamedSyncHook> _onServerRenamed = [];
  final List<ServerClearDataHook> _onClearServerData = [];
  final List<TailscaleAccountDeletedHook> _onTailscaleAccountDeleted = [];
  final List<ServerInventoryChangedHook> _onServersChanged = [];
  final List<ServerDataMigrateHook> _onServerDataMigrate = [];
  final List<ServerRouteChangedHook> _onServerRouteChanged = [];
  final List<ServerDeletedHook> _onServerDeleted = [];
  final List<ServerRefreshedHook> _onServerRefreshed = [];
  final List<ServerMetricsHook> _onServerMetrics = [];
  final List<ServerFailedHook> _onServerFailed = [];
  final List<ServerClosedHook> _onServerClosed = [];
  final List<ServerDepsInvalidatedHook> _onDependenciesInvalidated = [];
  final Map<String, int> _deletingCounts = {};
  ServerRefreshHandler? _refreshHandler;

  bool isDeleting(String serverId) => (_deletingCounts[serverId] ?? 0) > 0;

  void Function() beginDelete(String serverId) {
    _deletingCounts[serverId] = (_deletingCounts[serverId] ?? 0) + 1;
    var done = false;
    return () {
      if (done) return;
      done = true;
      final remaining = (_deletingCounts[serverId] ?? 0) - 1;
      if (remaining <= 0) {
        _deletingCounts.remove(serverId);
      } else {
        _deletingCounts[serverId] = remaining;
      }
    };
  }

  void Function() onBeforeDelete(ServerLifecycleHook hook) {
    _beforeDelete.add(hook);
    return () => _beforeDelete.remove(hook);
  }

  void Function() onBeforeRename(ServerRenameHook hook) {
    _beforeRename.add(hook);
    return () => _beforeRename.remove(hook);
  }

  void Function() onRefresh(ServerRefreshHandler handler) {
    _refreshHandler = handler;
    return () {
      if (identical(_refreshHandler, handler)) _refreshHandler = null;
    };
  }

  void Function() onTopologyChanged(VoidCallback listener) {
    _onTopologyChanged.add(listener);
    return () => _onTopologyChanged.remove(listener);
  }

  void Function() onBmcChanged(VoidCallback listener) {
    _onBmcChanged.add(listener);
    return () => _onBmcChanged.remove(listener);
  }

  void Function() onServerRenamed(ServerRenamedSyncHook listener) {
    _onServerRenamed.add(listener);
    return () => _onServerRenamed.remove(listener);
  }

  void Function() onClearServerData(ServerClearDataHook hook) {
    _onClearServerData.add(hook);
    return () => _onClearServerData.remove(hook);
  }

  void Function() onTailscaleAccountDeleted(TailscaleAccountDeletedHook hook) {
    _onTailscaleAccountDeleted.add(hook);
    return () => _onTailscaleAccountDeleted.remove(hook);
  }

  void Function() onServersChanged(ServerInventoryChangedHook listener) {
    _onServersChanged.add(listener);
    return () => _onServersChanged.remove(listener);
  }

  void Function() onServerDataMigrate(ServerDataMigrateHook hook) {
    _onServerDataMigrate.add(hook);
    return () => _onServerDataMigrate.remove(hook);
  }

  void Function() onServerRouteChanged(ServerRouteChangedHook listener) {
    _onServerRouteChanged.add(listener);
    return () => _onServerRouteChanged.remove(listener);
  }

  void Function() onServerDeleted(ServerDeletedHook listener) {
    _onServerDeleted.add(listener);
    return () => _onServerDeleted.remove(listener);
  }

  void Function() onServerRefreshed(ServerRefreshedHook listener) {
    _onServerRefreshed.add(listener);
    return () => _onServerRefreshed.remove(listener);
  }

  void Function() onServerMetrics(ServerMetricsHook listener) {
    _onServerMetrics.add(listener);
    return () => _onServerMetrics.remove(listener);
  }

  void Function() onServerFailed(ServerFailedHook listener) {
    _onServerFailed.add(listener);
    return () => _onServerFailed.remove(listener);
  }

  void Function() onServerClosed(ServerClosedHook listener) {
    _onServerClosed.add(listener);
    return () => _onServerClosed.remove(listener);
  }

  void Function() onDependenciesInvalidated(ServerDepsInvalidatedHook listener) {
    _onDependenciesInvalidated.add(listener);
    return () => _onDependenciesInvalidated.remove(listener);
  }

  /// Runs every registered deletion hook for [serverId], including any hook
  /// registered while earlier hooks were awaiting.
  Future<void> beforeDelete(String serverId) async {
    final invoked = <ServerLifecycleHook>{};
    while (true) {
      final pending = [
        for (final hook in _beforeDelete)
          if (invoked.add(hook)) hook,
      ];
      if (pending.isEmpty) break;
      for (final hook in pending) {
        if (!_beforeDelete.contains(hook)) continue;
        await hook(serverId);
      }
    }
  }

  Future<void> beforeRename(String oldId, String newId) async {
    for (final hook in List<ServerRenameHook>.of(_beforeRename)) {
      await hook(oldId, newId);
    }
  }

  void _notifyAll<T>(
    List<T> listeners,
    String label,
    void Function(T listener) invoke,
  ) {
    for (final listener in List<T>.of(listeners)) {
      try {
        invoke(listener);
      } catch (e, s) {
        Loggers.app.warning('ServerLifecycle.$label listener failed', e, s);
      }
    }
  }

  /// Notifies mounted route topology providers to reload their snapshots.
  void notifyTopologyChanged() {
    _notifyAll(
      _onTopologyChanged,
      'notifyTopologyChanged',
      (listener) => listener(),
    );
  }

  /// Notifies BMC target providers to reload after a linked server mutation.
  void notifyBmcChanged() {
    _notifyAll(_onBmcChanged, 'notifyBmcChanged', (listener) => listener());
  }

  /// Notifies synchronous subscribers (such as workspaces) that a server id
  /// was renamed from [oldId] to [newId].
  void notifyServerRenamed(String oldId, String newId) {
    _notifyAll(
      _onServerRenamed,
      'notifyServerRenamed($oldId -> $newId)',
      (listener) => listener(oldId, newId),
    );
  }

  /// Runs asynchronous best-effort auxiliary data cleanup hooks for deleted
  /// [serverId] (such as terminal Agent chats), isolating failures per hook.
  Future<void> clearServerData(String serverId) async {
    for (final hook in List<ServerClearDataHook>.of(_onClearServerData)) {
      try {
        await hook(serverId);
      } catch (e, s) {
        Loggers.app.warning('Clear auxiliary data hook for server $serverId', e, s);
      }
    }
  }

  /// Invokes all Tailscale-account deletion hooks synchronously up to their
  /// first suspension point and completes once all returned futures settle.
  Future<void> notifyTailscaleAccountDeleted(TailscaleAccount account) {
    final futures = <Future<void>>[
      for (final hook in List<TailscaleAccountDeletedHook>.of(
        _onTailscaleAccountDeleted,
      ))
        hook(account),
    ];
    if (futures.isEmpty) return Future<void>.value();
    return Future.wait(futures).then((_) {});
  }

  /// Notifies subscribers of server inventory additions/removals.
  void notifyServersChanged({
    List<String> added = const [],
    List<String> removed = const [],
  }) {
    if (added.isEmpty && removed.isEmpty) return;
    _notifyAll(
      _onServersChanged,
      'notifyServersChanged',
      (listener) => listener(added: added, removed: removed),
    );
  }

  /// Invokes all server-data rename hooks synchronously up to their first
  /// suspension point and completes once all migrations finish.
  Future<void> migrateServerData(String oldId, String newId) {
    final futures = <Future<void>>[
      for (final hook in List<ServerDataMigrateHook>.of(_onServerDataMigrate))
        hook(oldId, newId),
    ];
    if (futures.isEmpty) return Future<void>.value();
    return Future.wait(futures).then((_) {});
  }

  /// Notifies subscribers that [serverId]'s route/topology or identity changed.
  void notifyServerRouteChanged(String serverId, {required bool clearFocus}) {
    _notifyAll(
      _onServerRouteChanged,
      'notifyServerRouteChanged($serverId)',
      (listener) => listener(serverId, clearFocus: clearFocus),
    );
  }

  /// Notifies subscribers that [serverId] is being permanently deleted.
  void notifyServerDeleted(String serverId) {
    _notifyAll(
      _onServerDeleted,
      'notifyServerDeleted($serverId)',
      (listener) => listener(serverId),
    );
  }

  /// Notifies subscribers that [serverId] completed a status refresh.
  void notifyServerRefreshed({
    required String serverId,
    required bool justConnected,
    required ServerTransport transport,
    String? targetOs,
    CommandExec? sshExec,
  }) {
    _notifyAll(
      _onServerRefreshed,
      'notifyServerRefreshed($serverId)',
      (listener) => listener(
        serverId: serverId,
        justConnected: justConnected,
        transport: transport,
        targetOs: targetOs,
        sshExec: sshExec,
      ),
    );
  }

  /// Notifies subscribers with updated core metrics for [serverId].
  void notifyServerMetrics({
    required String serverId,
    required ServerStatus status,
    required String serverName,
    required bool isLocal,
  }) {
    _notifyAll(
      _onServerMetrics,
      'notifyServerMetrics($serverId)',
      (listener) => listener(
        serverId: serverId,
        status: status,
        serverName: serverName,
        isLocal: isLocal,
      ),
    );
  }

  /// Notifies subscribers that [serverId] entered a failed state.
  void notifyServerFailed({required String serverId, required Err? error}) {
    _notifyAll(
      _onServerFailed,
      'notifyServerFailed($serverId)',
      (listener) => listener(serverId: serverId, error: error),
    );
  }

  /// Notifies subscribers that [serverId]'s connection was closed locally.
  void notifyServerClosed({
    required String serverId,
    required ServerCloseReason reason,
  }) {
    _notifyAll(
      _onServerClosed,
      'notifyServerClosed($serverId)',
      (listener) => listener(serverId: serverId, reason: reason),
    );
  }

  /// Notifies subscribers to drop cached dependency probe reports (for
  /// [serverId], or all servers when [serverId] is `null`).
  void notifyDependenciesInvalidated({String? serverId}) {
    _notifyAll(
      _onDependenciesInvalidated,
      'notifyDependenciesInvalidated(${serverId ?? '*'})',
      (listener) => listener(serverId),
    );
  }

  /// [approveCommands] is whether a refresh of [spi], which may ask what else
  /// it needs to, may also ask to approve a `ProxyCommand`.
  Future<void> requestRefresh({
    Spi? spi,
    bool onlyFailed = false,
    bool approveCommands = true,
  }) async {
    final handler = _refreshHandler;
    if (handler == null) {
      Loggers.app.warning(
        'ServerLifecycle.requestRefresh called before a refresh handler was registered',
      );
      return;
    }
    await handler(
      spi: spi,
      onlyFailed: onlyFailed,
      approveCommands: approveCommands,
    );
  }

  void _dispose() {
    _beforeDelete.clear();
    _beforeRename.clear();
    _onTopologyChanged.clear();
    _onBmcChanged.clear();
    _onServerRenamed.clear();
    _onClearServerData.clear();
    _onTailscaleAccountDeleted.clear();
    _onServersChanged.clear();
    _onServerDataMigrate.clear();
    _onServerRouteChanged.clear();
    _onServerDeleted.clear();
    _onServerRefreshed.clear();
    _onServerMetrics.clear();
    _onServerFailed.clear();
    _onServerClosed.clear();
    _onDependenciesInvalidated.clear();
    _deletingCounts.clear();
    _refreshHandler = null;
  }
}

final serverLifecycleProvider = Provider<ServerLifecycle>((ref) {
  final lifecycle = ServerLifecycle();
  ServerLifecycle._attach(ref, lifecycle);
  return lifecycle;
});
