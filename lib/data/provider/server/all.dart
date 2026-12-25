import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show listEquals, mapEquals, setEquals;
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:server_box/core/plugin/plugin_metrics.dart';
import 'package:server_box/core/route/route_planner.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/service/scoped_token.dart';
import 'package:server_box/core/service/watch_sync.dart';
import 'package:server_box/core/service/widget_sync.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/bmc/bmc_cfg.dart';
import 'package:server_box/data/model/bmc/bmc_target.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/bmc/targets.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/provider/server/selection.dart';
import 'package:server_box/data/provider/server/try_limiter.dart';
import 'package:server_box/data/provider/workspace.dart';
import 'package:server_box/data/store/credential.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/node.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/server.dart' show ServerChangedConcurrently;
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/session_manager.dart';

export 'package:server_box/data/store/server.dart' show ServerChangedConcurrently;

part 'all.freezed.dart';
part 'all.g.dart';

@freezed
abstract class ServersState with _$ServersState {
  const factory ServersState({
    @Default({}) Map<String, Spi> servers,
    @Default([]) List<String> serverOrder,
    @Default(<String>{}) Set<String> tags,
    @Default(<String>{}) Set<String> manualDisconnectedIds,
    @Default(0) int routeRevision,
  }) = _ServersState;
}

/// A server with [id] already exists when attempting to add a new server.
class DuplicateServerIdException implements Exception {
  final String id;

  const DuplicateServerIdException(this.id);

  @override
  String toString() => 'DuplicateServerIdException($id)';
}

@Riverpod(keepAlive: true)
class ServersNotifier extends _$ServersNotifier {
  Future<void> _mutationTail = Future.value();
  final _pendingRenameTokens = <String, Object>{};

  Future<T> _mutate<T>(Future<T> Function() action) async {
    final previous = _mutationTail;
    final release = Completer<void>();
    _mutationTail = release.future;
    try {
      await previous.catchError((_) {});
      return await action();
    } finally {
      release.complete();
    }
  }

  @override
  ServersState build() {
    if (getIt.isRegistered<SettingStore>()) {
      final approvals = Stores.setting.approvedProxyCommands.listenable();
      void onApprovalsChanged() => _reconcileApprovalParking();
      approvals.addListener(onApprovalsChanged);
      ref.onDispose(() => approvals.removeListener(onApprovalsChanged));
    }
    return _load();
  }

  Future<void> reload({bool refreshConnections = true}) =>
      _reload(refreshConnections: refreshConnections, force: false);

  /// Reloads server state and forces subscribers (such as Monitor route digest
  /// watchers) to re-evaluate even when only backing `Node`/`Credential` rows
  /// changed.
  Future<void> reloadRoutes({bool refreshConnections = false}) =>
      _reload(refreshConnections: refreshConnections, force: true);

  Future<void> _reload({
    required bool refreshConnections,
    required bool force,
  }) async {
    Stores.server.dropCache();
    final loaded = _load();
    final newState = force
        ? loaded.copyWith(routeRevision: loaded.routeRevision + 1)
        : loaded;
    final selectedId = ref.read(serverSelectionProvider);
    if (selectedId != null && !newState.servers.containsKey(selectedId)) {
      ref.read(serverSelectionProvider.notifier).select(null);
    }
    if (newState == state) return;
    final removedIds = state.servers.keys
        .where((id) => !newState.servers.containsKey(id))
        .toList();
    final addedIds = newState.servers.keys
        .where((id) => !state.servers.containsKey(id))
        .toList();
    for (final id in removedIds) {
      _pendingRenameTokens.remove(id);
    }
    for (final id in addedIds) {
      _pendingRenameTokens.remove(id);
    }
    _tellPluginsServersChanged(added: addedIds, removed: removedIds);
    state = newState;
    if (refreshConnections) {
      await ref.read(serverLifecycleProvider).requestRefresh();
    }
  }

  /// Before the plugins' per-server scopes and [state] forget the removed.
  void _tellPluginsServersChanged({
    Iterable<String> added = const [],
    Iterable<String> removed = const [],
  }) {
    if (added.isEmpty && removed.isEmpty) return;
    unawaited(
      ref.read(pluginHookDispatcherProvider).onServersChanged(
        container: ref.container,
        added: added.toList(),
        removed: removed.toList(),
      ),
    );
  }

  ServersState _load() {
    final spis = Stores.server.fetch();
    final newServers = <String, Spi>{};
    final newServerOrder = <String>[];

    for (final spi in spis) {
      newServers[spi.id] = spi;
    }

    final serverOrder_ = Stores.setting.serverOrder.fetch();
    if (serverOrder_.isNotEmpty) {
      spis.reorder(order: serverOrder_, finder: (n, id) => n.id == id);
      newServerOrder.addAll(spis.map((e) => e.id));
    } else {
      newServerOrder.addAll(newServers.keys);
    }

    final newTags = _calculateTags(newServers);

    final prev = stateOrNull;
    if (prev != null) {
      var nextManual = prev.manualDisconnectedIds;
      if (_approvalParkedIds.isNotEmpty) {
        final copy = Set<String>.from(nextManual);
        var changed = false;
        for (final id in _approvalParkedIds.toList()) {
          final spi = newServers[id];
          if (spi == null || !_awaitsCommandApproval(spi)) {
            _approvalParkedIds.remove(id);
            if (copy.remove(id)) changed = true;
          }
        }
        if (changed) nextManual = copy;
      }
      return prev.copyWith(
        servers: newServers,
        serverOrder: newServerOrder,
        tags: newTags,
        manualDisconnectedIds: nextManual,
      );
    }
    return ServersState(
      servers: newServers,
      serverOrder: newServerOrder,
      tags: newTags,
    );
  }

  Set<String> _calculateTags(Map<String, Spi> servers) {
    final tags = <String>{};
    for (final spi in servers.values) {
      final spiTags = spi.tags;
      if (spiTags == null) continue;
      for (final t in spiTags) {
        tags.add(t);
      }
    }
    return tags;
  }

  void _clearSudoPasswordOverrideBestEffort(String id) {
    SudoPassword.forget(id);
    try {
      SudoPassword.unsave(id);
    } catch (e, s) {
      Loggers.app.warning(
        'Failed to clear sudo password override for server $id',
        e,
        s,
      );
    }
  }

