import 'dart:async';

import 'package:fl_lib/fl_lib.dart' hide Provider;
import 'package:fl_pi_llm/fl_pi_llm.dart' show LlmPermissionMode;
import 'package:flutter/foundation.dart' show immutable, listEquals;
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/monitor/http_agent.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/app_foreground.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/monitor/agent_endpoint.dart';
import 'package:server_box/data/model/server/monitor/monitor_agent.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';

/// A task of a monitor agent: which server, which task.
typedef RemoteTaskRef = ({String serverId, String flowId});

/// Tasks an agent found, and the endpoint identities of that agent.
typedef RemoteTaskHits = ({List<MonitorAgentFlow> flows, Set<String>? agentEndpoints});

/// Permission mode configuration reported by a server's monitor agent.
typedef RemoteAgentMode = ({LlmPermissionMode defaultMode, bool bypassAllowed});

const _unset = Object();

bool _offers(ServerState s) {
  final caps = s.agentCapabilities;
  return caps != null && caps.features.contains(MonitorFeature.agentMode) && caps.access.ok;
}

/// Canonical set of normalized endpoint identities for the Monitor agent
/// behind [node] on [spi].
///
/// Nodes forming a recognized legacy direct primary/fallback pair share their
/// combined URL set so failing over between the pair's LAN and WAN URLs (or
/// dropping `fallbackAddr`) stays on the same agent, while editing both URLs
/// to a different agent produces a disjoint set and resets cached state.
/// Independent Monitor nodes scope non-direct URLs with their upstream `via`
/// routing path so two agents sharing a loopback URL over different SSH hops
/// never collide.
Set<String> _agentEndpointsForNode(
  Spi spi,
  MonitorNode node, {
  RouteGraph? graph,
}) {
  final equivIds = SpiRouteQuery.equivalentMonitorAgentNodeIds(
    spi,
    node.id,
    graph: graph,
  );
  final urls = <String>{};
  if (equivIds.length > 1) {
    final nodes = graph != null
        ? [
            for (final r in graph.routes)
              if (r.enabled && graph.nodes[r.nodeId] is MonitorNode)
                graph.nodes[r.nodeId]! as MonitorNode,
          ]
        : SpiRouteQuery.enabledMonitorNodesOf(spi);
    for (final candidate in nodes) {
      if (!equivIds.contains(candidate.id)) continue;
      final url = normalizeAgentEndpoint(candidate.url.toString());
      if (url.isNotEmpty) urls.add('url:$url');
    }
  }
  final selfUrl = normalizeAgentEndpoint(node.url.toString());
  final viaKey = RouteDialService.monitorViaRoutingKeyFor(
    spi,
    node,
    graph: graph,
  );
  if (selfUrl.isNotEmpty) {
    urls.add(viaKey == null ? 'url:$selfUrl' : 'via:$viaKey|url:$selfUrl');
  }
  if (urls.isEmpty) {
    urls.add(viaKey == null ? 'node:${node.id}' : 'via:$viaKey|node:${node.id}');
  }
  return urls;
}

Set<String> _monitorIdentityKeys(Spi spi) {
  final keys = <String>{};
  for (final node in SpiRouteQuery.enabledMonitorNodesOf(spi)) {
    keys.addAll(_agentEndpointsForNode(spi, node));
  }
  return keys;
}

/// Where a new app-wide Agent conversation is started: `null` for this device,
/// else the id of a server whose monitor agent runs it as a task.
///
/// Container-scoped and kept alive across Agent tab revisits so the selection
/// persists for the session while remaining isolated across `ProviderContainer`s.
final remoteAgentNewOnProvider =
    NotifierProvider<RemoteAgentNewOnNotifier, String?>(
      RemoteAgentNewOnNotifier.new,
    );

final class RemoteAgentNewOnNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? serverId) => state = serverId;
}

/// Ordered Monitor-enabled servers that currently offer Agent mode.
final remoteAgentServersProvider =
    Provider.autoDispose<List<({String id, String name})>>((ref) {
      final all = ref.watch(serversProvider);
      return [
        for (final id in all.serverOrder)
          if (all.servers[id] case final spi?
              when SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor) &&
                  ref.watch(serverProvider(id).select(_offers)))
            (id: id, name: spi.name),
      ];
    });

/// Immutable snapshot of remote Agent tasks across all offering servers.
@immutable
final class RemoteAgentTasksState {
  const RemoteAgentTasksState({
    this.servers = const [],
    this.tasks = const {},
    this.selected,
    this.modes = const {},
    this.errors = const {},
    this.more = const {},
    this.loading = const {},
  });

