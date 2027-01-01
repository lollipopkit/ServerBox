import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/route/route_planner.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';

/// Pure in-memory draft of one server's routes and server-owned nodes and
/// credentials inside `ServerEditPage` (#2107 Phase 5).
final class RouteDraftState {
  const RouteDraftState({
    this.routes = const [],
    this.ownedNodes = const {},
    this.ownedCredentials = const {},
    this.pendingTailscaleNodes = const {},
    this.clearedPendingViaNodeIds = const {},
    this.authoredProxyCommands = const {},
    this.dialMode,
  });

  final List<ServerRoute> routes;
  final Map<String, Node> ownedNodes;
  final Map<String, rc.Credential> ownedCredentials;

  /// Shared [TailscaleNode]s needed by this draft that have not yet been
  /// persisted in `Stores.node` (created lazily on Save so opening/cancelling
  /// `ServerEditPage` never mutates SQLite).
  final Map<String, TailscaleNode> pendingTailscaleNodes;

  /// Owned node IDs whose `via` link was explicitly edited/cleared by the user,
  /// overriding any stale pending `via` reference in `sync_state`.
  final Set<String> clearedPendingViaNodeIds;

  /// Owned `CommandNode` commands explicitly authored/edited by the user on
  /// this device during this edit session (`nodeId -> command`).
  final Map<String, String> authoredProxyCommands;
  final DialMode? dialMode;

  RouteDraftState copyWith({
    List<ServerRoute>? routes,
    Map<String, Node>? ownedNodes,
    Map<String, rc.Credential>? ownedCredentials,
    Map<String, TailscaleNode>? pendingTailscaleNodes,
    Set<String>? clearedPendingViaNodeIds,
    Map<String, String>? authoredProxyCommands,
    DialMode? Function()? dialMode,
  }) => RouteDraftState(
    routes: routes ?? this.routes,
    ownedNodes: ownedNodes ?? this.ownedNodes,
    ownedCredentials: ownedCredentials ?? this.ownedCredentials,
    pendingTailscaleNodes: pendingTailscaleNodes ?? this.pendingTailscaleNodes,
    clearedPendingViaNodeIds:
        clearedPendingViaNodeIds ?? this.clearedPendingViaNodeIds,
    authoredProxyCommands: authoredProxyCommands ?? this.authoredProxyCommands,
    dialMode: dialMode != null ? dialMode() : this.dialMode,
  );

  /// Loads an existing persisted server's route graph into an editable draft.
  factory RouteDraftState.fromStored(
    Spi spi, {
    required Map<String, Node> allNodes,
    required Map<String, rc.Credential> allCreds,
    Map<String, TailscaleAccount> tailscaleAccounts = const {},
  }) {
    final ownedNodes = <String, Node>{
      for (final n in allNodes.values)
        if (n.ownerServerId == spi.id) n.id: n,
    };
    final ownedCreds = <String, rc.Credential>{
      for (final c in allCreds.values)
        if (c.ownerServerId == spi.id) c.id: c,
    };
    return RouteDraftState(
      routes: List<ServerRoute>.from(spi.routes),
      ownedNodes: ownedNodes,
      ownedCredentials: ownedCreds,
      dialMode: spi.dialMode,
    );
  }

