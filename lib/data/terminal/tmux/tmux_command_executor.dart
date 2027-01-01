import 'dart:async';
import 'dart:collection';

import 'package:server_box/data/terminal/tmux/tmux_control_protocol.dart';

/// Thrown when a command is submitted to or left pending on a closed
/// [TmuxCommandExecutor].
final class TmuxCommandExecutorClosedException implements Exception {
  const TmuxCommandExecutorClosedException();

  @override
  String toString() =>
      'TmuxCommandExecutorClosedException: tmux command executor is closed';
}

/// Owns the FIFO command queue for one tmux control-mode client.
///
/// This class is deliberately narrow: it knows how to enqueue a command,
/// complete the oldest pending command, fail every pending command, and expose
/// the startup result. It does not know about SSH, Flutter, tmux semantics, or
/// the protocol parser.
final class TmuxCommandExecutor {
  TmuxCommandExecutor({required this._writeCommand}) {
    // `startup` is awaited by `initialize`, but a client can be closed before
    // that happens. Attach the same no-op error handler the old inline queue
    // used so an unobserved startup failure cannot become an unhandled future.
    unawaited(startup.then((_) {}, onError: (_) {}));
  }

  final void Function(String command) _writeCommand;
  final _pending = Queue<_Pending>();
  final _startupCompleter = Completer<TmuxControlCommandResult>();
  bool _closed = false;

  bool get isClosed => _closed;
  int get pendingCount => _pending.length;
  Future<TmuxControlCommandResult> get startup => _startupCompleter.future;

  /// Enqueues a command and writes it to the transport.
  Future<TmuxControlCommandResult> run(String command) =>
      _run([command], const []);

  /// Enqueues [first] and [then] in one write, so that tmux runs the two with
  /// nothing between them.
  ///
  /// [onResults] is called with their answers as the second is read, before
  /// anything after it in the stream: a future's listener runs once the whole
  /// chunk has been handled.
  Future<void> runTogether(
    String first,
    String then, {
    required void Function(
      TmuxControlCommandResult first,
      TmuxControlCommandResult then,
    )
    onResults,
  }) {
    late final TmuxControlCommandResult firstResult;
    return _run(
      [first, then],
      [(result) => firstResult = result, (result) => onResults(firstResult, result)],
    );
  }

  Future<TmuxControlCommandResult> _run(
    List<String> commands,
    List<void Function(TmuxControlCommandResult result)> onResult,
  ) {
    if (_closed) {
      return Future.error(const TmuxCommandExecutorClosedException());
    }
    for (final cmd in commands) {
      if (cmd.contains('\n') || cmd.contains('\r')) {
        return Future.error(
          ArgumentError.value(cmd, 'commands', 'tmux control command must not contain line breaks'),
        );
      }
    }
    final pending = [
      for (var i = 0; i < commands.length; i++)
        _Pending(onResult.elementAtOrNull(i)),
    ];
    _pending.addAll(pending);
    try {
      _writeCommand(commands.join('\n'));
    } catch (error, stackTrace) {
      pending.forEach(_pending.remove);
      return Future.error(error, stackTrace);
    }
    // The last one's says how they all went.
    for (final earlier in pending.take(pending.length - 1)) {
      earlier.completer.future.ignore();
    }
    return pending.last.completer.future;
  }

  /// Completes the startup command, then commands in FIFO order.
  void complete(TmuxControlCommandResult result) {
    if (_closed) return;
    if (!_startupCompleter.isCompleted) {
      _startupCompleter.complete(result);
      return;
    }
    if (_pending.isEmpty) return;
    final pending = _pending.removeFirst();
    try {
      pending.onResult?.call(result);
      pending.completer.complete(result);
    } catch (error, stackTrace) {
      pending.completer.completeError(error, stackTrace);
    }
  }

  /// Fails the startup command and every pending command.
  void fail(Object error, [StackTrace? stackTrace]) {
    if (_closed) return;
    if (!_startupCompleter.isCompleted) {
      _startupCompleter.completeError(error, stackTrace);
    }
    while (_pending.isNotEmpty) {
      _pending.removeFirst().completer.completeError(error, stackTrace);
    }
  }

  /// Closes the queue and fails anything still waiting.
  void close() {
    if (_closed) return;
    const error = TmuxCommandExecutorClosedException();
    if (!_startupCompleter.isCompleted) {
      _startupCompleter.completeError(error);
    }
    while (_pending.isNotEmpty) {
      _pending.removeFirst().completer.completeError(error);
    }
    _closed = true;
  }
}

final class _Pending {
  _Pending(this.onResult);

  final void Function(TmuxControlCommandResult result)? onResult;
  final completer = Completer<TmuxControlCommandResult>();
}