  /// Servers whose agent offers Agent mode to this account: their id and
  /// name, in the order the server list has them.
  final List<({String id, String name})> servers;

  /// Per server id, its tasks, newest first.
  final Map<String, List<MonitorAgentFlow>> tasks;

  /// The task shown in the Agent's conversation pane, instead of a chat of
  /// this device. Exclusive with `AgentChats.of(null)`: picking one clears
  /// the other.
  final RemoteTaskRef? selected;

  /// Per server id, the permission mode a new task runs in unless another is
  /// picked, and whether `bypass` may be, as its list last said.
  final Map<String, RemoteAgentMode> modes;

  /// Per server id, why its list could not be read, for the history to say.
  final Map<String, String> errors;

  /// Per server id, the cursor of the page after what [tasks] holds; absent
  /// once the list is whole.
  final Map<String, String> more;

  /// Servers whose first page is being read: nothing of theirs is listed yet.
  final Set<String> loading;

  RemoteAgentTasksState copyWith({
    List<({String id, String name})>? servers,
    Map<String, List<MonitorAgentFlow>>? tasks,
    Object? selected = _unset,
    Map<String, RemoteAgentMode>? modes,
    Map<String, String>? errors,
    Map<String, String>? more,
    Set<String>? loading,
  }) => RemoteAgentTasksState(
    servers: servers ?? this.servers,
    tasks: tasks ?? this.tasks,
    selected: identical(selected, _unset)
        ? this.selected
        : selected as RemoteTaskRef?,
    modes: modes ?? this.modes,
    errors: errors ?? this.errors,
    more: more ?? this.more,
    loading: loading ?? this.loading,
  );
}

/// Container-scoped Riverpod `autoDispose` provider coordinating the Agent mode
/// tasks of every server whose monitor agent runs them for this account.
///
/// Tasks stay on their machines: what is here is each agent's list as it last
/// said, kept current by its event stream while actively observed. Pausing or
/// dropping listeners pauses event streams via `ref.onCancel`, resuming
/// restarts them via `ref.onResume`, and disposal closes all links, disposes
/// the lifecycle listener, and clears the `AgentChats.onAppScopeSelected` hook.
final remoteAgentTasksProvider =
    NotifierProvider.autoDispose<RemoteAgentTasksNotifier, RemoteAgentTasksState>(
      RemoteAgentTasksNotifier.new,
    );

final class RemoteAgentTasksNotifier extends Notifier<RemoteAgentTasksState> {
  /// Tasks read per page.
  static const pageSize = 50;

  RemoteTaskRef? _selectedForEndpoints;
  Set<String>? _selectedAgentEndpoints;

  /// Per-server token of the latest in-flight `_load`, so an older request's
  /// `finally` never clears a replacement request's loading indicator.
  final _loadTokens = <String, Object>{};

  /// Servers whose next page is being read.
  final _loadingMore = <String>{};

  /// Per-server endpoint identities of the agent that supplied the currently
  /// cached `tasks` list, used to bind task-scoped replies/actions even across
  /// full link replacements.
  final _tasksAgentEndpoints = <String, Set<String>>{};

  final _links = <String, _Link>{};
  var _paused = false;

  late final void Function() _clearSelectedHook = _clearSelectedFromAppScope;

  @override
  RemoteAgentTasksState build() {
    _paused = false;
    final initialServers = ref.read(remoteAgentServersProvider);
    ref.listen(serversProvider, (_, _) => _sync());
    ref.listen(remoteAgentServersProvider, (_, _) => _sync());

    final lifecycle = AppLifecycleListener(
      onShow: _sync,
      onResume: _sync,
      onHide: _pause,
      onPause: _pause,
      onDetach: _pause,
    );
    ref.onDispose(lifecycle.dispose);

    ref.onCancel(() {
      _paused = true;
      _pause();
    });
    ref.onResume(() {
      _paused = false;
      Future.microtask(() {
        if (!ref.mounted || _paused) return;
        _sync();
      });
    });
    ref.onDispose(_dispose);

    Future.microtask(() {
      if (!ref.mounted || _paused) return;
      _sync();
    });

    return RemoteAgentTasksState(
      servers: List<({String id, String name})>.unmodifiable(initialServers),
    );
  }

  /// Returns the Monitor agent endpoint identities explicitly captured when
  /// [taskRef] was selected (e.g. from a search result row), or null.
  Set<String>? selectedAgentEndpointsFor(RemoteTaskRef taskRef) =>
      _selectedForEndpoints == taskRef ? _selectedAgentEndpoints : null;

