import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart' show Err;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Reads currently loaded plugins from [container] without eagerly booting
/// the plugin runtime when uninitialized.
typedef LoadedPluginsReader = List<ffi.PluginInfo> Function(
  ProviderContainer container,
);

/// Reads plugin IDs excluded from targeting [serverId] in [container], or
/// returns `null` if the container is disposed.
typedef ExcludedPluginsForServerReader = List<String>? Function(
  ProviderContainer container,
  String serverId,
);

/// Dispatches a hook event through the host plugin service in [container].
typedef PluginHookDispatchFn = Future<void> Function({
  required ProviderContainer container,
  required ffi.PluginHookEvent event,
  String? only,
  List<String>? excludedPlugins,
});

/// Resolves the container-scoped [PluginHookDispatcher] for [tellPlugins].
typedef PluginHookDispatcherResolver = PluginHookDispatcher Function(
  ProviderContainer container,
);

/// Container-scoped dispatcher coordinating throttled, deduplicated lifecycle
/// hook dispatch from host server events to enabled plugins without eagerly
/// initializing the Wasmtime runtime when no plugins are loaded.
final class PluginHookDispatcher {
  static const _statusMinInterval = Duration(seconds: 10);
  static const _maxTrackedServers = 512;

  /// How long a plugin being turned off has for `pluginDisabling`.
  static const lastCall = Duration(seconds: 3);
  static final _log = Logger('PluginHooks');

  static LoadedPluginsReader? _defaultReadPlugins;
  static ExcludedPluginsForServerReader? _defaultReadExcludedPlugins;
  static PluginHookDispatchFn? _defaultDispatchHook;
  static PluginHookDispatcherResolver? _dispatcherResolver;

  /// Registers the provider-layer callbacks used by zero-arg
  /// [PluginHookDispatcher] instances and [tellPlugins].
  static void registerHostBridge({
    required LoadedPluginsReader readPlugins,
    required ExcludedPluginsForServerReader readExcludedPlugins,
    required PluginHookDispatchFn dispatchHook,
    required PluginHookDispatcherResolver dispatcherOf,
  }) {
    _defaultReadPlugins = readPlugins;
    _defaultReadExcludedPlugins = readExcludedPlugins;
    _defaultDispatchHook = dispatchHook;
    _dispatcherResolver = dispatcherOf;
  }

  final LoadedPluginsReader? _readPlugins;
  final ExcludedPluginsForServerReader? _readExcludedPlugins;
  final PluginHookDispatchFn? _dispatchHook;

  PluginHookDispatcher({
    this._readPlugins,
    this._readExcludedPlugins,
    this._dispatchHook,
  });

  final Map<String, DateTime> _lastStatusAt = {};

  /// Servers that answered since they last failed or were closed.
  final Set<String> _connected = {};

  /// What each failing server's plugins were last told, so the polls that go
  /// on failing the same way say nothing.
  final Map<String, ffi.PluginServerErrorKind> _failing = {};
  final Set<String> _inFlight = {};

  /// The version each plugin last ran as, the ones turned on, those still
  /// waiting for permission approval, and in-flight `pluginDisabling` futures.
  final Map<String, String> _versions = {};
  final Set<String> _enabled = {};
  final Set<String> _awaitingApproval = {};
  final Map<String, Future<void>> _disabling = {};
  Future<void> _foregroundQueue = Future.value();
  bool _foreground = true;

  final Map<String, Future<void>> _inventoryQueue = {};
  bool _disposed = false;

