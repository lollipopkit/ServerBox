import 'package:dartssh2/dartssh2.dart';

/// Whether [error] is an [SSHDisconnectError] indicating an authentication
/// rejection (RFC 4253 auth disconnect codes, plus OpenSSH's `MaxAuthTries`
/// disconnect sent as `SSH_DISCONNECT_PROTOCOL_ERROR`).
bool isSshAuthDisconnect(SSHDisconnectError error) => switch (error.reason) {
  SSHDisconnectReason.noMoreAuthMethodsAvailable ||
  SSHDisconnectReason.illegalUserName ||
  SSHDisconnectReason.authCancelledByUser => true,
  SSHDisconnectReason.protocolError => error.description
      .toLowerCase()
      .contains('too many authentication failures'),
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