  /// Server [serverId]'s new tasks now start in [mode].
  void setDefaultMode(String serverId, LlmPermissionMode mode) {
    if (!ref.mounted) return;
    final m = state.modes[serverId];
    if (m == null) return;
    state = state.copyWith(
      modes: Map<String, RemoteAgentMode>.unmodifiable({
        ...state.modes,
        serverId: (defaultMode: mode, bypassAllowed: m.bypassAllowed),
      }),
    );
  }

  /// Normalized endpoint identities of the Monitor agent currently associated
  /// with [serverId]'s open tasks, or null if no agent has answered yet.
  Set<String>? agentEndpointsOf(String serverId) {
    final eps =
        _links[serverId]?.respondingAgentEndpoints ??
        _tasksAgentEndpoints[serverId];
    return eps == null ? null : Set<String>.unmodifiable(eps);
  }

  /// Whether [serverId] currently has an enabled Monitor route configured.
  bool hasServer(String serverId) =>
      ref.mounted && _link(serverId, deferDrop: true) != null;

  /// Runs [action] against server [serverId]'s pooled route Monitor client,
  /// returning [RemoteAgentRan] with the action's value, or
  /// [RemoteAgentServerMissing] when [serverId] has no enabled Monitor route.
  ///
  /// Throws [RemoteAgentSwitchedException] when the server switches to a
  /// different independent Monitor agent before [action] runs (preventing stale
  /// task IDs or answers from hitting the wrong agent).
  ///
  /// When [expectedAgentEndpoints] is supplied, the call is bound to that
  /// specific agent identity even if `_link` replaced the server's link after
  /// an in-place route edit.
  Future<RemoteAgentRunResult<T>> run<T>(
    String serverId,
    Future<T> Function(MonitorHttpClient client) action, {
    Set<String>? expectedAgentEndpoints,
    void Function(Set<String> endpoints)? onAgentEndpoints,
  }) async {
    if (!ref.mounted) return RemoteAgentServerMissing<T>();
    final link = _link(serverId);
    if (link == null) return RemoteAgentServerMissing<T>();
    if (expectedAgentEndpoints != null) {
      final known = link.respondingAgentEndpoints ?? link.identityKeys;
      if (!known.any(expectedAgentEndpoints.contains)) {
        throw const RemoteAgentSwitchedException();
      }
    }
    try {
      final value = await link.run(
        action,
        abortOnAgentSwitch: true,
        expectedAgentEndpoints: expectedAgentEndpoints,
        onAgentEndpoints: onAgentEndpoints,
      );
      return RemoteAgentRan<T>(value);
    } on RemoteAgentSwitchedException {
      if (ref.mounted && identical(_links[serverId], link) && link.isRunning) {
        unawaited(_load(serverId));
      }
      rethrow;
    }
  }

  /// Server [serverId]'s events while observed: `flow`, `removed`, `pending`,
  /// `output`, `event`, `resync`.
  Stream<MonitorAgentEvent> events(String serverId) {
    if (!ref.mounted) return const Stream.empty();
    final link = _link(serverId, deferDrop: true);
    return link?.events.stream ?? const Stream.empty();
  }

  /// Reads every offering server's list again.
  Future<void> refresh() {
    if (!ref.mounted) return Future.value();
    final servers = _refreshOfferingServers();
    return Future.wait([for (final s in servers) _load(s.id)]);
  }