  /// Dispatches typed `serverConnected` (on state transition into `finished`)
  /// and throttled `serverStatus` hooks concurrently to enabled plugins.
  Future<void> onServerRefreshed({
    required ProviderContainer container,
    required String serverId,
    required bool justConnected,
    required String transport,
  }) async {
    if (_disposed) return;
    _connected.add(serverId);
    _failing.remove(serverId);
    final plugins = _pluginsOf(container);
    if (plugins.isEmpty) return;

    final tasks = <Future<void>>[];

    if (justConnected &&
        _hasHookSubscriber(plugins, ffi.PluginHookKind.serverConnected)) {
      tasks.add(
        _dispatchOnce(
          container: container,
          serverId: serverId,
          event: ffi.PluginHookEvent.serverConnected(
            serverId: serverId,
            transport: transport,
          ),
        ),
      );
    }

    if (_hasHookSubscriber(plugins, ffi.PluginHookKind.serverStatus)) {
      final now = DateTime.now();
      final last = _lastStatusAt[serverId];
      final key = _key(ffi.PluginHookKind.serverStatus, serverId);
      if (!_inFlight.contains(key) &&
          (last == null || now.difference(last) >= _statusMinInterval)) {
        _pruneStatusTimestamps(now);
        _lastStatusAt[serverId] = now;
        tasks.add(
          _dispatchOnce(
            container: container,
            serverId: serverId,
            event: ffi.PluginHookEvent.serverStatus(
              serverId: serverId,
              transport: transport,
            ),
          ),
        );
      }
    }

    if (tasks.isNotEmpty) {
      await Future.wait(tasks);
    }
  }

  /// A refresh of [serverId] failed with [error]: `serverDisconnected` when it
  /// had been answering, and `serverError` once until it answers again or
  /// fails another way.
  Future<void> onServerFailed({
    required ProviderContainer container,
    required String serverId,
    required Err? error,
  }) async {
    if (_disposed) return;
    final plugins = _pluginsOf(container);
    if (plugins.isEmpty) {
      _connected.remove(serverId);
      return;
    }
    final kind = serverErrorKindOf(error);
    final hasDisconnectSub = _hasHookSubscriber(
      plugins,
      ffi.PluginHookKind.serverDisconnected,
    );
    // Keep `_connected` while a prior disconnect dispatch is still in flight so
    // a subsequent disconnect after a quick recovery is retried on the next
    // failed refresh instead of being silently dropped.
    final tellDisconnect =
        _connected.contains(serverId) &&
        hasDisconnectSub &&
        !_inFlight.contains(
          _key(ffi.PluginHookKind.serverDisconnected, serverId),
        );
    if (tellDisconnect || !hasDisconnectSub) {
      _connected.remove(serverId);
    }
    // Not while the last one is still being told: it would be dropped, and
    // taken for told. The next failed refresh asks again.
    final tellError =
        _failing[serverId] != kind &&
        !_inFlight.contains(_key(ffi.PluginHookKind.serverError, serverId)) &&
        _hasHookSubscriber(plugins, ffi.PluginHookKind.serverError);
    if (tellError) _failing[serverId] = kind;
    await Future.wait([
      if (tellDisconnect)
        _dispatchOnce(
          container: container,
          serverId: serverId,
          event: ffi.PluginHookEvent.serverDisconnected(
            serverId: serverId,
            reason: ffi.PluginDisconnectReason.failed,
          ),
        ),
      if (tellError)
        _dispatchOnce(
          container: container,
          serverId: serverId,
          event: ffi.PluginHookEvent.serverError(
            serverId: serverId,
            error: kind,
          ),
        ),
    ]);
  }

  /// [serverId]'s connection was ended on this side, for [reason].
  Future<void> onServerClosed({
    required ProviderContainer container,
    required String serverId,
    required ffi.PluginDisconnectReason reason,
  }) async {
    if (_disposed) return;
    _failing.remove(serverId);
    if (!_connected.remove(serverId)) return;
    await _dispatchIfSubscribed(
      container: container,
      serverId: serverId,
      event: ffi.PluginHookEvent.serverDisconnected(
        serverId: serverId,
        reason: reason,
      ),
    );
  }

