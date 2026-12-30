import 'dart:async';

import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/cloudflare/manager.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/dial_context.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/ssh/dial_hooks.dart';
import 'package:server_box/core/ssh/proxy_command_socket.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/ssh/route_transport_socket.dart';
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/route_transport.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/node.dart';

/// Opens a `TailscaleNode` hop on this device via userspace tsnet (#2053).
final class TailscaleNodeDialer implements NodeDialer {
  const TailscaleNodeDialer();

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) async {
    if (node is! TailscaleNode) {
      throw RouteConfigurationException(
        'Expected TailscaleNode, got ${node.kind.name}',
        nodeId: node.id,
      );
    }
    cancel.throwIfCancelled();
    final account = context.tailscaleAccountsById[node.accountId];
    if (account == null) {
      throw RouteConfigurationException(
        'Tailscale account not found: ${node.accountId}',
        nodeId: node.id,
      );
    }

    final host = ProxyNode.stripBrackets(next.host);
    if (SshDialHooks.current case final hooks?) {
      final server = next.hookServer ?? context.spi;
      try {
        final sock = await hooks.open(
          SshDialAttempt(
            via: SshDialVia.tailscale,
            server: server,
            host: host,
            port: next.port,
            through: account.id,
            tailnetPeerOnly: next.tailscalePeerOnly,
          ),
        );
        if (cancel.isCancelled) {
          sock.destroy();
          throw const DialCancelledException();
        }
        return SshSocketRouteTransport(sock);
      } on TailscaleErr catch (e, s) {
        final isLocalHopError =
            e.isAuthDenial || e.type == TailscaleErrType.unavailable;
        throw NodeDialFailure(
          nodeId: isLocalHopError ? node.id : (next.nodeId ?? node.id),
          failureClass: classifyDialFailure(e),
          error: SSHErr(
            type: e.isAuthDenial ? SSHErrType.auth : SSHErrType.connect,
            message: e.message,
            cause: e,
            retryable: e.isRetryable,
          ),
          stackTrace: s,
          excludeNode: e.isAuthDenial,
        );
      }
    }

    final dialTimeout = context.timeout < const Duration(seconds: 15)
        ? const Duration(seconds: 15)
        : context.timeout;
    try {
      final sockFuture = TailscaleManager.shared.connectSsh(
        account,
        host,
        next.port,
        timeout: dialTimeout,
        peerOnly: next.tailscalePeerOnly,
        stateRoot: context.tailscaleStateRoot,
      );
      final sock = await raceCancel(
        sockFuture,
        cancel,
        onLateComplete: (s) => s.destroy(),
      );
      return SshSocketRouteTransport(sock);
    } on TailscaleErr catch (e, s) {
      // The bridge refuses plaintext that is not a peer of this account:
      // configuration, not a network failure, so no other route can help.
      if (e.type == TailscaleErrType.notPeer) {
        throw RouteConfigurationException(
          l10n.monitorPlaintextNotPeer(host, account.name),
          nodeId: next.nodeId ?? node.id,
        );
      }
      final isLocalHopError =
          e.isAuthDenial || e.type == TailscaleErrType.unavailable;
      throw NodeDialFailure(
        nodeId: isLocalHopError ? node.id : (next.nodeId ?? node.id),
        failureClass: classifyDialFailure(e),
        error: SSHErr(
          type: e.isAuthDenial ? SSHErrType.auth : SSHErrType.connect,
          message: e.message,
          cause: e,
          retryable: e.isRetryable,
        ),
        stackTrace: s,
        excludeNode: e.isAuthDenial,
      );
    }
  }
}

