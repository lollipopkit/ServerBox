import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/widgets.dart' show BuildContext, VoidCallback;
import 'package:server_box/core/monitor/detached_run.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/shell_backend.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/model/terminal/shell_backend.dart';
import 'package:server_box/data/terminal/monitor_terminal.dart';
import 'package:server_box/data/terminal/persistent_shell.dart';
import 'package:server_box/data/terminal/snippet_batch_utils.dart';
import 'package:server_box/data/terminal/snippet_runner.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';

enum BatchHostStatus { queued, running, done, failed }

enum BatchStepStatus { queued, running, ok, sent, failed, skipped }

/// Localized status strings used by [SnippetBatchRunner] when populating
/// per-host preview lines and terminal notices.
final class SnippetBatchLabels {
  const SnippetBatchLabels({
    this.queued = 'Queued',
    this.waitConnection = 'Connecting...',
    this.fail = 'Failed',
    this.sent = 'Sent',
    this.stop = 'Stop',
  });

  final String queued;
  final String waitConnection;
  final String fail;
  final String sent;
  final String stop;
}

/// Per-host connection snapshot and guarded reporting callbacks injected by the
/// UI layer so [SnippetBatchRunner] stays independent of Riverpod and widgets.
final class SnippetBatchHostHints {
  const SnippetBatchHostHints({
    this.granted,
    this.agentCapabilities,
    this.activeTransport,
    this.adopt,
    this.onAgentCapabilities,
    this.onTransportConnected,
    this.connectContext,
  });

  final MonitorAccess? granted;
  final MonitorCapabilities? agentCapabilities;
  final ServerTransport? activeTransport;
  final void Function(TerminalSession session)? adopt;
  final void Function(MonitorCapabilities caps)? onAgentCapabilities;
  final void Function(
    ServerTransport transport, {
    Set<ServerTransport> excluded,
  })?
  onTransportConnected;
  final BuildContext? Function()? connectContext;
}

/// One step's input, its own object so that a snippet still waiting out a
/// `${sleep}` answers for the step that typed it and no later one.
final class _StepInput {
  /// Whether all of it reached the shell.
  bool typed = false;
}

/// Mutable per-host state managed by [SnippetBatchRunner] and read by the UI.
final class HostBatchRun {
  HostBatchRun({
    required this.spi,
    required int stepCount,
  }) : stepStates = List<BatchStepStatus>.filled(
         stepCount,
         BatchStepStatus.queued,
       );

  final Spi spi;
  TerminalSession? session;
  BatchHostStatus status = BatchHostStatus.queued;
  int stepIndex = 0;
  final List<BatchStepStatus> stepStates;
  Duration elapsed = Duration.zero;
  String lastLine = '';
  bool handedOver = false;
  bool handingOver = false;
  String? handedOverText;
  bool cancelled = false;
  int generation = 0;
  final Stopwatch stopwatch = Stopwatch();
  VoidCallback? cancelActiveStep;

  /// The running step's input.
  var _stepInput = _StepInput();

  bool get stepInputTyped => _stepInput.typed;

  void cancelStep() {
    final cancel = cancelActiveStep;
    cancelActiveStep = null;
    cancel?.call();
  }

  void closeSessionIfOwned({
    bool defer = false,
    void Function(TerminalSession session)? deferClose,
  }) {
    cancelStep();
    final old = session;
    session = null;
    if (old == null || handedOver) return;
    if (defer && deferClose != null) {
      deferClose(old);
    } else {
      old.close();
    }
  }
}

/// Coordinates bounded-concurrency execution of one or more [Snippet]s across
/// multiple servers, including adopted-backend health probing, transport
/// failover, channel recovery, OSC 133 PTY observation, cancellation, and
/// live terminal handoff.
final class SnippetBatchRunner {
  SnippetBatchRunner({
    required this.snippets,
    required this.servers,
    required this.onChanged,
    this.stopOnError = true,
    this.maxConcurrent = 4,
    this.labels = const SnippetBatchLabels(),
    this.deferCloseSession,
    this.onBeforeRestartHost,
    this.resolveHostHints,
    TerminalSession Function(Spi spi)? createSession,
    this.connectBackend,
    this.osc133Policy = const Osc133StepWaitPolicy(),
    this.initialPromptWait = const Duration(milliseconds: 800),
    this.initialPromptSettle = const Duration(milliseconds: 120),
    this.adoptedPingTimeout = const Duration(seconds: 2),
    this.elapsedTickInterval = const Duration(milliseconds: 250),
  }) : _createSession =
           createSession ?? ((spi) => TerminalSession(source: ServerSource(spi))),
       runs = {
         for (final spi in servers)
           spi.id: HostBatchRun(spi: spi, stepCount: snippets.length),
       };