  /// Reads server [serverId]'s next page, if it has one and is not reading
  /// it already.
  Future<void> loadMore(String serverId) async {
    if (!ref.mounted) return;
    final cursor = state.more[serverId];
    final link = _link(serverId);
    if (cursor == null || link == null || !_loadingMore.add(serverId)) return;
    final expectedDigest = link.digest;
    final expectedAgentGen = link.agentGen;
    try {
      final page = await link.run(
        (c) => c.agentFlows(limit: pageSize, before: cursor),
        abortOnAgentSwitch: true,
      );
      if (!ref.mounted ||
          !identical(_links[serverId], link) ||
          link.digest != expectedDigest ||
          link.agentGen != expectedAgentGen) {
        return;
      }
      final had = state.tasks[serverId] ?? const <MonitorAgentFlow>[];
      final known = {for (final f in had) f.id};
      final merged = [
        ...had,
        ...page.flows.where((f) => !known.contains(f.id)),
      ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      final nextMore = {...state.more}..remove(serverId);
      if (page.next case final n?) nextMore[serverId] = n;
      state = state.copyWith(
        tasks: Map<String, List<MonitorAgentFlow>>.unmodifiable({
          ...state.tasks,
          serverId: List<MonitorAgentFlow>.unmodifiable(merged),
        }),
        more: Map<String, String>.unmodifiable(nextMore),
      );
    } on RemoteAgentSwitchedException {
      if (ref.mounted && identical(_links[serverId], link) && link.isRunning) {
        unawaited(_load(serverId));
      }
    } catch (e) {
      Loggers.app.warning('More agent tasks of $serverId', e);
    } finally {
      _loadingMore.remove(serverId);
    }
  }

  bool loadingMore(String serverId) => _loadingMore.contains(serverId);

  /// Tasks whose title or last line has [needle], as each server's agent finds
  /// them: the whole list, not only the pages read. [onAnswer] is told of each
  /// server's when it has answered; one that fails has none.
  Future<void> search(
    String needle, {
    required void Function(String serverId, RemoteTaskHits hits) onAnswer,
  }) async {
    if (!ref.mounted) return;
    Future<void> one(String id, _Link link) async {
      try {
        Set<String>? answeredEndpoints;
        final page = await link.run(
          (c) => c.agentFlows(limit: pageSize, query: needle),
          onAgentEndpoints: (eps) => answeredEndpoints = eps,
        );
        if (ref.mounted && answeredEndpoints != null) {
          onAnswer(id, (flows: page.flows, agentEndpoints: answeredEndpoints));
        }
      } catch (e) {
        Loggers.app.warning('Agent task search on $id', e);
      }
    }

    final servers = _refreshOfferingServers();
    await Future.wait([
      for (final s in servers)
        if (_link(s.id) case final link?) one(s.id, link),
    ]);
  }

  /// Shows task [taskRef] in the Agent's pane, optionally carrying the Monitor
  /// [agentEndpoints] that supplied [taskRef] (for example from a search result
  /// row) so opening the task binds to that exact agent identity.
  void select(RemoteTaskRef? taskRef, {Set<String>? agentEndpoints}) {
    if (!ref.mounted) return;
    if (taskRef != null) {
      AgentChats.onAppScopeSelected = _clearSelectedHook;
      _selectedForEndpoints = taskRef;
      _selectedAgentEndpoints = agentEndpoints == null
          ? null
          : Set<String>.unmodifiable(agentEndpoints);
    } else {
      _selectedForEndpoints = null;
      _selectedAgentEndpoints = null;
      if (identical(AgentChats.onAppScopeSelected, _clearSelectedHook)) {
        AgentChats.onAppScopeSelected = null;
      }
    }
    state = state.copyWith(selected: taskRef);
  }

  void _clearSelectedFromAppScope() {
    if (!ref.mounted) return;
    _selectedForEndpoints = null;
    _selectedAgentEndpoints = null;
    if (state.selected != null) {
      state = state.copyWith(selected: null);
    }
  }

  List<({String id, String name})> _refreshOfferingServers() {
    final servers = ref.read(remoteAgentServersProvider);
    if (!listEquals(state.servers, servers)) {
      state = state.copyWith(
        servers: List<({String id, String name})>.unmodifiable(servers),
      );
    }
    return servers;
  }

  _Link? _link(String serverId, {bool deferDrop = false}) {
    void dropNowOrLater() {
      if (!deferDrop) {
        _drop(serverId);
      } else if (_links.containsKey(serverId) ||
          state.tasks.containsKey(serverId)) {
        // Avoid synchronous provider-state mutations when called during another
        // notifier's `build()` (e.g. `RemoteTaskView` subscribing to `events`).
        Future.microtask(() {
          if (ref.mounted) _drop(serverId);
        });
      }
    }

    final spi = ref.read(serversProvider).servers[serverId];
    if (spi == null || !SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor)) {
      dropNowOrLater();
      return null;
    }
    final digest = RouteDialService.monitorConfigDigest(spi);
    final nextKeys = _monitorIdentityKeys(spi);
    final link = _links[serverId];
    if (link != null) {
      if (link.digest == digest) return link;
      // Preserve UI selection, cached tasks, and live event subscribers only
      // when the actual responding agent (if known) still shares a URL with the
      // updated routes — never merely because some other fallback URL overlaps.
      final activeEndpoints = link.respondingAgentEndpoints;
      final sameAgent = activeEndpoints != null
          ? activeEndpoints.any(nextKeys.contains)
          : link.identityKeys.any(nextKeys.contains);
      if (sameAgent) {
        link.rebind(spi, digest, nextKeys);
        return link;
      }
      if (deferDrop) {
        dropNowOrLater();
        return null;
      }
      _drop(serverId);
    }
    return _links[serverId] = _Link(
      serverId,
      spi,
      digest,
      nextKeys,
      onClearCachedState: _clearCachedState,
      onEvent: _onEvent,
      onRequestLoad: (id) => unawaited(_load(id)),
      hasTasks: (id) => ref.mounted && state.tasks.containsKey(id),
      isLoadInFlight: _loadTokens.containsKey,
    );
  }

