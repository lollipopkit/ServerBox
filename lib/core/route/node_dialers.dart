import 'dart:async';
import 'dart:io'
    show HandshakeException, HttpException, SocketException, TlsException;

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/cloudflare/manager.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/monitor/tunnel.dart';
import 'package:server_box/core/route/dial_context.dart';
import 'package:server_box/core/route/dial_trace.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/hop_pool.dart';
import 'package:server_box/core/route/overlay_dialers.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/route/ssh_client_builder.dart';
import 'package:server_box/core/route/tcp_proxy_dialers.dart';
import 'package:server_box/core/ssh/control_master.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/ssh/route_transport_socket.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/route_transport.dart';
import 'package:server_box/core/utils/late_value.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';

export 'package:server_box/core/route/dial_context.dart';
export 'package:server_box/core/route/overlay_dialers.dart';
export 'package:server_box/core/route/ssh_client_builder.dart';
export 'package:server_box/core/route/tcp_proxy_dialers.dart';

part 'monitor_hop_dialer.dart';
part 'ssh_hop_dialer.dart';

/// Registry mapping each hop [NodeKind] (plus direct TCP) to its [NodeDialer].
///
/// Inject a custom instance in tests to exercise race, pooling, cancellation,
/// and failure pruning without opening real sockets.
class NodeDialerRegistry implements NodeDialerLookup {
  NodeDialerRegistry({
    NodeDialer? directTcp,
    NodeDialer? sshHop,
    NodeDialer? monitorHop,
    NodeDialer? proxy,
    NodeDialer? tailscale,
    NodeDialer? tailcat,
    NodeDialer? command,
    NodeDialer? cloudflare,
    bool Function(TailscaleAccount account)? isTailscaleRunning,
    bool Function(String host)? hasCloudflareToken,
  }) : directTcp = directTcp ?? const DirectTcpDialer(),
       sshHop = sshHop ?? const SshHopDialer(),
       monitorHop = monitorHop ?? const MonitorHopDialer(),
       proxy = proxy ?? const ProxyNodeDialer(),
       tailscale = tailscale ?? const TailscaleNodeDialer(),
       tailcat = tailcat ?? const TailcatNodeDialer(),
       command = command ?? const CommandNodeDialer(),
       cloudflare = cloudflare ?? const CloudflareNodeDialer(),
       isTailscaleRunning =
           isTailscaleRunning ?? _defaultIsTailscaleRunning,
       hasCloudflareToken =
           hasCloudflareToken ?? _defaultHasCloudflareToken;

  static final shared = NodeDialerRegistry();

  @override
  final NodeDialer directTcp;
  final NodeDialer sshHop;
  final NodeDialer monitorHop;
  final NodeDialer proxy;
  final NodeDialer tailscale;
  final NodeDialer tailcat;
  final NodeDialer command;
  final NodeDialer cloudflare;
  @override
  final bool Function(TailscaleAccount account) isTailscaleRunning;
  @override
  final bool Function(String host) hasCloudflareToken;

  static bool _defaultIsTailscaleRunning(TailscaleAccount account) {
    try {
      return TailscaleManager.shared.stateOf(account.id).isRunning;
    } catch (_) {
      return false;
    }
  }

  static bool _defaultHasCloudflareToken(String host) {
    try {
      return CloudflareAccessManager.shared.hasValidTokenForHost(host);
    } catch (_) {
      return false;
    }
  }

  @override
  NodeDialer dialerForHop(Node hop) => switch (hop) {
    SshNode() => sshHop,
    MonitorNode() => monitorHop,
    ProxyNode() => proxy,
    TailscaleNode() => tailscale,
    TailcatNode() => tailcat,
    CommandNode() => command,
    CloudflareNode() => cloudflare,
    LocalNode() => throw RouteConfigurationException(
      'LocalNode ${hop.id} cannot be used as a hop',
      nodeId: hop.id,
    ),
  };
}

Future<
  ({
    int revision,
    HopPoolKey key,
    Map<String, String> identityFiles,
  })
