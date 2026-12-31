import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/ssh/shell_backend.dart';

void main() {
  test('resizing a session whose transport closed does not throw', () {
    // The terminal resizes from its layout, and a throw there left xterm's
    // buffers at the old size (SERVERBOX-M). A window-change is advisory; the
    // session reports its end through `done`.
    for (final error in <SSHError>[
      SSHStateError('Transport is closed'),
      SSHSocketError('Broken pipe'),
      SSHDisconnectError(
        reasonCode: SSHDisconnectReason.connectionLost.code,
        description: 'Connection lost',
        message: 'Disconnected by peer',
      ),
    ]) {
      final session = SshShellSession(_ClosedSession(error));
      expect(
        () => session.resizeTerminal(80, 24),
        returnsNormally,
        reason: '$error',
      );
      expect(() => session.write([0x61]), returnsNormally, reason: '$error');
      expect(() => session.close(), returnsNormally, reason: '$error');
    }
  });

  test('any other failure still reaches the caller', () {
    final session = SshShellSession(_ClosedSession());

    expect(() => session.resizeTerminal(-1, 24), throwsArgumentError);
  });

  test('writing or closing a closed session does not throw', () {
    final session = SshShellSession(_ClosedSession());

    expect(() => session.write([0x61]), returnsNormally);
    expect(() => session.close(), returnsNormally);
    // Repeated writes/resizes after close are ignored without touching session.
    expect(() => session.write([0x62]), returnsNormally);
    expect(() => session.resizeTerminal(-1, 24), returnsNormally);
  });
}

final class _ClosedSession implements SSHSession {
  _ClosedSession([SSHError? error])
    : _error = error ?? SSHStateError('Transport is closed');

  final SSHError _error;

  @override
  void write(data) {
    throw _error is SSHStateError
        ? StateError('Cannot add event after closing')
        : _error;
  }

  @override
  void close() {
    throw _error;
  }

  @override
  void resizeTerminal(
    int width,
    int height, [
    int pixelWidth = 0,
    int pixelHeight = 0,
  ]) {
    if (width < 0) throw ArgumentError.value(width, 'width');
    throw _error;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
