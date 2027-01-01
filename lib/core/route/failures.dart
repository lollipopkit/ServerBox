import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/ssh/disconnect.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/route_transport.dart'
    show ProxyDenialException;
import 'package:server_box/core/transport/transport_errors.dart';
import 'package:server_box/data/model/app/error.dart';

export 'package:server_box/core/transport/route_transport.dart'
    show ProxyDenialException;
export 'package:server_box/core/transport/transport_errors.dart'
    show
        DialFailureClass,
        DialStage,
        NodeDialFailure,
        RouteAttemptFailure,
        RouteConfigurationException,
        RouteDialException;

/// Classifies [error] according to #2107's typed failure table.
///
/// Set [fromProxy] to true when [error] originated from a `ProxyNode`
/// handshake (so `SSHErr(type: auth)` maps to [DialFailureClass.proxyDenial]).
DialFailureClass classifyDialFailure(
  Object error, {
  bool fromProxy = false,
}) {
  switch (error) {
    case NodeDialFailure(:final failureClass):
      return failureClass;
    case ProxyDenialException():
      return DialFailureClass.proxyDenial;
    case RouteConfigurationException() ||
        ServerChangedConcurrently() ||
        PrivateKeyChangedException():
      return DialFailureClass.configuration;
    case ProxyCommandApprovalRequiredException():
      return DialFailureClass.unapprovedCommand;
    case DialCancelledException() ||
        SshAuthCancelled() ||
        SshInteractionRequired() ||
        ProxyCommandRejectedException() ||
        SSHHostkeyRejected():
      return DialFailureClass.userDecision;
    case SSHHostkeyMismatch():
      return DialFailureClass.verificationMismatch;
    case SSHHostkeyError():
      return DialFailureClass.userDecision;
    case SSHAuthAbortError(:final reason):
      if (reason != null) {
        return classifyDialFailure(reason, fromProxy: fromProxy);
      }
      return DialFailureClass.authentication;
    case SSHAuthFailError() || SSHAuthError():
      return DialFailureClass.authentication;
    case SSHDisconnectError() when isSshAuthDisconnect(error):
      return DialFailureClass.authentication;
    case SSHSocketError(:final error):
      return classifyDialFailure(error, fromProxy: fromProxy);
    case SSHErr(:final type, :final cause):
      if (cause != null) {
        final inner = classifyDialFailure(cause, fromProxy: fromProxy);
        if (inner != DialFailureClass.unreachable) return inner;
      }
      if (type == SSHErrType.passwordChangeRequired) {
        return DialFailureClass.authentication;
      }
      if (type == SSHErrType.auth) {
        return fromProxy
            ? DialFailureClass.proxyDenial
            : DialFailureClass.authentication;
      }
      if (type == SSHErrType.agent || type == SSHErrType.noPrivateKey) {
        return DialFailureClass.configuration;
      }
      return DialFailureClass.unreachable;
    case MonitorHttpErr(:final type, :final cause):
      if ((type == MonitorHttpErrType.net ||
              type == MonitorHttpErrType.unknown) &&
          cause != null) {
        final inner = classifyDialFailure(cause, fromProxy: fromProxy);
        if (inner != DialFailureClass.unreachable) return inner;
      }
      return switch (type) {
        MonitorHttpErrType.certChanged =>
          DialFailureClass.verificationMismatch,
        MonitorHttpErrType.certUnconfirmed => DialFailureClass.firstContact,
        MonitorHttpErrType.cancelled => DialFailureClass.userDecision,
        MonitorHttpErrType.loginFailed ||
        MonitorHttpErrType.auth ||
        MonitorHttpErrType.reauth => DialFailureClass.authentication,
        MonitorHttpErrType.agentTooOld ||
        MonitorHttpErrType.clientTooOld => DialFailureClass.configuration,
        MonitorHttpErrType.net ||
        MonitorHttpErrType.targetUnreachable ||
        MonitorHttpErrType.relayForbidden ||
        MonitorHttpErrType.notGranted ||
        MonitorHttpErrType.forbidden ||
        MonitorHttpErrType.sudoRefused ||
        MonitorHttpErrType.notFound ||
        MonitorHttpErrType.badRequest ||
        MonitorHttpErrType.conflict ||
        MonitorHttpErrType.modified ||
        MonitorHttpErrType.invalidResponse ||
        MonitorHttpErrType.unknown => DialFailureClass.unreachable,
      };
    case TailscaleErr(:final type):
      // Invalid Tailcat/Tailscale arguments are configuration errors and must
      // not silently fall back to an alternate route; signed out / peer
      // offline / timeout / dialFailed / unavailable try the next candidate.
      if (type == TailscaleErrType.invalidArg) {
        return DialFailureClass.configuration;
      }
      return DialFailureClass.unreachable;
    case CloudflareAccessErr(:final type):
      return switch (type) {
        CloudflareAccessErrType.invalidHost ||
        CloudflareAccessErrType.invalidCredential ||
        CloudflareAccessErrType.noAccessApp ||
        CloudflareAccessErrType.metadataInvalid =>
          DialFailureClass.configuration,
        CloudflareAccessErrType.loginCancelled =>
          DialFailureClass.userDecision,
        CloudflareAccessErrType.denied => DialFailureClass.proxyDenial,
        CloudflareAccessErrType.loginRequired ||
        CloudflareAccessErrType.loginTimeout ||
        CloudflareAccessErrType.upgradeFailed ||
        CloudflareAccessErrType.transport ||
        CloudflareAccessErrType.notSaved ||
        CloudflareAccessErrType.closed => DialFailureClass.unreachable,
      };
    case SocketException() || TimeoutException() || HandshakeException() || HttpException():
      return DialFailureClass.unreachable;
    default:
      return DialFailureClass.unreachable;
  }
}
