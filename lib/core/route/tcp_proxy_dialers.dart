import 'package:server_box/core/route/dial_context.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/ssh/dial_hooks.dart';
import 'package:server_box/core/ssh/direct_socket.dart';
import 'package:server_box/core/ssh/proxy_socket.dart';
import 'package:server_box/core/ssh/route_transport_socket.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/route_transport.dart';
import 'package:server_box/data/model/route/node.dart';

/// Direct TCP base dialer (when a node has `via == null`).
final class DirectTcpDialer implements NodeDialer {
  const DirectTcpDialer();

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) async {
    cancel.throwIfCancelled();
    final host = ProxyNode.stripBrackets(next.host);
    if (host.isEmpty || next.port < 1 || next.port > 65535) {
      throw RouteConfigurationException(
        'Invalid direct target ${next.host}:${next.port}',
        nodeId: node.id,
      );
    }

    if (SshDialHooks.current case final hooks? when node is SshNode) {
      final server = next.hookServer ?? context.spiForNode(node);
      final sock = await hooks.open(
        SshDialAttempt(
          via: SshDialVia.direct,
          server: server,
          host: host,
          port: next.port,
        ),
      );
      if (cancel.isCancelled) {
        sock.destroy();
        throw const DialCancelledException();
      }
      return SshSocketRouteTransport(sock);
    }

    final future = DirectSshSocket.connect(
      host,
      next.port,
      timeout: context.timeout,
    );
    final result = await raceCancel(
      future,
      cancel,
      onLateComplete: (sock) => sock.destroy(),
    );
    return SshSocketRouteTransport(result, remoteIp: result.remoteIp);
  }
}

/// Opens a `ProxyNode` (SOCKS5 / HTTP CONNECT) hop directly over TCP or over an
/// upstream [via] transport.
final class ProxyNodeDialer implements NodeDialer {
  const ProxyNodeDialer();

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) async {
    if (node is! ProxyNode) {
      throw RouteConfigurationException(
        'Expected ProxyNode, got ${node.kind.name}',
        nodeId: node.id,
      );
    }
    cancel.throwIfCancelled();
    final cred = context.proxyCredentialOf(node);

    if (via == null) {
      if (SshDialHooks.current case final hooks?) {
        final server = next.hookServer ?? context.spi;
        final sock = await hooks.open(
          SshDialAttempt(
            via: SshDialVia.proxy,
            server: server,
            host: next.host,
            port: next.port,
            through: node.id,
          ),
        );
        if (cancel.isCancelled) {
          sock.destroy();
          throw const DialCancelledException();
        }
        return SshSocketRouteTransport(sock);
      }
    }

    final underlying =
        via ??
        await (context.dialers?.directTcp ?? const DirectTcpDialer()).open(
          node,
          next: DialTarget(host: node.host, port: node.port),
          context: context,
          cancel: cancel,
        );
    try {
      return await ProxySocket.connectOverTransport(
        underlying,
        type: node.type,
        user: cred?.user,
        pwd: cred?.pwd,
        host: next.host,
        port: next.port,
        timeout: context.timeout,
        cancel: cancel,
      );
    } catch (e, s) {
      underlying.destroy();
      final cls = classifyDialFailure(e, fromProxy: true);
      throw NodeDialFailure(
        nodeId: node.id,
        failureClass: cls,
        error: e,
        stackTrace: s,
        credentialId: node.credentialId,
      );
    }
  }
}

