import 'package:server_box/core/route/route_draft.dart';
import 'package:server_box/core/route/route_planner.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

/// How template routes from the canvas are merged onto each target server.
enum RouteBatchApplyMode { replace, append }

/// Why a target server cannot receive the batch-applied routes.
enum RouteBatchSkipReason {
  selfCycle,
  noMatchingEndpoint,
  invalidAfterApply,

  /// Every template route waits for something still syncing in.
  pendingReference,
}

/// Planned route mutation for one target server in a canvas batch apply
/// (#2107 Scenario S3).
final class RouteBatchTargetPlan {
  const RouteBatchTargetPlan({
    required this.target,
    this.nextSpi,
    this.expectedOwnedNodes = const {},
    this.expectedOwnedCredentials = const {},
    this.ownedNodes = const [],
    this.ownedCredentials = const [],
    this.pendingTailscaleNodes = const {},
    this.clearedPendingViaNodeIds = const {},
    this.validationErrors = const [],
    this.skipReason,
  });

  final Spi target;
  final Spi? nextSpi;
  final Map<String, Node> expectedOwnedNodes;
  final Map<String, Credential> expectedOwnedCredentials;
  final List<Node> ownedNodes;
  final List<Credential> ownedCredentials;
  final Map<String, TailscaleNode> pendingTailscaleNodes;
  final Set<String> clearedPendingViaNodeIds;
  final List<RouteValidationError> validationErrors;
  final RouteBatchSkipReason? skipReason;

  bool get canApply =>
      nextSpi != null && validationErrors.isEmpty && skipReason == null;
}

/// Computes validated per-server route plans for applying [sourceDraft] to
/// every server in [targetServers] (#2107 Scenario S3).
///
/// When [preserveTargetEndpoints] is true (default), template destination nodes
/// matching the source server's primary SSH host or Monitor URL are adapted to
/// each target server's own primary SSH host/port/credential or Monitor
/// URL/pin/credential while sharing the template's hop topology.
List<RouteBatchTargetPlan> buildRouteBatchPlans({
  required String sourceServerId,
  String? sourceServerName,
  required RouteDraftState sourceDraft,
  required List<Spi> targetServers,
  required Map<String, Node> storeNodes,
  required Map<String, Credential> storeCreds,
  required RoutePlanner basePlanner,
  RouteBatchApplyMode mode = RouteBatchApplyMode.replace,
  bool preserveTargetEndpoints = true,
  String Function() idGenerator = RouteDraftState.newId,
}) {
  final rekeyedSource = sourceDraft
      .rekeyCollidingPendingTailscale(storeNodes)
      .draft
      .pruned(storeNodes);
  final sourceMerged = rekeyedSource.mergedMaps(
    serverId: sourceServerId,
    storeNodes: storeNodes,
    storeCreds: storeCreds,
  );

  // Locate the source server's primary owned SSH and Monitor destinations so
  // multi-route templates referencing that address (e.g. direct + bastion +
  // Tailscale to 10.0.0.1) substitute cleanly to each target's 10.0.0.x.
  SshNode? sourcePrimarySsh;
  MonitorNode? sourcePrimaryMonitor;
  for (final pass in const [true, false]) {
    for (final r in rekeyedSource.routes) {
      if (pass && !r.enabled) continue;
      final n = sourceMerged.nodesById[r.nodeId];
      if (sourcePrimarySsh == null &&
          n is SshNode &&
          n.ownerServerId == sourceServerId &&
          n.host != TailcatNode.displayHost &&
          sourceMerged.nodesById[n.via] is! TailcatNode) {
        sourcePrimarySsh = n;
      }
      if (sourcePrimaryMonitor == null &&
          n is MonitorNode &&
          n.ownerServerId == sourceServerId) {
        sourcePrimaryMonitor = n;
      }
    }
  }

  return [
    for (final target in targetServers)
      if (target.id != sourceServerId)
        _TargetClonePlanner(
          sourceServerId: sourceServerId,
          sourceServerName: sourceServerName,
          rekeyedSource: rekeyedSource,
          sourceMerged: sourceMerged,
          sourcePrimarySsh: sourcePrimarySsh,
          sourcePrimaryMonitor: sourcePrimaryMonitor,
          target: target,
          storeNodes: storeNodes,
          storeCreds: storeCreds,
          basePlanner: basePlanner,
          mode: mode,
          preserveTargetEndpoints: preserveTargetEndpoints,
          idGenerator: idGenerator,
        ).plan(),
  ];
}