  /// Get a [Spi] by [spi] or [id].
  ///
  /// Priority: [spi] > [id]
  Spi? pick({Spi? spi, String? id}) {
    if (spi != null) {
      return state.servers[spi.id];
    }
    if (id != null) {
      return state.servers[id];
    }
    return null;
  }

  final _manualDisconnectGenerations = <String, int>{};

  /// Server IDs parked in `state.manualDisconnectedIds` solely because an
  /// add/update/topology change left them at an unapproved `CommandNode`
  /// (as opposed to an explicit user disconnect via [markManualDisconnected]).
  final _approvalParkedIds = <String>{};

  int manualDisconnectGeneration(String id) =>
      _manualDisconnectGenerations[id] ?? 0;

  void _parkForApproval(String id, Set<String> manualDisconnected) {
    if (manualDisconnected.add(id)) {
      _manualDisconnectGenerations[id] =
          (_manualDisconnectGenerations[id] ?? 0) + 1;
      _approvalParkedIds.add(id);
    }
  }

  void _unparkIfApprovalDerived(String id, Set<String> manualDisconnected) {
    if (_approvalParkedIds.remove(id)) {
      manualDisconnected.remove(id);
    }
  }

  void _reconcileApprovalParking() {
    if (!ref.mounted || _approvalParkedIds.isEmpty) return;
    final current = stateOrNull;
    if (current == null) return;
    final nextManual = Set<String>.from(current.manualDisconnectedIds);
    var changed = false;
    for (final id in _approvalParkedIds.toList()) {
      final spi = current.servers[id];
      if (spi == null) {
        _approvalParkedIds.remove(id);
        continue;
      }
      if (!_awaitsCommandApproval(spi)) {
        _approvalParkedIds.remove(id);
        if (nextManual.remove(id)) changed = true;
      }
    }
    if (changed) {
      state = current.copyWith(manualDisconnectedIds: nextManual);
    }
  }

  void markManualDisconnected(String id) {
    _manualDisconnectGenerations[id] =
        (_manualDisconnectGenerations[id] ?? 0) + 1;
    _approvalParkedIds.remove(id);
    if (state.manualDisconnectedIds.contains(id)) return;
    state = state.copyWith(
      manualDisconnectedIds: {...state.manualDisconnectedIds, id},
    );
  }

  void clearManualDisconnected(String id) {
    _approvalParkedIds.remove(id);
    if (!state.manualDisconnectedIds.contains(id)) return;
    final next = Set<String>.from(state.manualDisconnectedIds)..remove(id);
    state = state.copyWith(manualDisconnectedIds: next);
  }

  /// Atomically persists a server edit together with its owned route
  /// [ownedCredentials] and [ownedNodes] (when provided), PVE config, linked
  /// BMC target, and optional sudo password override, then reloads dependent
  /// providers unconditionally.
  Future<void> save(
    Spi? old,
    Spi spi, {
    Map<String, route.Credential>? expectedOwnedCredentials,
    Map<String, Node>? expectedOwnedNodes,
    List<route.Credential>? ownedCredentials,
    List<Node>? ownedNodes,
    Map<String, TailscaleNode> pendingTailscaleNodes = const {},
    Set<String> clearedPendingViaNodeIds = const {},
    PveConfig? pve,
    BmcCfg? bmc,
    String? sudoPassword,
    bool updateSudoPassword = false,
    bool autoRefresh = true,
  }) => _mutate(
    () => _save(
      old,
      spi,
      expectedOwnedCredentials: expectedOwnedCredentials,
      expectedOwnedNodes: expectedOwnedNodes,
      ownedCredentials: ownedCredentials,
      ownedNodes: ownedNodes,
      pendingTailscaleNodes: pendingTailscaleNodes,
      clearedPendingViaNodeIds: clearedPendingViaNodeIds,
      pve: pve,
      bmc: bmc,
      sudoPassword: sudoPassword,
      updateSudoPassword: updateSudoPassword,
      autoRefresh: autoRefresh,
    ),
  );

  /// Updates only a server's routes and owned route topology without altering
  /// its existing PVE, BMC, or sudo password settings (used by canvas batch
  /// apply, #2107).
  Future<void> saveRoutes(
    Spi old,
    Spi spi, {
    required Map<String, route.Credential> expectedOwnedCredentials,
    required Map<String, Node> expectedOwnedNodes,
    required List<route.Credential> ownedCredentials,
    required List<Node> ownedNodes,
    Map<String, TailscaleNode> pendingTailscaleNodes = const {},
    Set<String> clearedPendingViaNodeIds = const {},
  }) => _mutate(
    () => _save(
      old,
      spi,
      expectedOwnedCredentials: expectedOwnedCredentials,
      expectedOwnedNodes: expectedOwnedNodes,
      ownedCredentials: ownedCredentials,
      ownedNodes: ownedNodes,
      pendingTailscaleNodes: pendingTailscaleNodes,
      clearedPendingViaNodeIds: clearedPendingViaNodeIds,
      updatePve: false,
      updateBmc: false,
    ),
  );