  /// [added] and [removed] servers. Called while the plugins' per-server scopes
  /// still name the removed ones, so a plugin hears only of its own.
  Future<void> onServersChanged({
    required ProviderContainer container,
    Iterable<String> added = const [],
    Iterable<String> removed = const [],
  }) async {
    if (_disposed) return;
    final plugins = _pluginsOf(container);
    final hasRemoved = _hasHookSubscriber(
      plugins,
      ffi.PluginHookKind.serverRemoved,
    );
    final hasAdded = _hasHookSubscriber(
      plugins,
      ffi.PluginHookKind.serverAdded,
    );
    final readExcluded = _readExcludedPlugins ?? _defaultReadExcludedPlugins;
    final tasks = <Future<void>>[];
    for (final id in removed) {
      _connected.remove(id);
      _failing.remove(id);
      _lastStatusAt.remove(id);
      if (!hasRemoved || readExcluded == null) continue;
      // Snapshot per-server exclusions now while the removed server is still in
      // scope, then queue delivery serially per server so rapid add/remove
      // transitions are never coalesced away.
      final excluded = readExcluded(container, id);
      if (excluded == null) return;
      tasks.add(
        _enqueueInventory(
          container: container,
          serverId: id,
          event: ffi.PluginHookEvent.serverRemoved(serverId: id),
          excludedPlugins: excluded,
        ),
      );
    }
    for (final id in added) {
      if (!hasAdded || readExcluded == null) continue;
      final excluded = readExcluded(container, id);
      if (excluded == null) return;
      tasks.add(
        _enqueueInventory(
          container: container,
          serverId: id,
          event: ffi.PluginHookEvent.serverAdded(serverId: id),
          excludedPlugins: excluded,
        ),
      );
    }
    if (tasks.isNotEmpty) {
      await Future.wait(tasks);
    }
  }

  Future<void> _enqueueInventory({
    required ProviderContainer container,
    required String serverId,
    required ffi.PluginHookEvent event,
    required List<String> excludedPlugins,
  }) {
    final prev = _inventoryQueue[serverId];
    Future<void> run() async {
      if (_disposed) return;
      final dispatch = _dispatchHook ?? _defaultDispatchHook;
      if (dispatch == null) return;
      try {
        await dispatch(
          container: container,
          event: event,
          excludedPlugins: excludedPlugins,
        );
      } on StateError {
        // Container was disposed while the hook was running.
      } catch (e, s) {
        _log.warning('hook ${event.kind.name} for $serverId failed: $e', e, s);
      }
    }

    late final Future<void> next;
    final body = prev == null ? run() : prev.then((_) => run());
    next = body.whenComplete(() {
      if (identical(_inventoryQueue[serverId], next)) {
        _inventoryQueue.remove(serverId);
      }
    });
    _inventoryQueue[serverId] = next;
    return next;
  }

  /// The loaded plugins, without bootstrapping the Wasmtime runtime when
  /// the plugin provider has never been initialized.
  List<ffi.PluginInfo> _pluginsOf(ProviderContainer container) {
    final reader = _readPlugins ?? _defaultReadPlugins;
    if (reader == null) return const [];
    return reader(container);
  }

  Future<void> _dispatchIfSubscribed({
    required ProviderContainer container,
    required String serverId,
    required ffi.PluginHookEvent event,
  }) async {
    if (!_hasHookSubscriber(_pluginsOf(container), event.kind)) return;
    await _dispatchOnce(
      container: container,
      serverId: serverId,
      event: event,
    );
  }

  /// Something that happened once: a session, a transfer, a container. Told
  /// each time, however many of a kind are on their way; the host bounds how
  /// many a plugin hears in a minute.
  Future<void> tell({
    required ProviderContainer container,
    required ffi.PluginHookEvent event,
  }) async {
    if (_disposed || !_hasHookSubscriber(_pluginsOf(container), event.kind)) {
      return;
    }
    await _dispatch(container: container, event: event);
  }