>
_preparePooledHop<T extends Object>(
  Node node, {
  required HopPool<T> pool,
  required RouteDialContext context,
  required DialCancel cancel,
}) async {
  final baseDigest = routeConfigDigest(
    routeChainPayload(
      node,
      nodesById: context.nodesById,
      credentialsById: context.credentialsById,
      tailscaleAccountsById: context.tailscaleAccountsById,
      privateKeyOf: context.storedKeyMaterial,
    ),
  );
  final revision = pool.captureRevision(node.id, baseDigest);
  final identityFiles = await context.resolveChainIdentityFiles(
    node,
    cancel: cancel,
  );
  final key = HopPoolKey.forNode(
    node,
    nodesById: context.nodesById,
    credentialsById: context.credentialsById,
    tailscaleAccountsById: context.tailscaleAccountsById,
    privateKeyOf: context.storedKeyMaterial,
    identityFileOf: (sshNode, path) =>
        identityFiles[SshCredential.identityFileRef(path, sshNode.id)],
    unattended: context.unattended != null,
    noBrowser: context.declinesBrowserSignInFor(node),
    noProxyCommandPrompt: context.declinesProxyCommandPromptFor(node),
  );
  return (revision: revision, key: key, identityFiles: identityFiles);
}

Future<HopLease<T>> _acquirePooledHop<T extends Object>(
  Node node, {
  required HopPool<T> pool,
  required HopPoolKey key,
  required int revision,
  required RouteDialContext context,
  required DialCancel cancel,
  required Future<T> Function(DialCancel flightCancel) dial,
  required bool Function(T) isAlive,
  required void Function(T) close,
  void Function()? onAcquireError,
}) async {
  try {
    return await pool.acquire(
      key,
      dial: dial,
      isAlive: isAlive,
      close: close,
      cancel: cancel,
      revision: revision,
    );
  } catch (e, s) {
    onAcquireError?.call();
    if (e is NodeDialFailure) {
      throw context.normalizeHopFailure(e, hopId: node.id);
    }
    throw NodeDialFailure(
      nodeId: node.id,
      failureClass: classifyDialFailure(e),
      error: e,
      stackTrace: s,
      credentialId: node.credentialId,
      excludeNode: true,
    );
  }
}