  Future<void> _save(
    Spi? old,
    Spi spi, {
    Map<String, route.Credential>? expectedOwnedCredentials,
    Map<String, Node>? expectedOwnedNodes,
    List<route.Credential>? ownedCredentials,
    List<Node>? ownedNodes,
    Map<String, TailscaleNode> pendingTailscaleNodes = const {},
    Set<String> clearedPendingViaNodeIds = const {},
    PveConfig? pve,
    bool updatePve = true,
    BmcCfg? bmc,
    bool updateBmc = true,
    String? sudoPassword,
    bool updateSudoPassword = false,
    bool autoRefresh = true,
  }) async {
    final isRouteSave = ownedCredentials != null || ownedNodes != null;
    void validateDraftRoute() {
      final creds = ownedCredentials ?? const <route.Credential>[];
      final nodes = ownedNodes ?? const <Node>[];
      final planner = _draftRoutePlanner(
        serverId: spi.id,
        ownedCredentials: creds,
        ownedNodes: nodes,
        pendingTailscaleNodes: pendingTailscaleNodes,
        clearedPendingViaNodeIds: clearedPendingViaNodeIds,
      );
      final validation = planner.validate(spi, requireEnabledDestination: true);
      if (!validation.isValid) {
        throw RouteValidationException(validation.errors);
      }
    }

    if (isRouteSave) {
      validateDraftRoute();
    } else if (old == null ||
        !spi.routes.any((r) => r.enabled) ||
        !listEquals(old.routes, spi.routes)) {
      _validateStoredRoutes(spi);
    }

    if (old == null) {
      if (Stores.server.keys().contains(spi.id)) {
        throw DuplicateServerIdException(spi.id);
      }
    } else {
      if (state.servers[old.id] != old) {
        throw const ServerChangedConcurrently();
      }
      if (old != spi && spi.id != old.id) {
        await ref.read(serverLifecycleProvider).beforeRename(old.id, spi.id);
        if (state.servers.containsKey(spi.id)) {
          throw DuplicateNameException(spi.name);
        }
        // Re-validate against a fresh planner after awaiting `beforeRename` so
        // any concurrent topology changes (e.g. pending `via`) are reflected.
        if (isRouteSave) {
          validateDraftRoute();
        }
      }
    }

    final oldEndpoints = old == null
        ? const <DirectMonitorEndpoint>[]
        : SpiRouteQuery.directMonitorEndpointsOf(old);
    final oldSshLogins = old == null ? null : _sshLoginSignature(old);
    final clearedExistingPendingVia =
        old != null &&
        clearedPendingViaNodeIds.any(
          (nid) => PendingRefs.nodeViaOf(Stores.node.db, nid) != null,
        );
    final topologyChanged =
        isRouteSave &&
        (old == null ||
            spi.id != old.id ||
            clearedExistingPendingVia ||
            !listEquals(old.routes, spi.routes) ||
            old.dialMode != spi.dialMode ||
            (old.sshUsage ?? const SshUsage()) !=
                (spi.sshUsage ?? const SshUsage()) ||
            !mapEquals(
              {for (final c in Stores.credential.fetchOwnedBy(old.id)) c.id: c},
              {for (final c in ownedCredentials ?? const <route.Credential>[]) c.id: c},
            ) ||
            !mapEquals(
              {for (final n in Stores.node.fetchOwnedBy(old.id)) n.id: n},
              {for (final n in ownedNodes ?? const <Node>[]) n.id: n},
            ));
    final oldOwnedCommandNodeIds =
        old != null && isRouteSave && getIt.isRegistered<NodeStore>()
            ? {
                for (final n in Stores.node.fetchOwnedBy(old.id))
                  if (n is CommandNode) n.id,
              }
            : const <String>{};
    final newOrder = _nextOrderForSave(old, spi);
    try {
      runStoreTransaction(() {
        if (isRouteSave) {
          if (old != null && spi.id != old.id) {
            Stores.server.rename(
              old,
              spi,
              expectedOwnedCredentials: expectedOwnedCredentials,
              expectedOwnedNodes: expectedOwnedNodes,
              ownedCredentials: ownedCredentials ?? const [],
              ownedNodes: ownedNodes ?? const [],
              pendingTailscaleNodes: pendingTailscaleNodes,
              clearedPendingViaNodeIds: clearedPendingViaNodeIds,
              insideTransaction: true,
            );
            Stores.setting.serverOrder.putSync(newOrder);
          } else {
            Stores.server.saveWithOwned(
              spi,
              old: old,
              expectedOwnedCredentials: expectedOwnedCredentials,
              expectedOwnedNodes: expectedOwnedNodes,
              credentials: ownedCredentials ?? const [],
              nodes: ownedNodes ?? const [],
              pendingTailscaleNodes: pendingTailscaleNodes,
              clearedPendingViaNodeIds: clearedPendingViaNodeIds,
              insideTransaction: true,
            );
            if (old == null) {
              Stores.setting.serverOrder.putSync(newOrder);
            }
          }
        } else if (old == null) {
          Stores.server.put(spi);
          Stores.setting.serverOrder.putSync(newOrder);
        } else if (old != spi) {
          if (spi.id != old.id) {
            Stores.server.rename(old, spi, insideTransaction: true);
            Stores.setting.serverOrder.putSync(newOrder);
          } else {
            Stores.server.update(old, spi);
          }
        }
        if (updatePve) Stores.pve.put(spi.id, pve);
        if (updateBmc) _writeLinkedBmcInTx(spi, bmc);
        if (updateSudoPassword) {
          SudoPassword.save(spi.id, sudoPassword ?? '');
        }
      });
    } catch (_) {
      Stores.server.dropCache();
      Stores.node.dropCache();
      Stores.credential.dropCache();
      Stores.bmcTarget.dropCache();
      rethrow;
    }
    if (isRouteSave || (old != null && spi.id != old.id)) {
      Stores.credential.invalidate();
      Stores.node.invalidate();
      Stores.server.invalidate();
    }
    if (oldOwnedCommandNodeIds.isNotEmpty) {
      final keptCommandNodeIds = {
        for (final n in ownedNodes ?? const <Node>[])
          if (n is CommandNode) n.id,
      };
      final removedCommandNodeIds =
          oldOwnedCommandNodeIds.difference(keptCommandNodeIds);
      if (removedCommandNodeIds.isNotEmpty) {
        unawaited(ProxyCommandTrust.forgetMany(removedCommandNodeIds));
      }
    }
    if (updateSudoPassword) {
      SudoPassword.forget(spi.id);
    }

    if (old == null) {
      _applyAddedState(_committed(spi), newOrder, autoRefresh: autoRefresh);
    } else if (old != spi || topologyChanged) {
      final committed = _committed(spi);
      await _applyUpdatedState(
        old,
        committed,
        newOrder,
        oldEndpoints: oldEndpoints,
        topologyChanged: topologyChanged,
        sshLoginChanged: _sshLoginChanged(
          old,
          committed,
          oldSshLogins,
          topologyChanged: topologyChanged,
        ),
      );
    }

    // Committed: a failed refresh of what derives from it is not a failed save.
    try {
      ref.read(bmcTargetsProvider.notifier).reload();
      if (topologyChanged || old == null) {
        ref.read(routeCredentialsProvider.notifier).reload();
        ref.read(routeNodesProvider.notifier).reload();
      }
      if (spi.tags case final savedTags?
          when savedTags.isNotEmpty && getIt.isRegistered<SettingStore>()) {
        Stores.setting.ensureServerTagsRegistered(savedTags);
      }
    } catch (e, s) {
      Loggers.app.warning('Refresh after saving server ${spi.id}', e, s);
    }
  }

