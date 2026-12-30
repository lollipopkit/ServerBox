import 'dart:async';

import 'package:dartssh2/dartssh2.dart'
    show SSHChannelOpenError, SSHChannelRequestError;
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/terminal/snippet_runner.dart';
import 'package:xterm_plus/core.dart' show ProgramStatusRecords;

/// Outcome of executing a single snippet step on one host.
enum BatchStepOutcome { ok, sentUnconfirmed, failed }

/// Whether [error] from `SSHClient.execute` proves the remote side refused to
/// open or launch the exec channel before running the command.
bool isPreLaunchExecRefusal(Object error) =>
    error is SSHChannelOpenError || error is SSHChannelRequestError;

final _ptyMultiOrControlRe = RegExp(r'[\x00-\x08\x0A-\x1F\x7F]');

/// Whether typing [snippet] into a PTY submits a single non-macro command line
/// whose OSC 133 start/finish marks unambiguously correspond to the whole step.
///
/// Snippets with control macros (`${enter}`, `${sleep}`, `${ctrl+...}`) or
/// embedded newlines/control characters can queue multiple commands or feed
/// stdin to an interactive program, so an early OSC 133 finish mark cannot
/// prove the entire snippet succeeded.
bool canObserveSinglePtyCommand(Snippet snippet, Spi spi) {
  if (snippet.hasControlMacros) return false;
  final expanded = snippet.fmtWithSpi(spi);
  if (expanded.trim().isEmpty) return false;
  return !_ptyMultiOrControlRe.hasMatch(expanded);
}

/// Bounded wait for a remote shell to emit an OSC 133 start/finish mark after
/// input is written to a PTY.
///
/// Shells that already emitted an OSC 133 mark earlier in the session get a
/// slightly wider window to tolerate higher RTT; shells with no prior mark
/// fall back to `sentUnconfirmed` promptly.
final class Osc133StepWaitPolicy {
  const Osc133StepWaitPolicy({
    this.probeStartGrace = const Duration(milliseconds: 1200),
    this.knownStartGrace = const Duration(milliseconds: 2500),
  });

  final Duration probeStartGrace;
  final Duration knownStartGrace;

  Duration startGrace({required bool hasShellIntegration}) =>
      hasShellIntegration ? knownStartGrace : probeStartGrace;
}

