import 'package:dartssh2/dartssh2.dart';

/// Whether [error] is an [SSHDisconnectError] carrying an RFC 4253
/// authentication disconnect reason code.
bool isSshAuthDisconnect(SSHDisconnectError error) => switch (error.reason) {
  SSHDisconnectReason.noMoreAuthMethodsAvailable ||
  SSHDisconnectReason.illegalUserName ||
  SSHDisconnectReason.authCancelledByUser => true,
  _ => false,
};

/// Whether [error] is a transient [SSHDisconnectError] that may succeed on
/// reconnect, rather than an auth rejection, policy refusal, or protocol error.
bool isTransientSshDisconnect(SSHDisconnectError error) =>
    switch (error.reason) {
      SSHDisconnectReason.connectionLost ||
      SSHDisconnectReason.byApplication ||
      SSHDisconnectReason.tooManyConnections ||
      SSHDisconnectReason.serviceNotAvailable => true,
      _ => false,
    };
