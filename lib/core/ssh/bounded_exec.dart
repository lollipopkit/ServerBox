import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// Runs a client's status commands, each given up on after a time.
///
/// Giving up ends the command: left alone it would hold its channel, of which
/// sshd allows ten to a connection (`MaxSessions`), and a poll adds one every
/// time. Some cannot be ended (a `df` waiting on a dead NFS mount takes no
/// signal), and sshd keeps the channel until they are gone. Such a command is
/// not started again until then.
class BoundedSshExec {
  BoundedSshExec(this.client);

  final SSHClient client;

  /// How many sessions of each command were given up on and still hold a
  /// channel, or are about to.
  final _stuck = <String, int>{};

  /// [command]'s stdout. Throws [TimeoutException] past [timeout], and at once
  /// for a command that did not end the last time.
  Future<Uint8List> stdoutOf(
    String command, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (_stuck.containsKey(command)) {
      throw TimeoutException('The last one is still running', timeout);
    }
    final watch = Stopwatch()..start();
    final opening = client.execute(command);
    final SSHSession session;
    try {
      session = await opening.timeout(timeout);
    } on TimeoutException {
      _hold(command, opening.then(_end));
      rethrow;
    }
    final out = BytesBuilder(copy: false);
    final read = Completer<void>();
    final stdoutSub = session.stdout.listen(
      out.add,
      onDone: read.complete,
      onError: read.completeError,
      cancelOnError: true,
    );
    // Unread, it would fill its window and stop the command.
    session.stderr.drain<void>().ignore();
    void abandonRead() {
      // Keep draining so the remote channel window stays open while dropping
      // buffered bytes and detaching [read] so a late error is never unhandled.
      stdoutSub
        ..onData((_) {})
        ..onError((Object _, StackTrace _) {})
        ..onDone(() {});
      out.clear();
      _hold(command, _end(session, drainStdout: false));
    }

    final left = timeout - watch.elapsed;
    if (left <= Duration.zero) {
      abandonRead();
      throw TimeoutException('Command timed out before read', timeout);
    }
    try {
      await read.future.then((_) => session.done).timeout(left);
      return out.takeBytes();
    } on TimeoutException {
      abandonRead();
      rethrow;
    }
  }

  /// Keeps [command] from being started again until [gone].
  void _hold(String command, Future<void> gone) {
    _stuck.update(command, (count) => count + 1, ifAbsent: () => 1);
    gone.whenComplete(() {
      final left = _stuck[command]! - 1;
      if (left == 0) {
        _stuck.remove(command);
      } else {
        _stuck[command] = left;
      }
    }).ignore();
  }

  /// Ends [session]; answered once its channel is closed.
  static Future<void> _end(SSHSession session, {bool drainStdout = true}) {
    if (drainStdout) {
      session.stdout.drain<void>().ignore();
      session.stderr.drain<void>().ignore();
    }
    try {
      session.kill(SSHSignal.KILL);
    } catch (_) {
      // Gone with its connection, or meanwhile.
    }
    try {
      session.close();
    } catch (_) {
      // Gone with its connection, or meanwhile.
    }
    return session.done;
  }
}