  final List<Snippet> snippets;
  final List<Spi> servers;
  final bool stopOnError;
  final int maxConcurrent;
  final SnippetBatchLabels labels;
  final VoidCallback onChanged;
  final void Function(TerminalSession session)? deferCloseSession;
  final void Function(String serverId)? onBeforeRestartHost;
  final SnippetBatchHostHints Function(
    Spi spi, {
    required bool Function() isActive,
  })?
  resolveHostHints;
  final TerminalSession Function(Spi spi) _createSession;
  final Future<ShellBackend?> Function(
    TerminalSession session,
    Set<ServerTransport> excludeTransports, {
    required bool allowAdoptMonitor,
    required bool allowAdoptShared,
  })?
  connectBackend;
  final Osc133StepWaitPolicy osc133Policy;
  final Duration initialPromptWait;
  final Duration initialPromptSettle;
  final Duration adoptedPingTimeout;
  final Duration elapsedTickInterval;

  final Map<String, HostBatchRun> runs;

  bool _running = false;
  int _stopEpoch = 0;
  Timer? _elapsedTicker;
  bool _disposed = false;

  bool get isRunning => _running;

  List<HostBatchRun> get orderedRuns => [for (final spi in servers) runs[spi.id]!];

  /// Whether any host is still running or waiting for its turn.
  bool get anyUnfinished => runs.values.any(
    (r) =>
        r.status == BatchHostStatus.running ||
        r.status == BatchHostStatus.queued,
  );

  void _notify() {
    if (!_disposed) onChanged();
  }

  void _ensureTicker() {
    _elapsedTicker ??= Timer.periodic(elapsedTickInterval, (_) {
      if (_disposed) return;
      var anyRunning = false;
      for (final run in runs.values) {
        if (run.stopwatch.isRunning) {
          run.elapsed = run.stopwatch.elapsed;
          anyRunning = true;
        }
      }
      if (!anyRunning) {
        _elapsedTicker?.cancel();
        _elapsedTicker = null;
      }
      _notify();
    });
  }

  /// Starts (or restarts) execution on [targets] with bounded concurrency.
  Future<void> startHosts(List<Spi> targets) async {
    if (_disposed || targets.isEmpty || snippets.isEmpty) return;
    final stopEpoch = _stopEpoch;
    final errors = validateSnippetBatchMatrix(snippets, targets);

    final queue = <(HostBatchRun run, int gen)>[];
    for (final spi in targets) {
      final run = runs[spi.id];
      if (run == null) continue;
      // Cancel any in-flight step owned by this host before restarting it so
      // subset retries never disrupt unrelated running hosts.
      run.cancelStep();
      // Defer closing the previous session until after the frame when a UI
      // callback is supplied so mounted TerminalViews detach before disposal.
      run.closeSessionIfOwned(defer: true, deferClose: deferCloseSession);
      onBeforeRestartHost?.call(spi.id);
      run.handedOver = false;
      run.handingOver = false;
      run.handedOverText = null;
      run.cancelled = false;
      run.generation += 1;
      final startGen = run.generation;
      run.stepIndex = 0;
      run.stopwatch
        ..stop()
        ..reset();
      run.elapsed = Duration.zero;
      for (var i = 0; i < run.stepStates.length; i++) {
        run.stepStates[i] = BatchStepStatus.queued;
      }

      final session = _createSession(spi);
      run.session = session;

      final validationErr = errors[spi.id];
      if (validationErr != null) {
        run.status = BatchHostStatus.failed;
        run.stepIndex = validationErr.stepIndex;
        for (var i = 0; i < run.stepStates.length; i++) {
          run.stepStates[i] = i == validationErr.stepIndex
              ? BatchStepStatus.failed
              : BatchStepStatus.skipped;
        }
        run.lastLine = validationErr.message;
        session.writeLn('${labels.fail}: ${validationErr.message}');
      } else {
        run.status = BatchHostStatus.queued;
        run.lastLine = labels.queued;
        queue.add((run, startGen));
      }
    }

    _running = anyUnfinished;
    _notify();
    if (queue.isEmpty) return;
    _ensureTicker();

    var cursor = 0;
    Future<void> worker() async {
      while (!_disposed && _stopEpoch == stopEpoch) {
        if (cursor >= queue.length) return;
        final (run, startGen) = queue[cursor++];
        if (run.cancelled || run.generation != startGen) continue;
        await _executeHost(run, stopEpoch: stopEpoch, gen: startGen);
      }
    }

    final limit = maxConcurrent < 1 ? 1 : maxConcurrent;
    final workerCount = queue.length < limit ? queue.length : limit;
    await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
    if (_disposed) return;
    _running = anyUnfinished;
    _notify();
  }