  void _pause() {
    for (final l in _links.values) {
      l.stop();
    }
  }

  /// Follows the servers that offer Agent mode now, and forgets the rest.
  void _sync() {
    if (!ref.mounted) return;
    final servers = _refreshOfferingServers();
    final offering = {for (final s in servers) s.id};
    for (final id in [...state.tasks.keys, ..._links.keys]) {
      if (!offering.contains(id)) _drop(id);
    }
    if (_paused || !isAppForeground()) return;
    for (final id in offering) {
      if (_link(id) case final link?) {
        link.start();
        if (!state.tasks.containsKey(id) && !_loadTokens.containsKey(id)) {
          unawaited(_load(id));
        }
      }
    }
  }

  /// Reads server [serverId]'s newest page. What was read before it stays:
  /// a page further down is still where the list left off.
  Future<void> _load(String serverId) async {
    if (!ref.mounted) return;
    final link = _link(serverId);
    if (link == null) return;
    final expectedDigest = link.digest;
    final initialAgentGen = link.agentGen;
    int? leaseAgentGen;
    Set<String>? leaseEndpoints;
    final token = Object();
    _loadTokens[serverId] = token;
    final first = !state.tasks.containsKey(serverId);
    if (first && !state.loading.contains(serverId)) {
      state = state.copyWith(
        loading: Set<String>.unmodifiable({...state.loading, serverId}),
      );
    }
    try {
      final page = await link.run(
        (c) => c.agentFlows(limit: pageSize),
        onAgentEndpoints: (eps) => leaseEndpoints = eps,
        onLeaseRecorded: (switched) {
          leaseAgentGen = link.agentGen;
          if (switched && ref.mounted && identical(_links[serverId], link)) {
            _loadTokens.putIfAbsent(serverId, () => token);
            if (!state.tasks.containsKey(serverId) &&
                !state.loading.contains(serverId)) {
              state = state.copyWith(
                loading: Set<String>.unmodifiable({...state.loading, serverId}),
              );
            }
          }
        },
      );
      if (!ref.mounted ||
          !identical(_links[serverId], link) ||
          link.digest != expectedDigest ||
          link.agentGen != leaseAgentGen ||
          !identical(_loadTokens[serverId], token)) {
        return;
      }
      if (leaseEndpoints != null) {
        _tasksAgentEndpoints[serverId] = leaseEndpoints!;
      }
      final had = state.tasks[serverId];
      final fresh = {for (final f in page.flows) f.id};
      final kept = [...page.flows, ...?had?.where((f) => !fresh.contains(f.id))]
        ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      final nextMore = {...state.more};
      // Further than one page already read: the cursor of the furthest read.
      if (had == null ||
          (!state.more.containsKey(serverId) && had.length <= page.flows.length)) {
        nextMore.remove(serverId);
        if (page.next case final n?) nextMore[serverId] = n;
      }
      final nextErrors = state.errors.containsKey(serverId)
          ? Map<String, String>.unmodifiable({...state.errors}..remove(serverId))
          : null;
      final nextLoading = state.loading.contains(serverId)
          ? Set<String>.unmodifiable({...state.loading}..remove(serverId))
          : null;
      state = state.copyWith(
        tasks: Map<String, List<MonitorAgentFlow>>.unmodifiable({
          ...state.tasks,
          serverId: List<MonitorAgentFlow>.unmodifiable(kept),
        }),
        modes: Map<String, RemoteAgentMode>.unmodifiable({
          ...state.modes,
          serverId: (
            defaultMode: page.defaultMode,
            bypassAllowed: page.bypassAllowed,
          ),
        }),
        more: Map<String, String>.unmodifiable(nextMore),
        errors: nextErrors,
        loading: nextLoading,
      );
    } catch (e) {
      Loggers.app.warning('Agent tasks of $serverId', e);
      if (ref.mounted &&
          identical(_links[serverId], link) &&
          link.digest == expectedDigest &&
          link.agentGen == (leaseAgentGen ?? initialAgentGen) &&
          identical(_loadTokens[serverId], token)) {
        state = state.copyWith(
          errors: Map<String, String>.unmodifiable({...state.errors, serverId: '$e'}),
        );
      }
    } finally {
      if (identical(_loadTokens[serverId], token)) {
        _loadTokens.remove(serverId);
        if (ref.mounted && state.loading.contains(serverId)) {
          state = state.copyWith(
            loading: Set<String>.unmodifiable({...state.loading}..remove(serverId)),
          );
        }
      }
    }
  }