bool _reachesTargetOwned(
  String startId, {
  required String targetServerId,
  required Map<String, Node> sourceNodes,
  required Map<String, Node> storeNodes,
}) {
  final seen = <String>{};
  String? cur = startId;
  while (cur != null && seen.add(cur)) {
    final n = sourceNodes[cur] ?? storeNodes[cur];
    if (n == null) break;
    if (n.ownerServerId == targetServerId) return true;
    cur = n.via;
  }
  return false;
}

Object _credSignature(String credId, Map<String, Credential> creds) {
  final c = creds[credId];
  if (c == null) return ('missing_cred', credId);
  if (c.isShared) return ('shared_cred', c.id);
  return (
    'owned_cred',
    c.withId('').withOwnership(name: null, ownerServerId: null),
  );
}

Object _routeSignature(
  ServerRoute r,
  Map<String, Node> nodes,
  Map<String, Credential> creds, {
  Map<String, String> pendingVias = const {},
}) {
  final n = nodes[r.nodeId];
  if (n == null) return ('missing', r.nodeId);
  final effectiveVia =
      n.via ??
      (pendingVias.containsKey(n.id) ? ('pending', pendingVias[n.id]) : null);
  return switch (n) {
    SshNode(:final host, :final port, :final credentialId) => (
      'ssh',
      host,
      port,
      _credSignature(credentialId, creds),
      effectiveVia,
    ),
    MonitorNode(:final url, :final credentialId) => (
      'mon',
      url,
      _credSignature(credentialId, creds),
      effectiveVia,
    ),
    LocalNode() => 'local',
    _ => (n.kind, n.id, effectiveVia),
  };
}

final class _TargetClonePlanner {
  _TargetClonePlanner({
    required this.sourceServerId,
    required this.sourceServerName,
    required this.rekeyedSource,
    required this.sourceMerged,
    required this.sourcePrimarySsh,
    required this.sourcePrimaryMonitor,
    required this.target,
    required this.storeNodes,
    required this.storeCreds,
    required this.basePlanner,
    required this.mode,
    required this.preserveTargetEndpoints,
    required this.idGenerator,
  }) : _expectedOwnedNodes = {
         for (final n in storeNodes.values)
           if (n.ownerServerId == target.id) n.id: n,
       },
       _expectedOwnedCreds = {
         for (final c in storeCreds.values)
           if (c.ownerServerId == target.id) c.id: c,
       } {
    _targetOwnedNodes.addAll(_expectedOwnedNodes);
    _targetOwnedCreds.addAll(_expectedOwnedCreds);
    for (final pass in const [true, false]) {
      for (final r in target.routes) {
        if (pass && !r.enabled) continue;
        final n = storeNodes[r.nodeId];
        if (_targetPrimarySsh == null &&
            n is SshNode &&
            n.host != TailcatNode.displayHost &&
            storeNodes[n.via] is! TailcatNode) {
          _targetPrimarySsh = n;
        }
        if (_targetPrimaryMonitor == null && n is MonitorNode) {
          _targetPrimaryMonitor = n;
        }
      }
    }
  }

  final String sourceServerId;
  final String? sourceServerName;
  final RouteDraftState rekeyedSource;
  final ({Map<String, Node> nodesById, Map<String, Credential> credsById})
  sourceMerged;
  final SshNode? sourcePrimarySsh;
  final MonitorNode? sourcePrimaryMonitor;
  final Spi target;
  final Map<String, Node> storeNodes;
  final Map<String, Credential> storeCreds;
  final RoutePlanner basePlanner;
  final RouteBatchApplyMode mode;
  final bool preserveTargetEndpoints;
  final String Function() idGenerator;

  final Map<String, Node> _expectedOwnedNodes;
  final Map<String, Credential> _expectedOwnedCreds;
  SshNode? _targetPrimarySsh;
  MonitorNode? _targetPrimaryMonitor;

  final Map<String, Node> _targetOwnedNodes = {};
  final Map<String, Credential> _targetOwnedCreds = {};
  final Map<String, TailscaleNode> _targetPendingTs = {};
  final Set<String> _clearedPendingViaIds = {};
  final Set<String> _reusedTargetNodeIds = {};

