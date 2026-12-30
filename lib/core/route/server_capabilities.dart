import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/app/menu/server_func.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/capabilities.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/node.dart';
import 'package:server_box/data/store/stores.dart';

/// Route- and store-backed capability queries over [Spi.routes] (#2107).
///
/// Pure capability types and transport-level constructors remain in
/// `lib/data/model/server/capabilities.dart`.
abstract final class SpiCapabilities {
  /// What port forwarding can do on [spi]: the union across all enabled
  /// transports, matching shell, terminal, files, and remote desktop.
  static ServerCapabilities forwardsOf(
    Spi spi, {
    MonitorAccess? granted,
  }) => ofSpi(spi, granted: granted);

  /// Whether [spi]'s forwards are served exclusively by its agent (no SSH
  /// enabled to fall back to).
  static bool forwardsViaAgent(
    Spi spi, {
    Map<String, Node>? nodesById,
  }) {
    final transports = SpiRouteQuery.orderedTransportsOf(
      spi,
      nodesById: nodesById,
    );
    return !transports.contains(ServerTransport.ssh) &&
        transports.contains(ServerTransport.monitorHttp);
  }

  /// Whether [spi]'s files would be the agent's, should it serve them: it has
  /// no SSH, or the agent leads.
  static bool filesViaAgent(
    Spi spi, {
    Map<String, Node>? nodesById,
  }) {
    final transports = SpiRouteQuery.orderedTransportsOf(
      spi,
      nodesById: nodesById,
    );
    return !transports.contains(ServerTransport.ssh) ||
        transports.firstOrNull == ServerTransport.monitorHttp;
  }

  /// What a server can do across every way it is reachable.
  ///
  /// The union, not the preferred transport's answer. A server carrying both
  /// SSH and an agent really can do both sets of things — the agent has
  /// history the app never sampled, sshd has a byte stream the agent has no
  /// endpoint for — and asking "which transport leads" would hide half of
  /// that behind a preference that is about *ordering*, not about ability.
  ///
  /// When [spi.routes] is populated and destination nodes are available (from
  /// [nodesById] or [Stores.node]), computes the union directly over the
  /// enabled routes' destination kinds (#2107).
  static ServerCapabilities ofSpi(
    Spi spi, {
    MonitorAccess? granted,
    Map<String, Node>? nodesById,
  }) {
    if (spi.routes.isNotEmpty) {
      final hasNodeStore = nodesById == null && getIt.isRegistered<NodeStore>();
      final seenKinds = <NodeKind>{};
      ServerCapabilities? acc;
      for (final route in spi.routes) {
        if (!route.enabled) continue;
        final node = nodesById != null
            ? nodesById[route.nodeId]
            : (hasNodeStore ? Stores.node.fetchOne(route.nodeId) : null);
        if (node == null || !seenKinds.add(node.kind)) continue;
        final caps = ServerCapabilities.ofNodeKind(node.kind, granted: granted);
        if (caps == null) continue;
        acc = acc == null ? caps : UnionCapabilities(acc, caps);
      }
      if (acc != null) return acc;
    }

    final transports = SpiRouteQuery.orderedTransportsOf(
      spi,
      nodesById: nodesById,
    );
    if (transports.isEmpty) {
      return ServerCapabilities.ofTransport(
        ServerTransport.ssh,
        granted: granted,
      );
    }
    var acc = ServerCapabilities.ofTransport(
      transports.first,
      granted: granted,
    );
    for (var i = 1; i < transports.length; i++) {
      acc = UnionCapabilities(
        acc,
        ServerCapabilities.ofTransport(transports[i], granted: granted),
      );
    }
    return acc;
  }
}

/// Route-backed availability checks for [ServerFuncBtn].
extension ServerFuncBtnRouteX on ServerFuncBtn {
  /// [availableWith] for [spi], asked of the capabilities this entry runs on:
  /// a port forward only of the transport it goes through when the agent
  /// leads (see [SpiCapabilities.forwardsOf]), everything else of the
  /// server's union.
  bool availableOn(Spi spi, MonitorAccess? granted) => availableWith(
    this == ServerFuncBtn.portForward
        ? SpiCapabilities.forwardsOf(spi, granted: granted)
        : SpiCapabilities.ofSpi(spi, granted: granted),
  );

  /// Why this is not [availableWith] a server — what would make it so, where
  /// that is something its agent's operator can change.
  ///
  /// Only a server reached through its agent alone gets an answer of its own:
  /// with SSH there is nothing the agent could add, and this device's answer
  /// is this app's.
  String unavailableReason(Spi spi, MonitorAccess? granted) {
    final generic = l10n.funcUnavailableFmt(toStr);
    // A forward on a server whose agent leads goes through the agent alone,
    // SSH or not, so the agent is what would have to change.
    final agentOnly =
        !SpiRouteQuery.hasEnabledKind(spi, NodeKind.ssh) ||
        (this == ServerFuncBtn.portForward &&
            SpiCapabilities.forwardsViaAgent(spi));
    if (!agentOnly ||
        !SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor) ||
        granted == null) {
      return generic;
    }
    // The agent's one account may do anything the agent can; what it refuses
    // is a plaintext link.
    return switch (granted.why) {
      MonitorAccessWhy.insecureTransport => l10n.funcNeedsAgentHttps(toStr),
      _ => generic,
    };
  }
}