  void _onEvent(String serverId, MonitorAgentEvent e) {
    if (!ref.mounted) return;
    switch (e) {
      case MonitorAgentFlowEvent(:final flow):
        final list = [...?state.tasks[serverId]]
          ..removeWhere((x) => x.id == flow.id)
          ..add(flow)
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
        state = state.copyWith(
          tasks: Map<String, List<MonitorAgentFlow>>.unmodifiable({
            ...state.tasks,
            serverId: List<MonitorAgentFlow>.unmodifiable(list),
          }),
        );
      case MonitorAgentRemovedEvent(:final id):
        final list = [...?state.tasks[serverId]]
          ..removeWhere((x) => x.id == id);
        final clearSelected =
            state.selected == (serverId: serverId, flowId: id);
        if (clearSelected) {
          _selectedForEndpoints = null;
          _selectedAgentEndpoints = null;
          if (identical(AgentChats.onAppScopeSelected, _clearSelectedHook)) {
            AgentChats.onAppScopeSelected = null;
          }
        }
        state = state.copyWith(
          tasks: Map<String, List<MonitorAgentFlow>>.unmodifiable({
            ...state.tasks,
            serverId: List<MonitorAgentFlow>.unmodifiable(list),
          }),
          selected: clearSelected ? null : _unset,
        );
      case MonitorAgentResyncEvent():
        unawaited(_load(serverId));
      case MonitorAgentPendingEvent() ||
          MonitorAgentOutputEvent() ||
          MonitorAgentPiEvent():
        break;
    }
  }

  /// Clears cached task list, pagination cursor, modes, errors, and selection
  /// for [serverId] without closing its active [_Link] (used when a live link
  /// switches to a different responding Monitor agent).
  void _clearCachedState(String serverId) {
    _loadTokens.remove(serverId);
    _tasksAgentEndpoints.remove(serverId);
    if (!ref.mounted) return;
    final clearSelected = state.selected?.serverId == serverId;
    if (clearSelected) {
      _selectedForEndpoints = null;
      _selectedAgentEndpoints = null;
      if (identical(AgentChats.onAppScopeSelected, _clearSelectedHook)) {
        AgentChats.onAppScopeSelected = null;
      }
    }
    final hasLoading = state.loading.contains(serverId);
    final hasTasks = state.tasks.containsKey(serverId);
    final hasMore = state.more.containsKey(serverId);
    final hasModes = state.modes.containsKey(serverId);
    final hasErrors = state.errors.containsKey(serverId);
    if (!hasLoading &&
        !hasTasks &&
        !hasMore &&
        !hasModes &&
        !hasErrors &&
        !clearSelected) {
      return;
    }
    state = state.copyWith(
      loading: hasLoading
          ? Set<String>.unmodifiable({...state.loading}..remove(serverId))
          : null,
      tasks: hasTasks
          ? Map<String, List<MonitorAgentFlow>>.unmodifiable(
              {...state.tasks}..remove(serverId),
            )
          : null,
      more: hasMore
          ? Map<String, String>.unmodifiable({...state.more}..remove(serverId))
          : null,
      modes: hasModes
          ? Map<String, RemoteAgentMode>.unmodifiable(
              {...state.modes}..remove(serverId),
            )
          : null,
      errors: hasErrors
          ? Map<String, String>.unmodifiable(
              {...state.errors}..remove(serverId),
            )
          : null,
      selected: clearSelected ? null : _unset,
    );
  }

  void _drop(String serverId) {
    _links.remove(serverId)?.close();
    _clearCachedState(serverId);
  }

  void _dispose() {
    _paused = true;
    for (final l in _links.values) {
      l.close();
    }
    _links.clear();
    _loadTokens.clear();
    _tasksAgentEndpoints.clear();
    _loadingMore.clear();
    _selectedForEndpoints = null;
    _selectedAgentEndpoints = null;
    if (identical(AgentChats.onAppScopeSelected, _clearSelectedHook)) {
      AgentChats.onAppScopeSelected = null;
    }
  }
}

/// Outcome of [RemoteAgentTasksNotifier.run], separating a missing Monitor
/// route from an action's own return value (including `void` or `null`).
sealed class RemoteAgentRunResult<T> {
  const RemoteAgentRunResult();
}

