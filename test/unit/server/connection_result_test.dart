import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/route/connection_result.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/server_route.dart';
import 'package:server_box/data/model/server/connection_stat.dart';
import 'package:server_box/data/model/server/transport.dart';

void main() {
  test('a dial that ran out of time is a timeout, though it is a SocketException', () {
    expect(classifyConnectionError(const SocketException('Connection timed out')), ConnectionResult.timeout);
    expect(classifyConnectionError(TimeoutException('x')), ConnectionResult.timeout);
  });

  test('a refused or unreachable dial is a network error', () {
    expect(classifyConnectionError(const SocketException('Connection refused')), ConnectionResult.networkError);
    expect(classifyConnectionError(Exception('No route to host')), ConnectionResult.networkError);
  });

  test('a refused credential is an auth failure, anything else unknown', () {
    expect(classifyConnectionError(Exception('Permission denied (publickey)')), ConnectionResult.authFailed);
    expect(classifyConnectionError(StateError('odd')), ConnectionResult.unknownError);
    // Untyped exception carrying a hostname containing "auth" must not be
    // misclassified as authFailed via bare substring match.
    expect(
      classifyConnectionError(Exception("Failed resolving 'auth.example.com'")),
      ConnectionResult.unknownError,
    );
  });

  test('typed exceptions are classified before text fallbacks', () {
    // Regression: hostname containing "auth" must not be misclassified as authFailed.
    expect(
      classifyConnectionError(
        const SocketException("Failed host lookup: 'auth.example.com'"),
      ),
      ConnectionResult.networkError,
    );
    expect(
      classifyConnectionError(
        SSHErr(
          type: SSHErrType.connect,
          cause: const SocketException("Failed host lookup: 'auth.example.com'"),
        ),
      ),
      ConnectionResult.networkError,
    );
    expect(
      classifyConnectionError(
        const SSHErr(type: SSHErrType.auth, message: 'bad key'),
      ),
      ConnectionResult.authFailed,
    );
    expect(
      classifyConnectionError(
        SSHAuthAbortError(
          'aborted',
          SSHHandshakeError("Connection reset by peer 'auth.example.com'"),
        ),
      ),
      ConnectionResult.networkError,
    );
    expect(
      classifyConnectionError(
        const MonitorHttpErr(type: MonitorHttpErrType.net, message: 'auth host'),
      ),
      ConnectionResult.networkError,
    );
    expect(
      classifyConnectionError(
        const MonitorHttpErr(type: MonitorHttpErrType.auth, message: 'denied'),
      ),
      ConnectionResult.authFailed,
    );
    expect(
      classifyConnectionError(
        const MoshException(MoshErrType.udpTimeout, 'udp timeout'),
      ),
      ConnectionResult.timeout,
    );
    expect(
      classifyConnectionError(
        DioException(
          requestOptions: RequestOptions(path: '/health'),
          type: DioExceptionType.connectionTimeout,
        ),
      ),
      ConnectionResult.timeout,
    );
    expect(
      classifyConnectionError(
        const SocketException(
          'Connection failed',
          osError: OSError('Operation timed out', 60),
        ),
      ),
      ConnectionResult.timeout,
    );
    expect(
      classifyConnectionError(SSHHandshakeError('Handshake timed out')),
      ConnectionResult.timeout,
    );
    expect(
      classifyConnectionError(SSHAuthAbortError('Authentication timed out')),
      ConnectionResult.timeout,
    );
    expect(
      classifyConnectionError(
        SSHSocketError(TimeoutException('socket timeout')),
      ),
      ConnectionResult.timeout,
    );
    expect(
      classifyConnectionError(
        SSHDisconnectError(
          reasonCode: SSHDisconnectReason.noMoreAuthMethodsAvailable.code,
          description: 'No more auth methods',
          message:
              'Disconnected by peer (No more auth methods available, code 14)',
        ),
      ),
      ConnectionResult.authFailed,
    );
    expect(
      classifyConnectionError(
        SSHAuthAbortError(
          'aborted',
          SSHDisconnectError(
            reasonCode: SSHDisconnectReason.illegalUserName.code,
            description: 'Illegal user name',
            message: 'Disconnected by peer (Illegal user name, code 15)',
          ),
        ),
      ),
      ConnectionResult.authFailed,
    );
    expect(
      classifyConnectionError(
        SSHDisconnectError(
          reasonCode: SSHDisconnectReason.connectionLost.code,
          description: 'Connection lost',
          message: 'Disconnected by peer (Connection lost, code 10)',
        ),
      ),
      ConnectionResult.networkError,
    );
    expect(
      classifyConnectionError(
        SSHDisconnectError(
          reasonCode: SSHDisconnectReason.byApplication.code,
          description: 'Idle timeout',
          message: 'Disconnected by peer (By application, code 11): Idle timeout',
        ),
      ),
      ConnectionResult.networkError,
    );
    expect(
      classifyConnectionError(
        DioException(
          requestOptions: RequestOptions(path: '/health'),
          type: DioExceptionType.badResponse,
          response: Response(
            requestOptions: RequestOptions(path: '/health'),
            statusCode: 401,
          ),
        ),
      ),
      ConnectionResult.authFailed,
    );
    expect(
      classifyConnectionError(
        DioException(
          requestOptions: RequestOptions(path: '/health'),
          type: DioExceptionType.unknown,
          error: const SocketException("Failed host lookup: 'auth.example.com'"),
        ),
      ),
      ConnectionResult.networkError,
    );
  });

  group('MonitorHttpErr cause and certificate classification', () {
    test('MonitorHttpErr(net) recurses on cause and defaults unknownError to networkError', () {
      expect(
        classifyConnectionError(
          MonitorHttpErr(
            type: MonitorHttpErrType.net,
            message: '超时',
            cause: TimeoutException('Monitor upload stalled'),
          ),
        ),
        ConnectionResult.timeout,
      );
      expect(
        classifyConnectionError(
          MonitorHttpErr(
            type: MonitorHttpErrType.net,
            message: '超时',
            cause: DioException(
              requestOptions: RequestOptions(path: '/api/v1/status'),
              type: DioExceptionType.receiveTimeout,
            ),
          ),
        ),
        ConnectionResult.timeout,
      );
      expect(
        classifyConnectionError(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            message: 'auth.example.com',
            cause: WebSocketException('Failed upgrade to https://auth.example.com/ws'),
          ),
        ),
        ConnectionResult.networkError,
      );
      expect(
        classifyConnectionError(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            message: 'auth.example.com',
            cause: HttpException('Connection closed on auth.example.com'),
          ),
        ),
        ConnectionResult.networkError,
      );
      expect(
        classifyConnectionError(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            message: 'auth.example.com',
            cause: HandshakeException('TLS failed for auth.example.com'),
          ),
        ),
        ConnectionResult.networkError,
      );
      expect(
        classifyConnectionError(
          MonitorHttpErr(
            type: MonitorHttpErrType.net,
            message: 'odd',
            cause: StateError('odd'),
          ),
        ),
        ConnectionResult.networkError,
      );
      expect(
        classifyConnectionError(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            cause: TailscaleErr(
              type: TailscaleErrType.authRequired,
              message: 'sign in',
            ),
          ),
        ),
        ConnectionResult.authFailed,
      );
    });

    test('MonitorHttpErr(unknown) recurses on cause and cert errors map to authFailed', () {
      expect(
        classifyConnectionError(
          MonitorHttpErr(
            type: MonitorHttpErrType.unknown,
            message: 'HTTP 504',
            cause: DioException(
              requestOptions: RequestOptions(path: '/api/v1/status'),
              type: DioExceptionType.badResponse,
              response: Response(
                requestOptions: RequestOptions(path: '/api/v1/status'),
                statusCode: 504,
              ),
            ),
          ),
        ),
        ConnectionResult.timeout,
      );
      expect(
        classifyConnectionError(
          const MonitorHttpErr(
            type: MonitorHttpErrType.unknown,
            cause: CloudflareAccessErr(
              type: CloudflareAccessErrType.loginRequired,
              host: 'mon.example.com',
            ),
          ),
        ),
        ConnectionResult.authFailed,
      );
      expect(
        classifyConnectionError(
          const MonitorHttpErr(type: MonitorHttpErrType.unknown, message: 'odd'),
        ),
        ConnectionResult.unknownError,
      );
      expect(
        classifyConnectionError(
          const MonitorHttpErr(type: MonitorHttpErrType.certUnconfirmed),
        ),
        ConnectionResult.authFailed,
      );
      expect(
        classifyConnectionError(
          const MonitorHttpErr(type: MonitorHttpErrType.certChanged),
        ),
        ConnectionResult.authFailed,
      );
    });
  });

  group('typed route and overlay errors', () {
    test('RouteDialException delegates to primaryError', () {
      expect(
        classifyConnectionError(RouteDialException(const [])),
        ConnectionResult.unknownError,
      );
      expect(
        classifyConnectionError(
          RouteDialException([
            RouteAttemptFailure(
              route: const ServerRoute(nodeId: 'n1'),
              failureClass: DialFailureClass.unreachable,
              error: TimeoutException('hop timed out'),
              stackTrace: StackTrace.empty,
            ),
          ]),
        ),
        ConnectionResult.timeout,
      );
      expect(
        classifyConnectionError(
          RouteDialException([
            RouteAttemptFailure(
              route: const ServerRoute(nodeId: 'n1'),
              failureClass: DialFailureClass.proxyDenial,
              error: const ProxyDenialException('HTTP 407'),
              stackTrace: StackTrace.empty,
            ),
          ]),
        ),
        ConnectionResult.authFailed,
      );
    });

    test('NodeDialFailure classifies inner error and falls back by failureClass', () {
      expect(
        classifyConnectionError(
          NodeDialFailure(
            nodeId: 'n1',
            failureClass: DialFailureClass.unreachable,
            error: TimeoutException('timed out'),
            stackTrace: StackTrace.empty,
          ),
        ),
        ConnectionResult.timeout,
      );
      expect(
        classifyConnectionError(
          NodeDialFailure(
            nodeId: 'n1',
            failureClass: DialFailureClass.unreachable,
            error: StateError('peer offline'),
            stackTrace: StackTrace.empty,
          ),
        ),
        ConnectionResult.networkError,
      );
      for (final cls in const [
        DialFailureClass.authentication,
        DialFailureClass.proxyDenial,
        DialFailureClass.verificationMismatch,
        DialFailureClass.firstContact,
      ]) {
        expect(
          classifyConnectionError(
            NodeDialFailure(
              nodeId: 'n1',
              failureClass: cls,
              error: StateError('opaque'),
              stackTrace: StackTrace.empty,
            ),
          ),
          ConnectionResult.authFailed,
          reason: cls.name,
        );
      }
      expect(
        classifyConnectionError(
          NodeDialFailure(
            nodeId: 'n1',
            failureClass: DialFailureClass.configuration,
            error: const RouteConfigurationException('auth-prod missing'),
            stackTrace: StackTrace.empty,
          ),
        ),
        ConnectionResult.unknownError,
      );
    });

    test('TailscaleErr classifies by enum variant before text fallback', () {
      expect(
        classifyConnectionError(
          const TailscaleErr(type: TailscaleErrType.timeout, message: 't'),
        ),
        ConnectionResult.timeout,
      );
      for (final t in const [
        TailscaleErrType.authRequired,
        TailscaleErrType.authFailed,
      ]) {
        expect(
          classifyConnectionError(TailscaleErr(type: t, message: 'm')),
          ConnectionResult.authFailed,
          reason: t.name,
        );
      }
      for (final t in const [
        TailscaleErrType.dialFailed,
        TailscaleErrType.eof,
        TailscaleErrType.io,
      ]) {
        expect(
          classifyConnectionError(
            TailscaleErr(type: t, message: 'auth.ts.net unreachable'),
          ),
          ConnectionResult.networkError,
          reason: t.name,
        );
      }
      for (final t in const [
        TailscaleErrType.invalidHandle,
        TailscaleErrType.invalidArg,
        TailscaleErrType.alreadyStarted,
        TailscaleErrType.notStarted,
        TailscaleErrType.internal,
        TailscaleErrType.accountNotFound,
        TailscaleErrType.unavailable,
      ]) {
        expect(
          classifyConnectionError(
            TailscaleErr(type: t, message: 'auth host invalid'),
          ),
          ConnectionResult.unknownError,
          reason: t.name,
        );
      }
    });

    test('CloudflareAccessErr classifies by enum variant before text fallback', () {
      expect(
        classifyConnectionError(
          const CloudflareAccessErr(type: CloudflareAccessErrType.loginTimeout),
        ),
        ConnectionResult.timeout,
      );
      for (final t in const [
        CloudflareAccessErrType.loginRequired,
        CloudflareAccessErrType.denied,
        CloudflareAccessErrType.loginCancelled,
        CloudflareAccessErrType.invalidCredential,
      ]) {
        expect(
          classifyConnectionError(CloudflareAccessErr(type: t)),
          ConnectionResult.authFailed,
          reason: t.name,
        );
      }
      for (final t in const [
        CloudflareAccessErrType.upgradeFailed,
        CloudflareAccessErrType.transport,
        CloudflareAccessErrType.closed,
      ]) {
        expect(
          classifyConnectionError(
            CloudflareAccessErr(type: t, detail: 'auth.example.com reset'),
          ),
          ConnectionResult.networkError,
          reason: t.name,
        );
      }
      for (final t in const [
        CloudflareAccessErrType.metadataInvalid,
        CloudflareAccessErrType.noAccessApp,
        CloudflareAccessErrType.invalidHost,
        CloudflareAccessErrType.notSaved,
      ]) {
        expect(
          classifyConnectionError(
            CloudflareAccessErr(type: t, detail: 'auth.example.com'),
          ),
          ConnectionResult.unknownError,
          reason: t.name,
        );
      }
    });

    test('ProxyDenialException, RouteConfigurationException, and ServerTcpErr', () {
      expect(
        classifyConnectionError(const ProxyDenialException('SOCKS5 0x05')),
        ConnectionResult.authFailed,
      );
      expect(
        classifyConnectionError(
          const RouteConfigurationException('auth-prod network node missing'),
        ),
        ConnectionResult.unknownError,
      );
      expect(
        classifyConnectionError(
          const ServerTcpErr(
            type: ServerTcpErrType.relayNotGranted,
            transport: ServerTransport.monitorHttp,
          ),
        ),
        ConnectionResult.authFailed,
      );
      expect(
        classifyConnectionError(
          const ServerTcpErr(
            type: ServerTcpErrType.notOffered,
            transport: ServerTransport.local,
            message: 'auth',
          ),
        ),
        ConnectionResult.unknownError,
      );
      expect(
        classifyConnectionError(
          const ServerTcpErr(
            type: ServerTcpErrType.localUnsupported,
            transport: ServerTransport.local,
          ),
        ),
        ConnectionResult.unknownError,
      );
      expect(
        classifyConnectionError(
          ServerTcpErr(
            type: ServerTcpErrType.dial,
            transport: ServerTransport.monitorHttp,
            cause: TimeoutException('relay timed out'),
          ),
        ),
        ConnectionResult.timeout,
      );
      expect(
        classifyConnectionError(
          ServerTcpErr(
            type: ServerTcpErrType.dial,
            transport: ServerTransport.ssh,
            cause: StateError('opaque'),
          ),
        ),
        ConnectionResult.networkError,
      );
    });
  });
}