  // Memoize cloned source-owned hops & credentials per target so converging
  // routes keep converging after cloning.
  final Map<String, String> _clonedHopIds = {};
  final Map<String, String> _clonedCredIds = {};
  var _sawSelfCycle = false;
  // A route left out because what it needs has not synced in yet.
  var _sawPending = false;
  var _skippedDueToMissingEndpoint = false;

  RouteBatchTargetPlan plan() {
    final appliedRoutes = <ServerRoute>[];
    for (final r in rekeyedSource.routes) {
      final planned = _planRoute(r);
      if (planned != null) appliedRoutes.add(planned);
    }

    // If any template route would cycle through `target` (e.g. applying a
    // bastion-routed template onto the bastion itself), skip the whole target
    // rather than applying a partial subset that could delete the bastion node.
    if (_sawSelfCycle) {
      return RouteBatchTargetPlan(
        target: target,
        expectedOwnedNodes: _expectedOwnedNodes,
        expectedOwnedCredentials: _expectedOwnedCreds,
        skipReason: RouteBatchSkipReason.selfCycle,
      );
    }

    // In replace mode, if any template route required a matching target
    // endpoint that does not exist (e.g. an SSH+Monitor template targeting an
    // SSH-only server), mark the target ineligible rather than silently
    // dropping routes.
    if (appliedRoutes.isEmpty ||
        (mode == RouteBatchApplyMode.replace && _skippedDueToMissingEndpoint)) {
      return RouteBatchTargetPlan(
        target: target,
        expectedOwnedNodes: _expectedOwnedNodes,
        expectedOwnedCredentials: _expectedOwnedCreds,
        skipReason: _skippedDueToMissingEndpoint
            ? RouteBatchSkipReason.noMatchingEndpoint
            : appliedRoutes.isEmpty && _sawPending
            ? RouteBatchSkipReason.pendingReference
            : RouteBatchSkipReason.invalidAfterApply,
      );
    }

    final finalRoutes = _mergeFinalRoutes(appliedRoutes);
    final targetDraft = RouteDraftState(
      routes: finalRoutes,
      ownedNodes: _targetOwnedNodes,
      ownedCredentials: _targetOwnedCreds,
      pendingTailscaleNodes: _targetPendingTs,
      clearedPendingViaNodeIds: _clearedPendingViaIds,
      dialMode: mode == RouteBatchApplyMode.replace
          ? rekeyedSource.dialMode
          : (target.dialMode ?? rekeyedSource.dialMode),
    ).rekeyCollidingPendingTailscale(storeNodes).draft.pruned(storeNodes);

    final nextSpi = target.copyWith(
      routes: targetDraft.routes,
      dialMode: targetDraft.dialMode,
    );
    final planner = targetDraft.buildPlanner(
      serverId: target.id,
      basePlanner: basePlanner,
    );
    final validation = planner.validate(
      nextSpi,
      requireEnabledDestination: true,
    );
    if (!validation.isValid) {
      return RouteBatchTargetPlan(
        target: target,
        expectedOwnedNodes: _expectedOwnedNodes,
        expectedOwnedCredentials: _expectedOwnedCreds,
        validationErrors: validation.errors,
        skipReason: RouteBatchSkipReason.invalidAfterApply,
      );
    }

    return RouteBatchTargetPlan(
      target: target,
      nextSpi: nextSpi,
      expectedOwnedNodes: _expectedOwnedNodes,
      expectedOwnedCredentials: _expectedOwnedCreds,
      ownedNodes: targetDraft.ownedNodes.values.toList(),
      ownedCredentials: targetDraft.ownedCredentials.values.toList(),
      pendingTailscaleNodes: targetDraft.pendingTailscaleNodes,
      clearedPendingViaNodeIds: targetDraft.clearedPendingViaNodeIds,
    );
  }

  /// In replace mode, reuses the target's existing owned destination node ID
  /// matching [matches] (preferring an exact [via] match) so host keys,
  /// Monitor device registrations, and third-party jump references stay intact.
  String _allocReusedDestId(bool Function(Node) matches, String? via) {
    if (mode != RouteBatchApplyMode.replace) return idGenerator();
    String? fallbackId;
    for (final r in target.routes) {
      if (_reusedTargetNodeIds.contains(r.nodeId)) continue;
      final existing = _expectedOwnedNodes[r.nodeId];
      if (existing != null && matches(existing)) {
        if (existing.via == via) {
          _reusedTargetNodeIds.add(existing.id);
          _clearedPendingViaIds.add(existing.id);
          return existing.id;
        }
        fallbackId ??= existing.id;
      }
    }
    if (fallbackId != null) {
      _reusedTargetNodeIds.add(fallbackId);
      _clearedPendingViaIds.add(fallbackId);
      return fallbackId;
    }
    return idGenerator();
  }