  RoutePlanner _draftRoutePlanner({
    required String serverId,
    required List<route.Credential> ownedCredentials,
    required List<Node> ownedNodes,
    Map<String, TailscaleNode> pendingTailscaleNodes = const {},
    Set<String> clearedPendingViaNodeIds = const {},
  }) {
    final base = Stores.server.routePlanner();
    final nodesById = Map<String, Node>.from(base.nodesById)
      ..removeWhere((_, n) => n.ownerServerId == serverId);
    final pendingAliasRemap = <String, String>{};
    for (final e in pendingTailscaleNodes.entries) {
      final existing = nodesById[e.key];
      if (existing is TailscaleNode &&
          existing.isShared &&
          existing.accountId == e.value.accountId) {
        continue;
      }
      if (existing == null) {
        nodesById[e.key] = e.value;
      } else {
        // Keep the foreign active node untouched and validate the pending hop
        // under a collision-free draft-local alias matching the store's
        // remapping path.
        var aliasId = '__pending_ts_${e.value.accountId}';
        var suffix = 1;
        while (nodesById.containsKey(aliasId)) {
          aliasId = '__pending_ts_${e.value.accountId}_$suffix';
          suffix++;
        }
        nodesById[aliasId] = TailscaleNode(
          id: aliasId,
          name: e.value.name,
          accountId: e.value.accountId,
        );
        pendingAliasRemap[e.key] = aliasId;
      }
    }
    final pendingVias = Map<String, String>.from(base.pendingNodeVias);
    for (final rawNode in ownedNodes) {
      final n = pendingAliasRemap.isEmpty
          ? rawNode
          : _remapNodeViaForDraft(rawNode, pendingAliasRemap);
      nodesById[n.id] = n;
      if (n.via != null || clearedPendingViaNodeIds.contains(n.id)) {
        pendingVias.remove(n.id);
      }
    }
    final credsById = Map<String, route.Credential>.from(base.credentialsById)
      ..removeWhere((_, c) => c.ownerServerId == serverId);
    for (final c in ownedCredentials) {
      credsById[c.id] = c;
    }
    return RoutePlanner(
      nodesById: nodesById,
      credentialsById: credsById,
      tailscaleAccountsById: base.tailscaleAccountsById,
      heldNodeIds: base.heldNodeIds,
      heldCredentialIds: base.heldCredentialIds,
      heldTailscaleAccountIds: base.heldTailscaleAccountIds,
      pendingNodeVias: pendingVias,
      pendingNodeCreds: base.pendingNodeCreds,
    );
  }

  void _validateStoredRoutes(Spi spi) {
    final validation = Stores.server.routePlanner().validate(
      spi,
      requireEnabledDestination: true,
    );
    if (!validation.isValid) {
      throw RouteValidationException(validation.errors);
    }
  }

  /// [spi] as the store reads it back, so [state] holds what a later
  /// `ServerStore.update` compares against (child tables keep no order).
  Spi _committed(Spi spi) => Stores.server.fetchOne(spi.id) ?? spi;

  static Node _remapNodeViaForDraft(Node node, Map<String, String> remap) {
    final via = node.via;
    if (via == null) return node;
    final mapped = remap[via];
    if (mapped == null) return node;
    return switch (node) {
      SshNode n => n.copyWith(via: () => mapped),
      MonitorNode n => n.copyWith(via: () => mapped),
      ProxyNode n => n.copyWith(via: () => mapped),
      TailscaleNode() ||
      TailcatNode() ||
      CommandNode() ||
      CloudflareNode() ||
      LocalNode() => node,
    };
  }

  List<String> _nextOrderForSave(Spi? old, Spi spi) {
    final newOrder = List<String>.from(state.serverOrder);
    if (old == null) {
      if (!state.servers.containsKey(spi.id)) {
        newOrder.add(spi.id);
      }
    } else if (spi.id != old.id) {
      newOrder.update(old.id, spi.id);
    }
    return newOrder;
  }

  void _writeLinkedBmcInTx(Spi spi, BmcCfg? bmc) {
    final existing = Stores.bmcTarget.forServer(spi.id);
    if (bmc == null) {
      if (existing != null) Stores.bmcTarget.deleteById(existing.id);
      return;
    }
    final next = BmcTarget(
      id: existing?.id ?? ShortId.generate(),
      name: existing?.name.isNotEmpty == true ? existing!.name : spi.name,
      addr: bmc.addr,
      credId: bmc.credId,
      certSha256: bmc.certSha256,
      serverId: spi.id,
      // Keep existing BMC tags intact when editing the host; only seed
      // from the host's tags when creating a new linked target.
      tags: existing != null ? existing.tags : spi.tags,
    );
    if (existing != null) {
      Stores.bmcTarget.update(existing, next);
    } else {
      Stores.bmcTarget.put(next);
    }
  }

  /// Whether every way to [spi] runs a `ProxyCommand` nobody approved on this
  /// device, so that nothing connects until someone does. With any other way
  /// it is polled over that one ([DialFailureClass.unapprovedCommand]).
  static bool _awaitsCommandApproval(Spi spi) {
    if (!getIt.isRegistered<NodeStore>()) return false;
    final enabled = spi.routes.where((r) => r.enabled);
    return enabled.isNotEmpty &&
        enabled.every((r) => _runsUnapprovedCommand(r.nodeId));
  }

  /// Connects [spi] after it was added or changed: asking what the person has
  /// to answer, except to approve a command, which waits until they connect it.
  void _refreshChanged(Spi spi) {
    final asksForCommand =
        getIt.isRegistered<NodeStore>() &&
        spi.routes.any((r) => r.enabled && _runsUnapprovedCommand(r.nodeId));
    unawaited(
      ref
          .read(serverLifecycleProvider)
          .requestRefresh(spi: spi, approveCommands: !asksForCommand),
    );
  }

