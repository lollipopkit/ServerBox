import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/base.dart';
import 'package:dartssh2/src/ssh_channel.dart';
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

  test('close sends SIGHUP then destroys the channel, and still destroys if kill fails', () {
    final active = _RecordingSession();
    final shell = SshShellSession(active);
    shell.close();
    shell.close();
    expect(active.events, ['kill:HUP', 'destroy']);

    final killFails = _RecordingSession(killError: SSHStateError('gone'));
    SshShellSession(killFails).close();
    expect(killFails.events, ['kill:HUP', 'destroy']);
  });

  test('close skips SIGHUP after session.done completes but still destroys locally', () async {
    final ended = _RecordingSession();
    final shell = SshShellSession(ended);
    ended.doneCompleter.complete();
    await pumpEventQueue();

    shell.close();
    expect(ended.events, ['destroy']);
  });

  test('close against a real SSHSession sends SIGHUP + EOF + CHANNEL_CLOSE immediately even when peer ignores signal', () async {
    final sent = <SSHMessage>[];
    final controller = SSHChannelController(
      localId: 1,
      localMaximumPacketSize: 1024,
      localInitialWindowSize: 1024,
      remoteId: 2,
      remoteMaximumPacketSize: 1024,
      remoteInitialWindowSize: 1024,
      sendMessage: sent.add,
    );
    final shell = SshShellSession(SSHSession(controller.channel));
    final stdoutDone = shell.stdout!.drain<void>();
    final stderrDone = shell.stderr!.drain<void>();

    // Peer ignores signal requests and never replies on its own.
    shell.close();

    await shell.done.timeout(const Duration(seconds: 1));
    await stdoutDone.timeout(const Duration(seconds: 1));
    await stderrDone.timeout(const Duration(seconds: 1));
    expect(
      sent.map((m) => m.runtimeType).toList(),
      [
        SSH_Message_Channel_Request,
        SSH_Message_Channel_EOF,
        SSH_Message_Channel_Close,
      ],
    );
    final signal = sent.first as SSH_Message_Channel_Request;
    expect(signal.requestType, SSHChannelRequestType.signal);
    expect(signal.signalName, 'HUP');
  });
}

final class _RecordingSession implements SSHSession {
  _RecordingSession({this.killError});

  final SSHError? killError;
  final doneCompleter = Completer<void>();
  final events = <String>[];

  @override
  Future<void> get done => doneCompleter.future;

  @override
  void kill(SSHSignal signal) {
    events.add('kill:${signal.name}');
    if (killError case final err?) throw err;
  }

  @override
  void destroy() {
    events.add('destroy');
  }

  @override
  void close() {
    events.add('close');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
  Future<void> get done => Completer<void>().future;

  @override
  void kill(SSHSignal signal) {
    throw _error;
  }

  @override
  void destroy() {
    throw _error;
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
