import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/ssh/bounded_exec.dart';

void main() {
  /// Of a command that is to be given up on. One that is to answer has the
  /// default, however slow the machine.
  const timeout = Duration(milliseconds: 50);

  test('answers stdout alone', () async {
    final client = _Client();
    final reply = BoundedSshExec(client).stdoutOf('status');
    await pumpEventQueue();
    client.sessions.single
      ..say('hello', stderr: 'noise')
      ..end();
    expect(utf8.decode(await reply), 'hello');
    expect(client.sessions.single.signals, isEmpty);
  });

  test('ends a command it gives up on', () async {
    final client = _Client();
    final exec = BoundedSshExec(client);
    final reply = exec.stdoutOf('status', timeout: timeout);
    await expectLater(reply, throwsA(isA<TimeoutException>()));
    expect(client.sessions.single.signals, [SSHSignal.KILL]);
    expect(client.sessions.single.closed, isTrue);

    // Output arriving after timeout is drained rather than failing or blocking.
    client.sessions.single.say('late-noise');
    await pumpEventQueue();

    // It took the signal: the next one runs.
    client.sessions.single.end();
    await pumpEventQueue();
    final next = exec.stdoutOf('status');
    await pumpEventQueue();
    client.sessions.last
      ..say('back')
      ..end();
    expect(utf8.decode(await next), 'back');
  });

  test('one that cannot be ended holds one channel, not one a poll', () async {
    final client = _Client();
    final exec = BoundedSshExec(client);
    for (var poll = 0; poll < 12; poll++) {
      await expectLater(
        exec.stdoutOf('status', timeout: timeout),
        throwsA(isA<TimeoutException>()),
      );
    }
    expect(client.sessions, hasLength(1));

    // The extended commands are not held up by it.
    final other = exec.stdoutOf('extended');
    await pumpEventQueue();
    client.sessions.last.end();
    expect(await other, isEmpty);
  });

  test('ends a session that opens after it was given up on', () async {
    final client = _Client()..opening = Completer();
    final exec = BoundedSshExec(client);
    await expectLater(
      exec.stdoutOf('status', timeout: timeout),
      throwsA(isA<TimeoutException>()),
    );
    // Nor is another opened behind it.
    await expectLater(
      exec.stdoutOf('status', timeout: timeout),
      throwsA(isA<TimeoutException>()),
    );
    client.opening!.complete();
    await pumpEventQueue();
    expect(client.sessions.single.signals, [SSHSignal.KILL]);
    expect(client.sessions.single.closed, isTrue);
    expect(client.sessions.single.stdoutHasListener, isTrue);
    expect(client.sessions.single.stderrHasListener, isTrue);
  });

  test('two of one command are both waited for', () async {
    final client = _Client();
    final exec = BoundedSshExec(client);
    await Future.wait([
      for (var i = 0; i < 2; i++)
        expectLater(
          exec.stdoutOf('status', timeout: timeout),
          throwsA(isA<TimeoutException>()),
        ),
    ]);
    client.sessions.first.end();
    await pumpEventQueue();
    await expectLater(
      exec.stdoutOf('status'),
      throwsA(isA<TimeoutException>()),
    );
    client.sessions.last.end();
    await pumpEventQueue();
    final next = exec.stdoutOf('status');
    await pumpEventQueue();
    client.sessions.last.end();
    expect(await next, isEmpty);
  });
}

final class _Client implements SSHClient {
  final sessions = <_Session>[];
  Completer<void>? opening;

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
    bool forwardAgent = false,
  }) async {
    await opening?.future;
    final session = _Session();
    sessions.add(session);
    return session;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Session implements SSHSession {
  final signals = <SSHSignal>[];
  var closed = false;
  final _stdout = StreamController<Uint8List>();
  final _stderr = StreamController<Uint8List>();
  final _done = Completer<void>();

  bool get stdoutHasListener => _stdout.hasListener;
  bool get stderrHasListener => _stderr.hasListener;

  void say(String stdout, {String? stderr}) {
    _stdout.add(utf8.encode(stdout));
    if (stderr != null) _stderr.add(utf8.encode(stderr));
  }

  void end() {
    unawaited(_stdout.close());
    unawaited(_stderr.close());
    _done.complete();
  }

  @override
  Stream<Uint8List> get stdout => _stdout.stream;

  @override
  Stream<Uint8List> get stderr => _stderr.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void kill(SSHSignal signal) => signals.add(signal);

  @override
  void close() => closed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