/// Opens a [RouteTransport] carrying [target] through [viaNodeId]'s upstream
/// hop chain without requiring [target] to exist as a synthetic node in
/// [RouteDialContext.nodesById].
Future<RouteTransport> openTransportViaHop({
  required DialTarget target,
  required String viaNodeId,
  required RouteDialContext context,
  required DialCancel cancel,
  String? requesterId,
  Set<String> visited = const {},
  HopTraceCallback? onHopTrace,
}) async {
  cancel.throwIfCancelled();
  // Walk the whole `via` chain before dialing any hop: an SSH or Monitor hop
  // opens its own upstream through a pool, which [visited] does not reach,
  // and a cycle there waits on its own in-flight entry for good. A route the
  // planner checked has none; a draft being edited (a certificate probe) may.
  final chain = <String>{...visited, ?requesterId};
  for (var id = viaNodeId; ; ) {
    if (!chain.add(id)) {
      throw RouteConfigurationException('Cycle detected at node $id', nodeId: id);
    }
    final nextId = context.nodesById[id]?.via;
    if (nextId == null) break;
    id = nextId;
  }

  final hop = context.nodesById[viaNodeId];
  if (hop == null) {
    throw RouteConfigurationException(
      requesterId != null
          ? 'Missing hop node $viaNodeId referenced by $requesterId'
          : 'Missing hop node $viaNodeId',
      nodeId: viaNodeId,
    );
  }

  // Device-local hops (Tailscale, Tailcat, Command) and Monitor hops (which
  // open connections through their own `MonitorHttpClient.transportOpener`)
  // and ControlMaster-backed direct SSH hops do not need a pre-opened upstream
  // transport here.
  final nextVisited = {...visited, ?requesterId};
  RouteTransport? upstream;
  if (hop is ProxyNode && hop.via != null) {
    upstream = await openTransportChainForNode(
      hop,
      context: context,
      cancel: cancel,
      visited: nextVisited,
      onHopTrace: onHopTrace,
    );
  }

  final registry = context.dialers ?? NodeDialerRegistry.shared;
  final sw = Stopwatch()..start();
  try {
    final transport = await registry.dialerForHop(hop).open(
      hop,
      next: target,
      context: context,
      via: upstream,
      cancel: cancel,
    );
    sw.stop();
    onHopTrace?.call(
      nodeId: hop.id,
      kind: hop.kind,
      stage: DialStage.transport,
      durationMs: sw.elapsedMilliseconds,
      succeeded: true,
    );
    return transport;
  } catch (e, s) {
    sw.stop();
    upstream?.destroy();
    final failureClass = e is NodeDialFailure
        ? e.failureClass
        : classifyDialFailure(e, fromProxy: hop is ProxyNode);
    final failingNodeId = e is NodeDialFailure ? e.nodeId : hop.id;
    final failingKind = context.nodesById[failingNodeId]?.kind ?? hop.kind;
    final stage = e is NodeDialFailure
        ? (e.stage ?? DialStage.transport)
        : DialStage.transport;
    onHopTrace?.call(
      nodeId: failingNodeId,
      kind: failingKind,
      stage: stage,
      durationMs: sw.elapsedMilliseconds,
      succeeded: false,
      failureClass: failureClass,
      error: e is NodeDialFailure ? e.error : e,
    );
    if (e is NodeDialFailure) rethrow;
    throw NodeDialFailure(
      nodeId: hop.id,
      failureClass: failureClass,
      error: e,
      stackTrace: s,
      credentialId: hop.credentialId,
      stage: stage,
    );
  }
}

/// Opens a [RouteTransport] to [destination] by traversing its `via` chain from
/// this device outward toward [destination].
Future<RouteTransport> openTransportChainForNode(
  Node destination, {
  required RouteDialContext context,
  required DialCancel cancel,
  Set<String> visited = const {},
  HopTraceCallback? onHopTrace,
}) async {
  cancel.throwIfCancelled();
  if (visited.contains(destination.id)) {
    throw RouteConfigurationException(
      'Cycle detected at node ${destination.id}',
      nodeId: destination.id,
    );
  }
  final target = DialTarget.forNode(destination, context: context);
  final viaId = destination.via;
  if (viaId != null) {
    return openTransportViaHop(
      target: target,
      viaNodeId: viaId,
      context: context,
      cancel: cancel,
      requesterId: destination.id,
      visited: visited,
      onHopTrace: onHopTrace,
    );
  }

  final registry = context.dialers ?? NodeDialerRegistry.shared;
  final sw = Stopwatch()..start();
  try {
    final transport = await registry.directTcp.open(
      destination,
      next: target,
      context: context,
      cancel: cancel,
    );
    sw.stop();
    onHopTrace?.call(
      nodeId: destination.id,
      kind: destination.kind,
      stage: DialStage.transport,
      durationMs: sw.elapsedMilliseconds,
      succeeded: true,
    );
    return transport;
  } catch (e, s) {
    sw.stop();
    final failureClass = e is NodeDialFailure
        ? e.failureClass
        : classifyDialFailure(e);
    final stage = e is NodeDialFailure
        ? (e.stage ?? DialStage.transport)
        : DialStage.transport;
    onHopTrace?.call(
      nodeId: e is NodeDialFailure ? e.nodeId : destination.id,
      kind: destination.kind,
      stage: stage,
      durationMs: sw.elapsedMilliseconds,
      succeeded: false,
      failureClass: failureClass,
      error: e is NodeDialFailure ? e.error : e,
    );
    if (e is NodeDialFailure) rethrow;
    throw NodeDialFailure(
      nodeId: destination.id,
      failureClass: failureClass,
      error: e,
      stackTrace: s,
      credentialId: destination.credentialId,
      stage: stage,
    );
  }
}