  /// The App came to the front, or left it. Serialized so rapid pause/resume
  /// transitions always reach plugins in transition order.
  Future<void> onForeground({
    required ProviderContainer container,
    required bool foreground,
  }) {
    if (_disposed || _foreground == foreground) return Future.value();
    _foreground = foreground;
    final event = foreground
        ? const ffi.PluginHookEvent.appForeground()
        : const ffi.PluginHookEvent.appBackground();
    final next = _foregroundQueue.then(
      (_) => tell(container: container, event: event),
    );
    _foregroundQueue = next.catchError((_) {});
    return next;
  }

  /// [plugins] as the App starts: nothing about them is news.
  void onPluginsLoaded(List<ffi.PluginInfo> plugins) {
    _versions
      ..clear()
      ..addAll({
        for (final p in plugins)
          if (p.enabled) p.id: p.version,
      });
    _enabled
      ..clear()
      ..addAll({
        for (final p in plugins)
          if (p.enabled) p.id,
      });
    _awaitingApproval
      ..clear()
      ..addAll({
        for (final p in plugins)
          if (p.enabled && p.pendingPermissions.isNotEmpty) p.id,
      });
  }

  /// [plugins] as they are now: each that was turned on, approved, or runs as
  /// another version than it last did, hears of it, whatever changed it.
  Future<void> onPluginsChanged({
    required ProviderContainer container,
    required List<ffi.PluginInfo> plugins,
  }) async {
    if (_disposed) return;
    final present = {for (final p in plugins) p.id};
    _versions.removeWhere((id, _) => !present.contains(id));
    _enabled.retainAll(present);
    _awaitingApproval.retainAll(present);
    final told = <Future<void>>[];
    for (final p in plugins) {
      if (!p.enabled) {
        _enabled.remove(p.id);
        _awaitingApproval.remove(p.id);
        continue;
      }
      final previous = _versions[p.id];
      _versions[p.id] = p.version;
      final turnedOn = _enabled.add(p.id);
      final wasAwaiting = _awaitingApproval.remove(p.id);
      final stillAwaiting = p.pendingPermissions.isNotEmpty;
      if (stillAwaiting) _awaitingApproval.add(p.id);
      final approved = wasAwaiting && !stillAwaiting;
      final event = previous != null && previous != p.version
          ? ffi.PluginHookEvent.pluginUpdated(
              previous: previous,
              version: p.version,
            )
          : (turnedOn || approved)
          ? ffi.PluginHookEvent.pluginEnabled(version: p.version)
          : null;
      if (event == null || !p.hasHooks) continue;
      told.add(_dispatch(container: container, event: event, only: p.id));
    }
    await Future.wait(told);
  }

  /// [pluginId] is about to be turned off or removed: its last call, which
  /// waits for only so long. Concurrent callers share the same in-flight
  /// future so the hook runs once and teardown never interrupts it early.
  Future<void> onPluginDisabling({
    required ProviderContainer container,
    required String pluginId,
  }) {
    if (_disposed) return Future.value();
    final existing = _disabling[pluginId];
    if (existing != null) return existing;
    late final Future<void> run;
    run = () async {
      for (final p in _pluginsOf(container)) {
        if (p.id != pluginId || !p.enabled || !p.hasHooks) continue;
        await _dispatch(
          container: container,
          event: ffi.PluginHookEvent.pluginDisabling(version: p.version),
          only: pluginId,
        ).timeout(lastCall, onTimeout: () {});
        break;
      }
    }().whenComplete(() {
      if (identical(_disabling[pluginId], run)) {
        _disabling.remove(pluginId);
      }
    });
    _disabling[pluginId] = run;
    return run;
  }

  void _pruneStatusTimestamps(DateTime now) {
    if (_lastStatusAt.length < _maxTrackedServers) return;
    _lastStatusAt.removeWhere(
      (_, ts) => now.difference(ts) >= _statusMinInterval * 6,
    );
    while (_lastStatusAt.length >= _maxTrackedServers) {
      _lastStatusAt.remove(_lastStatusAt.keys.first);
    }
  }