  /// Whether the way to [nodeId] runs an unapproved `ProxyCommand`.
  static bool _runsUnapprovedCommand(String nodeId) {
    final seen = <String>{};
    String? cur = nodeId;
    while (cur != null && seen.add(cur)) {
      final node = Stores.node.fetchOneRaw(cur);
      if (node == null) return false;
      if (node is CommandNode &&
          !ProxyCommandTrust.isApproved(node.id, node.command)) {
        return true;
      }
      cur = node.via;
    }
    return false;
  }

  void _applyAddedState(
    Spi spi,
    List<String> newOrder, {
    bool autoRefresh = true,
  }) {
    final unapproved = _awaitsCommandApproval(spi);
    final skipRefresh = !autoRefresh || unapproved;
    final newServers = Map<String, Spi>.from(state.servers)..[spi.id] = spi;
    final newTags = _calculateTags(newServers);
    final newManualDisconnected = Set<String>.from(state.manualDisconnectedIds);
    final isNew = !state.servers.containsKey(spi.id);
    if (skipRefresh) {
      if (unapproved) {
        _parkForApproval(spi.id, newManualDisconnected);
      } else {
        _approvalParkedIds.remove(spi.id);
        if (newManualDisconnected.add(spi.id)) {
          _manualDisconnectGenerations[spi.id] =
              (_manualDisconnectGenerations[spi.id] ?? 0) + 1;
        }
      }
    } else {
      _approvalParkedIds.remove(spi.id);
      newManualDisconnected.remove(spi.id);
    }
    state = state.copyWith(
      servers: newServers,
      serverOrder: newOrder,
      tags: newTags,
      manualDisconnectedIds: newManualDisconnected,
    );
    if (isNew) {
      _pendingRenameTokens.remove(spi.id);
      _tellPluginsServersChanged(added: [spi.id]);
    }
    if (!skipRefresh) {
      _refreshChanged(spi);
    }
  }

  /// Set of effective SSH endpoint identities across enabled SSH routes for
  /// [spi], or `null` when any enabled route cannot establish its endpoint
  /// identity (missing node/credential, pending `via`, or cyclic hop chain).
  ///
  /// Used to retain session-cached sudo passwords only when an update leaves
  /// the effective SSH login unchanged.
  Set<Object>? _sshLoginSignature(Spi spi) {
    final out = <Object>{};
    if (spi.routes.isNotEmpty) {
      if (!getIt.isRegistered<NodeStore>() ||
          !getIt.isRegistered<CredentialStore>()) {
        return null;
      }
      for (final r in spi.routes) {
        if (!r.enabled) continue;
        final n = Stores.node.fetchOneRaw(r.nodeId);
        if (n == null) return null;
        if (n is! SshNode) continue;
        final c = Stores.credential.fetchOneRaw(n.credentialId);
        if (c is! route.SshCredential) return null;

        Object? hopChain;
        final seen = <String>{n.id};
        String? curVia = n.via;
        if (curVia == null &&
            PendingRefs.nodeViaOf(Stores.node.db, n.id) != null) {
          return null;
        }
        Node? directVia;
        while (curVia != null) {
          if (!seen.add(curVia)) return null;
          final hop = Stores.node.fetchOneRaw(curVia);
          if (hop == null || !hop.kind.canBeVia) return null;
          directVia ??= hop;
          final Object hopSig;
          switch (hop) {
            case TailcatNode(:final address, :final derpMapUrl):
              hopSig = ('tailcat', address, derpMapUrl);
            case CommandNode(:final command):
              hopSig = ('command', command);
            case CloudflareNode(:final hostname, :final credentialId):
              if (credentialId == null &&
                  PendingRefs.nodeCredOf(Stores.node.db, hop.id) != null) {
                return null;
              }
              hopSig = ('cloudflare', hostname, credentialId);
            case TailscaleNode(:final accountId):
              hopSig = ('tailscale', accountId);
            case SshNode(:final host, :final port):
              hopSig = ('ssh', host, port);
            case MonitorNode(:final url):
              hopSig = ('monitor', url);
            case ProxyNode(
              :final type,
              :final host,
              :final port,
              :final credentialId,
            ):
              if (credentialId == null &&
                  PendingRefs.nodeCredOf(Stores.node.db, hop.id) != null) {
                return null;
              }
              hopSig = ('proxy', type, host, port);
            case LocalNode():
              return null;
          }
          hopChain = (hopSig, hopChain);
          final nextVia = hop.via;
          if (nextVia == null &&
              PendingRefs.nodeViaOf(Stores.node.db, hop.id) != null) {
            return null;
          }
          curVia = nextVia;
        }

        // For a direct Tailcat hop, `n.host` is only a display placeholder;
        // the TailcatNode entry in `hopChain` identifies the peer.
        final effectiveHost = directVia is TailcatNode ? null : n.host;
        out.add(('ssh', effectiveHost, n.port, c.user, hopChain));
      }
      return out;
    }
    return out;
  }

  bool _sshLoginChanged(
    Spi old,
    Spi committed,
    Set<Object>? oldSshLogins, {
    required bool topologyChanged,
  }) {
    final newSshLogins = _sshLoginSignature(committed);
    if (oldSshLogins != null && newSshLogins != null) {
      final sameSingleLogin =
          oldSshLogins.length == 1 && setEquals(oldSshLogins, newSshLogins);
      if (sameSingleLogin) return false;
      return topologyChanged ||
          !listEquals(old.routes, committed.routes) ||
          !setEquals(oldSshLogins, newSshLogins);
    }
    return topologyChanged || !listEquals(old.routes, committed.routes);
  }

