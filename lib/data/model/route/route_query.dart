import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

typedef RouteNodeLookup = Node? Function(String nodeId);
typedef RouteCredentialLookup = route.Credential? Function(String credentialId);

/// Pure route-graph and `Map<String, Node>` queries over [Spi.routes] and
/// [RouteGraph], with no store or runtime dependencies.
abstract final class RouteQuery {
  /// Enabled destination [Node]s of [spi] in route priority order.
  static List<Node> enabledDestinationsOf(
    Spi spi,
    Map<String, Node> nodesById,
  ) => enabledDestinationsWith(spi, (id) => nodesById[id]);

  /// Enabled destination [Node]s of [spi] using a custom [nodeOf] lookup.
  static List<Node> enabledDestinationsWith(
    Spi spi,
    RouteNodeLookup nodeOf,
  ) {
    if (spi.routes.isEmpty) return const [];
    final out = <Node>[];
    for (final r in spi.routes) {
      if (!r.enabled) continue;
      final node = nodeOf(r.nodeId);
      if (node != null) out.add(node);
    }
    return out;
  }

  /// Distinct destination [NodeKind]s reachable via enabled routes of [spi].
  static Set<NodeKind> enabledKindsOf(
    Spi spi,
    Map<String, Node> nodesById,
  ) => enabledKindsWith(spi, (id) => nodesById[id]);

  static Set<NodeKind> enabledKindsWith(
    Spi spi,
    RouteNodeLookup nodeOf,
  ) => {
    for (final n in enabledDestinationsWith(spi, nodeOf)) n.kind,
  };

  static bool hasEnabledKind(
    Spi spi,
    NodeKind kind,
    Map<String, Node> nodesById,
  ) => enabledKindsOf(spi, nodesById).contains(kind);

  static bool isLocalServer(
    Spi spi,
    Map<String, Node> nodesById,
  ) => hasEnabledKind(spi, NodeKind.local, nodesById);

  /// Enabled [ServerTransport]s of [spi] in route priority order, optionally
  /// prioritizing [prefer] and filtering by [allowed].
  static List<ServerTransport> orderedTransportsOf(
    Spi spi,
    Map<String, Node> nodesById, {
    ServerTransport? prefer,
    Set<ServerTransport>? allowed,
  }) => orderedTransportsWith(
    spi,
    (id) => nodesById[id],
    prefer: prefer,
    allowed: allowed,
  );

  static List<ServerTransport> orderedTransportsWith(
    Spi spi,
    RouteNodeLookup nodeOf, {
    ServerTransport? prefer,
    Set<ServerTransport>? allowed,
  }) {
    final ordered = <ServerTransport>[];
    for (final node in enabledDestinationsWith(spi, nodeOf)) {
      final t = switch (node.kind) {
        NodeKind.ssh => ServerTransport.ssh,
        NodeKind.monitor => ServerTransport.monitorHttp,
        NodeKind.local => ServerTransport.local,
        NodeKind.proxy ||
        NodeKind.tailscale ||
        NodeKind.tailcat ||
        NodeKind.command ||
        NodeKind.cloudflare => null,
      };
      if (t == null) continue;
      if (allowed != null && !allowed.contains(t)) continue;
      if (!ordered.contains(t)) ordered.add(t);
    }
    if (prefer != null) {
      final idx = ordered.indexOf(prefer);
      if (idx > 0) {
        ordered.removeAt(idx);
        ordered.insert(0, prefer);
      }
    }
    return ordered;
  }

  static ServerTransport primaryTransportOf(
    Spi spi,
    Map<String, Node> nodesById,
  ) =>
      orderedTransportsOf(spi, nodesById).firstOrNull ?? ServerTransport.ssh;

  static ServerTransport? fallbackTransportOf(
    Spi spi,
    Map<String, Node> nodesById,
  ) {
    final ordered = orderedTransportsOf(spi, nodesById);
    return ordered.length > 1 ? ordered[1] : null;
  }

  /// First enabled [SshNode] in [spi.routes], optionally falling back to the
  /// first disabled [SshNode] when [includeDisabled] is true.
  static SshNode? primarySshNodeOf(
    Spi spi,
    Map<String, Node> nodesById, {
    bool includeDisabled = false,
  }) => primarySshNodeWith(
    spi,
    (id) => nodesById[id],
    includeDisabled: includeDisabled,
  );

  static SshNode? primarySshNodeWith(
    Spi spi,
    RouteNodeLookup nodeOf, {
    bool includeDisabled = false,
  }) {
    if (spi.routes.isEmpty) return null;
    SshNode? firstDisabled;
    for (final r in spi.routes) {
      if (!r.enabled && (!includeDisabled || firstDisabled != null)) continue;
      final node = nodeOf(r.nodeId);
      if (node is! SshNode) continue;
      if (r.enabled) return node;
      firstDisabled ??= node;
    }
    return firstDisabled;
  }

  /// Credential of the first enabled [SshNode] in [spi.routes] whose
  /// credential resolves to a [route.SshCredential], if any.
  static route.SshCredential? primarySshCredentialOf(
    Spi spi,
    Map<String, Node> nodesById,
    Map<String, route.Credential> credentialsById, {
    bool includeDisabled = false,
  }) => primarySshCredentialWith(
    spi,
    nodeOf: (id) => nodesById[id],
    credentialOf: (id) => credentialsById[id],
    includeDisabled: includeDisabled,
  );