  static bool _hasHookSubscriber(
    List<ffi.PluginInfo> plugins,
    ffi.PluginHookKind kind,
  ) {
    for (final p in plugins) {
      if (!p.enabled || !p.hasHooks) continue;
      if (p.subscribedHooks.contains(kind)) {
        return true;
      }
    }
    return false;
  }

  static String _key(ffi.PluginHookKind kind, String serverId) =>
      '${kind.name}::$serverId';

  Future<void> _dispatchOnce({
    required ProviderContainer container,
    required String serverId,
    required ffi.PluginHookEvent event,
  }) async {
    final key = _key(event.kind, serverId);
    if (!_inFlight.add(key)) return;
    try {
      await _dispatch(container: container, event: event);
    } finally {
      _inFlight.remove(key);
    }
  }

  Future<void> _dispatch({
    required ProviderContainer container,
    required ffi.PluginHookEvent event,
    String? only,
  }) async {
    if (_disposed) return;
    final dispatch = _dispatchHook ?? _defaultDispatchHook;
    if (dispatch == null) return;
    try {
      await dispatch(container: container, event: event, only: only);
    } on StateError {
      // Container was disposed while the hook was running.
    } catch (e, s) {
      _log.warning('hook ${event.kind.name} failed: $e', e, s);
    }
  }

  void dispose() {
    _disposed = true;
    _lastStatusAt.clear();
    _connected.clear();
    _failing.clear();
    _inFlight.clear();
    _versions.clear();
    _enabled.clear();
    _inventoryQueue.clear();
    _awaitingApproval.clear();
    _disabling.clear();
    _foregroundQueue = Future.value();
  }
}

/// Tells the plugins of [event] from code that holds no `ref`. Nothing where
/// the app's providers are not up.
void tellPlugins(ffi.PluginHookEvent event) {
  final container = AppContainer.maybeContainer;
  final resolve = PluginHookDispatcher._dispatcherResolver;
  if (container == null || resolve == null) return;
  try {
    unawaited(resolve(container).tell(container: container, event: event));
  } on StateError {
    // Container was disposed before the event could be dispatched.
  }
}

extension PluginHookEventX on ffi.PluginHookEvent {
  ffi.PluginHookKind get kind => switch (this) {
    ffi.PluginHookEvent_ServerConnected() => ffi.PluginHookKind.serverConnected,
    ffi.PluginHookEvent_ServerStatus() => ffi.PluginHookKind.serverStatus,
    ffi.PluginHookEvent_ServerDisconnected() =>
      ffi.PluginHookKind.serverDisconnected,
    ffi.PluginHookEvent_ServerError() => ffi.PluginHookKind.serverError,
    ffi.PluginHookEvent_ServerAdded() => ffi.PluginHookKind.serverAdded,
    ffi.PluginHookEvent_ServerRemoved() => ffi.PluginHookKind.serverRemoved,
    ffi.PluginHookEvent_SessionOpened() => ffi.PluginHookKind.sessionOpened,
    ffi.PluginHookEvent_SessionClosed() => ffi.PluginHookKind.sessionClosed,
    ffi.PluginHookEvent_CommandFinished() => ffi.PluginHookKind.commandFinished,
    ffi.PluginHookEvent_TransferFinished() =>
      ffi.PluginHookKind.transferFinished,
    ffi.PluginHookEvent_ContainerChanged() =>
      ffi.PluginHookKind.containerChanged,
    ffi.PluginHookEvent_AppForeground() => ffi.PluginHookKind.appForeground,
    ffi.PluginHookEvent_AppBackground() => ffi.PluginHookKind.appBackground,
    ffi.PluginHookEvent_PluginEnabled() => ffi.PluginHookKind.pluginEnabled,
    ffi.PluginHookEvent_PluginUpdated() => ffi.PluginHookKind.pluginUpdated,
    ffi.PluginHookEvent_PluginDisabling() => ffi.PluginHookKind.pluginDisabling,
  };