  Future<void> _applyUpdatedState(
    Spi old,
    Spi newSpi,
    List<String> newOrder, {
    List<DirectMonitorEndpoint>? oldEndpoints,
    bool topologyChanged = false,
    bool sshLoginChanged = true,
  }) async {
    // Both surfaces revoke in the background with the old credential
    // snapshot, ahead of their next mint for this server.
    revokeScopedTokensLeftBehind(
      old,
      newSpi,
      oldEndpoints: oldEndpoints,
      queueWatchEndpointRevoke: WatchSync.instance.revokeEndpoint,
      queueWidgetEndpointRevoke: WidgetSync.instance.revokeEndpoint,
    );

    final newServers = Map<String, Spi>.from(state.servers);
    final newManualDisconnected = Set<String>.from(
      state.manualDisconnectedIds,
    );

    if (newSpi.id != old.id) {
      newServers[newSpi.id] = newSpi;
      newServers.remove(old.id);
      if (newManualDisconnected.remove(old.id)) {
        newManualDisconnected.add(newSpi.id);
        _manualDisconnectGenerations[newSpi.id] =
            (_manualDisconnectGenerations[newSpi.id] ?? 0) + 1;
      }
      if (_approvalParkedIds.remove(old.id)) {
        _approvalParkedIds.add(newSpi.id);
      }
      ref.read(workspacesProvider.notifier).renameServer(old.id, newSpi.id);
      if (!Stores.selfAddr.rename(old.id, newSpi.id)) {
        Loggers.app.warning(
          'Failed to move the self-reported address from ${old.id} '
          'to ${newSpi.id}',
        );
      }
    } else {
      newServers[old.id] = newSpi;
    }

    final indirectIds = topologyChanged
        ? Stores.server.dependantsOf(newSpi.id).affectedServerIds
        : const <String>{};
    for (final sid in indirectIds) {
      final refreshed = Stores.server.fetchOne(sid);
      if (refreshed != null) newServers[sid] = refreshed;
    }

    final shouldCheckUnapproved =
        topologyChanged ||
        old.id != newSpi.id ||
        old.dialMode != newSpi.dialMode ||
        !listEquals(old.routes, newSpi.routes);
    final newAwaitsApproval = _awaitsCommandApproval(newSpi);
    if (shouldCheckUnapproved && newAwaitsApproval) {
      _parkForApproval(newSpi.id, newManualDisconnected);
    } else if (!newAwaitsApproval) {
      _unparkIfApprovalDerived(newSpi.id, newManualDisconnected);
    }
    for (final sid in indirectIds) {
      final dep = newServers[sid];
      if (dep == null) continue;
      if (_awaitsCommandApproval(dep)) {
        _parkForApproval(sid, newManualDisconnected);
      } else {
        _unparkIfApprovalDerived(sid, newManualDisconnected);
      }
    }

    final newTags = _calculateTags(newServers);
    // To a plugin, which knows a server by its id alone, one is gone and
    // another here.
    if (newSpi.id != old.id) _tellPluginsServersChanged(removed: [old.id]);
    state = state.copyWith(
      servers: newServers,
      serverOrder: newOrder,
      tags: newTags,
      manualDisconnectedIds: newManualDisconnected,
      routeRevision: topologyChanged
          ? state.routeRevision + 1
          : state.routeRevision,
    );

    if (newSpi.id != old.id) {
      _pendingRenameTokens.remove(old.id);
      final renameToken = Object();
      _pendingRenameTokens[newSpi.id] = renameToken;
      if (ref.read(serverSelectionProvider) == old.id) {
        ref.read(serverSelectionProvider.notifier).select(newSpi.id);
      }
      TermSessionManager.remove(TermSessionManager.statusSessionId(old.id));
      _clearSudoPasswordOverrideBestEffort(old.id);
      final pluginSvc = ref.read(pluginServiceProvider);
      try {
        pluginSvc.renameAllowedServer(old.id, newSpi.id);
      } catch (e, s) {
        Loggers.app.warning(
          'Rename allowed server ${old.id} -> ${newSpi.id}',
          e,
          s,
        );
      }
      unawaited(
        pluginSvc
            .renameServerStore(old.id, newSpi.id)
            .catchError(
              (Object e, StackTrace s) => Loggers.app.warning(
                'Move plugin store ${old.id} -> ${newSpi.id}',
                e,
                s,
              ),
            )
            // Once what a plugin kept of the server is under its new id.
            .then((_) {
              if (!ref.mounted ||
                  !identical(_pendingRenameTokens[newSpi.id], renameToken)) {
                return;
              }
              _pendingRenameTokens.remove(newSpi.id);
              if (state.servers.containsKey(newSpi.id)) {
                _tellPluginsServersChanged(added: [newSpi.id]);
              }
            }),
      );
    } else if (sshLoginChanged) {
      // The login may be another account now, whose sudo password the one
      // typed this session is not.
      SudoPassword.forget(old.id);
    }

    if (topologyChanged ||
        old.id != newSpi.id ||
        old.dialMode != newSpi.dialMode ||
        !listEquals(old.routes, newSpi.routes)) {
      try {
        ref
            .read(pluginMetricsRevisionsProvider.notifier)
            .removeTarget(old.id);
        unawaited(
          ref
              .read(pluginServiceProvider)
              .removeProbeTarget(old.id, clearFocus: old.id != newSpi.id)
              .catchError(
                (Object e, StackTrace s) => Loggers.app.warning(
                  'Remove probe target for server ${old.id}',
                  e,
                  s,
                ),
              ),
        );
      } catch (e, s) {
        Loggers.app.warning('Clear plugin metrics for server ${old.id}', e, s);
      }
      TryLimiter.reset(newSpi.id);
      if (!newManualDisconnected.contains(newSpi.id) &&
          !_awaitsCommandApproval(newSpi)) {
        _refreshChanged(newSpi);
      }
    }
    for (final sid in indirectIds) {
      final dep = newServers[sid];
      if (dep != null &&
          !newManualDisconnected.contains(sid) &&
          !_awaitsCommandApproval(dep)) {
        TryLimiter.reset(sid);
        _refreshChanged(dep);
      }
    }
  }

  Future<void> addServer(Spi spi) => _mutate(() => _addServer(spi));

  /// Finds a configured server whose primary direct SSH route matches
  /// `(host, port, user)`.
  Spi? findByDirectSsh({
    required String host,
    required int port,
    required String user,
  }) {
    final hasNodeStore = getIt.isRegistered<NodeStore>();
    for (final other in state.servers.values) {
      final node = SpiRouteQuery.primarySshNodeOf(other);
      final cred = SpiRouteQuery.primarySshCredentialOf(other);
      final hasPendingVia =
          node != null &&
          hasNodeStore &&
          PendingRefs.nodeViaOf(Stores.node.db, node.id) != null;
      if (node != null &&
          cred != null &&
          node.via == null &&
          !hasPendingVia &&
          node.host == host &&
          node.port == port &&
          cred.user == user) {
        return other;
      }
    }
    return null;
  }