/// Opens a `TailcatNode` hop on this device via libtailcat (#2052).
final class TailcatNodeDialer implements NodeDialer {
  const TailcatNodeDialer();

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) async {
    if (node is! TailcatNode) {
      throw RouteConfigurationException(
        'Expected TailcatNode, got ${node.kind.name}',
        nodeId: node.id,
      );
    }
    cancel.throwIfCancelled();

    if (SshDialHooks.current case final hooks?) {
      final server = next.hookServer ?? context.spi;
      try {
        final sock = await hooks.open(
          SshDialAttempt(
            via: SshDialVia.tailcat,
            server: server,
            host: node.address,
            port: next.port,
            through: node.derpMapUrl,
          ),
        );
        if (cancel.isCancelled) {
          sock.destroy();
          throw const DialCancelledException();
        }
        return SshSocketRouteTransport(sock);
      } on TailscaleErr catch (e, s) {
        throw NodeDialFailure(
          nodeId: node.id,
          failureClass: classifyDialFailure(e),
          error: SSHErr(
            type: e.isAuthDenial ? SSHErrType.auth : SSHErrType.connect,
            message: e.message,
            cause: e,
            retryable: e.isRetryable || e.type == TailscaleErrType.unavailable,
          ),
          stackTrace: s,
        );
      }
    }

    final dialTimeout = context.timeout < const Duration(seconds: 15)
        ? const Duration(seconds: 15)
        : context.timeout;
    try {
      final sockFuture = TailscaleManager.shared.connectTailcatSsh(
        node.address,
        next.port,
        derpMapUrl: node.derpMapUrl,
        timeout: dialTimeout,
      );
      final sock = await raceCancel(
        sockFuture,
        cancel,
        onLateComplete: (s) => s.destroy(),
      );
      return SshSocketRouteTransport(sock);
    } on TailscaleErr catch (e, s) {
      throw NodeDialFailure(
        nodeId: node.id,
        failureClass: classifyDialFailure(e),
        error: SSHErr(
          type: e.isAuthDenial ? SSHErrType.auth : SSHErrType.connect,
          message: e.message,
          cause: e,
          retryable: e.isRetryable || e.type == TailscaleErrType.unavailable,
        ),
        stackTrace: s,
      );
    }
  }
}

/// Opens a `CommandNode` (ProxyCommand) hop on this device (#2107 Other).
final class CommandNodeDialer implements NodeDialer {
  const CommandNodeDialer();

  /// Expands ProxyCommand tokens per #2107 Other:
  /// `%h`, `%p`, `%r`, `%n`, `%j` (always empty), `%%`.
  static String expandCommand(
    CommandNode node, {
    required DialTarget next,
    required RouteDialContext context,
  }) => ProxyCommandSocket.resolveCommand(
    command: node.command,
    host: next.host,
    port: next.port,
    user: next.user ?? 'root',
    originalHost: next.originalHost ?? context.spi.name,
    jump: '',
  );

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) async {
    if (node is! CommandNode) {
      throw RouteConfigurationException(
        'Expected CommandNode, got ${node.kind.name}',
        nodeId: node.id,
      );
    }
    cancel.throwIfCancelled();

    if (!ProxyCommandTrust.isApproved(
      node.id,
      node.command,
      snapshot: context.approvedProxyCommands,
    )) {
      if (!context.allowsInteractiveProxyCommandPrompt) {
        // Without `unattended.decline()`: another route may yet connect, or
        // fail for a reason of its own.
        throw ProxyCommandApprovalRequiredException(
          node.id,
          ProxyCommandTrust.digestOf(node.command),
        );
      }
      final resolved = expandCommand(node, next: next, context: context);
      final endpoint = next.host.contains(':')
          ? '[${next.host}]:${next.port}'
          : '${next.host}:${next.port}';
      final accepted = await context.promptQueue.add(() async {
        if (ProxyCommandTrust.isApproved(
          node.id,
          node.command,
          snapshot: context.approvedProxyCommands,
        )) {
          return true;
        }
        cancel.throwIfCancelled();
        final info = ProxyCommandPromptInfo(
          spi: context.spi,
          node: node,
          command: node.command,
          resolvedCommand: resolved,
          endpoint: next.user == null ? endpoint : '${next.user}@$endpoint',
          cancel: cancel,
        );
        final ok = await (context.onProxyCommandPrompt ??
            ProxyCommandTrust.showPrompt)(info);
        cancel.throwIfCancelled();
        if (ok) {
          context.approvedProxyCommands[node.id] = ProxyCommandTrust.digestOf(
            node.command,
          );
          if (context.onProxyCommandApproved case final persist?) {
            await persist(node);
          } else {
            await ProxyCommandTrust.approve(node.id, node.command);
          }
        }
        return ok;
      }, cancel: cancel);
      cancel.throwIfCancelled();
      if (!accepted) {
        throw const ProxyCommandRejectedException();
      }
    }

    if (SshDialHooks.current case final hooks?) {
      final server = next.hookServer ?? context.spi;
      final sock = await hooks.open(
        SshDialAttempt(
          via: SshDialVia.command,
          server: server,
          host: next.host,
          port: next.port,
          through: node.command,
        ),
      );
      if (cancel.isCancelled) {
        sock.destroy();
        throw const DialCancelledException();
      }
      return SshSocketRouteTransport(sock);
    }

    final sockFuture = ProxyCommandSocket.connect(
      command: node.command,
      host: next.host,
      port: next.port,
      user: next.user ?? 'root',
      originalHost: next.originalHost ?? context.spi.name,
      jump: '',
      timeout: context.timeout,
    );
    final sock = await raceCancel(
      sockFuture,
      cancel,
      onLateComplete: (s) => s.destroy(),
    );
    return SshSocketRouteTransport(sock);
  }
}