  /// Whether [routes] + [allNodes] + [allCreds] fits the Simple Form shape
  /// (#2107 UI):
  /// - No custom `dialMode`
  /// - Either a single enabled owned `LocalNode` (with no SSH/Monitor routes),
  ///   OR at most one plain owned direct `SshNode` (enabled or parked disabled,
  ///   no `via`, no `legacyAlgorithms`, no `controlPath`, owned credential)
  ///   and/or at most one plain owned direct `MonitorNode` (enabled or parked
  ///   disabled, no `via`, owned credential).
  static bool isSimple({
    required String serverId,
    required List<ServerRoute> routes,
    required DialMode? dialMode,
    required Map<String, Node> allNodes,
    required Map<String, rc.Credential> allCreds,
  }) {
    if (dialMode != null) return false;
    if (routes.isEmpty) return true;
    var sshCount = 0;
    var enabledSshCount = 0;
    var monitorCount = 0;
    var enabledMonitorCount = 0;
    var localCount = 0;
    for (final r in routes) {
      final node = allNodes[r.nodeId];
      if (node == null || node.ownerServerId != serverId) return false;
      switch (node) {
        case LocalNode():
          if (!r.enabled) return false;
          localCount++;
        case SshNode(
          :final via,
          :final credentialId,
          :final legacyAlgorithms,
          :final controlPath,
        ):
          if (via != null || legacyAlgorithms || controlPath != null) {
            return false;
          }
          final cred = allCreds[credentialId];
          if (cred is! rc.SshCredential || cred.ownerServerId != serverId) {
            return false;
          }
          // Simple mode cannot display both stored keys and identity files at
          // once, nor multiple identity files, nor `forwardAgent` without an
          // `identityAgent`, without dropping them on save.
          if (cred.keyIds.isNotEmpty && cred.identityFiles.isNotEmpty) {
            return false;
          }
          if (cred.identityFiles.length > 1) return false;
          if (cred.identityAgent == null && cred.forwardAgent) return false;
          sshCount++;
          if (r.enabled) enabledSshCount++;
        case MonitorNode(:final via, :final credentialId):
          if (via != null) return false;
          final cred = allCreds[credentialId];
          if (cred is! rc.MonitorCredential || cred.ownerServerId != serverId) {
            return false;
          }
          monitorCount++;
          if (r.enabled) enabledMonitorCount++;
        case ProxyNode():
        case TailscaleNode():
        case TailcatNode():
        case CommandNode():
        case CloudflareNode():
          return false;
      }
    }
    if (localCount > 0) {
      return localCount == 1 &&
          enabledSshCount == 0 &&
          enabledMonitorCount == 0 &&
          sshCount <= 1 &&
          monitorCount <= 1;
    }
    return sshCount <= 1 && monitorCount <= 1;
  }

  /// Merges [storeNodes] and [storeCreds] with this draft's owned objects
  /// (replacing any previously persisted owned objects of [serverId]).
  ({Map<String, Node> nodesById, Map<String, rc.Credential> credsById})
  mergedMaps({
    required String serverId,
    required Map<String, Node> storeNodes,
    required Map<String, rc.Credential> storeCreds,
  }) {
    final nodes = Map<String, Node>.from(storeNodes)
      ..removeWhere((_, n) => n.ownerServerId == serverId);
    final rekeyed = rekeyCollidingPendingTailscale(nodes);
    nodes
      ..addAll(rekeyed.draft.pendingTailscaleNodes)
      ..addAll(rekeyed.draft.ownedNodes);
    final creds = Map<String, rc.Credential>.from(storeCreds)
      ..removeWhere((_, c) => c.ownerServerId == serverId)
      ..addAll(ownedCredentials);
    return (nodesById: nodes, credsById: creds);
  }

  /// Re-keys any entry in [pendingTailscaleNodes] whose key collides with a
  /// non-matching node in [storeNodes] (or [ownedNodes]) to a collision-free
  /// draft alias and updates all [ownedNodes] `via` references to match.
  ///
  /// Calling this before hydrating an editor or pruning guarantees that
  /// `ownedNodes.via`, `pendingTailscaleNodes` keys, and `mergedMaps` always
  /// agree even if a concurrent sync inserts a stored node with the same key.
  ({RouteDraftState draft, Map<String, String> keyRemap})
  rekeyCollidingPendingTailscale(Map<String, Node> storeNodes) {
    if (pendingTailscaleNodes.isEmpty) {
      return (draft: this, keyRemap: const {});
    }
    final rekeyed = rekeyPendingTailscaleEntries(
      storeNodes: storeNodes,
      ownedNodes: ownedNodes,
      pendingTailscaleNodes: pendingTailscaleNodes,
    );
    if (rekeyed.keyRemap.isEmpty &&
        rekeyed.pendingTailscaleNodes.length == pendingTailscaleNodes.length) {
      return (draft: this, keyRemap: const {});
    }
    return (
      draft: copyWith(
        ownedNodes: rekeyed.ownedNodes,
        pendingTailscaleNodes: rekeyed.pendingTailscaleNodes,
      ),
      keyRemap: rekeyed.keyRemap,
    );
  }