/// [RemoteAgentTasksNotifier.run] executed its action and produced [value].
final class RemoteAgentRan<T> extends RemoteAgentRunResult<T> {
  final T value;

  const RemoteAgentRan(this.value);
}

/// [RemoteAgentTasksNotifier.run] did not run because the server has no
/// enabled Monitor route.
final class RemoteAgentServerMissing<T> extends RemoteAgentRunResult<T> {
  const RemoteAgentServerMissing();
}

/// Raised when an agent-bound remote task action is rejected because the
/// server switched to a different Monitor agent before the request ran.
final class RemoteAgentSwitchedException implements Exception {
  const RemoteAgentSwitchedException();
}

/// One server's pooled route Monitor holder and its event stream, reconnected
/// while observed.
final class _Link {
  _Link(
    this.serverId,
    this.spi,
    this.digest,
    this.identityKeys, {
    required this.onClearCachedState,
    required this.onEvent,
    required this.onRequestLoad,
    required this.hasTasks,
    required this.isLoadInFlight,
  });

  final String serverId;
  final void Function(String serverId) onClearCachedState;
  final void Function(String serverId, MonitorAgentEvent event) onEvent;
  final void Function(String serverId) onRequestLoad;
  final bool Function(String serverId) hasTasks;
  final bool Function(String serverId) isLoadInFlight;

  Spi spi;
  String digest;
  Set<String> identityKeys;
  Set<String>? _respondingAgentEndpoints;
  Set<String>? get respondingAgentEndpoints => _respondingAgentEndpoints;
  int _agentGen = 0;
  int get agentGen => _agentGen;
  late RouteMonitorHolder _holder = _createHolder(spi);

  static RouteMonitorHolder _createHolder(Spi spi) => RouteMonitorHolder(
    (cancel) => RouteDialService.acquireMonitor(
      spi,
      cancel: cancel,
      options: const RouteDialOptions(allowProxyCommandPrompt: false),
    ),
  );

  final events = StreamController<MonitorAgentEvent>.broadcast();
  StreamSubscription<MonitorAgentEvent>? _sub;
  Timer? _retry;
  var _backoff = const Duration(seconds: 1);
  var _running = false;
  bool get isRunning => _running;
  var _connected = false;
  var _connectGen = 0;

  bool _recordRespondingLease(
    RouteMonitorLease lease, {
    bool fromConnect = false,
  }) {
    final nextEndpoints = _agentEndpointsForNode(
      spi,
      lease.destination,
      graph: lease.connection.dialedGraph,
    );
    final prevEndpoints = _respondingAgentEndpoints;
    _respondingAgentEndpoints = nextEndpoints;
    if (prevEndpoints != null && !prevEndpoints.any(nextEndpoints.contains)) {
      _agentGen++;
      onClearCachedState(serverId);
      final oldSub = _sub;
      _sub = null;
      if (oldSub != null) {
        unawaited(oldSub.cancel().catchError((_) {}));
      }
      if (!fromConnect) {
        _connectGen++;
        _retry?.cancel();
        _retry = null;
        if (_running) {
          _backoff = const Duration(seconds: 1);
          unawaited(_connect());
        }
      }
      return true;
    }
    return false;
  }

  /// Rebinds this link to updated route config [nextSpi]/[nextDigest] without
  /// closing [events] or dropping UI selection state.
  void rebind(Spi nextSpi, String nextDigest, Set<String> nextIdentityKeys) {
    final oldHolder = _holder;
    spi = nextSpi;
    digest = nextDigest;
    identityKeys = nextIdentityKeys;
    if (_respondingAgentEndpoints case final active?) {
      final narrowed = active.intersection(nextIdentityKeys);
      if (narrowed.isNotEmpty) _respondingAgentEndpoints = narrowed;
    }
    _holder = _createHolder(nextSpi);
    final wasRunning = _running;
    _connectGen++;
    _retry?.cancel();
    _retry = null;
    final sub = _sub;
    _sub = null;
    unawaited(() async {
      try {
        await sub?.cancel();
      } catch (e) {
        Loggers.app.fine('Agent events of $serverId closed during rebind', e);
      } finally {
        oldHolder.release();
      }
    }());
    if (wasRunning) {
      _backoff = const Duration(seconds: 1);
      unawaited(_connect());
      // If a first-page load had not yet populated `tasks`, rebinding invalidates
      // the in-flight load's digest so we must explicitly fetch a fresh page on
      // the new holder rather than waiting for `_connected` to become true.
      if (!hasTasks(serverId)) {
        onRequestLoad(serverId);
      }
    }
  }

