import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:dio/dio.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/ssh/disconnect.dart';
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/connection_stat.dart';

/// Classifies a failed connection attempt into a [ConnectionResult].
///
/// Known exception types are classified directly before any text fallback so
/// hostnames or error details containing words like "auth" cannot misclassify
/// transport errors.
ConnectionResult classifyConnectionError(Object e) {
  switch (e) {
    case TimeoutException() || SSHKeepAliveError():
      return ConnectionResult.timeout;
    case RouteDialException(:final failures, :final primaryError):
      return failures.isEmpty
          ? ConnectionResult.unknownError
          : classifyConnectionError(primaryError);
    case NodeDialFailure(:final failureClass, :final error):
      final inner = classifyConnectionError(error);
      if (inner != ConnectionResult.unknownError) return inner;
      return switch (failureClass) {
        DialFailureClass.unreachable => ConnectionResult.networkError,
        DialFailureClass.authentication ||
        DialFailureClass.proxyDenial ||
        DialFailureClass.verificationMismatch ||
        DialFailureClass.firstContact => ConnectionResult.authFailed,
        DialFailureClass.configuration ||
        DialFailureClass.userDecision ||
        DialFailureClass.unapprovedCommand => ConnectionResult.unknownError,
      };
    case ProxyDenialException():
      return ConnectionResult.authFailed;
    case RouteConfigurationException():
      return ConnectionResult.unknownError;
    case TailscaleErr(:final type):
      return switch (type) {
        TailscaleErrType.timeout => ConnectionResult.timeout,
        TailscaleErrType.authRequired ||
        TailscaleErrType.authFailed => ConnectionResult.authFailed,
        TailscaleErrType.dialFailed ||
        TailscaleErrType.eof ||
        TailscaleErrType.io => ConnectionResult.networkError,
        TailscaleErrType.invalidHandle ||
        TailscaleErrType.invalidArg ||
        TailscaleErrType.alreadyStarted ||
        TailscaleErrType.notStarted ||
        TailscaleErrType.internal ||
        TailscaleErrType.accountNotFound ||
        TailscaleErrType.unavailable ||
        TailscaleErrType.notPeer => ConnectionResult.unknownError,
        TailscaleErrType.leftTailnet => ConnectionResult.networkError,
      };
    case CloudflareAccessErr(:final type):
      return switch (type) {
        CloudflareAccessErrType.loginTimeout => ConnectionResult.timeout,
        CloudflareAccessErrType.loginRequired ||
        CloudflareAccessErrType.denied ||
        CloudflareAccessErrType.loginCancelled ||
        CloudflareAccessErrType.invalidCredential =>
          ConnectionResult.authFailed,
        CloudflareAccessErrType.upgradeFailed ||
        CloudflareAccessErrType.transport ||
        CloudflareAccessErrType.closed => ConnectionResult.networkError,
        CloudflareAccessErrType.metadataInvalid ||
        CloudflareAccessErrType.noAccessApp ||
        CloudflareAccessErrType.invalidHost ||
        CloudflareAccessErrType.notSaved => ConnectionResult.unknownError,
      };
    case ServerTcpErr(:final type, :final cause):
      return switch (type) {
        ServerTcpErrType.relayNotGranted => ConnectionResult.authFailed,
        ServerTcpErrType.notOffered ||
        ServerTcpErrType.localUnsupported => ConnectionResult.unknownError,
        ServerTcpErrType.dial => switch (cause != null
            ? classifyConnectionError(cause)
            : ConnectionResult.networkError) {
          ConnectionResult.unknownError => ConnectionResult.networkError,
          final classified => classified,
        },
      };
    case SSHAuthAbortError(:final message, :final reason):
      if (reason != null) return classifyConnectionError(reason);
      return isTimeoutMessage(message)
          ? ConnectionResult.timeout
          : ConnectionResult.authFailed;
    case SSHAuthError() || SSHHostkeyError():
      return ConnectionResult.authFailed;
    case SSHErr(:final type, :final cause):
      return switch (type) {
        SSHErrType.auth ||
        SSHErrType.interactiveAuth ||
        SSHErrType.passwordChangeRequired ||
        SSHErrType.noPrivateKey => ConnectionResult.authFailed,
        SSHErrType.connect => switch (cause != null
            ? classifyConnectionError(cause)
            : ConnectionResult.networkError) {
          ConnectionResult.unknownError => ConnectionResult.networkError,
          final classified => classified,
        },
        SSHErrType.agent ||
        SSHErrType.segments ||
        SSHErrType.writeScript ||
        SSHErrType.getStatus ||
        SSHErrType.unknown =>
          cause != null
              ? classifyConnectionError(cause)
              : ConnectionResult.unknownError,
      };
    case MonitorHttpErr(:final type, :final cause):
      return switch (type) {
        MonitorHttpErrType.auth ||
        MonitorHttpErrType.loginFailed ||
        MonitorHttpErrType.forbidden ||
        MonitorHttpErrType.reauth ||
        MonitorHttpErrType.notGranted ||
        MonitorHttpErrType.relayForbidden ||
        MonitorHttpErrType.sudoRefused ||
        MonitorHttpErrType.certUnconfirmed ||
        MonitorHttpErrType.certChanged => ConnectionResult.authFailed,
        MonitorHttpErrType.net => switch (cause != null
            ? classifyConnectionError(cause)
            : ConnectionResult.networkError) {
          ConnectionResult.unknownError => ConnectionResult.networkError,
          final classified => classified,
        },
        MonitorHttpErrType.targetUnreachable => ConnectionResult.networkError,
        MonitorHttpErrType.unknown =>
          cause != null
              ? classifyConnectionError(cause)
              : ConnectionResult.unknownError,
        MonitorHttpErrType.cancelled ||
        MonitorHttpErrType.invalidResponse ||
        MonitorHttpErrType.conflict ||
        MonitorHttpErrType.modified ||
        MonitorHttpErrType.notFound ||
        MonitorHttpErrType.badRequest ||
        MonitorHttpErrType.agentTooOld ||
        MonitorHttpErrType.clientTooOld => ConnectionResult.unknownError,
      };
    case DioException(:final type, :final response, :final error):
      return switch (type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => ConnectionResult.timeout,
        DioExceptionType.connectionError => ConnectionResult.networkError,
        DioExceptionType.badResponse => switch (response?.statusCode) {
          401 || 403 => ConnectionResult.authFailed,
          408 || 504 => ConnectionResult.timeout,
          _ => ConnectionResult.unknownError,
        },
        DioExceptionType.unknown when error != null => classifyConnectionError(
          error,
        ),
        _ => ConnectionResult.unknownError,
      };
    case MoshException(:final type):
      return switch (type) {
        MoshErrType.udpTimeout => ConnectionResult.timeout,
        MoshErrType.sendBufferFull ||
        MoshErrType.connectFailed => ConnectionResult.networkError,
        MoshErrType.serverNotFound ||
        MoshErrType.invalidConfig => ConnectionResult.unknownError,
      };
    case SocketException():
      return isSocketTimeout(e)
          ? ConnectionResult.timeout
          : ConnectionResult.networkError;
    case HttpException() || HandshakeException() || WebSocketException():
      return ConnectionResult.networkError;
    case SSHHandshakeError(:final message):
      return isTimeoutMessage(message)
          ? ConnectionResult.timeout
          : ConnectionResult.networkError;
    case SSHDisconnectError():
      return isSshAuthDisconnect(e)
          ? ConnectionResult.authFailed
          : ConnectionResult.networkError;
    case SSHSocketError(:final error):
      return switch (classifyConnectionError(error)) {
        ConnectionResult.unknownError => ConnectionResult.networkError,
        final classified => classified,
      };
    default:
      break;
  }

  final said = e.toString().toLowerCase();
  if (isTimeoutMessage(said)) return ConnectionResult.timeout;
  if (said.contains('auth') ||
      said.contains('permission denied') ||
      said.contains('access denied')) {
    return ConnectionResult.authFailed;
  }
  if (said.contains('connection refused') ||
      said.contains('no route to host') ||
      said.contains('network') ||
      said.contains('socket')) {
    return ConnectionResult.networkError;
  }
  return ConnectionResult.unknownError;
}
