part of 'node_dialers.dart';

/// Opens a `direct-tcpip` channel through an `SshNode` hop (using an external
/// ControlMaster when `node.via == null && node.controlPath != null`, or a
/// pooled authenticated `SSHClient` lease from [RouteDialContext.sshHopPool]).
final class SshHopDialer implements NodeDialer {
  const SshHopDialer();

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) async {
    if (node is! SshNode) {
      throw RouteConfigurationException(
        'Expected SshNode, got ${node.kind.name}',
        nodeId: node.id,
      );
    }
    cancel.throwIfCancelled();
    final cred = context.sshCredentialOf(node);
    if (cred == null) {
      throw RouteConfigurationException(
        'Missing SSH credential ${node.credentialId} for hop ${node.id}',
        nodeId: node.id,
      );
    }

    final baseDigest = routeConfigDigest(
      routeChainPayload(
        node,
        nodesById: context.nodesById,
        credentialsById: context.credentialsById,
        tailscaleAccountsById: context.tailscaleAccountsById,
        privateKeyOf: context.storedKeyMaterial,
      ),
    );
    final revision = context.sshHopPool.captureRevision(node.id, baseDigest);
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

    bool clientAlive(SSHClient c) => !c.isClosed;

    // ControlMaster is permitted only on an SshNode with no `via` hop (#2107).
    // Skip probing ControlMaster when we already hold a live pooled SSH
    // connection to this hop.
    if (node.via == null &&
        node.controlPath != null &&
        controlMasterSupported &&
        !context.sshHopPool.hasLive(key, isAlive: clientAlive)) {
      try {
        final masterSock = await raceCancel(
          openThroughMasterNode(
            node,
            user: cred.user,
            originalHost: node.tokenOriginalHost(context.spiForNode(node).name),
            host: next.host,
            port: next.port,
            timeout: context.timeout,
            hookServer: context.spiForNode(node),
          ),
          cancel,
          onLateComplete: (s) => s?.destroy(),
        );
        if (masterSock != null) {
          // ControlMaster bypassed the upstream `via` (which was null anyway).
          return SshSocketRouteTransport(masterSock);
        }
      } catch (e, s) {
        if (e is NodeDialFailure) rethrow;
        // Master is alive but could not forward to `next`: attribute to `next`
        // so other targets through this master can still be tried.
        throw NodeDialFailure(
          nodeId: next.nodeId ?? node.id,
          failureClass: classifyDialFailure(e),
          error: e,
          stackTrace: s,
        );
      }
    }

    final HopLease<SSHClient> lease;
    var dialTookVia = false;
    try {
      lease = await context.sshHopPool.acquire(
        key,
        dial: (flightCancel) {
          dialTookVia = true;
          return dialAuthenticatedSshNode(
            node,
            context: context,
            via: via,
            cancel: flightCancel,
            preResolvedIdentityFiles: identityFiles,
          );
        },
        isAlive: clientAlive,
        close: (c) => c.close(),
        cancel: cancel,
        revision: revision,
      );
    } catch (e, s) {
      if (!dialTookVia) via?.destroy();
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

    // If a cached hop was reused, any freshly opened `via` passed in is unused.
    if (!dialTookVia) via?.destroy();
    try {
      final forwardFuture = lease.value
          .forwardLocal(next.host, next.port)
          .timeoutDisposing(
            context.timeout,
            dispose: (stale) => stale.destroy(),
            onTimeout: () => throw TimeoutException(
              'Opening a channel through ${node.id}',
              context.timeout,
            ),
          );
      final channel = await raceCancel(
        forwardFuture,
        cancel,
        onLateComplete: (ch) => ch.destroy(),
      );
      return SshSocketRouteTransport(
        channel,
        onDestroy: lease.release,
      );
    } catch (e, s) {
      lease.release();
      if (e is NodeDialFailure) rethrow;
      // The jump hop itself is alive; forwarding to `next` failed. Attribute to
      // `next.nodeId` without excluding the jump hop.
      throw NodeDialFailure(
        nodeId: next.nodeId ?? node.id,
        failureClass: classifyDialFailure(e),
        error: e,
        stackTrace: s,
      );
    }
  }
}

/// Opens an authenticated [SSHClient] to [node] (recursively traversing any
/// `node.via` chain when [via] is not already supplied).
Future<SSHClient> dialAuthenticatedSshNode(
  SshNode node, {
  required RouteDialContext context,
  RouteTransport? via,
  required DialCancel cancel,
  Map<String, String>? preResolvedIdentityFiles,
}) async {
  final transport =
      via ??
      await openTransportChainForNode(
        node,
        context: context,
        cancel: cancel,
      );
  final VerifiedSshHandle verified;
  try {
    verified = await verifySshOverTransport(
      node,
      transport: transport,
      context: context,
      siblingNodeIds: const {},
      cancel: cancel,
      preResolvedIdentityFiles: preResolvedIdentityFiles,
    );
  } on DialCancelledException {
    rethrow;
  } catch (e, s) {
    if (cancel.isCancelled ||
        (e is NodeDialFailure && e.error is DialCancelledException)) {
      throw const DialCancelledException();
    }
    if (e is NodeDialFailure) {
      throw e.stage != null ? e : e.copyWith(stage: DialStage.verify);
    }
    throw NodeDialFailure(
      nodeId: node.id,
      failureClass: classifyDialFailure(e),
      error: e,
      stackTrace: s,
      credentialId: node.credentialId,
      excludeNode: true,
      stage: DialStage.verify,
    );
  }
  try {
    if (!verified.alreadyAuthenticated) {
      verified.client.authenticate();
    }
    await raceCancel(
      verified.client.authenticated,
      cancel,
      onLateComplete: (_) => verified.client.close(),
    );
    context.unattended?.settle();
    return verified.client;
  } on DialCancelledException {
    verified.client.close();
    rethrow;
  } catch (e, s) {
    verified.client.close();
    if (verified.deferredIdentity &&
        classifyDialFailure(e) == DialFailureClass.authentication) {
      throw NodeDialFailure(
        nodeId: node.id,
        failureClass: DialFailureClass.userDecision,
        error: SshInteractionRequired(),
        stackTrace: s,
        credentialId: node.credentialId,
        excludeNode: true,
        stage: DialStage.auth,
      );
    }
    if (e is NodeDialFailure) {
      throw e.stage != null ? e : e.copyWith(stage: DialStage.auth);
    }
    throw NodeDialFailure(
      nodeId: node.id,
      failureClass: classifyDialFailure(e),
      error: e,
      stackTrace: s,
      credentialId: node.credentialId,
      excludeNode: true,
      stage: DialStage.auth,
    );
  }
}