  String? _cloneCredIfOwned(String srcCredId) {
    final cred = sourceMerged.credsById[srcCredId];
    if (cred == null) return null;
    if (cred.isShared) return cred.id;
    final cached = _clonedCredIds[cred.id];
    if (cached != null) return cached;
    final nextId = idGenerator();
    _targetOwnedCreds[nextId] = cred
        .withId(nextId)
        .withOwnership(name: null, ownerServerId: target.id);
    _clonedCredIds[cred.id] = nextId;
    return nextId;
  }

  bool _reachesTarget(String startId) => _reachesTargetOwned(
    startId,
    targetServerId: target.id,
    sourceNodes: sourceMerged.nodesById,
    storeNodes: storeNodes,
  );

  String? _resolveHop(String hopId, Set<String> visiting) {
    if (!visiting.add(hopId)) {
      _sawSelfCycle = true;
      return null;
    }
    try {
      final cached = _clonedHopIds[hopId];
      if (cached != null) return cached;

      final hop = sourceMerged.nodesById[hopId];
      if (hop == null || hop is LocalNode) return null;
      if (hop.via == null &&
          !rekeyedSource.clearedPendingViaNodeIds.contains(hop.id) &&
          basePlanner.pendingNodeVias.containsKey(hop.id)) {
        _sawPending = true;
        return null;
      }
      if (hop.kind.credentialOptional &&
          hop.credentialId == null &&
          basePlanner.pendingNodeCreds.containsKey(hop.id)) {
        _sawPending = true;
        return null;
      }

      if (hop.isShared) {
        if (_reachesTarget(hop.id)) {
          _sawSelfCycle = true;
          return null;
        }
        if (rekeyedSource.pendingTailscaleNodes[hop.id] case final pendingTs?) {
          // Reuse an already-persisted shared TailscaleNode for the same
          // account so append-mode deduplication matches existing routes.
          for (final existing in storeNodes.values) {
            if (existing is TailscaleNode &&
                existing.isShared &&
                existing.accountId == pendingTs.accountId) {
              return existing.id;
            }
          }
          _targetPendingTs[hop.id] = pendingTs;
        }
        return hop.id;
      }

      if (hop.ownerServerId == target.id || _reachesTarget(hop.id)) {
        _sawSelfCycle = true;
        return null;
      }

      if (hop.ownerServerId != sourceServerId) {
        // Owned by a third server (e.g. Bastion A in S3): reference directly.
        return hop.id;
      }

      // Owned by sourceServerId: clone hop + upstream closure for `target.id`.
      String? clonedVia;
      if (hop.via case final upstreamId?) {
        clonedVia = _resolveHop(upstreamId, visiting);
        if (clonedVia == null) return null;
      }
      final nextId = idGenerator();
      final clonedNode = _cloneOwnedHop(hop, nextId, clonedVia);
      if (clonedNode == null) return null;
      _targetOwnedNodes[nextId] = clonedNode;
      _clonedHopIds[hopId] = nextId;
      return nextId;
    } finally {
      visiting.remove(hopId);
    }
  }