  static route.SshCredential? primarySshCredentialWith(
    Spi spi, {
    required RouteNodeLookup nodeOf,
    required RouteCredentialLookup credentialOf,
    bool includeDisabled = false,
  }) {
    if (spi.routes.isEmpty) return null;
    route.SshCredential? firstDisabled;
    for (final r in spi.routes) {
      if (!r.enabled && (!includeDisabled || firstDisabled != null)) continue;
      final node = nodeOf(r.nodeId);
      if (node is! SshNode) continue;
      final cred = credentialOf(node.credentialId);
      if (cred is! route.SshCredential) continue;
      if (r.enabled) return cred;
      firstDisabled ??= cred;
    }
    return firstDisabled;
  }

  /// Trimmed host of [spi]'s leading SSH node, or `null` when absent, empty,
  /// or routed via a [TailcatNode] whose peer address is secret.
  static String? primarySshHostOf(
    Spi spi,
    Map<String, Node> nodesById,
  ) => primarySshHostWith(spi, (id) => nodesById[id]);

  static String? primarySshHostWith(
    Spi spi,
    RouteNodeLookup nodeOf,
  ) {
    final node = primarySshNodeWith(spi, nodeOf);
    if (node == null) return null;
    final viaNode = node.via == null ? null : nodeOf(node.via!);
    if (viaNode is TailcatNode) return null;
    final host = node.host.trim();
    return host.isEmpty ? null : host;
  }

  static List<MonitorNode> enabledMonitorNodesOf(
    Spi spi,
    Map<String, Node> nodesById,
  ) => enabledMonitorNodesWith(spi, (id) => nodesById[id]);

  static List<MonitorNode> enabledMonitorNodesWith(
    Spi spi,
    RouteNodeLookup nodeOf,
  ) => [
    for (final node in enabledDestinationsWith(spi, nodeOf))
      if (node is MonitorNode) node,
  ];

  static ({String addr, bool isPrimary})? insecureMonitorEndpointOf(
    Spi spi,
    Map<String, Node> nodesById,
  ) => insecureMonitorEndpointWith(spi, (id) => nodesById[id]);

  static ({String addr, bool isPrimary})? insecureMonitorEndpointWith(
    Spi spi,
    RouteNodeLookup nodeOf, {
    Map<String, Set<String>>? tailscalePeerHostsByAccountId,
  }) {
    final nodes = enabledMonitorNodesWith(spi, nodeOf);
    for (var i = 0; i < nodes.length; i++) {
      final node = nodes[i];
      final via = node.via;
      final firstHop = via == null ? null : nodeOf(via);
      if (node.needsInsecureOptInVia(
        firstHop,
        tailscalePeerHostsByAccountId: tailscalePeerHostsByAccountId,
      )) {
        return (addr: node.url.toString(), isPrimary: i == 0);
      }
    }
    return null;
  }

  /// Human-readable primary address of [spi] derived from its enabled routes.
  static String displayAddrOf(
    Spi spi,
    Map<String, Node> nodesById,
    Map<String, route.Credential> credentialsById,
  ) => displayAddrWith(
    spi,
    nodeOf: (id) => nodesById[id],
    credentialOf: (id) => credentialsById[id],
  );

  static String displayAddrWith(
    Spi spi, {
    required RouteNodeLookup nodeOf,
    required RouteCredentialLookup credentialOf,
  }) {
    final destinations = enabledDestinationsWith(spi, nodeOf);
    if (destinations.isNotEmpty) {
      final first = destinations.first;
      switch (first) {
        case LocalNode():
          return 'localhost';
        case MonitorNode():
          return first.url.toString();
        case SshNode():
          final viaNode = first.via == null ? null : nodeOf(first.via!);
          final cred = credentialOf(first.credentialId);
          final user = cred is route.SshCredential ? cred.user : null;
          final trimmedHost = first.host.trim();
          final host = (viaNode is TailcatNode || trimmedHost.isEmpty)
              ? 'tailcat'
              : (trimmedHost.contains(':') && !trimmedHost.startsWith('[')
                    ? '[$trimmedHost]'
                    : trimmedHost);
          final hostPort = '$host:${first.port}';
          return user == null || user.isEmpty ? hostPort : '$user@$hostPort';
        case ProxyNode() ||
            TailscaleNode() ||
            TailcatNode() ||
            CommandNode() ||
            CloudflareNode():
          break;
      }
    }
    return spi.name;
  }

  /// Tailscale account IDs referenced by enabled routes in [graph] whose
  /// destination matches [kind] (optionally restricted to [onlyNodeId]).
  static Set<String> tailscaleAccountIdsForRouteKind(
    RouteGraph graph,
    NodeKind kind, {
    String? onlyNodeId,
  }) {
    final ids = <String>{};
    for (final r in graph.routes) {
      if (!r.enabled) continue;
      if (onlyNodeId != null && r.nodeId != onlyNodeId) continue;
      final dest = graph.nodes[r.nodeId];
      if (dest == null || dest.kind != kind) continue;
      final visited = <String>{};
      Node? cur = dest;
      while (cur != null && visited.add(cur.id)) {
        if (cur is TailscaleNode) {
          final trimmed = cur.accountId.trim();
          if (trimmed.isNotEmpty) ids.add(trimmed);
        }
        cur = cur.via == null ? null : graph.nodes[cur.via!];
      }
    }
    return ids;
  }
}