  /// Stops all queued and running hosts.
  void stopAll() {
    if (_disposed) return;
    _stopEpoch += 1;
    for (final run in runs.values) {
      if (run.status == BatchHostStatus.running ||
          run.status == BatchHostStatus.queued) {
        final wasRunning = run.status == BatchHostStatus.running;
        run.cancelled = true;
        run.stopwatch.stop();
        run.elapsed = run.stopwatch.elapsed;
        run.cancelStep();
        final session = run.session;
        if (session != null && !run.handedOver) {
          if (wasRunning && session.foreground != null) {
            session.sendTyped('\x03');
            session.writeLn('^C');
          } else {
            run.handedOverText = session.terminal.buffer.getText().trimRight();
            run.closeSessionIfOwned(defer: true, deferClose: deferCloseSession);
          }
        }
        run.status = BatchHostStatus.failed;
        for (var k = 0; k < run.stepStates.length; k++) {
          if (run.stepStates[k] == BatchStepStatus.running) {
            run.stepStates[k] = BatchStepStatus.failed;
          } else if (run.stepStates[k] == BatchStepStatus.queued) {
            run.stepStates[k] = BatchStepStatus.skipped;
          }
        }
        run.lastLine = labels.stop;
      }
    }
    _running = false;
    _notify();
  }

  /// Prepares [run]'s session for interactive terminal handoff, opening a shell
  /// and replaying scrollback when the host only ran non-interactive exec steps.
  ///
  /// Returns the detached [TerminalSession] on success, or an error string when
  /// handoff failed.
  Future<({TerminalSession? session, String? error})> prepareHandoff(
    HostBatchRun run,
  ) async {
    final session = run.session;
    if (_disposed ||
        session == null ||
        session.isClosed ||
        run.handedOver ||
        run.handingOver ||
        run.status == BatchHostStatus.queued ||
        (session.foreground == null &&
            (session.backend == null || session.backend!.isClosed))) {
      return (session: null, error: null);
    }

    final wasRunning = run.status == BatchHostStatus.running;
    final gen = run.generation;
    var priorOutput = session.terminal.buffer.getText().trimRight();
    run.handingOver = true;
    run.cancelled = true;
    run.stopwatch.stop();
    run.elapsed = run.stopwatch.elapsed;
    run.cancelStep();
    _notify();

    String? handoffFailure;
    try {
      if (session.foreground == null) {
        if (session.backend == null || session.backend!.isClosed) {
          handoffFailure = labels.fail;
          return (session: null, error: null);
        }
        final shell = await session.openShell();
        if (_disposed ||
            run.generation != gen ||
            !identical(run.session, session) ||
            session.isClosed ||
            run.handedOver) {
          shell?.close();
          return (session: null, error: null);
        }
        if (shell == null) {
          handoffFailure = labels.fail;
          return (session: null, error: labels.fail);
        }
        priorOutput = _bindForegroundPreservingOutput(session, shell);
      }
      if (_disposed ||
          run.generation != gen ||
          !identical(run.session, session) ||
          session.isClosed ||
          session.foreground == null) {
        handoffFailure = labels.fail;
        return (session: null, error: null);
      }

      run.handedOverText = priorOutput;
      run.handedOver = true;
      run.session = null;
      if (run.status == BatchHostStatus.running) {
        run.status = BatchHostStatus.done;
        for (var k = 0; k < run.stepStates.length; k++) {
          run.stepStates[k] = switch (run.stepStates[k]) {
            BatchStepStatus.running =>
              run.stepInputTyped
                  ? BatchStepStatus.sent
                  : BatchStepStatus.failed,
            BatchStepStatus.queued => BatchStepStatus.skipped,
            final settled => settled,
          };
        }
      }
      run.handingOver = false;
      _running = anyUnfinished;
      _notify();
      return (session: session, error: null);
    } catch (e) {
      handoffFailure = '$e';
      final showErr =
          !_disposed &&
          run.generation == gen &&
          identical(run.session, session) &&
          !session.isClosed;
      return (session: null, error: showErr ? '$e' : null);
    } finally {
      if (!run.handedOver && run.generation == gen) {
        run.handingOver = false;
        if (wasRunning && run.status == BatchHostStatus.running) {
          _markHostFailed(run, handoffFailure ?? labels.fail);
        }
        if (!_disposed) {
          _running = anyUnfinished;
          _notify();
        }
      }
    }
  }