  /// The servers it names. The last is the one a hook's calls are on: where a
  /// transfer went, when both its ends are servers.
  List<String> get servers => switch (this) {
    ffi.PluginHookEvent_ServerConnected(:final serverId) ||
    ffi.PluginHookEvent_ServerStatus(:final serverId) ||
    ffi.PluginHookEvent_ServerDisconnected(:final serverId) ||
    ffi.PluginHookEvent_ServerError(:final serverId) ||
    ffi.PluginHookEvent_ServerAdded(:final serverId) ||
    ffi.PluginHookEvent_ServerRemoved(:final serverId) ||
    ffi.PluginHookEvent_ContainerChanged(:final serverId) => [serverId],
    ffi.PluginHookEvent_SessionOpened(:final serverId) ||
    ffi.PluginHookEvent_SessionClosed(:final serverId) ||
    ffi.PluginHookEvent_CommandFinished(:final serverId) => [?serverId],
    ffi.PluginHookEvent_TransferFinished(:final fromServer, :final toServer) =>
      [?fromServer, ?toServer],
    ffi.PluginHookEvent_AppForeground() ||
    ffi.PluginHookEvent_AppBackground() ||
    ffi.PluginHookEvent_PluginEnabled() ||
    ffi.PluginHookEvent_PluginUpdated() ||
    ffi.PluginHookEvent_PluginDisabling() => const [],
  };
}

/// What a plugin is told of [error]: its kind, never its words, which may name
/// hosts, accounts and commands.
ffi.PluginServerErrorKind serverErrorKindOf(Err? error) {
  if (error == null) return ffi.PluginServerErrorKind.unreachable;
  if (error case SSHErr(
    type: SSHErrType.interactiveAuth || SSHErrType.passwordChangeRequired,
  )) {
    return ffi.PluginServerErrorKind.interaction;
  }
  return switch (classifyDialFailure(error)) {
    DialFailureClass.verificationMismatch ||
    DialFailureClass.firstContact => ffi.PluginServerErrorKind.verification,
    DialFailureClass.authentication => ffi.PluginServerErrorKind.authentication,
    DialFailureClass.unapprovedCommand ||
    DialFailureClass.userDecision => ffi.PluginServerErrorKind.interaction,
    DialFailureClass.configuration => ffi.PluginServerErrorKind.configuration,
    DialFailureClass.proxyDenial => ffi.PluginServerErrorKind.unreachable,
    DialFailureClass.unreachable =>
      _answered(error)
          ? ffi.PluginServerErrorKind.status
          : ffi.PluginServerErrorKind.unreachable,
  };
}

/// Whether [error] is of a server that was reached, and not of its connection.
bool _answered(Err error) => switch (error) {
  SSHErr(:final type, :final cause) => switch (type) {
    SSHErrType.segments ||
    SSHErrType.writeScript ||
    SSHErrType.getStatus => !_isConnectionLoss(cause),
    _ => false,
  },
  MonitorHttpErr(:final type) => switch (type) {
    MonitorHttpErrType.invalidResponse ||
    MonitorHttpErrType.notGranted ||
    MonitorHttpErrType.forbidden ||
    MonitorHttpErrType.notFound ||
    MonitorHttpErrType.badRequest => true,
    _ => false,
  },
  LocalServerErr() => true,
  _ => false,
};

bool _isConnectionLoss(Object? cause) => switch (cause) {
  SSHSocketError() ||
  SSHStateError() ||
  SSHKeepAliveError() ||
  SSHHandshakeError() ||
  SSHDisconnectError() ||
  SocketException() ||
  TimeoutException() ||
  HandshakeException() ||
  HttpException() => true,
  _ => false,
};
