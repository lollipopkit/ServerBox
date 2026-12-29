part of 'node_dialers.dart';

/// Opens a `/api/v1/stream/ws` TCP relay channel through a `MonitorNode` hop
/// using a pooled `MonitorHttpClient` lease and negotiating `stream_half_close`
/// when advertised by `/capabilities` (#2117 / #2107).
final class MonitorHopDialer implements NodeDialer {
  const MonitorHopDialer();

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) async {
    if (node is! MonitorNode) {
      throw RouteConfigurationException(
        'Expected MonitorNode, got ${node.kind.name}',
        nodeId: node.id,
      );
    }
    cancel.throwIfCancelled();

    final baseDigest = routeConfigDigest(
      routeChainPayload(
        node,
        nodesById: context.nodesById,
        credentialsById: context.credentialsById,
        tailscaleAccountsById: context.tailscaleAccountsById,
        privateKeyOf: context.storedKeyMaterial,
      ),
    );
    final revision = context.monitorHopPool.captureRevision(
      node.id,
      baseDigest,
    );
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
          identityFiles[route.SshCredential.identityFileRef(path, sshNode.id)],
      unattended: context.unattended != null,
      noBrowser: context.declinesBrowserSignInFor(node),
      noProxyCommandPrompt: context.declinesProxyCommandPromptFor(node),
    );

    final HopLease<MonitorHttpClient> lease;
    try {
      lease = await context.monitorHopPool.acquire(
        key,
        dial: (flightCancel) => dialAuthenticatedMonitorNode(
          node,
          context: context,
          cancel: flightCancel,
        ),
        isAlive: (c) => c.isAlive,
        close: (c) => c.dispose(),
        cancel: cancel,
        revision: revision,
      );
    } catch (e, s) {
      via?.destroy();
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

    // MonitorHttpClient opens its own transports per connection via its
    // `transportOpener`; destroy any unused `via` if one was passed.
    via?.destroy();

    try {
      // Asked once per pooled client, not once per connection through it.
      var supportsHalfClose = lease.value.knownStreamHalfClose ?? false;
      if (lease.value.knownStreamHalfClose == null) {
        try {
          final caps = await raceCancel(
            lease.value.capabilities(),
            cancel,
            onLateComplete: (_) {},
          );
          supportsHalfClose =
              caps.features.contains(MonitorFeature.streamHalfClose);
        } on DialCancelledException {
          rethrow;
        } catch (_) {
          // Older agent or capability read error: fall back to non-half-close.
        }
      }
      cancel.throwIfCancelled();
      final channel = await raceCancel(
        MonitorTunnelChannel.dial(
          client: lease.value,
          remoteHost: next.host,
          remotePort: next.port,
          halfClose: supportsHalfClose,
          timeout: context.timeout,
        ),
        cancel,
        onLateComplete: (ch) => unawaited(ch.close()),
      );
      return MonitorTunnelRouteTransport(
        channel,
        onDestroy: lease.release,
      );
    } catch (e, s) {
      lease.release();
      if (e is NodeDialFailure) rethrow;
      throw NodeDialFailure(
        nodeId: next.nodeId ?? node.id,
        failureClass: classifyDialFailure(e),
        error: e,
        stackTrace: s,
      );
    }
  }
}

/// Builds a [MonitorHttpClient] for [node], connecting through its `via`
/// chain when it has one, without authenticating yet.
MonitorHttpClient buildMonitorClientForNode(
  MonitorNode node, {
  required RouteDialContext context,
  HopTraceCallback? onHopTrace,
}) {
  final via = node.via;
  final hop = via == null ? null : context.nodesById[via];
  // A plaintext URL is encrypted only while it stays inside WireGuard. The
  // bridge proves the destination is one of the account's peers before it
  // dials and then dials that peer's IP through its netstack, so the link
  // cannot fall back to the host network. `allowInsecure` skips that on
  // purpose.
  final plaintextOverTailnet = hop is TailscaleNode &&
      !node.allowInsecure &&
      !isSecureRemoteEndpoint(node.url);
  return MonitorHttpClient(
    node,
    pwd: context.monitorCredentialOf(node)?.pwd,
    connectTimeout: context.timeout,
    transportEncrypted: plaintextOverTailnet,
    transportOpener: via == null
        ? null
        : (uri, timeout, cancel) async {
            // The chain reaches [node]'s own address, as [node]'s scheme says,
            // whatever [uri] names: a request for anywhere else would arrive
            // there instead.
            final target = DialTarget.forNode(node, context: context);
            bool secure(Uri u) => u.isScheme('https') || u.isScheme('wss');
            final port = uri.hasPort ? uri.port : (secure(uri) ? 443 : 80);
            if (uri.host != target.host ||
                port != target.port ||
                secure(uri) != secure(node.url)) {
              throw RouteConfigurationException(
                'Monitor ${node.id} is reached at ${node.url}, not $uri',
                nodeId: node.id,
              );
            }
            return openTransportChainForNode(
              node,
              context: context.withTimeout(timeout),
              cancel: cancel ?? DialCancel(),
              tailscalePeerOnly: plaintextOverTailnet,
              onHopTrace: onHopTrace,
            );
          },
  );
}