  /// Disposes the runner, stopping tickers and closing owned sessions.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _elapsedTicker?.cancel();
    _elapsedTicker = null;
    for (final run in runs.values) {
      run.cancelled = true;
      run.stopwatch.stop();
      run.closeSessionIfOwned();
    }
  }

  Future<void> _executeHost(
    HostBatchRun run, {
    required int stopEpoch,
    required int gen,
  }) async {
    final session = run.session;
    if (session == null || session.isClosed) return;
    final secretPwd = SpiRouteQuery.primarySshCredentialOf(run.spi)?.pwd;

    bool isActive() =>
        !_disposed &&
        !run.cancelled &&
        !run.handedOver &&
        run.generation == gen &&
        _stopEpoch == stopEpoch &&
        !session.isClosed;

    run.status = BatchHostStatus.running;
    run.lastLine = labels.waitConnection;
    run.stopwatch
      ..reset()
      ..start();
    _notify();

    final hints =
        resolveHostHints?.call(run.spi, isActive: isActive) ??
        const SnippetBatchHostHints();
    hints.adopt?.call(session);

    Future<T> withBackend<T>({
      required Future<T> Function() action,
      bool checkAdoptedHealth = false,
      bool allowTransportFailover = true,
      bool Function(Object error)? canRetryActionError,
      bool dropOnError = false,
    }) {
      return session.runWithBackendFailover<T>(
        action: action,
        connectBackend: connectBackend == null
            ? null
            : (excluded, {required allowAdoptMonitor, required allowAdoptShared}) =>
                  connectBackend!(
                    session,
                    excluded,
                    allowAdoptMonitor: allowAdoptMonitor,
                    allowAdoptShared: allowAdoptShared,
                  ),
        granted: hints.granted,
        agentCapabilities: hints.agentCapabilities,
        activeTransport: hints.activeTransport,
        context: hints.connectContext,
        onAgentCapabilities: hints.onAgentCapabilities,
        onTransportConnected: hints.onTransportConnected,
        onConnecting: () => session.writeLn(labels.waitConnection),
        isActive: isActive,
        checkAdoptedHealth: checkAdoptedHealth,
        allowTransportFailover: allowTransportFailover,
        canRetryActionError: canRetryActionError,
        dropOnError: dropOnError,
        pingTimeout: adoptedPingTimeout,
      );
    }

    try {
      await withBackend<void>(
        action: () async {},
        checkAdoptedHealth: true,
      );
      if (!isActive()) return;

      ShellSession? ptyShell;
      Future<ShellSession?> ensurePtyShell() async {
        if (ptyShell != null && identical(session.foreground, ptyShell)) {
          return ptyShell;
        }
        final opened = await withBackend<ShellSession?>(
          action: () => session.openShell(),
        );
        if (opened == null || !isActive()) {
          opened?.close();
          return null;
        }
        _bindForegroundPreservingOutput(session, opened);
        ptyShell = opened;
        await _waitForInitialPrompt(run, session, opened, isActive);
        return isActive() ? opened : null;
      }

      var anyStepFailed = false;
      stepLoop:
      for (var i = 0; i < snippets.length; i++) {
        if (!isActive()) return;
        final snippet = snippets[i];
        run.stepIndex = i;
        run.stepStates[i] = BatchStepStatus.running;
        run._stepInput = _StepInput();
        run.lastLine = snippet.name;
        _notify();

        if (snippets.length > 1) {
          session.writeLn('\r\n# [${i + 1}/${snippets.length}] ${snippet.name}');
        }

        final ({BatchStepOutcome outcome, int? exitCode}) stepResult;
        if (!snippet.hasControlMacros &&
            (session.canExec || session.backend is MonitorShellBackend)) {
          stepResult = await _runNonInteractiveStep(
            run: run,
            session: session,
            snippet: snippet,
            secretPwd: secretPwd,
            withBackend: withBackend,
            isActive: isActive,
          );
        } else {
          final shell = await ensurePtyShell();
          if (shell == null) {
            if (!isActive()) return;
            session.writeLn(labels.fail);
            _markHostFailed(run, labels.fail);
            return;
          }
          stepResult = await _runInteractivePtyStep(
            run: run,
            session: session,
            shell: shell,
            snippet: snippet,
            secretPwd: secretPwd,
            isActive: isActive,
          );
        }

        if (!isActive()) return;

        switch (stepResult.outcome) {
          case BatchStepOutcome.ok:
            run.stepStates[i] = BatchStepStatus.ok;
          case BatchStepOutcome.sentUnconfirmed:
            run.stepStates[i] = BatchStepStatus.sent;
            // Without an observable completion/exit signal, avoid typing
            // subsequent snippets into an interactive command still running
            // when stop-on-error is enabled. Mark the host failed so skipped
            // steps are not reported as a full success and remain retryable.
            if (stopOnError && i + 1 < snippets.length) {
              anyStepFailed = true;
              for (var k = i + 1; k < run.stepStates.length; k++) {
                run.stepStates[k] = BatchStepStatus.skipped;
              }
              run.lastLine = labels.sent;
              _notify();
              break stepLoop;
            }
          case BatchStepOutcome.failed:
            anyStepFailed = true;
            run.stepStates[i] = BatchStepStatus.failed;
            if (stepResult.exitCode != null) {
              run.lastLine = 'exit ${stepResult.exitCode}';
            }
            if (stopOnError) {
              for (var k = i + 1; k < run.stepStates.length; k++) {
                run.stepStates[k] = BatchStepStatus.skipped;
              }
              _notify();
              break stepLoop;
            }
        }
        _notify();
      }

      if (!isActive()) return;
      run.stopwatch.stop();
      run.elapsed = run.stopwatch.elapsed;
      run.status = anyStepFailed
          ? BatchHostStatus.failed
          : BatchHostStatus.done;
      _notify();
    } on TerminalSessionClosed {
      return;
    } catch (e, st) {
      Loggers.app.warning('Batch snippet run failed on ${run.spi.name}', e, st);
      if (!isActive()) return;
      final safeErr = redactSecretText('$e', secretPwd);
      session.writeLn('${labels.fail}: $safeErr');
      _markHostFailed(run, safeErr);
    }
  }

  void _markHostFailed(HostBatchRun run, String reason) {
    run.stopwatch.stop();
    run.elapsed = run.stopwatch.elapsed;
    run.status = BatchHostStatus.failed;
    if (run.stepIndex < run.stepStates.length &&
        run.stepStates[run.stepIndex] != BatchStepStatus.ok) {
      run.stepStates[run.stepIndex] = BatchStepStatus.failed;
    }
    for (var k = run.stepIndex + 1; k < run.stepStates.length; k++) {
      if (run.stepStates[k] == BatchStepStatus.queued) {
        run.stepStates[k] = BatchStepStatus.skipped;
      }
    }
    run.lastLine = reason;
    _notify();
  }

  void _updatePreviewLine(
    HostBatchRun run,
    String rawText,
    String? secretPwd,
  ) {
    final clean = stripTerminalAnsi(rawText);
    for (final rawLine in clean.split(RegExp(r'[\r\n]+')).reversed) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) continue;
      run.lastLine = redactSecretText(trimmed, secretPwd);
      return;
    }
  }

  void _writeNormalizedToTerminal(TerminalSession session, String text) {
    if (text.isEmpty) return;
    final normalized = text.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
    session.terminal.write(normalized);
  }

  /// Binds [shell] as foreground while preserving any prior scrollback output
  /// written by earlier non-interactive steps (`bindForeground` clears buffer).
  String _bindForegroundPreservingOutput(
    TerminalSession session,
    ShellSession shell,
  ) {
    final priorOutput = session.terminal.buffer.getText().trimRight();
    session.bindForeground(shell);
    if (priorOutput.isNotEmpty) {
      _writeNormalizedToTerminal(session, '$priorOutput\r\n');
    }
    return priorOutput;
  }

  /// Runs a non-interactive snippet using the active transport's native
  /// execution API without retrying after a command has been dispatched.
  Future<({BatchStepOutcome outcome, int? exitCode})> _runNonInteractiveStep({
    required HostBatchRun run,
    required TerminalSession session,
    required Snippet snippet,
    required String? secretPwd,
    required Future<T> Function<T>({
      required Future<T> Function() action,
      bool checkAdoptedHealth,
      bool allowTransportFailover,
      bool Function(Object error)? canRetryActionError,
      bool dropOnError,
    })
    withBackend,
    required bool Function() isActive,
  }) async {
    final expanded = snippet.fmtWithSpi(run.spi);
    final cancelled = Completer<void>();
    ShellSession? activeExecShell;
    void cancelStep() {
      activeExecShell?.close();
      if (!cancelled.isCompleted) cancelled.complete();
    }

    run.cancelActiveStep = cancelStep;

    try {
      await withBackend<void>(action: () async {});
      if (!isActive() || cancelled.isCompleted) {
        return (outcome: BatchStepOutcome.failed, exitCode: null);
      }

      // What a step prints, on the terminal and in the preview, as it comes.
      ({void Function(List<int> bytes) add, void Function() close})
      outputWriter() {
        final text = StringBuffer();
        final decoder = const Utf8Decoder(
          allowMalformed: true,
        ).startChunkedConversion(StringConversionSink.fromStringSink(text));
        void write() {
          final printed = text.toString();
          text.clear();
          if (printed.isEmpty || !isActive()) return;
          _writeNormalizedToTerminal(session, printed);
          _updatePreviewLine(run, printed, secretPwd);
        }

        return (
          add: (bytes) {
            decoder.add(bytes);
            write();
          },
          close: () {
            decoder.close();
            write();
          },
        );
      }

      if (session.backend case final MonitorShellBackend monitor) {
        // Dispatch exactly once: never re-run a Monitor exec across transports
        // once the request has been sent to the agent.
        final output = outputWriter();
        int? code;
        try {
          code = await Future.any([
            monitor.runScript(
              expanded,
              onOutput: output.add,
              cancel: cancelled.future,
            ),
            cancelled.future.then((_) => null),
          ]);
          output.close();
        } on DetachedRunUnavailable {
          // A machine without `sh`: one command, as long as its agent lets it.
          final outcome = await Future.any<PersistentShellCommandResult?>([
            monitor.runExec(expanded, keepTruncated: true),
            cancelled.future.then((_) => null),
          ]);
          if (outcome != null && outcome.output.isNotEmpty && isActive()) {
            _writeNormalizedToTerminal(session, '${outcome.output}\n');
            _updatePreviewLine(run, outcome.output, secretPwd);
          }
          code = outcome?.exitCode;
        }
        if (cancelled.isCompleted || !isActive()) {
          return (outcome: BatchStepOutcome.failed, exitCode: null);
        }
        return (
          outcome: code == 0 ? BatchStepOutcome.ok : BatchStepOutcome.failed,
          exitCode: code,
        );
      }

      final execShell = await withBackend<ShellSession?>(
        action: () => session.execute(expanded),
        allowTransportFailover: false,
        canRetryActionError: isPreLaunchExecRefusal,
      );
      if (execShell == null || !isActive() || cancelled.isCompleted) {
        execShell?.close();
        return (outcome: BatchStepOutcome.failed, exitCode: null);
      }

      activeExecShell = execShell;
      final subs = <StreamSubscription<List<int>>>[];
      final streamDrains = <Future<void>>[];

      void listenStream(Stream<List<int>>? stream) {
        if (stream == null) return;
        final drained = Completer<void>();
        streamDrains.add(drained.future);
        final output = outputWriter();
        subs.add(
          stream.listen(
            output.add,
            onDone: () {
              output.close();
              if (!drained.isCompleted) drained.complete();
            },
            onError: (Object e, StackTrace st) {
              Loggers.app.info('Batch exec stream error: $e');
              if (!drained.isCompleted) drained.complete();
            },
            cancelOnError: false,
          ),
        );
      }

      listenStream(execShell.stdout);
      listenStream(execShell.stderr);

      try {
        await Future.any([execShell.done, cancelled.future]);
        if (!isActive() || cancelled.isCompleted) {
          return (outcome: BatchStepOutcome.failed, exitCode: null);
        }
        // Let buffered stdout/stderr chunks finish flushing before cancelling.
        if (streamDrains.isNotEmpty) {
          await Future.wait(
            streamDrains,
          ).timeout(const Duration(milliseconds: 250), onTimeout: () => []);
        }
        if (!isActive()) {
          return (outcome: BatchStepOutcome.failed, exitCode: null);
        }
        if (execShell is SshShellSession) {
          // Null exitCode means the channel died or was killed by a signal.
          final code = execShell.exitCode;
          return (
            outcome: code == 0 ? BatchStepOutcome.ok : BatchStepOutcome.failed,
            exitCode: code,
          );
        }
        return (outcome: BatchStepOutcome.sentUnconfirmed, exitCode: null);
      } finally {
        for (final sub in subs) {
          unawaited(sub.cancel());
        }
      }
    } finally {
      if (identical(run.cancelActiveStep, cancelStep)) {
        run.cancelActiveStep = null;
      }
    }
  }

  Future<void> _waitForInitialPrompt(
    HostBatchRun run,
    TerminalSession session,
    ShellSession shell,
    bool Function() isActive,
  ) async {
    final gotOutput = Completer<void>();
    void onChunk(String data) {
      if (!gotOutput.isCompleted && data.isNotEmpty) {
        gotOutput.complete();
      }
    }

    void cancelStep() {
      if (!gotOutput.isCompleted) gotOutput.complete();
    }

    run.cancelActiveStep = cancelStep;
    session.addOutputListener(onChunk);
    try {
      await Future.any([
        gotOutput.future,
        shell.done,
        Future<void>.delayed(initialPromptWait),
      ]);
      if (isActive() && initialPromptSettle > Duration.zero) {
        await Future<void>.delayed(initialPromptSettle);
      }
    } finally {
      if (identical(run.cancelActiveStep, cancelStep)) {
        run.cancelActiveStep = null;
      }
      session.removeOutputListener(onChunk);
    }
  }

  /// Runs an interactive/macro snippet (or a PTY-only transport like Mosh)
  /// through `snippet.runInTerm`.
  ///
  /// Uses OSC 133 shell integration when available to observe completion and
  /// exit status; otherwise reports [BatchStepOutcome.sentUnconfirmed] rather
  /// than fabricating a zero exit code.
  Future<({BatchStepOutcome outcome, int? exitCode})> _runInteractivePtyStep({
    required HostBatchRun run,
    required TerminalSession session,
    required ShellSession shell,
    required Snippet snippet,
    required String? secretPwd,
    required bool Function() isActive,
  }) async {
    final cancelled = Completer<void>();
    final input = run._stepInput;

    void onOutput(String chunk) {
      if (!isActive()) return;
      _updatePreviewLine(run, chunk, secretPwd);
    }

    void cancelStep() {
      if (!cancelled.isCompleted) cancelled.complete();
    }

    run.cancelActiveStep = cancelStep;
    session.addOutputListener(onOutput);
    try {
      final singleCommand = canObserveSinglePtyCommand(snippet, run.spi);
      return await observeOsc133PtyStep(
        shellStatus: session.status.shell,
        sendInput: () async {
          input.typed = await snippet.runInTerm(
            session.terminal,
            run.spi,
            autoEnter: true,
            typeWith: session.typeAsApp,
            alive: () => isActive() && identical(session.foreground, shell),
          );
        },
        shellDone: shell.done,
        cancelled: cancelled.future,
        isAlive: () =>
            isActive() &&
            !cancelled.isCompleted &&
            identical(session.foreground, shell),
        expectSingleCommand: singleCommand,
        policy: osc133Policy,
      );
    } finally {
      if (identical(run.cancelActiveStep, cancelStep)) {
        run.cancelActiveStep = null;
      }
      session.removeOutputListener(onOutput);
    }
  }
}
