import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart'
    show SSHChannelOpenError, SSHChannelRequestError;
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/monitor/detached_run.dart';
import 'package:server_box/core/monitor/terminal.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/app/tab.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/model/terminal/shell_backend.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/terminal.dart';
import 'package:server_box/data/terminal/persistent_shell.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/view/page/ssh/present_server.dart';
import 'package:server_box/view/page/ssh/snippet_run.dart';
import 'package:server_box/view/page/ssh/widget/mosh_status_banner.dart';
import 'package:server_box/view/page/ssh/widget/terminal_header.dart';
import 'package:server_box/view/page/ssh/widget/terminal_shortcuts.dart';
import 'package:server_box/view/widget/server_picker.dart';
import 'package:server_box/view/widget/terminal_look_scope.dart';
import 'package:xterm_plus/core.dart' show ProgramStatusRecords;
import 'package:xterm_plus/ui.dart' hide TerminalThemes;

/// Whether [error] from `SSHClient.execute` proves the remote side refused to
/// open or launch the exec channel before running the command.
@visibleForTesting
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
@visibleForTesting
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
@visibleForTesting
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

/// Outcome of executing a single snippet step on one host.
@visibleForTesting
enum BatchStepOutcome { ok, sentUnconfirmed, failed }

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

/// Picks one or more target servers and runs [snippets] on them.
///
/// A single snippet on a single server opens the existing [SnippetRunPage].
/// Multiple snippets or multiple servers open a confirmation sheet followed by
/// [SnippetBatchRunPage].
Future<void> launchSnippetsRun(
  BuildContext context,
  WidgetRef ref,
  List<Snippet> snippets,
) async {
  if (snippets.isEmpty) return;
  if (ref.read(serversProvider).servers.isEmpty) {
    Toast.show(libL10n.empty);
    return;
  }
  final chosen = await pickServers(
    context,
    title: libL10n.server,
    clearable: true,
  );
  if (chosen == null || chosen.isEmpty || !context.mounted) return;

  if (snippets.length == 1 && chosen.length == 1) {
    unawaited(
      SnippetRunPage.route.go(
        context,
        SnippetRunPageArgs(spi: chosen.single, snippet: snippets.single),
      ),
    );
    return;
  }

  final confirmed = await _showBatchConfirmSheet(
    context,
    snippets: snippets,
    servers: chosen,
  );
  if (confirmed == null || !context.mounted) return;

  unawaited(
    SnippetBatchRunPage.route.go(
      context,
      SnippetBatchRunPageArgs(
        snippets: snippets,
        servers: chosen,
        stopOnError: confirmed.stopOnError,
      ),
    ),
  );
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

Future<({bool stopOnError})?> _showBatchConfirmSheet(
  BuildContext context, {
  required List<Snippet> snippets,
  required List<Spi> servers,
}) {
  final errors = validateSnippetBatchMatrix(snippets, servers);
  final runnableCount = servers.length - errors.length;
  final stopOnError = ValueNotifier<bool>(true);

  return context.showSheet<({bool stopOnError})>(
    title: l10n.snippetBatchConfirmTitle(snippets.length, servers.length),
    child: DisposeWith(
      notifiers: [stopOnError],
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.snippetBatchOrder,
                style: UIs.text12Grey.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              for (var i = 0; i < snippets.length; i++) ...[
                _BatchConfirmSnippetRow(index: i + 1, snippet: snippets[i]),
                if (i + 1 < snippets.length) const SizedBox(height: 5),
              ],
              const SizedBox(height: 12),
              Text(
                '${libL10n.server} (${servers.length})',
                style: UIs.text12Grey.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final spi in servers)
                    _BatchConfirmHostChip(
                      spi: spi,
                      error: errors[spi.id]?.message,
                    ),
                ],
              ),
              if (snippets.length > 1) ...[
                const SizedBox(height: 12),
                ValBuilder(
                  listenable: stopOnError,
                  builder: (stop) => MergeSemantics(
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      dense: true,
                      title: Text(
                        l10n.snippetBatchStopOnError,
                        style: const TextStyle(fontSize: 13),
                      ),
                      trailing: ExcludeFocus(
                        child: SwitchX(
                          value: stop,
                          onChanged: (v) => stopOnError.value = v,
                        ),
                      ),
                      onTap: () => stopOnError.value = !stop,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
    actions: [
      Btn.cancel(),
      FilledButton.icon(
        onPressed: runnableCount > 0
            ? () => context.popSheet((stopOnError: stopOnError.value))
            : null,
        icon: const Icon(Icons.play_arrow_rounded, size: 17),
        label: Text('${libL10n.run} ($runnableCount)'),
      ),
    ],
  );
}

class _BatchConfirmSnippetRow extends StatelessWidget {
  const _BatchConfirmSnippetRow({
    required this.index,
    required this.snippet,
  });

  final int index;
  final Snippet snippet;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final firstLine = snippet.script
        .split('\n')
        .map((e) => e.trim())
        .firstWhere((e) => e.isNotEmpty, orElse: () => '');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Container(
            width: 20,
            height: 20,
            decoration: BoxDecoration(
              color: scheme.primary,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: Text(
              '$index',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: scheme.onPrimary,
              ),
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  snippet.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (firstLine.isNotEmpty)
                  Text(
                    firstLine,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: UIs.text11Grey.copyWith(fontFamily: 'monospace'),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _BatchConfirmHostChip extends StatelessWidget {
  const _BatchConfirmHostChip({required this.spi, this.error});

  final Spi spi;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasErr = error != null;
    return Tooltip(
      message: error ?? '',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: hasErr ? scheme.errorContainer : scheme.secondaryContainer,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasErr) ...[
              Icon(
                Icons.error_outline_rounded,
                size: 13,
                color: scheme.onErrorContainer,
              ),
              const SizedBox(width: 4),
            ],
            Flexible(
              child: Text(
                hasErr ? '${spi.name} · $error' : spi.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: hasErr
                      ? scheme.onErrorContainer
                      : scheme.onSecondaryContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final class SnippetBatchRunPageArgs {
  const SnippetBatchRunPageArgs({
    required this.snippets,
    required this.servers,
    this.stopOnError = true,
  });

  final List<Snippet> snippets;
  final List<Spi> servers;
  final bool stopOnError;
}

enum _BatchHostStatus { queued, running, done, failed }

enum _BatchStepStatus { queued, running, ok, sent, failed, skipped }

enum _BatchFilter { all, running, done, failed }

/// One step's input, its own object so that a snippet still waiting out a
/// `${sleep}` answers for the step that typed it and no later one.
final class _StepInput {
  /// Whether all of it reached the shell.
  bool typed = false;
}

final class _HostBatchRun {
  _HostBatchRun({
    required this.spi,
    required int stepCount,
  }) : stepStates = List<_BatchStepStatus>.filled(
         stepCount,
         _BatchStepStatus.queued,
       );

  final Spi spi;
  TerminalSession? session;
  _BatchHostStatus status = _BatchHostStatus.queued;
  int stepIndex = 0;
  final List<_BatchStepStatus> stepStates;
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
  var stepInput = _StepInput();

  void cancelStep() {
    final cancel = cancelActiveStep;
    cancelActiveStep = null;
    cancel?.call();
  }

  void closeSessionIfOwned({bool defer = false}) {
    cancelStep();
    final old = session;
    session = null;
    if (old == null || handedOver) return;
    if (defer) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.close());
    } else {
      old.close();
    }
  }
}

/// Runs one or more snippets sequentially across multiple servers with bounded
/// concurrency, live status filtering, per-host terminal output, and handoff.
class SnippetBatchRunPage extends ConsumerStatefulWidget {
  const SnippetBatchRunPage({super.key, required this.args});

  final SnippetBatchRunPageArgs args;

  @override
  ConsumerState<SnippetBatchRunPage> createState() =>
      _SnippetBatchRunPageState();

  static const route = AppRouteArg<void, SnippetBatchRunPageArgs>(
    page: SnippetBatchRunPage.new,
    path: '/snippets/batch-run',
  );
}

class _SnippetBatchRunPageState extends ConsumerState<SnippetBatchRunPage> {
  static const _maxConcurrent = 4;
  static const _wideBreakpoint = 720.0;

  late final Map<String, _HostBatchRun> _runs = {
    for (final spi in widget.args.servers)
      spi.id: _HostBatchRun(spi: spi, stepCount: widget.args.snippets.length),
  };

  final _controllers = <String, TerminalController>{};
  final _focusNodes = <String, FocusNode>{};
  final _termKeys = <String, GlobalKey<TerminalViewState>>{};
  final _ctrlACHandlers = <String, TerminalCtrlACHandler>{};

  late String? _activeServerId = widget.args.servers.firstOrNull?.id;
  _BatchFilter _filter = _BatchFilter.all;
  bool _mobileShowDetail = false;
  bool _running = false;
  int _batchEpoch = 0;
  Timer? _elapsedTicker;

  @override
  void initState() {
    super.initState();
    for (final spi in widget.args.servers) {
      _controllers[spi.id] = TerminalController();
      _focusNodes[spi.id] = FocusNode();
      _termKeys[spi.id] = GlobalKey<TerminalViewState>();
      _ctrlACHandlers[spi.id] = TerminalCtrlACHandler();
    }
    if (widget.args.servers.isNotEmpty && widget.args.snippets.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_startHosts(widget.args.servers));
      });
    }
  }

  @override
  void dispose() {
    _elapsedTicker?.cancel();
    for (final run in _runs.values) {
      run.cancelled = true;
      run.stopwatch.stop();
      run.closeSessionIfOwned();
    }
    for (final c in _controllers.values) {
      c.dispose();
    }
    for (final f in _focusNodes.values) {
      f.dispose();
    }
    for (final h in _ctrlACHandlers.values) {
      h.dispose();
    }
    super.dispose();
  }

  /// Whether any host is still running or waiting for its turn.
  bool get _anyUnfinished => _runs.values.any(
    (r) =>
        r.status == _BatchHostStatus.running ||
        r.status == _BatchHostStatus.queued,
  );

  void _ensureTicker() {
    _elapsedTicker ??= Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!mounted) return;
      var anyRunning = false;
      for (final run in _runs.values) {
        if (run.stopwatch.isRunning) {
          run.elapsed = run.stopwatch.elapsed;
          anyRunning = true;
        }
      }
      if (!anyRunning) {
        _elapsedTicker?.cancel();
        _elapsedTicker = null;
      }
      setState(() {});
    });
  }

  Future<void> _startHosts(List<Spi> targets) async {
    if (targets.isEmpty || widget.args.snippets.isEmpty) return;
    final epoch = ++_batchEpoch;
    final errors = validateSnippetBatchMatrix(widget.args.snippets, targets);

    final queue = <_HostBatchRun>[];
    for (final spi in targets) {
      final run = _runs[spi.id];
      if (run == null) continue;
      // Defer closing the previous session until after the frame so any
      // mounted TerminalView / MoshStatusBanner detaches before disposal.
      run.closeSessionIfOwned(defer: true);
      _controllers[spi.id]?.clearSelection();
      run.handedOver = false;
      run.handingOver = false;
      run.handedOverText = null;
      run.cancelled = false;
      run.generation += 1;
      run.stepIndex = 0;
      run.stopwatch
        ..stop()
        ..reset();
      run.elapsed = Duration.zero;
      for (var i = 0; i < run.stepStates.length; i++) {
        run.stepStates[i] = _BatchStepStatus.queued;
      }

      final session = TerminalSession(source: ServerSource(spi));
      run.session = session;

      final validationErr = errors[spi.id];
      if (validationErr != null) {
        run.status = _BatchHostStatus.failed;
        run.stepIndex = validationErr.stepIndex;
        for (var i = 0; i < run.stepStates.length; i++) {
          run.stepStates[i] = i == validationErr.stepIndex
              ? _BatchStepStatus.failed
              : _BatchStepStatus.skipped;
        }
        run.lastLine = validationErr.message;
        session.writeLn('${libL10n.fail}: ${validationErr.message}');
      } else {
        run.status = _BatchHostStatus.queued;
        run.lastLine = l10n.snippetBatchQueued;
        queue.add(run);
      }
    }

    setState(() => _running = queue.isNotEmpty);
    if (queue.isEmpty) return;
    _ensureTicker();

    var cursor = 0;
    Future<void> worker() async {
      while (mounted && _batchEpoch == epoch) {
        if (cursor >= queue.length) return;
        final run = queue[cursor++];
        if (run.cancelled || _batchEpoch != epoch) return;
        await _executeHost(run, epoch: epoch, gen: run.generation);
      }
    }

    final workerCount =
        queue.length < _maxConcurrent ? queue.length : _maxConcurrent;
    await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
    if (!mounted || _batchEpoch != epoch) return;
    setState(() {
      _running = _anyUnfinished;
    });
  }

  Future<void> _executeHost(
    _HostBatchRun run, {
    required int epoch,
    required int gen,
  }) async {
    final session = run.session;
    if (session == null || session.isClosed) return;
    final secretPwd = SpiRouteQuery.primarySshCredentialOf(run.spi)?.pwd;

    bool isActive() =>
        mounted &&
        !run.cancelled &&
        !run.handedOver &&
        run.generation == gen &&
        _batchEpoch == epoch &&
        !session.isClosed;

    void refresh() {
      if (mounted) setState(() {});
    }

    run.status = _BatchHostStatus.running;
    run.lastLine = l10n.waitConnection;
    run.stopwatch
      ..reset()
      ..start();
    refresh();

    final server = ref.readPresentServer(run.spi.id);
    final granted = server?.agentAccess;
    final agentCapabilities = server?.agentCapabilities;
    final activeTransport = server?.activeTransport;
    final fallbackTransport = SpiRouteQuery.fallbackTransportOf(run.spi);

    session.adopt(
      server?.client,
      granted: granted,
      agentCapabilities: agentCapabilities,
      activeTransport: activeTransport,
      viaHop: server?.clientViaHop ?? false,
      activeRouteNodeId: server?.activeRouteNodeId,
    );
    var usedAdoptedBackend = session.backend != null;

    void onAgentCaps(MonitorCapabilities caps) {
      if (!isActive() || ref.readPresentServer(run.spi.id) == null) return;
      ref
          .read(serverProvider(run.spi.id).notifier)
          .recordAgentCapabilities(run.spi, caps);
    }

    void onTransport(
      ServerTransport transport, {
      Set<ServerTransport> excluded = const {},
    }) {
      if (!isActive() || ref.readPresentServer(run.spi.id) == null) return;
      ref
          .read(serverProvider(run.spi.id).notifier)
          .recordActiveTransport(
            run.spi,
            transport,
            primaryFailed:
                transport == fallbackTransport &&
                (excluded.isNotEmpty || activeTransport != fallbackTransport),
          );
    }

    /// Establishes a healthy backend connection, failing over across configured
    /// transports only BEFORE a command is dispatched so non-idempotent scripts
    /// are never executed twice.
    Future<void> ensureReachableBackend({
      bool checkAdoptedHealth = false,
    }) async {
      final excluded = <ServerTransport>{};
      while (true) {
        try {
          if (session.backend == null || session.backend!.isClosed) {
            session.writeLn(l10n.waitConnection);
            await session.connect(
              granted: granted,
              agentCapabilities: agentCapabilities,
              activeTransport: activeTransport,
              excludeTransports: excluded,
              context: mounted ? context : null,
              onAgentCapabilities: onAgentCaps,
              onTransportConnected: (t) =>
                  onTransport(t, excluded: excluded),
            );
            usedAdoptedBackend = false;
            return;
          }
          if (checkAdoptedHealth && usedAdoptedBackend) {
            await session.backend!.ping().timeout(const Duration(seconds: 2));
          }
          return;
        } catch (e) {
          if (!isActive() ||
              isTransportFailoverBlocked(e) ||
              e is TimeoutException ||
              (e is MonitorHttpErr &&
                  e.type == MonitorHttpErrType.invalidResponse)) {
            rethrow;
          }
          final failedTransport = session.backendTransport;
          if (usedAdoptedBackend) {
            usedAdoptedBackend = false;
            session.dropBackend(alive: false);
            continue;
          }
          if (fallbackTransport != null &&
              failedTransport != null &&
              excluded.add(failedTransport)) {
            final remaining = SpiRouteQuery.orderedTransportsOf(
              run.spi,
              allowed: const {
                ServerTransport.ssh,
                ServerTransport.monitorHttp,
              }.difference(excluded),
            );
            if (remaining.isNotEmpty) {
              session.dropBackend(alive: false);
              continue;
            }
          }
          rethrow;
        }
      }
    }

    /// Runs a pre-execution channel setup ([action], e.g. `openShell` or SSH
    /// `execute` channel open). Retries once on a fresh dedicated connection
    /// only when an adopted shared backend fails with a retryable error
    /// ([canRetryError] restricts `execute` to explicit pre-launch refusals so
    /// a post-send disconnect never dispatches a non-idempotent command twice).
    Future<T> openChannelRecoveringAdopted<T>(
      Future<T> Function() action, {
      bool Function(Object error)? canRetryError,
    }) async {
      await ensureReachableBackend();
      try {
        return await action();
      } catch (e) {
        if (!isActive() ||
            !usedAdoptedBackend ||
            isTransportFailoverBlocked(e) ||
            (canRetryError != null && !canRetryError(e))) {
          rethrow;
        }
        var backendAlive = false;
        final current = session.backend;
        if (current != null && !current.isClosed) {
          try {
            await current.ping().timeout(const Duration(seconds: 2));
            backendAlive = true;
          } catch (_) {
            backendAlive = false;
          }
        }
        if (!isActive()) rethrow;
        usedAdoptedBackend = false;
        session.dropBackend(alive: backendAlive);
        await ensureReachableBackend();
        if (!isActive()) throw const TerminalSessionClosed();
        return await action();
      }
    }

    try {
      await ensureReachableBackend(checkAdoptedHealth: true);
      if (!isActive()) return;

      ShellSession? ptyShell;
      Future<ShellSession?> ensurePtyShell() async {
        if (ptyShell != null && identical(session.foreground, ptyShell)) {
          return ptyShell;
        }
        final opened = await openChannelRecoveringAdopted(
          () => session.openShell(),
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
      for (var i = 0; i < widget.args.snippets.length; i++) {
        if (!isActive()) return;
        final snippet = widget.args.snippets[i];
        run.stepIndex = i;
        run.stepStates[i] = _BatchStepStatus.running;
        run.stepInput = _StepInput();
        run.lastLine = snippet.name;
        refresh();

        if (widget.args.snippets.length > 1) {
          session.writeLn('\r\n# [${i + 1}/${widget.args.snippets.length}] ${snippet.name}');
        }

        final ({BatchStepOutcome outcome, int? exitCode}) stepResult;
        if (!snippet.hasControlMacros &&
            (session.canExec || session.backend is MonitorShellBackend)) {
          stepResult = await _runNonInteractiveStep(
            run: run,
            session: session,
            snippet: snippet,
            secretPwd: secretPwd,
            openChannelRecoveringAdopted: openChannelRecoveringAdopted,
            ensureReachableBackend: ensureReachableBackend,
            isActive: isActive,
          );
        } else {
          final shell = await ensurePtyShell();
          if (shell == null) {
            if (!isActive()) return;
            session.writeLn(libL10n.fail);
            _markHostFailed(run, libL10n.fail);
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
            run.stepStates[i] = _BatchStepStatus.ok;
          case BatchStepOutcome.sentUnconfirmed:
            run.stepStates[i] = _BatchStepStatus.sent;
            // Without an observable completion/exit signal, avoid typing
            // subsequent snippets into an interactive command still running
            // when stop-on-error is enabled. Mark the host failed so skipped
            // steps are not reported as a full success and remain retryable.
            if (widget.args.stopOnError &&
                i + 1 < widget.args.snippets.length) {
              anyStepFailed = true;
              for (var k = i + 1; k < run.stepStates.length; k++) {
                run.stepStates[k] = _BatchStepStatus.skipped;
              }
              run.lastLine = l10n.snippetBatchSent;
              refresh();
              i = widget.args.snippets.length;
              break;
            }
          case BatchStepOutcome.failed:
            anyStepFailed = true;
            run.stepStates[i] = _BatchStepStatus.failed;
            if (stepResult.exitCode != null) {
              run.lastLine = 'exit ${stepResult.exitCode}';
            }
            if (widget.args.stopOnError) {
              for (var k = i + 1; k < run.stepStates.length; k++) {
                run.stepStates[k] = _BatchStepStatus.skipped;
              }
              refresh();
              i = widget.args.snippets.length;
              break;
            }
        }
        refresh();
      }

      if (!isActive()) return;
      run.stopwatch.stop();
      run.elapsed = run.stopwatch.elapsed;
      run.status = anyStepFailed
          ? _BatchHostStatus.failed
          : _BatchHostStatus.done;
      refresh();
    } on TerminalSessionClosed {
      return;
    } catch (e, st) {
      Loggers.app.warning('Batch snippet run failed on ${run.spi.name}', e, st);
      if (!isActive()) return;
      final safeErr = redactSecretText('$e', secretPwd);
      session.writeLn('${libL10n.fail}: $safeErr');
      _markHostFailed(run, safeErr);
    }
  }

  void _markHostFailed(_HostBatchRun run, String reason) {
    run.stopwatch.stop();
    run.elapsed = run.stopwatch.elapsed;
    run.status = _BatchHostStatus.failed;
    if (run.stepIndex < run.stepStates.length &&
        run.stepStates[run.stepIndex] != _BatchStepStatus.ok) {
      run.stepStates[run.stepIndex] = _BatchStepStatus.failed;
    }
    for (var k = run.stepIndex + 1; k < run.stepStates.length; k++) {
      if (run.stepStates[k] == _BatchStepStatus.queued) {
        run.stepStates[k] = _BatchStepStatus.skipped;
      }
    }
    run.lastLine = reason;
    if (mounted) setState(() {});
  }

  void _updatePreviewLine(
    _HostBatchRun run,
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
    required _HostBatchRun run,
    required TerminalSession session,
    required Snippet snippet,
    required String? secretPwd,
    required Future<T> Function<T>(
      Future<T> Function(), {
      bool Function(Object error)? canRetryError,
    })
    openChannelRecoveringAdopted,
    required Future<void> Function({bool checkAdoptedHealth})
    ensureReachableBackend,
    required bool Function() isActive,
  }) async {
    final expanded = snippet.fmtWithSpi(run.spi);
    final cancelled = Completer<void>();
    ShellSession? activeExecShell;
    run.cancelActiveStep = () {
      activeExecShell?.close();
      if (!cancelled.isCompleted) cancelled.complete();
    };

    try {
      await ensureReachableBackend();
      if (!isActive() || cancelled.isCompleted) {
        return (outcome: BatchStepOutcome.failed, exitCode: null);
      }

      // What a step prints, on the terminal and in the preview, as it comes.
      ({void Function(List<int> bytes) add, void Function() close}) outputWriter() {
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
            monitor.runScript(expanded, onOutput: output.add, cancel: cancelled.future),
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

      final execShell = await openChannelRecoveringAdopted(
        () => session.execute(expanded),
        canRetryError: isPreLaunchExecRefusal,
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
          await Future.wait(streamDrains)
              .timeout(const Duration(milliseconds: 250), onTimeout: () => []);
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
      run.cancelActiveStep = null;
    }
  }

  Future<void> _waitForInitialPrompt(
    _HostBatchRun run,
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

    run.cancelActiveStep = () {
      if (!gotOutput.isCompleted) gotOutput.complete();
    };
    session.addOutputListener(onChunk);
    try {
      await Future.any([
        gotOutput.future,
        shell.done,
        Future<void>.delayed(const Duration(milliseconds: 800)),
      ]);
      if (isActive()) {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
    } finally {
      run.cancelActiveStep = null;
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
    required _HostBatchRun run,
    required TerminalSession session,
    required ShellSession shell,
    required Snippet snippet,
    required String? secretPwd,
    required bool Function() isActive,
  }) async {
    final cancelled = Completer<void>();
    final input = run.stepInput;

    void onOutput(String chunk) {
      if (!isActive()) return;
      _updatePreviewLine(run, chunk, secretPwd);
    }

    run.cancelActiveStep = () {
      if (!cancelled.isCompleted) cancelled.complete();
    };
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
      );
    } finally {
      run.cancelActiveStep = null;
      session.removeOutputListener(onOutput);
    }
  }

  void _stopAll() {
    _batchEpoch += 1;
    for (final run in _runs.values) {
      if (run.status == _BatchHostStatus.running ||
          run.status == _BatchHostStatus.queued) {
        final wasRunning = run.status == _BatchHostStatus.running;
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
            // Snapshot output and defer closing until after this frame so any
            // mounted TerminalView / MoshStatusBanner detaches cleanly.
            run.handedOverText = session.terminal.buffer.getText().trimRight();
            run.closeSessionIfOwned(defer: true);
          }
        }
        run.status = _BatchHostStatus.failed;
        for (var k = 0; k < run.stepStates.length; k++) {
          if (run.stepStates[k] == _BatchStepStatus.running) {
            run.stepStates[k] = _BatchStepStatus.failed;
          } else if (run.stepStates[k] == _BatchStepStatus.queued) {
            run.stepStates[k] = _BatchStepStatus.skipped;
          }
        }
        run.lastLine = libL10n.stop;
      }
    }
    setState(() => _running = false);
  }

  void _copyOutput(_HostBatchRun run) {
    final text =
        run.handedOverText ?? run.session?.terminal.buffer.getText().trimRight();
    if (text == null || text.isEmpty) {
      Toast.show(libL10n.empty);
      return;
    }
    Pfs.copy(text);
    Toast.success(libL10n.success);
  }

  Future<void> _continueInTerminal(_HostBatchRun run) async {
    final session = run.session;
    if (session == null ||
        session.isClosed ||
        run.handedOver ||
        run.handingOver) {
      return;
    }
    final wasRunning = run.status == _BatchHostStatus.running;
    final gen = run.generation;
    // Snapshot prior output before bindForeground clears the terminal buffer,
    // and stop any background step so nothing races with shell handoff.
    var priorOutput = session.terminal.buffer.getText().trimRight();
    run.handingOver = true;
    run.cancelled = true;
    run.stopwatch.stop();
    run.elapsed = run.stopwatch.elapsed;
    run.cancelStep();
    setState(() {});

    String? handoffFailure;
    try {
      // If this host used non-interactive exec channels, open an interactive
      // shell on the existing backend and replay scrollback into it.
      if (session.foreground == null) {
        if (session.backend == null || session.backend!.isClosed) {
          handoffFailure = libL10n.fail;
          return;
        }
        final shell = await session.openShell();
        if (!mounted ||
            run.generation != gen ||
            !identical(run.session, session) ||
            session.isClosed ||
            run.handedOver) {
          shell?.close();
          return;
        }
        if (shell == null) {
          handoffFailure = libL10n.fail;
          Toast.error(libL10n.fail);
          return;
        }
        priorOutput = _bindForegroundPreservingOutput(session, shell);
      }
      if (!mounted ||
          run.generation != gen ||
          !identical(run.session, session) ||
          session.isClosed ||
          session.foreground == null) {
        handoffFailure = libL10n.fail;
        return;
      }

      run.handedOverText = priorOutput;
      run.handedOver = true;
      // Detach immediately so this page never mounts a second TerminalView on
      // the handed-over session or touches its notifiers after it is closed.
      run.session = null;
      if (run.status == _BatchHostStatus.running) {
        run.status = _BatchHostStatus.done;
        for (var k = 0; k < run.stepStates.length; k++) {
          run.stepStates[k] = switch (run.stepStates[k]) {
            _BatchStepStatus.running =>
              run.stepInput.typed ? _BatchStepStatus.sent : _BatchStepStatus.failed,
            _BatchStepStatus.queued => _BatchStepStatus.skipped,
            final settled => settled,
          };
        }
      }

      ref
          .read(terminalRequestsProvider.notifier)
          .add(run.spi, session: session);
      ref.read(homeTabRequestProvider.notifier).go(AppTab.ssh);
      if (_anyUnfinished) {
        // Leaving would end every other host's run with this page: the
        // terminal is on the tab under it once they finish.
        run.handingOver = false;
        setState(() {});
        Toast.success(libL10n.success);
      } else {
        context.pop();
      }
    } catch (e) {
      handoffFailure = '$e';
      if (mounted &&
          run.generation == gen &&
          identical(run.session, session) &&
          !session.isClosed) {
        Toast.error('$e');
      }
    } finally {
      if (!run.handedOver && run.generation == gen) {
        run.handingOver = false;
        if (wasRunning && run.status == _BatchHostStatus.running) {
          _markHostFailed(run, handoffFailure ?? libL10n.fail);
        }
        if (mounted) {
          setState(() {
            _running = _anyUnfinished;
          });
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final allRuns = [for (final spi in widget.args.servers) _runs[spi.id]!];
    if (allRuns.isEmpty || widget.args.snippets.isEmpty) {
      return Scaffold(
        appBar: CustomAppBar(title: Text(libL10n.snippet)),
        body: Center(
          child: EmptyPane(icon: Icons.dns_outlined, label: libL10n.empty),
        ),
      );
    }

    final runningCount = allRuns
        .where(
          (r) =>
              r.status == _BatchHostStatus.running ||
              r.status == _BatchHostStatus.queued,
        )
        .length;
    final doneCount = allRuns
        .where((r) => r.status == _BatchHostStatus.done)
        .length;
    final failedCount = allRuns
        .where((r) => r.status == _BatchHostStatus.failed)
        .length;
    final finishedRatio = (doneCount + failedCount) / allRuns.length;

    // Fall back to `all` when the previously selected status group empties out.
    final effectiveFilter = switch (_filter) {
      _BatchFilter.running when runningCount == 0 => _BatchFilter.all,
      _BatchFilter.failed when failedCount == 0 => _BatchFilter.all,
      _ => _filter,
    };

    final visibleRuns = [
      for (final r in allRuns)
        if (effectiveFilter == _BatchFilter.all ||
            (effectiveFilter == _BatchFilter.running &&
                (r.status == _BatchHostStatus.running ||
                    r.status == _BatchHostStatus.queued)) ||
            (effectiveFilter == _BatchFilter.done &&
                r.status == _BatchHostStatus.done) ||
            (effectiveFilter == _BatchFilter.failed &&
                r.status == _BatchHostStatus.failed))
          r,
    ];
    final activeRun =
        (_activeServerId == null ? null : _runs[_activeServerId]) ??
        allRuns.first;

    return LayoutBuilder(
      builder: (context, cons) {
        final wide = cons.maxWidth >= _wideBreakpoint;
        final showMobileDetail = !wide && _mobileShowDetail;
        final title = showMobileDetail
            ? activeRun.spi.name
            : (widget.args.snippets.length == 1
                  ? widget.args.snippets.single.name
                  : l10n.snippetBatchConfirmTitle(
                      widget.args.snippets.length,
                      widget.args.servers.length,
                    ));

        return PopScope(
          canPop: !showMobileDetail,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && showMobileDetail) {
              setState(() => _mobileShowDetail = false);
            }
          },
          child: Scaffold(
            appBar: CustomAppBar(
              leading: showMobileDetail
                  ? Btn.icon(
                      icon: const Icon(Icons.arrow_back_rounded),
                      text: l10n.back,
                      onTap: () => setState(() => _mobileShowDetail = false),
                    )
                  : null,
              title: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              centerTitle: false,
              actions: showMobileDetail
                  ? _buildDetailActions(activeRun)
                  : _buildGlobalActions(failedCount),
            ),
            body: Column(
              children: [
                if (!showMobileDetail) ...[
                  LinearProgressIndicator(
                    value: _running && finishedRatio == 0 ? null : finishedRatio,
                    minHeight: 2.5,
                  ),
                  _buildFilterBar(
                    activeFilter: effectiveFilter,
                    total: allRuns.length,
                    runningCount: runningCount,
                    doneCount: doneCount,
                    failedCount: failedCount,
                  ),
                  Divider(
                    height: Hairline.thickness,
                    thickness: Hairline.thickness,
                    color: Hairline.color(context),
                  ),
                ],
                Expanded(
                  child: wide
                      ? Row(
                          children: [
                            SizedBox(
                              width: 310,
                              child: _buildHostList(
                                visibleRuns,
                                activeId: activeRun.spi.id,
                                wide: true,
                              ),
                            ),
                            VerticalDivider(
                              width: Hairline.thickness,
                              thickness: Hairline.thickness,
                              color: Hairline.color(context),
                            ),
                            Expanded(
                              child: _buildDetailPane(activeRun, wide: true),
                            ),
                          ],
                        )
                      : showMobileDetail
                      ? _buildDetailPane(activeRun, wide: false)
                      : _buildHostList(
                          visibleRuns,
                          activeId: activeRun.spi.id,
                          wide: false,
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  List<Widget> _buildGlobalActions(int failedCount) {
    final scheme = Theme.of(context).colorScheme;
    if (_running) {
      return [
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 8),
          child: FilledButton.tonalIcon(
            onPressed: _stopAll,
            style: FilledButton.styleFrom(
              foregroundColor: scheme.error,
              visualDensity: VisualDensity.compact,
            ),
            icon: const Icon(Icons.stop_rounded, size: 17),
            label: Text(libL10n.stop),
          ),
        ),
      ];
    }
    return [
      if (failedCount > 0)
        Btn.text(
          text: '${l10n.snippetBatchRetryFailed} ($failedCount)',
          onTap: () {
            final failedServers = [
              for (final spi in widget.args.servers)
                if (_runs[spi.id]?.status == _BatchHostStatus.failed) spi,
            ];
            unawaited(_startHosts(failedServers));
          },
        ),
      Btn.icon(
        text: l10n.snippetRunAgain,
        icon: const Icon(Icons.refresh_rounded, size: 19),
        onTap: () => unawaited(_startHosts(widget.args.servers)),
      ),
      const SizedBox(width: 4),
    ];
  }

  List<Widget> _buildDetailActions(_HostBatchRun run) {
    final sess = run.session;
    final canContinue =
        !run.handedOver &&
        !run.handingOver &&
        run.status != _BatchHostStatus.queued &&
        sess != null &&
        !sess.isClosed &&
        (sess.foreground != null ||
            (sess.backend != null && !sess.backend!.isClosed));
    return [
      if (!_running && run.status == _BatchHostStatus.failed)
        Btn.text(
          text: libL10n.retry,
          onTap: () => unawaited(_startHosts([run.spi])),
        ),
      Btn.icon(
        text: libL10n.copy,
        icon: const Icon(Icons.copy_rounded, size: 18),
        onTap: () => _copyOutput(run),
      ),
      Btn.text(
        text: l10n.continueInTerminal,
        onTap: canContinue ? () => unawaited(_continueInTerminal(run)) : null,
      ),
    ];
  }

  Widget _buildFilterBar({
    required _BatchFilter activeFilter,
    required int total,
    required int runningCount,
    required int doneCount,
    required int failedCount,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: EdgeFadeRow(
        child: Row(
          spacing: 6,
          children: [
            _FilterChip(
              label: '${libL10n.all} $total',
              selected: activeFilter == _BatchFilter.all,
              onTap: () => setState(() => _filter = _BatchFilter.all),
            ),
            if (runningCount > 0)
              _FilterChip(
                label: '${libL10n.running} $runningCount',
                selected: activeFilter == _BatchFilter.running,
                dotColor: Theme.of(context).colorScheme.primary,
                onTap: () => setState(() => _filter = _BatchFilter.running),
              ),
            _FilterChip(
              label: '${libL10n.success} $doneCount',
              selected: activeFilter == _BatchFilter.done,
              dotColor: context.isDark
                  ? const Color(0xFF4ADE80)
                  : const Color(0xFF15803D),
              onTap: () => setState(() => _filter = _BatchFilter.done),
            ),
            if (failedCount > 0)
              _FilterChip(
                label: '${libL10n.fail} $failedCount',
                selected: activeFilter == _BatchFilter.failed,
                dotColor: Theme.of(context).colorScheme.error,
                onTap: () => setState(() => _filter = _BatchFilter.failed),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildHostList(
    List<_HostBatchRun> runs, {
    required String activeId,
    required bool wide,
  }) {
    if (runs.isEmpty) {
      return Center(
        child: EmptyPane(icon: Icons.dns_outlined, label: libL10n.empty),
      );
    }
    final scheme = Theme.of(context).colorScheme;
    return ListView.separated(
      padding: const EdgeInsets.all(8),
      itemCount: runs.length,
      separatorBuilder: (_, _) => const SizedBox(height: 5),
      itemBuilder: (context, index) {
        final run = runs[index];
        final selected = wide && run.spi.id == activeId;
        final color = _statusColor(context, run.status);
        final elapsedSec = (run.elapsed.inMilliseconds / 1000).toStringAsFixed(
          1,
        );
        final curSnippet =
            widget.args.snippets[run.stepIndex.clamp(
              0,
              widget.args.snippets.length - 1,
            )];
        return Material(
          color: selected
              ? scheme.secondaryContainer.withValues(alpha: 0.45)
              : scheme.surfaceContainer,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(11),
            side: BorderSide(
              color: selected
                  ? scheme.primary.withValues(alpha: 0.5)
                  : Colors.transparent,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => setState(() {
              _activeServerId = run.spi.id;
              if (!wide) _mobileShowDetail = true;
            }),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: color,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          run.spi.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (run.elapsed > Duration.zero)
                        Text(
                          '${elapsedSec}s',
                          style: UIs.text11Grey.copyWith(
                            fontFamily: 'monospace',
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                    ],
                  ),
                  if (widget.args.snippets.length > 1) ...[
                    const SizedBox(height: 3),
                    Text(
                      '${run.stepIndex + 1}/${widget.args.snippets.length} · ${curSnippet.name}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: UIs.text11Grey,
                    ),
                  ],
                  if (run.lastLine.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      run.lastLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: UIs.text11Grey.copyWith(
                        fontFamily: 'monospace',
                        color: run.status == _BatchHostStatus.failed
                            ? scheme.error
                            : null,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildDetailPane(_HostBatchRun run, {required bool wide}) {
    final addr = SpiRouteQuery.displayAddrOf(run.spi);
    final rawSession = run.session;
    final session =
        (run.handedOver || rawSession == null || rawSession.isClosed)
        ? null
        : rawSession;
    final controller = _controllers[run.spi.id]!;
    final focusNode = _focusNodes[run.spi.id]!;
    final termKey = _termKeys[run.spi.id]!;
    final ctrlAC = _ctrlACHandlers[run.spi.id]!;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wide) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
            child: Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: _statusColor(context, run.status),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          run.spi.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (addr.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            addr,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: UIs.text11Grey.copyWith(
                              fontFamily: 'monospace',
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                ..._buildDetailActions(run),
              ],
            ),
          ),
          Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: Hairline.color(context),
          ),
        ],
        if (widget.args.snippets.length > 1) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            child: EdgeFadeRow(
              child: Row(
                spacing: 6,
                children: [
                  for (var i = 0; i < widget.args.snippets.length; i++)
                    _StepStatusPill(
                      index: i + 1,
                      name: widget.args.snippets[i].name,
                      status: run.stepStates[i],
                    ),
                ],
              ),
            ),
          ),
          Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: Hairline.color(context),
          ),
        ],
        Expanded(
          child: session == null
              ? SingleChildScrollView(
                  padding: const EdgeInsets.all(14),
                  child: SelectableText(
                    run.handedOverText ?? libL10n.empty,
                    style: UIs.text12Grey.copyWith(fontFamily: 'monospace'),
                  ),
                )
              : TerminalLookScope(
                  builder: (context, look) => ColoredBox(
                    color: look.opaqueBackground,
                    child: Stack(
                      children: [
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 6,
                          ),
                          child: KeyedSubtree(
                            key: ValueKey((run.spi.id, run.generation)),
                            child: TerminalView(
                              session.terminal,
                              key: termKey,
                              controller: controller,
                              focusNode: focusNode,
                              textStyle: TerminalLook.styleOf(context),
                              theme: look.theme,
                              backgroundOpacity: 0,
                              keyboardType: TextInputType.text,
                              keyboardAppearance: look.brightness,
                              deleteDetection: isMobile,
                              onCopied: () {
                                if (mounted) controller.clearSelection();
                              },
                              onCopyFailed: (e, s) {
                                if (mounted) {
                                  context.showErrSheet(e, s, libL10n.copy);
                                }
                              },
                              onSelectAll: () => termKey
                                  .currentState
                                  ?.laidOutRenderTerminal
                                  ?.selectAll(),
                              onPaste: () => unawaited(
                                pasteIntoTerminal(
                                  termKey: termKey,
                                  isLocal: isLocalHostTerminalSource(
                                    session.source,
                                  ),
                                  shellPath: resolveTerminalFallbackShellPath(
                                    session.source,
                                    session: session,
                                  ),
                                  session: session,
                                ),
                              ),
                              onKeyEvent: (node, event) => ctrlAC.handle(
                                focusNode: node,
                                event: event,
                                controller: controller,
                                termKey: termKey,
                              ),
                              autofocus: false,
                              hideScrollBar: false,
                              predictionOverlay: session.predictionOverlay,
                            ),
                          ),
                        ),
                        Positioned(
                          top: 6,
                          left: 8,
                          right: 8,
                          child: MoshStatusBanner(
                            linkStatus: session.moshLinkStatus,
                            onRebind: () => session.moshSession?.rebind(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        ),
      ],
    );
  }

  Color _statusColor(BuildContext context, _BatchHostStatus status) {
    final scheme = Theme.of(context).colorScheme;
    return switch (status) {
      _BatchHostStatus.queued => scheme.outline,
      _BatchHostStatus.running => scheme.primary,
      _BatchHostStatus.done =>
        context.isDark ? const Color(0xFF4ADE80) : const Color(0xFF15803D),
      _BatchHostStatus.failed => scheme.error,
    };
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.dotColor,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected ? scheme.secondaryContainer : scheme.surfaceContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
        side: BorderSide(
          color: selected
              ? scheme.primary.withValues(alpha: 0.45)
              : Colors.transparent,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (dotColor != null) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: dotColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 5),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected
                      ? scheme.onSecondaryContainer
                      : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StepStatusPill extends StatelessWidget {
  const _StepStatusPill({
    required this.index,
    required this.name,
    required this.status,
  });

  final int index;
  final String name;
  final _BatchStepStatus status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = context.isDark;
    final (bg, fg) = switch (status) {
      _BatchStepStatus.ok => (
        const Color(0xFF22C55E).withValues(alpha: dark ? 0.16 : 0.12),
        dark ? const Color(0xFF4ADE80) : const Color(0xFF15803D),
      ),
      _BatchStepStatus.sent => (
        scheme.tertiaryContainer,
        scheme.onTertiaryContainer,
      ),
      _BatchStepStatus.running => (scheme.secondaryContainer, scheme.primary),
      _BatchStepStatus.failed => (
        scheme.errorContainer,
        scheme.onErrorContainer,
      ),
      _BatchStepStatus.skipped => (
        scheme.surfaceContainer,
        scheme.outline,
      ),
      _BatchStepStatus.queued => (
        scheme.surfaceContainer,
        scheme.onSurfaceVariant,
      ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        switch (status) {
          _BatchStepStatus.skipped =>
            '$index. $name · ${l10n.snippetBatchSkipped}',
          _BatchStepStatus.sent => '$index. $name · ${l10n.snippetBatchSent}',
          _ => '$index. $name',
        },
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          color: fg,
        ),
      ),
    );
  }
}
