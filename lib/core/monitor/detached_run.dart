import 'dart:async';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/data/model/server/monitor/monitor_exec_output.dart';
import 'package:server_box/src/rust/api/detached_run.dart';
import 'package:server_box/src/rust/api/exec_session.dart' show SudoEntry;

/// Narrow interface over a lazily acquired, failover-capable Monitor client
/// lease so `core/monitor/` stays decoupled from `core/route/`.
abstract interface class MonitorClientRunner {
  String? get currentNodeId;

  Future<T> runOnClient<T>(
    Future<T> Function(MonitorHttpClient client) action, {
    void Function(String nodeId)? onNodeId,
  });

  void dropLease();

  void release();
}

/// A script run on a server's agent for as long as it takes.
///
/// The agent ends a command of its `/exec` after a minute and answers with
/// nothing, so the script is started in the background and asked about
/// (`sbm_ffi::detached_run`). It goes on while the agent cannot be reached;
/// what it printed meanwhile comes with the next answer.
class MonitorDetachedRun {
  /// Takes over [_holder], and releases it at the end.
  ///
  /// When [forNode] is provided, stopping a run after failover dials the exact
  /// agent node that started the script instead of whichever node now holds a
  /// lease.
  MonitorDetachedRun(this._holder, {this.forNode});

  final MonitorClientRunner _holder;
  final MonitorClientRunner Function(String nodeId)? forNode;

  /// How long the agent may be out of reach before the run is given up.
  static const _giveUpAfter = Duration(minutes: 10);
  static const _shortestWait = Duration(milliseconds: 500);
  static const _longestWait = Duration(seconds: 5);

  static const _maxChunkBytes = 512 * 1024;

  /// Starts [script], the way [entry] says with [password] where it asks for
  /// one, and gives [onOutput] what it prints, as it comes, until it ends or
  /// [cancel] completes, which stops it. Its exit status, null when it has none:
  /// stopped, killed, or lost with the machine.
  ///
  /// Throws [DetachedRunUnavailable] where the agent cannot run it like this
  /// (there is no `sh`): nothing was run then.
  Future<int?> run(
    String script, {
    required void Function(Uint8List output) onOutput,
    required Future<void> cancel,
    SudoEntry entry = SudoEntry.direct,
    String? password,
  }) async {
    final login = entry == SudoEntry.sudoPassword ? '${password ?? ''}\n' : '';
    var cancelled = false;
    final stop = cancel.then((_) => cancelled = true);
    String? run;
    String? node;
    // It ended, or is to: its files go. Given up, it goes on without this app.
    var done = false;
    // When the script exited on its own, its temp dir belongs to the unprivileged
    // user and needs no sudo/password replay to clean up.
    var endedNormally = false;
    try {
      if (entry == SudoEntry.sudoPassword && password != null) {
        if (password.contains('\n') || password.contains('\r') || password.contains('\x00')) {
          throw ArgumentError.value('password', 'password', 'sudo password must not contain line breaks or NUL bytes');
        }
      }
      final started = await _holder.runOnClient(
        (client) => client.exec(
          detachedRunStartCommand(entry: entry),
          stdin: '$login$script',
        ),
        onNodeId: (nodeId) => node = nodeId,
      );
      run = detachedRunFind(stdout: started.stdout);
      if (run == null) throw const DetachedRunUnavailable();

      final sinceStart = Stopwatch()..start();
      final sinceAnswer = Stopwatch()..start();
      var offset = 0;
      while (!cancelled) {
        final (poll, error) = await _poll(run, offset, node);
        if (cancelled) break;
        if (poll != null) {
          sinceAnswer.reset();
          offset += poll.output.length;
          if (poll.output.isNotEmpty) onOutput(poll.output);
          if (poll.isLast) {
            done = true;
            endedNormally = poll.state is RunState_Ended;
            return switch (poll.state) {
              RunState_Ended(:final field0) => field0,
              _ => null,
            };
          }
          // A full chunk means more bytes are already queued in `$d/out`; drain
          // immediately without waiting up to 5s between chunks.
          if (poll.output.length >= _maxChunkBytes) continue;
        } else if (sinceAnswer.elapsed > _giveUpAfter) {
          throw error ?? TimeoutException('The Monitor does not answer', _giveUpAfter);
        }
        // Each question is a command in the agent's log: fewer, the longer it
        // takes.
        final wait = sinceStart.elapsed ~/ 60;
        await Future.any([
          stop,
          Future<void>.delayed(
            wait < _shortestWait
                ? _shortestWait
                : wait > _longestWait
                ? _longestWait
                : wait,
          ),
        ]);
      }
      done = true;
      return null;
    } finally {
      if (run != null && done) {
        final stopEntry = endedNormally ? SudoEntry.direct : entry;
        final stopStdin = endedNormally ? '' : login;
        unawaited(_stop(detachedRunStopCommand(run: run, entry: stopEntry), stopStdin, node));
      } else {
        _holder.release();
      }
    }
  }

  /// The answer, or why there is none.
  Future<(DetachedRunPoll?, Object?)> _poll(String run, int offset, String? node) async {
    try {
      String? answering;
      final MonitorExecOutput out = await _holder.runOnClient(
        (client) => client.exec(detachedRunPollCommand(run: run, offset: offset)),
        onNodeId: (nodeId) => answering = nodeId,
      );
      final poll = detachedRunReadPoll(stdout: out.stdout);
      // Another agent, on a machine that has no such run.
      if (poll?.state is RunState_Lost && answering != node && poll!.output.isEmpty) return (null, null);
      return (poll, null);
    } catch (e) {
      Loggers.app.info('Asking about a running script failed: $e');
      return (null, e);
    }
  }

  /// Asked more than once where the agent is out of reach: a script that was to
  /// stop would go on. Always targets [node] (the agent that started the run)
  /// so a failover lease on another node cannot falsely report success.
  Future<void> _stop(String command, String login, String? node) async {
    MonitorClientRunner holder = _holder;
    final pin = forNode;
    if (node != null && pin != null && holder.currentNodeId != node) {
      holder.release();
      holder = pin(node);
    }
    try {
      for (var wait = const Duration(seconds: 1); ; wait *= 2) {
        try {
          String? answering;
          await holder.runOnClient(
            (client) async {
              if (node != null && answering != node) {
                throw StateError('Stop requires node $node, got $answering');
              }
              return client.exec(command, stdin: login);
            },
            onNodeId: (nodeId) => answering = nodeId,
          );
          return;
        } catch (e) {
          Loggers.app.warning('Ending a script failed: $e');
          if (wait > const Duration(minutes: 1)) return;
          if (node != null && holder.currentNodeId != node) {
            if (pin != null && identical(holder, _holder)) {
              holder.release();
              holder = pin(node);
            } else {
              holder.dropLease();
            }
          }
          await Future<void>.delayed(wait);
        }
      }
    } finally {
      holder.release();
    }
  }
}

/// The agent cannot run a script in the background; nothing was run.
class DetachedRunUnavailable implements Exception {
  const DetachedRunUnavailable();

  @override
  String toString() => 'The Monitor cannot run a script in the background';
}
