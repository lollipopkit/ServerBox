import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/data/file/backend/scp_protocol.dart';
import 'package:server_box/data/file/backend/sftp_escalation.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_issue.dart';

void main() {
  test('what this device says when a directory is gone', () {
    // Verbatim from a file tab reopened into a download folder that had been
    // cleared out since.
    final error = const PathNotFoundException(
      '/Users/x/Documents/file/host/home/u',
      OSError('No such file or directory', 2),
      'Directory listing failed',
    );

    expect(classifyFileError(error), FileIssue.notFound);
  });

  test('what a server says, in its own numbers', () {
    expect(
      classifyFileError(SftpStatusError(SftpStatusCode.noSuchFile, 'No such file')),
      FileIssue.notFound,
    );
    expect(
      classifyFileError(SftpStatusError(SftpStatusCode.permissionDenied, '')),
      FileIssue.denied,
    );
    // What a server sends when it has decided not to be specific.
    expect(
      classifyFileError(SftpStatusError(SftpStatusCode.failure, 'Failure')),
      FileIssue.denied,
    );
    expect(
      classifyFileError(SftpStatusError(SftpStatusCode.connectionLost, '')),
      FileIssue.unknown,
    );
  });

  test('this device says it with a typed exception, not a raw errno', () {
    // dart:io maps the platform's codes: a raw number means something else on
    // Windows (13 is ERROR_INVALID_DATA there).
    expect(
      classifyFileError(
        const PathAccessException('/a', OSError('Access is denied.', 5)),
      ),
      FileIssue.denied,
    );
    expect(
      classifyFileError(
        const FileSystemException('x', '/a', OSError('The data is invalid.', 13)),
      ),
      FileIssue.unknown,
    );
    // An untrusted filename carrying "permission denied" inside a
    // FileSystemException must never be misclassified as denied or trigger sudo.
    expect(
      classifyFileError(
        const FileSystemException(
          'Refusing a listing entry that is a path',
          '../permission denied',
        ),
      ),
      FileIssue.unknown,
    );
    expect(
      isPermissionDenied(
        const FileSystemException(
          'Refusing a listing entry that is a path',
          '../permission denied',
        ),
      ),
      isFalse,
    );
  });

  test('a monitor agent says it with a status', () {
    DioException status(int code) => DioException(
      requestOptions: RequestOptions(),
      response: Response(requestOptions: RequestOptions(), statusCode: code),
    );
    expect(classifyFileError(status(403)), FileIssue.denied);
    expect(classifyFileError(status(404)), FileIssue.notFound);
    expect(classifyFileError(status(500)), FileIssue.unknown);
    expect(
      classifyFileError(const MonitorHttpErr(type: MonitorHttpErrType.forbidden)),
      FileIssue.denied,
    );
    expect(
      classifyFileError(const MonitorHttpErr(type: MonitorHttpErrType.notFound)),
      FileIssue.notFound,
    );
    // Without a typed cause, MonitorHttpErr(net) does not parse message text.
    expect(
      classifyFileError(
        const MonitorHttpErr(
          type: MonitorHttpErrType.net,
          message: 'Connection timed out',
        ),
      ),
      FileIssue.unknown,
    );
    // Non-English localized timeout messages still classify as timeout via cause.
    expect(
      classifyFileError(
        MonitorHttpErr(
          type: MonitorHttpErrType.net,
          message: '超时',
          cause: TimeoutException('Monitor upload stalled'),
        ),
      ),
      FileIssue.timeout,
    );
    expect(
      classifyFileError(
        MonitorHttpErr(
          type: MonitorHttpErrType.net,
          message: 'タイムアウト',
          cause: DioException(
            requestOptions: RequestOptions(path: '/api/v1/fs/list'),
            type: DioExceptionType.receiveTimeout,
          ),
        ),
      ),
      FileIssue.timeout,
    );
    expect(
      classifyFileError(
        const MonitorHttpErr(
          type: MonitorHttpErrType.net,
          message: '连接超时',
          cause: SocketException(
            '连接失败',
            osError: OSError('操作超时', 60),
          ),
        ),
      ),
      FileIssue.timeout,
    );
  });

  test('transport exceptions never misclassify spoofed refusal or absence text', () {
    for (final error in <Object>[
      const SocketException('Permission denied'),
      const SocketException('No such file'),
      const HttpException('Permission denied'),
      const HttpException('No such file'),
      const HandshakeException('Permission denied'),
      const HandshakeException('No such file'),
      const WebSocketException('Permission denied'),
      const WebSocketException('No such file'),
      const MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'Permission denied',
      ),
      const MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'No such file',
      ),
      const MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'Permission denied',
        cause: SocketException('Permission denied'),
      ),
      const MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'No such file',
        cause: HttpException('No such file'),
      ),
      const MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'Permission denied',
        cause: HandshakeException('Permission denied'),
      ),
      const MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'Permission denied',
        cause: WebSocketException('Permission denied'),
      ),
      MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'Permission denied',
        cause: Exception('Permission denied'),
      ),
      const TailscaleErr(
        type: TailscaleErrType.dialFailed,
        message: 'Permission denied',
      ),
      const CloudflareAccessErr(
        type: CloudflareAccessErrType.denied,
        detail: 'Permission denied',
      ),
    ]) {
      expect(classifyFileError(error), FileIssue.unknown, reason: '$error');
      expect(isPermissionDenied(error), isFalse, reason: '$error');
    }

    // Typed socket/overlay timeouts still classify as timeout independent of locale.
    for (final error in <Object>[
      const SocketException('Connection timed out'),
      const SocketException('failed', osError: OSError('操作超时', 60)),
      const SocketException('failed', osError: OSError('连接超时', 110)),
      const SocketException('failed', osError: OSError('超时', 10060)),
      const TailscaleErr(type: TailscaleErrType.timeout, message: '超时'),
      const CloudflareAccessErr(type: CloudflareAccessErrType.loginTimeout),
    ]) {
      expect(classifyFileError(error), FileIssue.timeout, reason: '$error');
    }
  });

  test('a wrapped SFTP failure reads as its cause', () {
    expect(
      classifyFileError(SftpUnavailable(TimeoutException('open'))),
      FileIssue.timeout,
    );
    // Remote SSH disconnect text must never fall through to `_classifyText`
    // and trigger sudo escalation or false notFound.
    final spoofedDenied = SftpUnavailable(
      SSHDisconnectError(
        reasonCode: SSHDisconnectReason.byApplication.code,
        description: 'Permission denied',
        message:
            'Disconnected by peer (By application, code 11): Permission denied',
      ),
    );
    expect(classifyFileError(spoofedDenied), FileIssue.unknown);
    expect(isPermissionDenied(spoofedDenied), isFalse);
    expect(
      classifyFileError(
        SftpUnavailable(
          SSHDisconnectError(
            reasonCode: SSHDisconnectReason.byApplication.code,
            description: 'No such file',
            message:
                'Disconnected by peer (By application, code 11): No such file',
          ),
        ),
      ),
      FileIssue.unknown,
    );
    expect(
      classifyFileError(
        SftpUnavailable(
          SSHDisconnectError(
            reasonCode: SSHDisconnectReason.byApplication.code,
            description: 'Idle timeout',
            message:
                'Disconnected by peer (By application, code 11): Idle timeout',
          ),
        ),
      ),
      FileIssue.unknown,
    );
    expect(
      classifyFileError(SftpUnavailable(SSHKeepAliveError('ping timeout'))),
      FileIssue.timeout,
    );
  });

  test('numbers inside other words are not codes', () {
    expect(classifyFileError('exit code 23'), FileIssue.unknown);
    expect(classifyFileError('exit code 32'), FileIssue.unknown);
    expect(classifyFileError('connection failure'), FileIssue.unknown);
  });

  test('a refusal is told from an absence, whichever words it uses', () {
    expect(classifyFileError('Permission denied'), FileIssue.denied);
    expect(classifyFileError('Access denied'), FileIssue.denied);
    expect(
      classifyFileError(
        PathAccessException(
          '/Users/test/Documents/ServerBox',
          const OSError('Operation not permitted', 1),
        ),
      ),
      FileIssue.denied,
    );
    expect(classifyFileError('No such file'), FileIssue.notFound);
  });

  test('a timeout is neither', () {
    expect(
      classifyFileError(TimeoutException('SFTP list directory timed out')),
      FileIssue.timeout,
    );
    expect(classifyFileError('SFTP stat timeout'), FileIssue.timeout);
  });

  test('anything else stays unknown rather than being guessed at', () {
    expect(classifyFileError('Connection closed'), FileIssue.unknown);
    expect(classifyFileError(null), FileIssue.unknown);
  });

  test('the sudo retry and the page agree about the same error', () {
    // Two callers, one classifier: "offer sudo" and "say permission denied"
    // must not be able to disagree.
    for (final error in [
      'Permission denied',
      'Access denied',
      SftpStatusError(SftpStatusCode.permissionDenied, ''),
      SftpStatusError(SftpStatusCode.failure, ''),
    ]) {
      expect(isPermissionDenied(error), isTrue, reason: '$error');
    }
    for (final error in ['No such file', 'Connection closed', 'failure', null]) {
      expect(isPermissionDenied(error), isFalse, reason: '$error');
    }
  });

  test('ScpException preserves timeout causes without leaking spoofed transport text', () {
    expect(
      classifyFileError(
        ScpException(
          'scp: the remote side never finished',
          cause: TimeoutException('exit timed out'),
        ),
      ),
      FileIssue.timeout,
    );
    expect(
      classifyFileError(
        const ScpException(
          'scp: Permission denied',
          cause: SocketException('Permission denied'),
        ),
      ),
      FileIssue.unknown,
    );
    expect(
      classifyFileError(
        const ScpException('scp: /etc/shadow: Permission denied'),
      ),
      FileIssue.denied,
    );
  });
}