  /// Re-keys any entry in [pendingTailscaleNodes] whose key collides with a
  /// non-matching node in [storeNodes] or [ownedNodes] to a collision-free
  /// `__pending_ts_<accountId>` alias and remaps all [ownedNodes] `via`
  /// references to match.
  static ({
    Map<String, Node> ownedNodes,
    Map<String, TailscaleNode> pendingTailscaleNodes,
    Map<String, String> keyRemap,
  })
  rekeyPendingTailscaleEntries({
    required Map<String, Node> storeNodes,
    required Map<String, Node> ownedNodes,
    required Map<String, TailscaleNode> pendingTailscaleNodes,
  }) {
    if (pendingTailscaleNodes.isEmpty) {
      return (
        ownedNodes: ownedNodes,
        pendingTailscaleNodes: pendingTailscaleNodes,
        keyRemap: const {},
      );
    }
    final occupied = <String, Node>{...storeNodes, ...ownedNodes};
    final nextPending = <String, TailscaleNode>{};
    final remap = <String, String>{};
    for (final e in pendingTailscaleNodes.entries) {
      final existing = occupied[e.key];
      if (existing is TailscaleNode &&
          existing.isShared &&
          existing.accountId == e.value.accountId) {
        // Matching shared node now exists in store; no pending entry needed.
        continue;
      }
      if (existing == null && !nextPending.containsKey(e.key)) {
        nextPending[e.key] = e.value;
        occupied[e.key] = e.value;
      } else {
        final aliasId = uniquePendingTailscaleAlias(e.value.accountId, {
          ...occupied,
          ...nextPending,
        });
        final rekeyed = TailscaleNode(
          id: aliasId,
          name: e.value.name,
          accountId: e.value.accountId,
        );
        nextPending[aliasId] = rekeyed;
        occupied[aliasId] = rekeyed;
        remap[e.key] = aliasId;
      }
    }
    final nextOwned = remap.isEmpty
        ? ownedNodes
        : {
            for (final e in ownedNodes.entries)
              e.key: e.value.withRemappedVia(remap),
          };
    return (
      ownedNodes: nextOwned,
      pendingTailscaleNodes: nextPending,
      keyRemap: remap,
    );
  }

  /// Picks a draft-local Tailscale alias ID guaranteed to be absent from
  /// [occupiedNodes] (including both stored nodes and aliases created earlier
  /// in the same merge).
  static String uniquePendingTailscaleAlias(
    String accountId,
    Map<String, Node> occupiedNodes,
  ) {
    var candidate = '__pending_ts_$accountId';
    var suffix = 1;
    while (occupiedNodes.containsKey(candidate)) {
      candidate = '__pending_ts_${accountId}_$suffix';
      suffix++;
    }
    return candidate;
  }