/// [run] on a one-shot client of the first of [endpoints] whose agent
/// answers `/health`: the next is tried only when one cannot be reached,
/// before anything is sent to sign in. For the surfaces that speak to an agent
/// straight from outside the app (watch, widgets), which use direct endpoints
/// only.
Future<T> withDirectMonitor<T>(
  List<DirectMonitorEndpoint> endpoints,
  Future<T> Function(MonitorHttpClient client) run,
) async {
  if (endpoints.isEmpty) {
    throw ArgumentError.value(endpoints, 'endpoints', 'no endpoint to reach');
  }
  for (var i = 0; ; i++) {
    final ep = endpoints[i];
    final client = MonitorHttpClient(
      ep.node,
      pwd: ep.pwd,
      deviceGeneration: ep.deviceGeneration,
    );
    try {
      try {
        await client.probeHealth();
      } on MonitorHttpErr catch (e) {
        if (e.type != MonitorHttpErrType.net || i == endpoints.length - 1) {
          rethrow;
        }
        Loggers.app.info('Monitor unreachable at ${ep.endpoint}, trying the next');
        continue;
      }
      return await run(client);
    } finally {
      client.dispose();
    }
  }
}

/// Whether [error] indicates a transport-layer failure before receiving an HTTP
/// response from a direct Monitor bastion (`node.via == null`).
bool _isDirectMonitorTransportError(Object error) => switch (error) {
  MonitorHttpErr(:final type) => type == MonitorHttpErrType.net,
  SocketException() ||
      TimeoutException() ||
      HandshakeException() ||
      TlsException() ||
      HttpException() => true,
  _ => false,
};

/// Opens and authenticates a [MonitorHttpClient] for [node].
Future<MonitorHttpClient> dialAuthenticatedMonitorNode(
  MonitorNode node, {
  required RouteDialContext context,
  required DialCancel cancel,
}) async {
  final client = buildMonitorClientForNode(node, context: context);
  final disposeCancel = cancel.listen(client.dispose);
  try {
    try {
      await client.probeHealth(cancel: cancel);
    } on DialCancelledException {
      rethrow;
    } catch (e, s) {
      if (cancel.isCancelled) throw const DialCancelledException();
      if (e is NodeDialFailure) rethrow;
      final failureClass = classifyDialFailure(e);
      final stage = node.via == null && _isDirectMonitorTransportError(e)
          ? DialStage.transport
          : DialStage.verify;
      throw NodeDialFailure(
        nodeId: node.id,
        failureClass: failureClass,
        error: e,
        stackTrace: s,
        credentialId: node.credentialId,
        excludeNode: true,
        stage: stage,
      );
    }
    cancel.throwIfCancelled();
    try {
      await client.authenticate();
    } on DialCancelledException {
      rethrow;
    } catch (e, s) {
      if (cancel.isCancelled) throw const DialCancelledException();
      if (e is NodeDialFailure) rethrow;
      final failureClass = classifyDialFailure(e);
      final stage = node.via == null && _isDirectMonitorTransportError(e)
          ? DialStage.transport
          : DialStage.auth;
      throw NodeDialFailure(
        nodeId: node.id,
        failureClass: failureClass,
        error: e,
        stackTrace: s,
        credentialId: node.credentialId,
        excludeNode: true,
        stage: stage,
      );
    }
    cancel.throwIfCancelled();
    return client;
  } catch (_) {
    client.dispose();
    rethrow;
  } finally {
    disposeCancel();
  }
}

