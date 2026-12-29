import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/dial_cancel.dart';
import 'package:server_box/core/route/dial_context.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/route_transport.dart';
import 'package:server_box/core/ssh/agent.dart';
import 'package:server_box/core/ssh/algorithms.dart';
import 'package:server_box/core/ssh/auth.dart';
import 'package:server_box/core/ssh/client.dart' show GenSSHClientStatus;
import 'package:server_box/core/ssh/dial_hooks.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/core/ssh/identities.dart';
import 'package:server_box/core/ssh/key_unlock.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/utils/transport_failover.dart'
    show isSshAuthCancelled;
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/host_cert_authority.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

/// Verified (KEX + host key checked) SSH client awaiting [SSHClient.authenticate].
final class VerifiedSshHandle {
  const VerifiedSshHandle({
    required this.client,
    required this.transport,
    required this.deferredIdentity,
    this.alreadyAuthenticated = false,
    this.needsUnlock = false,
  });

  final SSHClient client;
  final RouteTransport transport;
  final bool deferredIdentity;
  final bool alreadyAuthenticated;

  /// Verified without a key that needs a passphrase (a race asks nothing
  /// before it has a winner): [client] holds no such key, so authenticating
  /// it is not what the user configured. The winner is unlocked and dialled
  /// again instead.
  final bool needsUnlock;
}

/// Whether host certificates are trusted on [node], and the other names a
/// certificate may vouch for it under: never when the last hop is a
/// [TailcatNode] (#2107 Other).
({bool allowHostCert, List<String> alsoKnownAs}) _hostCertScope(
  SshNode node,
  RouteDialContext context,
) {
  final lastHop = node.via == null ? null : context.nodesById[node.via!];
  final allowHostCert = lastHop is! TailcatNode;
  return (
    allowHostCert: allowHostCert,
    alsoKnownAs: allowHostCert
        ? context.hostCertAlsoKnownAs(node)
        : const <String>[],
  );
}

/// Performs TCP/transport KEX + host-key / host-certificate verification on
/// [node] over [transport], stopping before authentication (#2107 Strategy /
/// Race).
Future<VerifiedSshHandle> verifySshOverTransport(
  SshNode node, {
  required RouteTransport transport,
  required RouteDialContext context,
  required Set<String> siblingNodeIds,
  required DialCancel cancel,
  Future<void> Function()? beforeFirstContactPrompt,
  bool interactiveUnlock = true,
  Map<String, String>? preResolvedIdentityFiles,
}) async {
  final cred = context.sshCredentialOf(node);
  if (cred == null) {
    transport.destroy();
    throw RouteConfigurationException(
      'Missing SSH credential ${node.credentialId} for ${node.id}',
      nodeId: node.id,
    );
  }

  final nodeSpi = context.spiForNode(node);
  final (:allowHostCert, :alsoKnownAs) = _hostCertScope(node, context);

  // When debug dial hooks are active, delegate client creation directly to the
  // hook so baseline dial tests record the exact user, host keys, and
  // certificate principals without requiring a live sshd.
  if (SshDialHooks.current case final hooks?) {
    final sshSocket = RouteTransportSshSocket(
      transport,
      label: 'Route(${node.id})',
    );
    final nodeKeys = <String, String>{
      for (final e in context.knownHostFingerprints.entries)
        if (splitHostKeyStorageKey(e.key).$1 == node.id ||
            siblingNodeIds.contains(splitHostKeyStorageKey(e.key).$1))
          e.key: e.value,
    };
    final hookClient = await hooks.client(
      SshClientAttempt(
        server: nodeSpi,
        socket: sshSocket,
        user: cred.user,
        hostKeys: nodeKeys,
        certifiedAs: allowHostCert
            ? HostCertAuthority.principalsFor(
                host: node.host,
                alsoKnownAs: alsoKnownAs,
              )
            : null,
      ),
    );
    return VerifiedSshHandle(
      client: hookClient,
      transport: transport,
      deferredIdentity: false,
      alreadyAuthenticated: true,
    );
  }

  final built = await buildSshClientForNode(
    node,
    transport: transport,
    context: context,
    siblingNodeIds: siblingNodeIds,
    beforeFirstContactPrompt: beforeFirstContactPrompt,
    cancel: cancel,
    interactiveUnlock: interactiveUnlock,
    preResolvedIdentityFiles: preResolvedIdentityFiles,
  );
  final client = built.client;
  final deferredIdentity = built.deferredIdentity;
  final needsUnlock = built.needsUnlock;

  final disposeCancel = cancel.listen(() {
    client.close();
    transport.destroy();
  });

  try {
    await raceCancel(
      client.hostVerified,
      cancel,
      onLateComplete: (_) {
        client.close();
        transport.destroy();
      },
    );
    return VerifiedSshHandle(
      client: client,
      transport: transport,
      deferredIdentity: deferredIdentity,
      needsUnlock: needsUnlock,
    );
  } catch (e, s) {
    client.close();
    transport.destroy();
    if (e is NodeDialFailure) rethrow;
    throw NodeDialFailure(
      nodeId: node.id,
      failureClass: classifyDialFailure(e),
      error: e,
      stackTrace: s,
      credentialId: node.credentialId,
    );
  } finally {
    disposeCancel();
  }
}