/// Observes OSC 133 shell-integration marks on [shellStatus] around a PTY
/// step [sendInput].
///
/// When [expectSingleCommand] is false (interactive macros or multi-line PTY
/// input) or another command is already running in [shellStatus] when the step
/// begins, returns [BatchStepOutcome.sentUnconfirmed] once [sendInput]
/// completes so an earlier command's finish mark can never be mistaken for
/// completion of the final command.
Future<({BatchStepOutcome outcome, int? exitCode})> observeOsc133PtyStep({
  required ProgramStatusRecords shellStatus,
  required Future<void> Function() sendInput,
  required Future<void> shellDone,
  required Future<void> cancelled,
  required bool Function() isAlive,
  bool expectSingleCommand = true,
  Osc133StepWaitPolicy policy = const Osc133StepWaitPolicy(),
}) async {
  var aborted = false;
  final abortCompleter = Completer<void>();
  void markAborted() {
    aborted = true;
    if (!abortCompleter.isCompleted) abortCompleter.complete();
  }

  unawaited(
    shellDone.then((_) => markAborted(), onError: (_, _) => markAborted()),
  );
  unawaited(
    cancelled.then((_) => markAborted(), onError: (_, _) => markAborted()),
  );

  bool stillAlive() => !aborted && isAlive();

  var lastCommand = shellStatus.command;
  final priorCommandRunning = lastCommand?.running ?? false;

  // Multi-command / macro snippets or a shell already busy running a prior
  // command cannot safely map the next OSC 133;D mark to completion of the
  // final command written by [sendInput].
  if (!expectSingleCommand || priorCommandRunning) {
    await Future.any([sendInput(), abortCompleter.future]);
    if (!stillAlive()) {
      return (outcome: BatchStepOutcome.failed, exitCode: null);
    }
    return (outcome: BatchStepOutcome.sentUnconfirmed, exitCode: null);
  }

  var hasShellIntegration = lastCommand != null;
  var commandRunning = false;
  var sawFinished = false;
  int? lastExitCode;

  Completer<void>? startWaiter;
  Completer<void>? finishWaiter;

  void onShellStatus() {
    final cmd = shellStatus.command;
    if (identical(cmd, lastCommand)) return;
    lastCommand = cmd;
    if (cmd == null) return;
    hasShellIntegration = true;
    if (cmd.running) {
      commandRunning = true;
      sawFinished = false;
      if (startWaiter != null && !startWaiter.isCompleted) {
        startWaiter.complete();
      }
    } else if (commandRunning) {
      // Only accept 133;D after observing a 133;C start mark for this step so
      // stray initial-prompt or prior-step finish marks are never misattributed.
      commandRunning = false;
      sawFinished = true;
      lastExitCode = cmd.exitCode;
      if (finishWaiter != null && !finishWaiter.isCompleted) {
        finishWaiter.complete();
      }
    }
  }

  shellStatus.addListener(onShellStatus);
  try {
    await Future.any([sendInput(), abortCompleter.future]);
    if (!stillAlive()) {
      return (outcome: BatchStepOutcome.failed, exitCode: null);
    }

    // Remote shells emit OSC 133;C only after receiving Enter over the
    // network. Wait up to the bounded grace window before assuming the shell
    // has no OSC 133 integration.
    if (!commandRunning && !sawFinished) {
      final waiter = startWaiter = Completer<void>();
      final graceTimedOut = Completer<void>();
      final startTimer = Timer(
        policy.startGrace(hasShellIntegration: hasShellIntegration),
        () {
          if (!graceTimedOut.isCompleted) graceTimedOut.complete();
        },
      );
      try {
        await Future.any([
          waiter.future,
          abortCompleter.future,
          graceTimedOut.future,
        ]);
      } finally {
        startTimer.cancel();
        startWaiter = null;
      }
      if (!stillAlive()) {
        return (outcome: BatchStepOutcome.failed, exitCode: null);
      }
    }

    // Once OSC 133 reported the command as running, wait until it finishes
    // (or the shell exits / the run is cancelled).
    if (commandRunning) {
      final waiter = finishWaiter = Completer<void>();
      try {
        await Future.any([waiter.future, abortCompleter.future]);
      } finally {
        finishWaiter = null;
      }
      if (!stillAlive()) {
        return (outcome: BatchStepOutcome.failed, exitCode: null);
      }
    }

    if (sawFinished) {
      final code = lastExitCode;
      if (code == null) {
        return (outcome: BatchStepOutcome.sentUnconfirmed, exitCode: null);
      }
      return (
        outcome: code == 0 ? BatchStepOutcome.ok : BatchStepOutcome.failed,
        exitCode: code,
      );
    }
    return (outcome: BatchStepOutcome.sentUnconfirmed, exitCode: null);
  } finally {
    shellStatus.removeListener(onShellStatus);
  }
}

/// Strips ANSI CSI/OSC escape sequences and C0 control bytes (keeping CR/LF/TAB)
/// for clean single-line status previews.
final _ansiAndC0Re = RegExp(
  r'\x1B(?:\][^\x07\x1B]*(?:\x07|\x1B\\)|\[[0-?]*[ -/]*[@-~]|[@-Z\\-_])|[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]',
);

/// Strips ANSI escapes and non-printable C0 control bytes from terminal text.
String stripTerminalAnsi(String raw) => raw.replaceAll(_ansiAndC0Re, '');

/// Redacts [secret] (e.g. a server's password) from preview text.
String redactSecretText(String text, String? secret) {
  if (secret == null || secret.isEmpty) return text;
  return text.replaceAll(secret, '••••');
}

/// Validates [snippets] against every server in [servers], returning the first
/// failing snippet index and error message per server id.
Map<String, ({int stepIndex, String message})> validateSnippetBatchMatrix(
  List<Snippet> snippets,
  List<Spi> servers,
) {
  final errors = <String, ({int stepIndex, String message})>{};
  for (final spi in servers) {
    for (var i = 0; i < snippets.length; i++) {
      try {
        snippets[i].previewWithSpi(spi);
      } on SnippetException catch (e) {
        errors[spi.id] = (stepIndex: i, message: e.message);
        break;
      } catch (e) {
        errors[spi.id] = (stepIndex: i, message: e.toString());
        break;
      }
    }
  }
  return errors;
}