  /// Adds [spi] unless another configured server with a different id already
  /// matches its connection target, returning the conflicting server when
  /// rejected. Existing ids still update in place.
  Future<Spi?> addServerIfUnique(
    Spi spi, {
    List<route.Credential>? ownedCredentials,
    List<Node>? ownedNodes,
  }) => _mutate(() async {
    if (!state.servers.containsKey(spi.id)) {
      Spi? duplicate;
      final nodesById = ownedNodes == null
          ? null
          : {
              if (getIt.isRegistered<NodeStore>())
                for (final n in Stores.node.fetch()) n.id: n,
              for (final n in ownedNodes) n.id: n,
            };
      final credsById = ownedCredentials == null
          ? null
          : {
              if (getIt.isRegistered<CredentialStore>())
                for (final c in Stores.credential.fetch()) c.id: c,
              for (final c in ownedCredentials) c.id: c,
            };
      final incomingNode = SpiRouteQuery.primarySshNodeOf(
        spi,
        nodesById: nodesById,
      );
      final incomingCred = SpiRouteQuery.primarySshCredentialOf(
        spi,
        nodesById: nodesById,
        credentialsById: credsById,
      );
      if (incomingNode != null &&
          incomingCred != null &&
          incomingNode.via == null) {
        duplicate = findByDirectSsh(
          host: incomingNode.host,
          port: incomingNode.port,
          user: incomingCred.user,
        );
      }
      if (duplicate != null) return duplicate;
    }
    if (ownedCredentials != null || ownedNodes != null) {
      await _save(
        state.servers[spi.id],
        spi,
        ownedCredentials: ownedCredentials,
        ownedNodes: ownedNodes,
        updatePve: false,
        updateBmc: false,
      );
    } else {
      await _addServer(spi);
    }
    return null;
  });

  Future<void> _addServer(Spi spi) async {
    _validateStoredRoutes(spi);

    final exists = state.servers.containsKey(spi.id);
    final newOrder = List<String>.from(state.serverOrder);
    if (!exists) {
      newOrder.add(spi.id);
    } else {
      Loggers.app.warning(
        'addServer: id ${spi.id} already exists, updating in place',
      );
    }

    try {
      runStoreTransaction(() {
        Stores.server.put(spi);
        Stores.setting.serverOrder.putSync(newOrder);
      });
    } catch (_) {
      Stores.server.dropCache();
      rethrow;
    }
    _applyAddedState(_committed(spi), newOrder);
  }

  Future<void> delServer(
    String id, {
    Set<String>? confirmedAffectedServerIds,
    Set<String>? confirmedServersLeftWithoutEnabledRoute,
  }) => _mutate(
    () => _delServer(
      id,
      confirmedAffectedServerIds: confirmedAffectedServerIds,
      confirmedServersLeftWithoutEnabledRoute:
          confirmedServersLeftWithoutEnabledRoute,
    ),
  );