  Future<T> run<T>(
    Future<T> Function(MonitorHttpClient client) action, {
    bool abortOnAgentSwitch = false,
    Set<String>? expectedAgentEndpoints,
    void Function(Set<String> endpoints)? onAgentEndpoints,
    void Function(bool switched)? onLeaseRecorded,
  }) {
    final holder = _holder;
    final expectedAgentGen = _agentGen;
    return holder.run(
      action,
      onLease: (lease) {
        if (!identical(holder, _holder)) {
          if (abortOnAgentSwitch || expectedAgentEndpoints != null) {
            throw const RemoteAgentSwitchedException();
          }
          if (onAgentEndpoints != null) {
            final leaseEndpoints = _agentEndpointsForNode(
              spi,
              lease.destination,
              graph: lease.connection.dialedGraph,
            );
            onAgentEndpoints(Set<String>.unmodifiable(leaseEndpoints));
          }
          return;
        }
        final switched = _recordRespondingLease(lease);
        final activeEndpoints = _respondingAgentEndpoints;
        if (expectedAgentEndpoints != null &&
            (activeEndpoints == null ||
                !activeEndpoints.any(expectedAgentEndpoints.contains))) {
          throw const RemoteAgentSwitchedException();
        }
        if (activeEndpoints != null) {
          onAgentEndpoints?.call(Set<String>.unmodifiable(activeEndpoints));
        }
        final genChanged = switched || _agentGen != expectedAgentGen;
        onLeaseRecorded?.call(genChanged);
        if (genChanged && abortOnAgentSwitch) {
          throw const RemoteAgentSwitchedException();
        }
      },
    );
  }

  void start() {
    if (_running) return;
    _running = true;
    unawaited(_connect());
  }

  Future<void> _connect() async {
    if (!_running) return;
    final gen = ++_connectGen;
    final RouteMonitorLease lease;
    try {
      lease = await _holder.current();
    } catch (e) {
      if (!_running || gen != _connectGen) return;
      Loggers.app.warning('Agent events dial of $serverId', e);
      _again();
      return;
    }
    if (!_running || gen != _connectGen) return;
    final switchedAgent = _recordRespondingLease(lease, fromConnect: true);
    _sub = lease.client.agentEvents().listen(
      (e) {
        if (!_running || gen != _connectGen) return;
        _backoff = const Duration(seconds: 1);
        onEvent(serverId, e);
        if (!events.isClosed) events.add(e);
      },
      // An error ends the subscription without `onDone`: it reconnects too.
      onError: (Object e) {
        if (!_running || gen != _connectGen) return;
        Loggers.app.warning('Agent events of $serverId', e);
        if (RouteDialService.isMonitorTransportError(e)) lease.invalidate();
        _again();
      },
      onDone: () {
        if (!_running || gen != _connectGen) return;
        _again();
      },
      cancelOnError: true,
    );
    // Anything missed while down, after an agent switch, or when no initial
    // page load is currently in flight: read a fresh page after stream opens.
    if (_connected ||
        switchedAgent ||
        (!hasTasks(serverId) && !isLoadInFlight(serverId))) {
      onRequestLoad(serverId);
    }
    // The open task as well: its messages, its output, what it waits on.
    if ((_connected || switchedAgent) && !events.isClosed) {
      events.add(const MonitorAgentResyncEvent());
    }
    _connected = true;
  }

  void _again() {
    _sub = null;
    if (!_running) return;
    _retry = Timer(_backoff, () => unawaited(_connect()));
    final next = _backoff * 2;
    _backoff = next > const Duration(seconds: 30) ? const Duration(seconds: 30) : next;
  }

  /// Ends the stream, and lets go of the connection it had: an SSH hop would
  /// be kept open by it.
  void stop() => unawaited(
    _stop().whenComplete(() {
      if (!_running) _holder.dropLease();
    }),
  );

  Future<void> _stop() async {
    _running = false;
    _connectGen++;
    _retry?.cancel();
    final sub = _sub;
    _sub = null;
    try {
      await sub?.cancel();
    } catch (e) {
      // The request ends with the stream, and ending it closes the
      // connection: that is what was asked for, not a failure.
      Loggers.app.fine('Agent events of $serverId closed', e);
    }
  }

  /// [stop], and lets go of the route lease once the stream has let go of its
  /// response: released first, the client's forced close broke the response
  /// still being read, and that error had no listener left to go to.
  /// [events] ends here too: a page still listening learns the link is gone.
  void close() => unawaited(
    _stop().whenComplete(() {
      _holder.release();
      return events.close();
    }),
  );
}