  Node? _cloneOwnedHop(Node hop, String nextId, String? clonedVia) =>
      switch (hop) {
        SshNode n => () {
          final cid = _cloneCredIfOwned(n.credentialId);
          if (cid == null) return null;
          return SshNode(
            id: nextId,
            ownerServerId: target.id,
            host: n.host,
            port: n.port,
            credentialId: cid,
            via: clonedVia,
            legacyAlgorithms: n.legacyAlgorithms,
            controlPath: clonedVia == null ? n.controlPath : null,
            alias: n.normalizedAlias ?? SshNode.normalizeAlias(sourceServerName),
          );
        }(),
        MonitorNode n => () {
          final cid = _cloneCredIfOwned(n.credentialId);
          if (cid == null) return null;
          return MonitorNode(
            id: nextId,
            ownerServerId: target.id,
            url: n.url,
            credentialId: cid,
            certSha256: n.certSha256,
            allowInsecure: n.allowInsecure,
            via: clonedVia,
          );
        }(),
        ProxyNode n => () {
          String? cid;
          if (n.credentialId case final srcCid?) {
            cid = _cloneCredIfOwned(srcCid);
            if (cid == null) return null;
          }
          return ProxyNode(
            id: nextId,
            ownerServerId: target.id,
            type: n.type,
            host: n.host,
            port: n.port,
            credentialId: cid,
            via: clonedVia,
          );
        }(),
        TailcatNode n => TailcatNode(
          id: nextId,
          ownerServerId: target.id,
          address: n.address,
          derpMapUrl: n.derpMapUrl,
        ),
        CommandNode n => CommandNode(
          id: nextId,
          ownerServerId: target.id,
          command: n.command,
        ),
        CloudflareNode n => () {
          String? cid;
          if (n.credentialId case final srcCid?) {
            cid = _cloneCredIfOwned(srcCid);
            if (cid == null) return null;
          }
          return CloudflareNode(
            id: nextId,
            ownerServerId: target.id,
            hostname: n.hostname,
            credentialId: cid,
          );
        }(),
        TailscaleNode() || LocalNode() => null,
      };

  ServerRoute? _planRoute(ServerRoute r) {
    final dest = sourceMerged.nodesById[r.nodeId];
    if (dest == null || dest is LocalNode) return null;

    if (dest.isShared) {
      if (_reachesTarget(dest.id)) {
        _sawSelfCycle = true;
        return null;
      }
      return ServerRoute(nodeId: dest.id, enabled: r.enabled);
    }

    if (dest.ownerServerId != sourceServerId) {
      if (dest.ownerServerId == target.id || _reachesTarget(dest.id)) {
        _sawSelfCycle = true;
        return null;
      }
      return ServerRoute(nodeId: dest.id, enabled: r.enabled);
    }

    if (dest.via == null &&
        !rekeyedSource.clearedPendingViaNodeIds.contains(dest.id) &&
        basePlanner.pendingNodeVias.containsKey(dest.id)) {
      _sawPending = true;
      return null;
    }

    String? clonedVia;
    if (dest.via case final viaId?) {
      clonedVia = _resolveHop(viaId, <String>{});
      if (clonedVia == null) return null;
    }

    final viaNode = clonedVia == null
        ? null
        : (_targetOwnedNodes[clonedVia] ??
              _targetPendingTs[clonedVia] ??
              storeNodes[clonedVia]);
    final isTailcatVia = viaNode is TailcatNode;

    return switch (dest) {
      final SshNode n => _planSshDestination(
        n,
        enabled: r.enabled,
        clonedVia: clonedVia,
        isTailcatVia: isTailcatVia,
      ),
      final MonitorNode n => _planMonitorDestination(
        n,
        enabled: r.enabled,
        clonedVia: clonedVia,
      ),
      _ => null,
    };
  }

  ServerRoute? _planSshDestination(
    SshNode n, {
    required bool enabled,
    required String? clonedVia,
    required bool isTailcatVia,
  }) {
    final matchesSourcePrimary =
        preserveTargetEndpoints &&
        !isTailcatVia &&
        sourcePrimarySsh != null &&
        n.host == sourcePrimarySsh!.host;
    if (matchesSourcePrimary && _targetPrimarySsh == null) {
      _skippedDueToMissingEndpoint = true;
      return null;
    }
    final host = matchesSourcePrimary ? _targetPrimarySsh!.host : n.host;
    final port = (matchesSourcePrimary && n.port == sourcePrimarySsh!.port)
        ? _targetPrimarySsh!.port
        : n.port;
    final srcCred = sourceMerged.credsById[n.credentialId];
    final String? credId;
    if (matchesSourcePrimary && _targetPrimarySsh != null) {
      credId = _targetPrimarySsh!.credentialId;
    } else if (srcCred != null && srcCred.isShared) {
      credId = srcCred.id;
    } else {
      credId = _cloneCredIfOwned(n.credentialId);
    }
    if (credId == null) return null;
    final nextId = _allocReusedDestId(
      (existing) =>
          existing is SshNode && existing.host == host && existing.port == port,
      clonedVia,
    );
    _targetOwnedNodes[nextId] = SshNode(
      id: nextId,
      ownerServerId: target.id,
      host: host,
      port: port,
      credentialId: credId,
      via: clonedVia,
      legacyAlgorithms: matchesSourcePrimary
          ? _targetPrimarySsh!.legacyAlgorithms
          : n.legacyAlgorithms,
      controlPath: clonedVia != null
          ? null
          : (matchesSourcePrimary
                ? _targetPrimarySsh!.controlPath
                : n.controlPath),
      alias: matchesSourcePrimary
          ? _targetPrimarySsh!.normalizedAlias
          : n.normalizedAlias,
    );
    return ServerRoute(nodeId: nextId, enabled: enabled);
  }