  Future<void> _delServer(
    String id, {
    Set<String>? confirmedAffectedServerIds,
    Set<String>? confirmedServersLeftWithoutEnabledRoute,
  }) async {
    final deleting = state.servers[id];
    if (deleting == null) return;
    final lifecycle = ref.read(serverLifecycleProvider);
    final finishLifecycleDeletion = lifecycle.beginDelete(id);
    final finishWidgetDeletion = WidgetSync.instance.beginServerDeletion(deleting);
    var watchRevoked = false;
    // Made where it is used: a server may be added while the hooks below run.
    List<String> newOrder() => List.of(state.serverOrder)..remove(id);
    final ownedCommandNodeIds = getIt.isRegistered<NodeStore>()
        ? [
            for (final n in Stores.node.fetchOwnedBy(id))
              if (n is CommandNode) n.id,
          ]
        : const <String>[];
    final Set<String> affectedIds;
    try {
      // Commit the SQLite deletion (and impact check) BEFORE any irreversible
      // side effects (Watch revoke, lifecycle hooks, workspaces, port forwards,
      // connection stats, terminal chats, serverOrder) so a
      // DeleteImpactChangedException leaves the server completely untouched.
      affectedIds = Stores.server.deleteByIdReturningAffected(
        id,
        confirmedAffectedServerIds: confirmedAffectedServerIds,
        confirmedServersLeftWithoutEnabledRoute:
            confirmedServersLeftWithoutEnabledRoute,
      );
      _pendingRenameTokens.remove(id);
      if (ownedCommandNodeIds.isNotEmpty) {
        unawaited(ProxyCommandTrust.forgetMany(ownedCommandNodeIds));
      }
      WatchSync.instance.revokeServer(deleting);
      watchRevoked = true;
      WidgetSync.instance.revokeServer(deleting);
      // Once the DB delete commits, post-commit cleanup steps are best-effort
      // so a throwing hook or write can never leave the deleted server in UI
      // state or skip affected-server refreshes.
      try {
        await lifecycle.beforeDelete(id);
      } catch (e, s) {
        Loggers.app.warning('Run beforeDelete hooks for server $id', e, s);
      }
      try {
        ref.read(workspacesProvider.notifier).removeServer(id);
      } catch (e, s) {
        Loggers.app.warning('Remove server $id from workspaces', e, s);
      }
      try {
        await _clearServerData(id);
      } catch (e, s) {
        Loggers.app.warning('Clear auxiliary data for server $id', e, s);
      }
      try {
        ref.read(pluginMetricsRevisionsProvider.notifier).removeTarget(id);
        final pluginSvc = ref.read(pluginServiceProvider);
        _tellPluginsServersChanged(removed: [id]);
        try {
          pluginSvc.removeAllowedServer(id);
        } catch (e, s) {
          Loggers.app.warning(
            'Remove allowed server for server $id',
            e,
            s,
          );
        }
        unawaited(
          pluginSvc
              .removeProbeTarget(id, clearFocus: true)
              .catchError(
                (Object e, StackTrace s) =>
                    Loggers.app.warning('Remove probe target for server $id', e, s),
              ),
        );
        unawaited(
          pluginSvc
              .deleteServerStore(id)
              .catchError(
                (Object e, StackTrace s) =>
                    Loggers.app.warning('Delete plugin store for server $id', e, s),
              ),
        );
      } catch (e, s) {
        Loggers.app.warning('Clear plugin metrics for server $id', e, s);
      }
      try {
        Stores.setting.serverOrder.put(newOrder());
      } catch (e, s) {
        Loggers.app.warning('Persist serverOrder after deleting $id', e, s);
      }
    } finally {
      finishLifecycleDeletion();
      finishWidgetDeletion();
      if (watchRevoked) {
        WatchSync.instance.finishServerDeletion(id);
      }
    }
    final newServers = Map<String, Spi>.from(state.servers);
    newServers.remove(id);
    for (final sid in affectedIds) {
      final refreshed = Stores.server.fetchOne(sid);
      if (refreshed != null) {
        newServers[sid] = refreshed;
      }
    }

    final newTags = _calculateTags(newServers);
    _approvalParkedIds.remove(id);
    final newManualDisconnected = Set<String>.from(state.manualDisconnectedIds)
      ..remove(id);

    // The row goes with the server — the foreign key cascades — but the whole
    // map this store keeps in memory does not, so a list drawn afterwards read
    // a mark for a server that no longer exists.
    for (final sid in affectedIds) {
      final dep = newServers[sid];
      if (dep == null) continue;
      if (_awaitsCommandApproval(dep)) {
        _parkForApproval(sid, newManualDisconnected);
      } else {
        _unparkIfApprovalDerived(sid, newManualDisconnected);
      }
    }
    Stores.serverDist.remove(id);
    state = state.copyWith(
      servers: newServers,
      serverOrder: newOrder(),
      tags: newTags,
      manualDisconnectedIds: newManualDisconnected,
      routeRevision: affectedIds.isNotEmpty
          ? state.routeRevision + 1
          : state.routeRevision,
    );
    try {
      ref.read(bmcTargetsProvider.notifier).reload();
      ref.read(routeCredentialsProvider.notifier).reload();
      ref.read(routeNodesProvider.notifier).reload();
    } catch (e, s) {
      Loggers.app.warning('Refresh derived stores after deleting server $id', e, s);
    }
    _clearSudoPasswordOverrideBestEffort(id);

    for (final sid in affectedIds) {
      final dep = newServers[sid];
      if (dep != null &&
          !newManualDisconnected.contains(sid) &&
          !_awaitsCommandApproval(dep)) {
        TryLimiter.reset(sid);
        _refreshChanged(dep);
      }
    }

    // Now that the row is gone, so the rebuilt lists cannot contain it.
    // Not waited for: on iOS/Android `push` talks to remaining monitor agents
    // and WatchConnectivity, which can stall for tens of seconds and leave the
    // edit page open after the confirmation sheet closes.
    unawaited(WatchSync.instance.push());
    unawaited(WidgetSync.instance.push());

    // Deselect if the deleted server was selected; live `serverProvider(id)`
    // notifiers dispose themselves via their `serversProvider` listener.
    if (ref.read(serverSelectionProvider) == id) {
      ref.read(serverSelectionProvider.notifier).select(null);
    }
    TermSessionManager.remove(TermSessionManager.statusSessionId(id));
  }

  Future<void> _clearServerData(String id) async {
    Stores.portForward.clearServer(id);
    Stores.connectionStats.clearServerStats(id);
    Stores.selfAddr.forget(id);
    try {
      await AgentChats.clearScope(AgentScope.terminal(id));
    } catch (e, s) {
      // The chats stay, with their sessions, for a later delete to take.
      Loggers.app.warning('Delete the terminal chats of $id', e, s);
    }
  }

  Future<void> updateServerOrder(List<String> order) =>
      _mutate(() => _updateServerOrder(order));

  Future<void> _updateServerOrder(List<String> order) async {
    final seen = <String>{};
    final newOrder = <String>[];

    for (final id in order) {
      if (!state.servers.containsKey(id)) {
        continue;
      }
      if (!seen.add(id)) {
        continue;
      }
      newOrder.add(id);
    }

    for (final id in state.servers.keys) {
      if (seen.add(id)) {
        newOrder.add(id);
      }
    }

    if (_isSameOrder(newOrder, state.serverOrder)) {
      return;
    }

    Stores.setting.serverOrder.put(newOrder);
    state = state.copyWith(serverOrder: newOrder);
  }

  bool _isSameOrder(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    return listEquals(a, b);
  }

  Future<void> updateServer(Spi old, Spi newSpi) =>
      _mutate(() => _updateServer(old, newSpi));

  Future<void> _updateServer(Spi old, Spi newSpi) async {
    if (!newSpi.routes.any((r) => r.enabled) ||
        !listEquals(old.routes, newSpi.routes)) {
      _validateStoredRoutes(newSpi);
    }

    final current = state.servers[old.id];
    if (current == null || current != old) {
      throw const ServerChangedConcurrently();
    }

    if (old == newSpi) return;
    if (newSpi.id != old.id) {
      await ref.read(serverLifecycleProvider).beforeRename(old.id, newSpi.id);
      if (state.servers.containsKey(newSpi.id)) {
        throw DuplicateNameException(newSpi.name);
      }
    }
    // After the wait, so a reorder published meanwhile is kept.
    final oldEndpoints = SpiRouteQuery.directMonitorEndpointsOf(old);
    final oldSshLogins = _sshLoginSignature(old);
    final newOrder = _nextOrderForSave(old, newSpi);
    if (newSpi.id != old.id) {
      try {
        runStoreTransaction(() {
          Stores.server.rename(old, newSpi);
          Stores.setting.serverOrder.putSync(newOrder);
        });
      } catch (_) {
        Stores.server.dropCache();
        Stores.bmcTarget.dropCache();
        rethrow;
      }
      ref.read(bmcTargetsProvider.notifier).reload();
    } else {
      Stores.server.update(old, newSpi);
    }
    final committed = _committed(newSpi);
    await _applyUpdatedState(
      old,
      committed,
      newOrder,
      oldEndpoints: oldEndpoints,
      sshLoginChanged: _sshLoginChanged(
        old,
        committed,
        oldSshLogins,
        topologyChanged: false,
      ),
    );
  }
}