  /// Builds a [RoutePlanner] overlaying uncommitted owned route objects onto
  /// [basePlanner], re-keying colliding pending Tailscale entries and clearing
  /// superseded `pendingNodeVias`.
  static RoutePlanner buildOverlayPlanner({
    required String serverId,
    required RoutePlanner basePlanner,
    required Iterable<rc.Credential> ownedCredentials,
    required Iterable<Node> ownedNodes,
    Map<String, TailscaleNode> pendingTailscaleNodes = const {},
    Set<String> clearedPendingViaNodeIds = const {},
    Map<String, Set<String>>? tailscalePeersByAccountId,
  }) {
    final ownedNodesById = {for (final n in ownedNodes) n.id: n};
    final nodesById = Map<String, Node>.from(basePlanner.nodesById)
      ..removeWhere((_, n) => n.ownerServerId == serverId);
    final rekeyed = rekeyPendingTailscaleEntries(
      storeNodes: nodesById,
      ownedNodes: ownedNodesById,
      pendingTailscaleNodes: pendingTailscaleNodes,
    );
    nodesById
      ..addAll(rekeyed.pendingTailscaleNodes)
      ..addAll(rekeyed.ownedNodes);

    final pendingVias = Map<String, String>.from(basePlanner.pendingNodeVias);
    for (final entry in rekeyed.ownedNodes.entries) {
      if (entry.value.via != null ||
          clearedPendingViaNodeIds.contains(entry.key)) {
        pendingVias.remove(entry.key);
      }
    }

    final credsById = Map<String, rc.Credential>.from(
      basePlanner.credentialsById,
    )..removeWhere((_, c) => c.ownerServerId == serverId);
    for (final c in ownedCredentials) {
      credsById[c.id] = c;
    }

    return RoutePlanner(
      nodesById: nodesById,
      credentialsById: credsById,
      tailscaleAccountsById: basePlanner.tailscaleAccountsById,
      heldNodeIds: basePlanner.heldNodeIds,
      heldCredentialIds: basePlanner.heldCredentialIds,
      heldTailscaleAccountIds: basePlanner.heldTailscaleAccountIds,
      pendingNodeVias: pendingVias,
      pendingNodeCreds: basePlanner.pendingNodeCreds,
      tailscalePeersByAccountId: tailscalePeersByAccountId,
    );
  }

  /// Deterministic snapshot of the upstream hop chain starting at [viaNodeId],
  /// covering hop IDs and endpoint details so TLS certificate review detects
  /// both hop switches and concurrent edits to a hop's host/port.
  static String hopEndpointSnapshot(
    String? viaNodeId,
    Map<String, Node> nodesById,
  ) {
    if (viaNodeId == null) return '';
    final parts = <String>[];
    final seen = <String>{};
    String? cur = viaNodeId;
    while (cur != null && seen.add(cur)) {
      final n = nodesById[cur];
      if (n == null) {
        parts.add('missing:$cur');
        break;
      }
      parts.add(switch (n) {
        SshNode(:final id, :final host, :final port) => 'ssh:$id:$host:$port',
        MonitorNode(:final id, :final url) => 'mon:$id:$url',
        ProxyNode(:final id, :final type, :final host, :final port) =>
          'proxy:$id:${type.name}:$host:$port',
        TailscaleNode(:final id, :final accountId) => 'ts:$id:$accountId',
        TailcatNode(:final id, :final address, :final derpMapUrl) =>
          'tc:$id:$address:${derpMapUrl ?? ''}',
        CommandNode(:final id, :final command) => 'cmd:$id:$command',
        CloudflareNode(:final id, :final hostname) =>
          'cf:$id:${CloudflareNode.normalizeHostname(hostname ?? '')}',
        LocalNode(:final id) => 'local:$id',
      });
      cur = n.via;
    }
    return parts.join('>');
  }

  /// Builds a [RoutePlanner] against the merged draft + store topology.
  RoutePlanner buildPlanner({
    required String serverId,
    required RoutePlanner basePlanner,
    Map<String, Set<String>>? tailscalePeersByAccountId,
  }) => buildOverlayPlanner(
    serverId: serverId,
    basePlanner: basePlanner,
    ownedCredentials: ownedCredentials.values,
    ownedNodes: ownedNodes.values,
    pendingTailscaleNodes: pendingTailscaleNodes,
    clearedPendingViaNodeIds: clearedPendingViaNodeIds,
    tailscalePeersByAccountId: tailscalePeersByAccountId,
  );

