import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/transport_errors.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/server_route.dart';
import 'package:server_box/data/model/server/transport.dart';

void main() {
  group('ServerTransport', () {
    test('fromName resolves every declared transport by exact name', () {
      for (final transport in ServerTransport.values) {
        expect(ServerTransport.fromName(transport.name), transport);
      }
      expect(ServerTransport.fromName('ssh'), ServerTransport.ssh);
      expect(
        ServerTransport.fromName('monitorHttp'),
        ServerTransport.monitorHttp,
      );
      expect(ServerTransport.fromName('local'), ServerTransport.local);
    });

    test('fromName returns null for unknown, mismatched case, or non-string values', () {
      expect(ServerTransport.fromName(null), isNull);
      expect(ServerTransport.fromName(''), isNull);
      expect(ServerTransport.fromName('SSH'), isNull);
      expect(ServerTransport.fromName('monitor_http'), isNull);
      expect(ServerTransport.fromName('grpc'), isNull);
      expect(ServerTransport.fromName(0), isNull);
      expect(ServerTransport.fromName(true), isNull);
    });
  });

  group('MonitorHttpErr cause unwrapping in failover and Cloudflare helpers', () {
    test('isTransportFailoverBlocked recurses into MonitorHttpErr.cause', () {
      expect(
        isTransportFailoverBlocked(
          MonitorHttpErr(
            type: MonitorHttpErrType.net,
            cause: SSHHostkeyMismatch(SSHHostkeyType.ed25519, Uint8List(0)),
          ),
        ),
        isTrue,
      );
      expect(
        isTransportFailoverBlocked(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            cause: CloudflareAccessErr(
              type: CloudflareAccessErrType.loginCancelled,
            ),
          ),
        ),
        isTrue,
      );
      expect(
        isTransportFailoverBlocked(
          const MonitorHttpErr(
            type: MonitorHttpErrType.unknown,
            cause: SshAuthCancelled(),
          ),
        ),
        isTrue,
      );
      expect(
        isTransportFailoverBlocked(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            cause: ProxyCommandApprovalRequiredException('cmd1', 'digest'),
          ),
        ),
        isFalse,
      );
      expect(
        isTransportFailoverBlocked(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            cause: SocketException('Connection refused'),
          ),
        ),
        isFalse,
      );
    });

    test('isCommandApprovalRequired unwraps MonitorHttpErr.cause', () {
      const approval = ProxyCommandApprovalRequiredException('cmd1', 'digest');
      expect(
        isCommandApprovalRequired(
          const MonitorHttpErr(type: MonitorHttpErrType.net, cause: approval),
        ),
        isTrue,
      );
      expect(
        isCommandApprovalRequired(
          const MonitorHttpErr(
            type: MonitorHttpErrType.unknown,
            cause: SSHErr(type: SSHErrType.connect, cause: approval),
          ),
        ),
        isTrue,
      );
      expect(
        isCommandApprovalRequired(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            cause: SocketException('Connection refused'),
          ),
        ),
        isFalse,
      );
      expect(
        isCommandApprovalRequired(
          const MonitorHttpErr(type: MonitorHttpErrType.net),
        ),
        isFalse,
      );
    });

    test('isSshAuthCancelled and CloudflareAccessErr.loginRequiredIn unwrap MonitorHttpErr.cause', () {
      expect(
        isSshAuthCancelled(
          const MonitorHttpErr(
            type: MonitorHttpErrType.unknown,
            cause: CloudflareAccessErr(
              type: CloudflareAccessErrType.loginCancelled,
            ),
          ),
        ),
        isTrue,
      );
      const cfLogin = CloudflareAccessErr(
        type: CloudflareAccessErrType.loginRequired,
        host: 'mon.example.com',
        tokenRevision: 5,
      );
      expect(
        CloudflareAccessErr.loginRequiredIn(
          const MonitorHttpErr(
            type: MonitorHttpErrType.unknown,
            cause: cfLogin,
          ),
        ),
        same(cfLogin),
      );
      expect(
        CloudflareAccessErr.loginRequiredIn(
          const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            cause: SSHErr(type: SSHErrType.connect, cause: cfLogin),
          ),
        ),
        same(cfLogin),
      );
      expect(
        CloudflareAccessErr.loginRequiredIn(
          const MonitorHttpErr(type: MonitorHttpErrType.net),
        ),
        isNull,
      );
    });

    test('MonitorHttpErr equality and hashCode ignore cause like SSHErr', () {
      final a = MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'timed out',
        cause: Exception('first'),
      );
      final b = MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'timed out',
        cause: Exception('second'),
      );
      expect(a, equals(b));
      expect(a.hashCode, equals(b.hashCode));
    });
  });

  group('Route dial failure unwrapping in failover helpers', () {
    const route = ServerRoute(nodeId: 'n1');

    test('isTransportFailoverBlocked handles DialCancelledException, NodeDialFailure, and RouteDialException', () {
      expect(isTransportFailoverBlocked(const DialCancelledException()), isTrue);
      expect(
        isTransportFailoverBlocked(
          NodeDialFailure(
            nodeId: 'n1',
            failureClass: DialFailureClass.userDecision,
            error: const SshAuthCancelled(),
            stackTrace: StackTrace.current,
          ),
        ),
        isTrue,
      );
      expect(
        isTransportFailoverBlocked(
          RouteDialException([
            RouteAttemptFailure(
              route: route,
              failureClass: DialFailureClass.userDecision,
              error: const DialCancelledException(),
              stackTrace: StackTrace.current,
            ),
          ]),
        ),
        isTrue,
      );
      expect(
        isTransportFailoverBlocked(
          RouteDialException([
            RouteAttemptFailure(
              route: route,
              failureClass: DialFailureClass.unreachable,
              error: const SocketException('Connection refused'),
              stackTrace: StackTrace.current,
            ),
          ]),
        ),
        isFalse,
      );
      // Empty RouteDialException must not misclassify its DialCancelledException
      // primaryError fallback as user-cancelled failover block.
      expect(isTransportFailoverBlocked(RouteDialException(const [])), isFalse);
    });

    test('isSshAuthCancelled and isCommandApprovalRequired unwrap NodeDialFailure and RouteDialException', () {
      const approval = ProxyCommandApprovalRequiredException('cmd1', 'digest');
      expect(
        isSshAuthCancelled(
          NodeDialFailure(
            nodeId: 'n1',
            failureClass: DialFailureClass.userDecision,
            error: const SshAuthCancelled(),
            stackTrace: StackTrace.current,
          ),
        ),
        isTrue,
      );
      expect(
        isSshAuthCancelled(
          RouteDialException([
            RouteAttemptFailure(
              route: route,
              failureClass: DialFailureClass.userDecision,
              error: const SshAuthCancelled(),
              stackTrace: StackTrace.current,
            ),
          ]),
        ),
        isTrue,
      );
      expect(isSshAuthCancelled(RouteDialException(const [])), isFalse);

      expect(
        isCommandApprovalRequired(
          NodeDialFailure(
            nodeId: 'n1',
            failureClass: DialFailureClass.unapprovedCommand,
            error: approval,
            stackTrace: StackTrace.current,
          ),
        ),
        isTrue,
      );
      expect(
        isCommandApprovalRequired(
          RouteDialException([
            RouteAttemptFailure(
              route: route,
              failureClass: DialFailureClass.unapprovedCommand,
              error: approval,
              stackTrace: StackTrace.current,
            ),
          ]),
        ),
        isTrue,
      );
      expect(isCommandApprovalRequired(RouteDialException(const [])), isFalse);
    });
  });
}
