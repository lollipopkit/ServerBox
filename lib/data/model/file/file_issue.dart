import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:dio/dio.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/data/file/backend/scp_protocol.dart'
    show ScpException;
import 'package:server_box/data/model/app/error.dart';

/// What a failed file operation actually means.
///
/// The same four answers arrive as `PathNotFoundException` from `dart:io`, as
/// `SftpStatusError` from a server, and as an HTTP status from a monitor agent.
/// A page that wants to say "this folder is gone" should not have to know which
/// of those it is looking at. Read off the error's type where it has one; only
/// what a shell printed (SCP's commands, sudo) is read by its words.
enum FileIssue {
  /// Nothing there — deleted, renamed, or never existed.
  notFound,

  /// This user is not allowed to. The one that has a way past it, where the
  /// backend has a shell behind it.
  denied,

  /// The far side stopped answering.
  timeout,

  unknown,
}

FileIssue classifyFileError(Object? error) => switch (error) {
  SftpUnavailable(:final cause) => classifyFileError(cause),
  TimeoutException() => FileIssue.timeout,
  SocketException() =>
    isSocketTimeout(error) ? FileIssue.timeout : FileIssue.unknown,
  HttpException() ||
  HandshakeException() ||
  WebSocketException() => FileIssue.unknown,
  RouteDialException(:final primaryError) => classifyFileError(primaryError),
  NodeDialFailure(:final error) => classifyFileError(error),
  ProxyDenialException() || RouteConfigurationException() => FileIssue.unknown,
  TailscaleErr(type: TailscaleErrType.timeout) => FileIssue.timeout,
  TailscaleErr() => FileIssue.unknown,
  CloudflareAccessErr(type: CloudflareAccessErrType.loginTimeout) =>
    FileIssue.timeout,
  CloudflareAccessErr() => FileIssue.unknown,
  // dart:io maps each platform's codes onto these; macOS TCC's EPERM for
  // protected folders such as Documents is a PathAccessException too.
  PathNotFoundException() => FileIssue.notFound,
  PathAccessException() => FileIssue.denied,
  // Other `FileSystemException`s are typed local or validation errors (such as
  // refusing a path-traversal listing entry or excessive tree depth), never
  // raw shell text; falling through to `_classifyText` would let a malicious
  // remote filename containing "permission denied" trigger sudo escalation.
  FileSystemException() => FileIssue.unknown,
  SftpStatusError(:final code) => switch (code) {
    SftpStatusCode.noSuchFile => FileIssue.notFound,
    SftpStatusCode.permissionDenied => FileIssue.denied,
    // `SSH_FX_FAILURE` is what a server sends when it has decided not to be
    // specific, which for a write it refused usually means the same thing.
    SftpStatusCode.failure => FileIssue.denied,
    _ => FileIssue.unknown,
  },
  // Typed SSH transport/protocol errors never carry shell file-operation text;
  // do not let remote disconnect/handshake descriptions fall through to
  // `_classifyText` where "permission denied" could trigger sudo escalation.
  SSHKeepAliveError() => FileIssue.timeout,
  SSHAuthAbortError(:final reason?) => classifyFileError(reason),
  SSHSocketError(:final error) => classifyFileError(error),
  SSHError() => FileIssue.unknown,
  SSHErr(:final cause?) =>
    classifyFileError(cause) == FileIssue.timeout
        ? FileIssue.timeout
        : FileIssue.unknown,
  SSHErr() => FileIssue.unknown,
  ServerTcpErr(:final cause?) =>
    classifyFileError(cause) == FileIssue.timeout
        ? FileIssue.timeout
        : FileIssue.unknown,
  ServerTcpErr() => FileIssue.unknown,
  // 403 is a monitor agent refusing a path outside the roots it serves.
  MonitorHttpErr(type: MonitorHttpErrType.forbidden) => FileIssue.denied,
  MonitorHttpErr(type: MonitorHttpErrType.notFound) => FileIssue.notFound,
  // A transport failure carries its typed cause (a Dio timeout,
  // TimeoutException, or SocketException) so non-English localized timeout
  // messages still classify as timeout while untrusted transport text never
  // misclassifies as a file refusal or absence.
  MonitorHttpErr(type: MonitorHttpErrType.net, :final cause?) =>
    classifyFileError(cause) == FileIssue.timeout
        ? FileIssue.timeout
        : FileIssue.unknown,
  MonitorHttpErr() => FileIssue.unknown,
  DioException(type: DioExceptionType.connectionTimeout) ||
  DioException(type: DioExceptionType.sendTimeout) ||
  DioException(type: DioExceptionType.receiveTimeout) => FileIssue.timeout,
  DioException(:final response?) => switch (response.statusCode) {
    403 => FileIssue.denied,
    404 => FileIssue.notFound,
    _ => FileIssue.unknown,
  },
  DioException() => FileIssue.unknown,
  ScpException(:final cause?) =>
    classifyFileError(cause) == FileIssue.timeout
        ? FileIssue.timeout
        : FileIssue.unknown,
  _ => _classifyText('$error'),
};

/// What a shell printed, which has no type to go by.
FileIssue _classifyText(String text) {
  final message = text.toLowerCase();

  // First, because a "no such file" is often reported with words that the
  // refusal test below would also match.
  if (message.contains('no such file')) return FileIssue.notFound;

  if (isTimeoutMessage(message)) {
    return FileIssue.timeout;
  }

  if (message.contains('permission denied') ||
      message.contains('access denied') ||
      message.contains('operation not permitted')) {
    return FileIssue.denied;
  }

  return FileIssue.unknown;
}

/// The SFTP subsystem would not open on a connection that is otherwise up.
///
/// [toString] is the original's, so the detail shown on screen is unchanged;
/// [classifyFileError] reads its [cause].
final class SftpUnavailable implements Exception {
  const SftpUnavailable(this.cause);

  final Object cause;

  @override
  String toString() => '$cause';
}