/// Opens a `CloudflareNode` hop on this device via native `sbm_cloudflare` (#2130).
///
/// Interactive dials (`context.unattended == null`) prompt via browser sign-in
/// when Access requires authentication and cache the resulting token locally on
/// this device; unattended/background dials never open a browser.
final class CloudflareNodeDialer implements NodeDialer {
  const CloudflareNodeDialer();

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) async {
    if (node is! CloudflareNode) {
      throw RouteConfigurationException(
        'Expected CloudflareNode, got ${node.kind.name}',
        nodeId: node.id,
      );
    }
    cancel.throwIfCancelled();
    final targetHost = node.effectiveHostname(next.host);
    if (targetHost.isEmpty) {
      throw RouteConfigurationException(
        'Empty Cloudflare Tunnel hostname',
        nodeId: node.id,
      );
    }
    final cred = context.cloudflareCredentialOf(node);
    if (node.credentialId != null &&
        (cred == null ||
            cred.clientId.trim().isEmpty ||
            cred.clientSecret.trim().isEmpty)) {
      throw RouteConfigurationException(
        'Missing or empty Cloudflare credential ${node.credentialId} for hop ${node.id}',
        nodeId: node.id,
      );
    }

    try {
      if (SshDialHooks.current case final hooks?) {
        final server = next.hookServer ?? context.spi;
        final sock = await hooks.open(
          SshDialAttempt(
            via: SshDialVia.cloudflare,
            server: server,
            host: targetHost,
            port: next.port,
            through: cred?.clientId,
          ),
        );
        if (cancel.isCancelled) {
          sock.destroy();
          throw const DialCancelledException();
        }
        return SshSocketRouteTransport(sock);
      }

      final dialTimeout = context.timeout < const Duration(seconds: 15)
          ? const Duration(seconds: 15)
          : context.timeout;
      return await CloudflareAccessManager.shared.connect(
        host: targetHost,
        serviceTokenId: cred?.clientId,
        serviceTokenSecret: cred?.clientSecret,
        timeout: dialTimeout,
        cancel: cancel,
        interactive: context.allowsInteractiveBrowserAuth,
        snapshotTokens: context.cloudflareTokens,
        promptQueue: context.promptQueue,
      );
    } on CloudflareAccessErr catch (e, s) {
      if (node.credentialId == null &&
          e.type == CloudflareAccessErrType.loginRequired &&
          !context.allowsInteractiveBrowserAuth) {
        context.unattended?.decline();
      }
      throw _wrapFailure(
        node,
        e,
        s,
        signInDeferred: context.browserSignInDeferred,
      );
    }
  }

  static NodeDialFailure _wrapFailure(
    CloudflareNode node,
    CloudflareAccessErr e,
    StackTrace s, {
    bool signInDeferred = false,
  }) {
    // Keep service-token redirect classification identical across both
    // production `CloudflareAccessManager` and `SshDialHooks` test paths.
    final effectiveErr =
        node.credentialId != null &&
            e.type == CloudflareAccessErrType.loginRequired
        ? CloudflareAccessErr(
            type: CloudflareAccessErrType.denied,
            detail: e.detail.isNotEmpty
                ? e.detail
                : 'Access redirected service-token request to login',
            host: e.host,
            cause: e,
          )
        : e;
    final hasFixedHostname = node.hostname?.trim().isNotEmpty ?? false;
    return NodeDialFailure(
      nodeId: node.id,
      failureClass: classifyDialFailure(effectiveErr),
      error: SSHErr(
        type: effectiveErr.isAuthDenial ? SSHErrType.auth : SSHErrType.connect,
        message: effectiveErr.messageWithDetail,
        cause: effectiveErr,
        retryable: effectiveErr.isRetryable,
      ),
      stackTrace: s,
      // Only exclude the CloudflareNode itself when it fixes the Access
      // hostname; hostless shared nodes dial a different hostname per route,
      // and bastion hops above them re-attribute exclusion to the hop itself.
      excludeNode:
          hasFixedHostname &&
          (effectiveErr.isAuthDenial ||
              (effectiveErr.type == CloudflareAccessErrType.loginRequired &&
                  !signInDeferred)),
    );
  }
}