  /// Returns only owned objects still reachable from [routes], pruning stale
  /// draft nodes/credentials before validation and persistence.
  RouteDraftState pruned(Map<String, Node> storeNodes) {
    final reachableNodes = <String>{};
    final reachableCreds = <String>{};

    void walk(String nodeId) {
      if (!reachableNodes.add(nodeId)) return;
      final n =
          ownedNodes[nodeId] ??
          pendingTailscaleNodes[nodeId] ??
          storeNodes[nodeId];
      if (n == null) return;
      if (n.credentialId case final cid?) reachableCreds.add(cid);
      if (n.via case final viaId?) walk(viaId);
    }

    for (final r in routes) {
      walk(r.nodeId);
    }
    return copyWith(
      ownedNodes: {
        for (final e in ownedNodes.entries)
          if (reachableNodes.contains(e.key)) e.key: e.value,
      },
      ownedCredentials: {
        for (final e in ownedCredentials.entries)
          if (reachableCreds.contains(e.key)) e.key: e.value,
      },
      pendingTailscaleNodes: {
        for (final e in pendingTailscaleNodes.entries)
          if (reachableNodes.contains(e.key)) e.key: e.value,
      },
      clearedPendingViaNodeIds: {
        for (final id in clearedPendingViaNodeIds)
          if (reachableNodes.contains(id)) id,
      },
    );
  }

  /// Whether at least one enabled route is a direct `SshNode` (`via == null`),
  /// which is required for Mosh.
  bool hasDirectSshRoute(Map<String, Node> allNodes) {
    for (final r in routes) {
      if (!r.enabled) continue;
      final n = ownedNodes[r.nodeId] ?? allNodes[r.nodeId];
      if (n is SshNode && n.via == null) return true;
    }
    return false;
  }

  /// First enabled SSH route's credential.
  ///
  /// When [includeDisabled] is true, falls back to the first disabled SSH
  /// route's credential if no enabled SSH route exists (for PVE password / user
  /// defaults on Monitor-only servers with a parked SSH route).
  rc.SshCredential? primarySshCredential({
    required Map<String, Node> allNodes,
    required Map<String, rc.Credential> allCreds,
    bool includeDisabled = false,
  }) {
    rc.SshCredential? firstDisabled;
    for (final r in routes) {
      if (!r.enabled && (!includeDisabled || firstDisabled != null)) continue;
      final n = ownedNodes[r.nodeId] ?? allNodes[r.nodeId];
      if (n is SshNode) {
        final c = ownedCredentials[n.credentialId] ?? allCreds[n.credentialId];
        if (c is rc.SshCredential) {
          if (r.enabled) return c;
          firstDisabled ??= c;
        }
      }
    }
    return firstDisabled;
  }

  /// All distinct `TailscaleAccount` IDs referenced anywhere in [routes].
  Set<String> referencedTailscaleAccountIds(Map<String, Node> allNodes) {
    final ids = <String>{};
    final seen = <String>{};
    void walk(String nodeId) {
      if (!seen.add(nodeId)) return;
      final n = ownedNodes[nodeId] ?? allNodes[nodeId];
      if (n == null) return;
      if (n is TailscaleNode) ids.add(n.accountId);
      if (n.via case final viaId?) walk(viaId);
    }

    for (final r in routes) {
      walk(r.nodeId);
    }
    return ids;
  }

  /// Default server display name when the user leaves the Name field blank.
  String defaultServerName({
    required Map<String, Node> allNodes,
    required String localHostname,
  }) {
    for (final r in routes) {
      if (!r.enabled) continue;
      final n = ownedNodes[r.nodeId] ?? allNodes[r.nodeId];
      switch (n) {
        case LocalNode():
          return localHostname;
        case SshNode(:final host):
          if (host.trim().isNotEmpty) return host.trim();
        case MonitorNode(:final url):
          if (url.host.isNotEmpty) return url.host;
        default:
          break;
      }
    }
    return '';
  }

  /// Builds a concise hop-chain summary (`via A → B`) for one route row.
  static String? hopChainSummary(
    Node destination, {
    required Map<String, Node> allNodes,
    required Map<String, rc.Credential> allCreds,
    required Map<String, TailscaleAccount> tsAccounts,
    required Map<String, Spi> serversById,
  }) {
    final hops = <String>[];
    final seen = <String>{destination.id};
    var nextId = destination.via;
    while (nextId != null && seen.add(nextId)) {
      final hop = allNodes[nextId];
      if (hop == null) {
        hops.add('?$nextId');
        break;
      }
      hops.add(
        describeNode(
          hop,
          allCreds: allCreds,
          tsAccounts: tsAccounts,
          serversById: serversById,
        ),
      );
      nextId = hop.via;
    }
    return hops.isEmpty ? null : hops.join(' → ');
  }