/// Builds the [SSHClient] the route layer gives [node] over [transport]:
/// identities, agent, password and keyboard-interactive callbacks, algorithms
/// and host certificate trust, with authentication deferred. The handshake has
/// not run yet: [verifySshOverTransport] awaits it.
Future<({SSHClient client, bool deferredIdentity, bool needsUnlock})>
buildSshClientForNode(
  SshNode node, {
  required RouteTransport transport,
  required RouteDialContext context,
  required DialCancel cancel,
  Set<String> siblingNodeIds = const {},
  Future<void> Function()? beforeFirstContactPrompt,
  bool interactiveUnlock = true,
  Map<String, String>? preResolvedIdentityFiles,
}) async {
  final cred = context.sshCredentialOf(node);
  if (cred == null) {
    transport.destroy();
    throw RouteConfigurationException(
      'Missing SSH credential ${node.credentialId} for ${node.id}',
      nodeId: node.id,
    );
  }
  final nodeSpi = context.spiForNode(node);
  final hop = node.via == null ? null : context.nodesById[node.via!];
  final (:allowHostCert, :alsoKnownAs) = _hostCertScope(node, context);
  final verifier = NodeHostKeyVerifier(
    node: node,
    spi: nodeSpi,
    cache: context.knownHostFingerprints,
    siblingNodeIds: siblingNodeIds,
    persistCallback: context.onHostKeyAccepted ?? persistHostKeyFingerprint,
    returnMismatchDirectly: context.returnHostKeyMismatchDirectly,
    beforeFirstContactPrompt: beforeFirstContactPrompt,
    cancel: cancel,
    promptQueue: context.promptQueue,
    prompt: (info) {
      // Unattended dials never ask, a custom prompt included.
      if (context.unattended case final gate?) {
        gate.decline();
        return Future.value(false);
      }
      return (context.onHostKeyPrompt ?? showHostKeyPrompt)(info);
    },
  );

  final hostCertificateTrust = allowHostCert && context.hostCertAuthorities.isNotEmpty
      ? HostCertAuthority.trustFor(
          context.hostCertAuthorities,
          host: node.host,
          port: node.port,
          alsoKnownAs: alsoKnownAs,
        )
      : null;

  if (cancel.isCancelled) {
    transport.destroy();
    throw const DialCancelledException();
  }

  final onKb = context.onKeyboardInteractive;
  final keyRefs = cred.keyRefsAt(node.id);
  final SSHAgentClient? agent;
  try {
    agent = await openSshAgent(
      node,
      cred,
      via: hop,
      hasOtherAuth:
          (cred.pwd?.isNotEmpty == true) ||
          keyRefs.isNotEmpty ||
          onKb != null,
      originalHost: node.tokenOriginalHost(nodeSpi.name),
    );
  } catch (_) {
    transport.destroy();
    rethrow;
  }
  if (cancel.isCancelled) {
    try {
      await agent?.close();
    } catch (_) {
    } finally {
      transport.destroy();
    }
    throw const DialCancelledException();
  }

  // Prepare auth material (keys) ahead of client construction (user cancelling passphrase unlock stops immediately;
  // unattended locked key sets `deferredIdentity` so agent/pwd may still work;
  // interactive passphrase prompts go through `context.promptQueue`).
  final openedKeys = <String>[];
  var deferredIdentity = false;
  var needsUnlock = false;
  // Not unlocking interactively: a key that needs a passphrase is skipped
  // without asking, and the handle says so.
  final unlockGate =
      context.unattended ?? (interactiveUnlock ? null : NonInteractiveSsh());
  Object? lastKeyErr;
  Future<void> openKey(String cacheKey, String raw) async {
    cancel.throwIfCancelled();
    final label = privateKeyDisplayName(cacheKey);
    final needsPrompt =
        PrivateKeyUnlock.isLocked(raw) &&
        !PrivateKeyUnlock.isOpen(cacheKey, pem: raw);
    Future<String> unlock() => PrivateKeyUnlock.open(
      raw,
      cacheKey: cacheKey,
      keyName: label,
      unattended: unlockGate,
      cancel: cancel,
    );
    try {
      final pem = needsPrompt && unlockGate == null
          ? await context.promptQueue.add(unlock, cancel: cancel)
          : await unlock();
      openedKeys.add(pem);
    } on SshInteractionRequired {
      if (context.unattended != null) {
        deferredIdentity = true;
      } else {
        needsUnlock = true;
      }
    } on DialCancelledException {
      rethrow;
    } on PrivateKeyChangedException {
      rethrow;
    } catch (e, s) {
      if (isSshAuthCancelled(e)) rethrow;
      lastKeyErr ??= e;
      Loggers.app.warning(
        'SSH key $label unavailable for ${nodeSpi.name}; trying remaining auth',
        e,
        s,
      );
    }
  }

  try {
    if (keyRefs.isNotEmpty) {
      context.onStatus?.call(GenSSHClientStatus.key);
      if (context.privateKeysByKeyId case final preloaded?) {
        for (final ref in keyRefs) {
          cancel.throwIfCancelled();
          final pem = preloaded[ref];
          if (pem != null && pem.isNotEmpty) {
            await openKey(ref, pem);
          }
        }
      } else if (context.storedPrivateKeysByKeyId case final captured?
          when cred.keyIds.isNotEmpty) {
        for (final ref in keyRefs) {
          cancel.throwIfCancelled();
          final pem = captured[ref];
          if (pem != null && pem.isNotEmpty) {
            await openKey(ref, pem);
          }
        }
      } else if (preResolvedIdentityFiles != null &&
          cred.keyIds.isEmpty &&
          keyRefs.any((ref) => preResolvedIdentityFiles[ref]?.isNotEmpty == true)) {
        for (final ref in keyRefs) {
          cancel.throwIfCancelled();
          final pem = preResolvedIdentityFiles[ref];
          if (pem != null && pem.isNotEmpty) {
            await openKey(ref, pem);
          }
        }
      } else {
        try {
          final resolved = await resolvePrivateKeysAsync(
            node,
            cred,
            via: hop,
            originalHost: node.tokenOriginalHost(nodeSpi.name),
          );
          cancel.throwIfCancelled();
          for (final MapEntry(key: ref, :value) in resolved.entries) {
            if (value.isNotEmpty) await openKey(ref, value);
          }
        } catch (e, s) {
          if (e is DialCancelledException ||
              e is PrivateKeyChangedException ||
              isSshAuthCancelled(e)) {
            rethrow;
          }
          lastKeyErr ??= e;
          if (cred.pwd?.isNotEmpty != true && agent == null && onKb == null) {
            rethrow;
          }
          Loggers.app.warning(
            'SSH key unavailable for ${nodeSpi.name}; falling back to other auth',
            e,
            s,
          );
        }
      }
      if (openedKeys.isEmpty &&
          !deferredIdentity &&
          !needsUnlock &&
          cred.pwd?.isNotEmpty != true &&
          agent == null &&
          onKb == null) {
        if (lastKeyErr case final err?) {
          throw err;
        }
        throw SSHErr(
          type: SSHErrType.noPrivateKey,
          message: l10n.privateKeyNotFoundFmt(
            privateKeyDisplayName(keyRefs.first),
          ),
        );
      }
    } else if (cred.pwd?.isNotEmpty == true) {
      context.onStatus?.call(GenSSHClientStatus.pwd);
    }
    cancel.throwIfCancelled();
  } catch (_) {
    await agent?.close();
    transport.destroy();
    rethrow;
  }

  List<SSHKeyPair> identities = const <SSHKeyPair>[];
  if (openedKeys.isNotEmpty) {
    try {
      identities = await identitiesOf(openedKeys);
      cancel.throwIfCancelled();
    } catch (e, s) {
      if (e is DialCancelledException) {
        await agent?.close();
        transport.destroy();
        rethrow;
      }
      if (cred.pwd?.isNotEmpty == true ||
          agent != null ||
          onKb != null ||
          deferredIdentity) {
        Loggers.app.warning(
          'SSH key for ${nodeSpi.name} does not parse; continuing with other auth',
          e,
          s,
        );
      } else {
        await agent?.close();
        transport.destroy();
        throw SSHErr(
          type: SSHErrType.noPrivateKey,
          message: l10n.privateKeyFileUnreadable(
            privateKeyDisplayName(keyRefs.first),
            '$e',
          ),
          cause: e,
        );
      }
    }
  }

  final forwardAgent = cred.forwardAgent
      ? sshAgentConnector(
          node,
          cred,
          via: hop,
          originalHost: node.tokenOriginalHost(nodeSpi.name),
        )
      : null;

  final algorithms = SshAlgorithms.of(
    node,
    preferCertificates: hostCertificateTrust != null,
    pinnedKeyTypes: verifier.pinnedKeyTypes,
  );

  final sshSocket = RouteTransportSshSocket(
    transport,
    label: 'Route(${node.id})',
  );

  // The stored password is not sent again once refused ([StoredPasswordFill]).
  final pwd = (cred.pwd?.isEmpty ?? true) ? null : cred.pwd;
  final storedPassword = StoredPasswordFill(pwd);

  final client = SSHClient(
    sshSocket,
    username: cred.user,
    identities: identities.isEmpty ? null : identities,
    identityAgent: agent,
    forwardAgent: forwardAgent,
    algorithms: algorithms,
    hostCertificateTrust: hostCertificateTrust,
    onCheckHostKey: verifier.check,
    onPasswordRequest: pwd == null ? null : storedPassword.takePassword,
    onUserInfoRequest: onKb == null
        ? null
        : (request) async {
            final filled = storedPassword.take(request);
            // Nobody to ask for another: a sign-in that failed, which counts as
            // one and leaves the other routes to be tried.
            if (storedPassword.refused &&
                context.unattended != null &&
                KeyboardInteractiveAuth.asksPassword(request)) {
              return null;
            }
            try {
              return await context.promptQueue.add(
                // Bind keyboard-interactive password pre-fill strictly to this
                // node's credential rather than the server's primary route.
                () async => await KeyboardInteractiveAuth.withPasswordOverride(
                  filled,
                  () => onKb(
                    nodeSpi.copyWith(routes: [ServerRoute(nodeId: node.id)]),
                    request,
                    cancel,
                  ),
                ),
                cancel: cancel,
              );
            } on DialCancelledException {
              return null;
            }
          },
    deferAuthentication: true,
    handshakeTimeout: context.timeout,
    authTimeout: context.timeout,
  );
  if (agent != null) {
    unawaited(client.authenticated.catchError((_) {}).whenComplete(agent.close));
  }

  return (
    client: client,
    deferredIdentity: deferredIdentity,
    needsUnlock: needsUnlock,
  );
}