  ServerRoute? _planMonitorDestination(
    MonitorNode n, {
    required bool enabled,
    required String? clonedVia,
  }) {
    final matchesSourcePrimary =
        preserveTargetEndpoints &&
        sourcePrimaryMonitor != null &&
        n.url == sourcePrimaryMonitor!.url;
    if (matchesSourcePrimary && _targetPrimaryMonitor == null) {
      _skippedDueToMissingEndpoint = true;
      return null;
    }
    final url = matchesSourcePrimary ? _targetPrimaryMonitor!.url : n.url;
    final String? certSha256;
    if (matchesSourcePrimary) {
      final targetHasPendingVia =
          _targetPrimaryMonitor!.via == null &&
          basePlanner.pendingNodeVias.containsKey(_targetPrimaryMonitor!.id);
      final oldHopScope = RouteDraftState.hopEndpointSnapshot(
        _targetPrimaryMonitor!.via,
        storeNodes,
      );
      final newHopScope = RouteDraftState.hopEndpointSnapshot(
        clonedVia,
        {...storeNodes, ..._targetOwnedNodes, ..._targetPendingTs},
      );
      // Carry the target's existing TLS pin only when both URL and
      // effective hop scope match; a new hop path requires fresh review.
      certSha256 = (!targetHasPendingVia && oldHopScope == newHopScope)
          ? _targetPrimaryMonitor!.certSha256
          : null;
    } else {
      final srcHopScope = RouteDraftState.hopEndpointSnapshot(
        n.via,
        sourceMerged.nodesById,
      );
      final newHopScope = RouteDraftState.hopEndpointSnapshot(
        clonedVia,
        {...storeNodes, ..._targetOwnedNodes, ..._targetPendingTs},
      );
      certSha256 = srcHopScope == newHopScope ? n.certSha256 : null;
    }
    final allowInsecure = matchesSourcePrimary
        ? _targetPrimaryMonitor!.allowInsecure
        : n.allowInsecure;
    final srcCred = sourceMerged.credsById[n.credentialId];
    final String? credId;
    if (matchesSourcePrimary && _targetPrimaryMonitor != null) {
      credId = _targetPrimaryMonitor!.credentialId;
    } else if (srcCred != null && srcCred.isShared) {
      credId = srcCred.id;
    } else {
      credId = _cloneCredIfOwned(n.credentialId);
    }
    if (credId == null) return null;
    final nextId = _allocReusedDestId(
      (existing) => existing is MonitorNode && existing.url == url,
      clonedVia,
    );
    _targetOwnedNodes[nextId] = MonitorNode(
      id: nextId,
      ownerServerId: target.id,
      url: url,
      credentialId: credId,
      certSha256: certSha256,
      allowInsecure: allowInsecure,
      via: clonedVia,
    );
    return ServerRoute(nodeId: nextId, enabled: enabled);
  }

  List<ServerRoute> _mergeFinalRoutes(List<ServerRoute> appliedRoutes) {
    if (mode == RouteBatchApplyMode.replace) return appliedRoutes;
    final mergedForSig = {...storeNodes, ..._targetOwnedNodes};
    final mergedCredsForSig = {...storeCreds, ..._targetOwnedCreds};
    // Key deduplication on `(signature, enabled)` so a disabled target route
    // stays intact without suppressing an enabled appended equivalent, while
    // distinct credentials remain separate login alternatives.
    final existingSigs = {
      for (final r in target.routes)
        (
          _routeSignature(
            r,
            mergedForSig,
            mergedCredsForSig,
            pendingVias: basePlanner.pendingNodeVias,
          ),
          r.enabled,
        ),
    };
    return [
      ...target.routes,
      for (final r in appliedRoutes)
        if (existingSigs.add((
          _routeSignature(
            r,
            mergedForSig,
            mergedCredsForSig,
            pendingVias: basePlanner.pendingNodeVias,
          ),
          r.enabled,
        )))
          r,
    ];
  }
}