  static String describeNode(
    Node node, {
    required Map<String, rc.Credential> allCreds,
    required Map<String, TailscaleAccount> tsAccounts,
    required Map<String, Spi> serversById,
  }) {
    if (node.name case final name? when name.trim().isNotEmpty) return name;
    final ownerName = node.ownerServerId == null
        ? null
        : serversById[node.ownerServerId]?.name;
    final sshUser = switch (node.credentialId) {
      final cid? => switch (allCreds[cid]) {
        rc.SshCredential(:final user) => user,
        _ => null,
      },
      null => null,
    };
    final tsName = switch (node) {
      TailscaleNode(:final accountId) => tsAccounts[accountId]?.name,
      _ => null,
    };
    final label = node.derivedLabel(
      sshUser: sshUser,
      tailscaleAccountName: tsName,
    );
    if (ownerName != null && ownerName.isNotEmpty) {
      return '$ownerName ($label)';
    }
    return label;
  }

  /// Generates a fresh opaque ID for a new owned node or credential.
  static String newId() => ShortId.generate();

  /// Converts one selected [route] (or an empty draft carrying only `dialMode`)
  /// into a Simple-mode-compatible [RouteDraftState] without mutating shared
  /// nodes or credentials.
  static RouteFlattenResult flattenRouteForSimple({
    required String serverId,
    required RouteDraftState sourceDraft,
    required ServerRoute? route,
    required Map<String, Node> allNodes,
    required Map<String, rc.Credential> allCreds,
    Map<String, TailscaleAccount> tsAccounts = const {},
    Map<String, Spi> serversById = const {},
    String Function() idGenerator = newId,
  }) {
    final changes = <RouteFlattenChange>[];
    final clearedPending = <String>{};
    if (sourceDraft.dialMode case final mode?) {
      changes.add(
        RouteFlattenChange(
          RouteFlattenChangeKind.clearedDialMode,
          detail: mode.name,
        ),
      );
    }

    if (route == null) {
      return RouteFlattenResult(
        draft: RouteDraftState(
          clearedPendingViaNodeIds: Set<String>.of(
            sourceDraft.clearedPendingViaNodeIds,
          ),
        ),
        changes: changes,
      );
    }

    final node = allNodes[route.nodeId];
    switch (node) {
      case LocalNode():
        final owned = node.ownerServerId == serverId;
        final nextNode = owned
            ? node
            : node.copyWith(
                id: idGenerator(),
                name: () => null,
                ownerServerId: () => serverId,
              );
        if (!owned) {
          changes.add(
            const RouteFlattenChange(RouteFlattenChangeKind.clonedSharedNode),
          );
        }
        if (!route.enabled) {
          changes.add(
            const RouteFlattenChange(RouteFlattenChangeKind.enabledRoute),
          );
        }
        return RouteFlattenResult(
          draft: RouteDraftState(
            routes: [ServerRoute(nodeId: nextNode.id, enabled: true)],
            ownedNodes: {nextNode.id: nextNode},
          ),
          changes: changes,
        );

      case SshNode():
        final viaId = node.via;
        final viaNode = viaId == null ? null : allNodes[viaId];
        final isTailcatVia =
            viaNode is TailcatNode ||
            (viaId != null &&
                viaNode == null &&
                node.host == TailcatNode.displayHost);
        var nextHost = node.host;
        var needsDirectHost = false;
        if (viaId != null) {
          if (isTailcatVia) {
            nextHost = '';
            needsDirectHost = true;
            changes.add(
              const RouteFlattenChange(
                RouteFlattenChangeKind.replacedTailcatHost,
              ),
            );
          } else {
            changes.add(
              RouteFlattenChange(
                RouteFlattenChangeKind.removedVia,
                detail: hopChainSummary(
                  node,
                  allNodes: allNodes,
                  allCreds: allCreds,
                  tsAccounts: tsAccounts,
                  serversById: serversById,
                ),
              ),
            );
          }
        }
        if (node.legacyAlgorithms) {
          changes.add(
            const RouteFlattenChange(
              RouteFlattenChangeKind.clearedLegacyAlgorithms,
            ),
          );
        }
        if (node.controlPath != null) {
          changes.add(
            const RouteFlattenChange(RouteFlattenChangeKind.clearedControlPath),
          );
        }

        final rawCred = allCreds[node.credentialId];
        final rc.SshCredential nextCred;
        String? clonedFromCredId;
        if (rawCred is! rc.SshCredential) {
          nextCred = rc.SshCredential(
            id: idGenerator(),
            ownerServerId: serverId,
            user: 'root',
          );
          changes.add(
            const RouteFlattenChange(
              RouteFlattenChangeKind.resetMissingCredential,
            ),
          );
        } else {
          final credOwned = rawCred.ownerServerId == serverId;
          final keyIds = List<String>.of(rawCred.keyIds);
          var identityFiles = List<String>.of(rawCred.identityFiles);
          var forwardAgent = rawCred.forwardAgent;
          if (keyIds.isNotEmpty && identityFiles.isNotEmpty) {
            identityFiles = const [];
            changes.add(
              const RouteFlattenChange(
                RouteFlattenChangeKind.trimmedIdentityFiles,
              ),
            );
          } else if (identityFiles.length > 1) {
            identityFiles = [identityFiles.first];
            changes.add(
              const RouteFlattenChange(
                RouteFlattenChangeKind.trimmedIdentityFiles,
              ),
            );
          }
          if (rawCred.identityAgent == null && forwardAgent) {
            forwardAgent = false;
            changes.add(
              const RouteFlattenChange(
                RouteFlattenChangeKind.clearedForwardAgent,
              ),
            );
          }
          if (!credOwned) {
            clonedFromCredId = rawCred.id;
            changes.add(
              const RouteFlattenChange(
                RouteFlattenChangeKind.clonedSharedCredential,
              ),
            );
          }
          nextCred = rawCred.copyWith(
            id: credOwned ? rawCred.id : idGenerator(),
            name: credOwned ? null : () => null,
            ownerServerId: () => serverId,
            keyIds: keyIds,
            identityFiles: identityFiles,
            forwardAgent: forwardAgent,
          );
        }

        final nodeOwned = node.ownerServerId == serverId;
        if (!nodeOwned) {
          changes.add(
            const RouteFlattenChange(RouteFlattenChangeKind.clonedSharedNode),
          );
        }
        final nextNode = node.copyWith(
          id: nodeOwned ? node.id : idGenerator(),
          name: nodeOwned ? null : () => null,
          ownerServerId: () => serverId,
          host: nextHost,
          credentialId: nextCred.id,
          via: () => null,
          legacyAlgorithms: false,
          controlPath: () => null,
        );
        if (nodeOwned &&
            (viaId != null ||
                sourceDraft.clearedPendingViaNodeIds.contains(node.id))) {
          clearedPending.add(nextNode.id);
        }
        if (!route.enabled) {
          changes.add(
            const RouteFlattenChange(RouteFlattenChangeKind.enabledRoute),
          );
        }
        return RouteFlattenResult(
          draft: RouteDraftState(
            routes: [ServerRoute(nodeId: nextNode.id, enabled: true)],
            ownedNodes: {nextNode.id: nextNode},
            ownedCredentials: {nextCred.id: nextCred},
            clearedPendingViaNodeIds: clearedPending,
          ),
          changes: changes,
          needsDirectHost: needsDirectHost,
          clonedFromCredId: clonedFromCredId,
        );

      case MonitorNode():
        final viaId = node.via;
        final clearPin = viaId != null && node.certSha256 != null;
        if (viaId != null) {
          changes.add(
            RouteFlattenChange(
              RouteFlattenChangeKind.removedVia,
              detail: hopChainSummary(
                node,
                allNodes: allNodes,
                allCreds: allCreds,
                tsAccounts: tsAccounts,
                serversById: serversById,
              ),
            ),
          );
          if (clearPin) {
            changes.add(
              const RouteFlattenChange(RouteFlattenChangeKind.clearedCertPin),
            );
          }
        }

        final rawCred = allCreds[node.credentialId];
        final rc.MonitorCredential nextCred;
        String? clonedFromCredId;
        if (rawCred is! rc.MonitorCredential) {
          nextCred = rc.MonitorCredential(
            id: idGenerator(),
            ownerServerId: serverId,
          );
          changes.add(
            const RouteFlattenChange(
              RouteFlattenChangeKind.resetMissingCredential,
            ),
          );
        } else {
          final credOwned = rawCred.ownerServerId == serverId;
          if (!credOwned) {
            clonedFromCredId = rawCred.id;
            changes.add(
              const RouteFlattenChange(
                RouteFlattenChangeKind.clonedSharedCredential,
              ),
            );
          }
          nextCred = rawCred.copyWith(
            id: credOwned ? rawCred.id : idGenerator(),
            name: credOwned ? null : () => null,
            ownerServerId: () => serverId,
          );
        }

        final nodeOwned = node.ownerServerId == serverId;
        if (!nodeOwned) {
          changes.add(
            const RouteFlattenChange(RouteFlattenChangeKind.clonedSharedNode),
          );
        }
        final nextNode = node.copyWith(
          id: nodeOwned ? node.id : idGenerator(),
          name: nodeOwned ? null : () => null,
          ownerServerId: () => serverId,
          credentialId: nextCred.id,
          certSha256: clearPin ? () => null : null,
          via: () => null,
        );
        if (nodeOwned &&
            (viaId != null ||
                sourceDraft.clearedPendingViaNodeIds.contains(node.id))) {
          clearedPending.add(nextNode.id);
        }
        if (!route.enabled) {
          changes.add(
            const RouteFlattenChange(RouteFlattenChangeKind.enabledRoute),
          );
        }
        return RouteFlattenResult(
          draft: RouteDraftState(
            routes: [ServerRoute(nodeId: nextNode.id, enabled: true)],
            ownedNodes: {nextNode.id: nextNode},
            ownedCredentials: {nextCred.id: nextCred},
            clearedPendingViaNodeIds: clearedPending,
          ),
          changes: changes,
          clonedFromCredId: clonedFromCredId,
        );

      case ProxyNode():
      case TailscaleNode():
      case TailcatNode():
      case CommandNode():
      case CloudflareNode():
      case null:
        changes.add(
          const RouteFlattenChange(RouteFlattenChangeKind.unsupportedRoute),
        );
        return RouteFlattenResult(
          draft: const RouteDraftState(),
          changes: changes,
        );
    }
  }
}

/// Kind of adjustment applied when flattening an Advanced route into Simple mode.
enum RouteFlattenChangeKind {
  removedVia,
  replacedTailcatHost,
  clonedSharedNode,
  clonedSharedCredential,
  clearedDialMode,
  clearedLegacyAlgorithms,
  clearedControlPath,
  clearedCertPin,
  trimmedIdentityFiles,
  clearedForwardAgent,
  enabledRoute,
  resetMissingCredential,
  unsupportedRoute,
}

/// One structured adjustment produced by [RouteDraftState.flattenRouteForSimple].
final class RouteFlattenChange {
  const RouteFlattenChange(this.kind, {this.detail});

  final RouteFlattenChangeKind kind;
  final String? detail;
}

/// Result of converting an Advanced route draft to a Simple-compatible draft.
final class RouteFlattenResult {
  const RouteFlattenResult({
    required this.draft,
    required this.changes,
    this.needsDirectHost = false,
    this.clonedFromCredId,
  });

  final RouteDraftState draft;
  final List<RouteFlattenChange> changes;
  final bool needsDirectHost;

  /// Original credential ID when a shared credential was cloned into an owned copy.
  final String? clonedFromCredId;

  bool get isLossless => changes.isEmpty;
}
