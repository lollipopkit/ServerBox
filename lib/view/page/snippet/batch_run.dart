import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/app/tab.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/res/terminal.dart';
import 'package:server_box/data/terminal/snippet_batch_runner.dart';
import 'package:server_box/data/terminal/snippet_batch_utils.dart';
import 'package:server_box/data/terminal/terminal_clipboard_image_paste.dart';
import 'package:server_box/view/page/ssh/present_server.dart';
import 'package:server_box/view/page/ssh/snippet_run.dart';
import 'package:server_box/view/page/ssh/widget/mosh_status_banner.dart';
import 'package:server_box/view/page/ssh/widget/terminal_header.dart';
import 'package:server_box/view/page/ssh/widget/terminal_shortcuts.dart';
import 'package:server_box/view/widget/server_picker.dart';
import 'package:server_box/view/widget/terminal_look_scope.dart';
import 'package:xterm_plus/ui.dart' hide TerminalThemes;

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

enum _BatchFilter { all, running, done, failed }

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
  static const _wideBreakpoint = 720.0;

  late final SnippetBatchRunner _runner = SnippetBatchRunner(
    snippets: widget.args.snippets,
    servers: widget.args.servers,
    stopOnError: widget.args.stopOnError,
    labels: SnippetBatchLabels(
      queued: l10n.snippetBatchQueued,
      waitConnection: l10n.waitConnection,
      fail: libL10n.fail,
      sent: l10n.snippetBatchSent,
      stop: libL10n.stop,
    ),
    onChanged: () {
      if (mounted) setState(() {});
    },
    deferCloseSession: (old) =>
        WidgetsBinding.instance.addPostFrameCallback((_) => old.close()),
    onBeforeRestartHost: (id) => _controllers[id]?.clearSelection(),
    resolveHostHints: (spi, {required isActive}) {
      final hints = ref.presentServerTerminalHints(
        spi,
        isActive: () => mounted && isActive(),
      );
      return SnippetBatchHostHints(
        granted: hints.granted,
        agentCapabilities: hints.agentCapabilities,
        activeTransport: hints.activeTransport,
        adopt: hints.adoptInto,
        onAgentCapabilities: hints.onAgentCapabilities,
        onTransportConnected: hints.onTransportConnected,
        connectContext: () => mounted ? context : null,
      );
    },
  );

  final _controllers = <String, TerminalController>{};
  final _focusNodes = <String, FocusNode>{};
  final _termKeys = <String, GlobalKey<TerminalViewState>>{};
  final _ctrlACHandlers = <String, TerminalCtrlACHandler>{};

  late String? _activeServerId = widget.args.servers.firstOrNull?.id;
  _BatchFilter _filter = _BatchFilter.all;
  bool _mobileShowDetail = false;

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
        if (mounted) unawaited(_runner.startHosts(widget.args.servers));
      });
    }
  }

  @override
  void dispose() {
    _runner.dispose();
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

  void _copyOutput(HostBatchRun run) {
    final text =
        run.handedOverText ?? run.session?.terminal.buffer.getText().trimRight();
    if (text == null || text.isEmpty) {
      Toast.show(libL10n.empty);
      return;
    }
    Pfs.copy(text);
    Toast.success(libL10n.success);
  }

  Future<void> _continueInTerminal(HostBatchRun run) async {
    final (:session, :error) = await _runner.prepareHandoff(run);
    if (!mounted) {
      session?.close();
      return;
    }
    if (error != null) {
      Toast.error(error);
    }
    if (session == null) return;

    ref.read(terminalRequestsProvider.notifier).add(run.spi, session: session);
    ref.read(homeTabRequestProvider.notifier).go(AppTab.ssh);
    if (_runner.anyUnfinished) {
      // Leaving would end every other host's run with this page: the
      // terminal is on the tab under it once they finish.
      Toast.success(libL10n.success);
    } else {
      context.pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final allRuns = _runner.orderedRuns;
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
              r.status == BatchHostStatus.running ||
              r.status == BatchHostStatus.queued,
        )
        .length;
    final doneCount = allRuns
        .where((r) => r.status == BatchHostStatus.done)
        .length;
    final failedCount = allRuns
        .where((r) => r.status == BatchHostStatus.failed)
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
                (r.status == BatchHostStatus.running ||
                    r.status == BatchHostStatus.queued)) ||
            (effectiveFilter == _BatchFilter.done &&
                r.status == BatchHostStatus.done) ||
            (effectiveFilter == _BatchFilter.failed &&
                r.status == BatchHostStatus.failed))
          r,
    ];
    final activeRun =
        (_activeServerId == null ? null : _runner.runs[_activeServerId]) ??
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
                    value: _runner.isRunning && finishedRatio == 0
                        ? null
                        : finishedRatio,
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
    if (_runner.isRunning) {
      return [
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 8),
          child: FilledButton.tonalIcon(
            onPressed: _runner.stopAll,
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
                if (_runner.runs[spi.id]?.status == BatchHostStatus.failed) spi,
            ];
            unawaited(_runner.startHosts(failedServers));
          },
        ),
      Btn.icon(
        text: l10n.snippetRunAgain,
        icon: const Icon(Icons.refresh_rounded, size: 19),
        onTap: () => unawaited(_runner.startHosts(widget.args.servers)),
      ),
      const SizedBox(width: 4),
    ];
  }

  List<Widget> _buildDetailActions(HostBatchRun run) {
    final sess = run.session;
    final canContinue =
        !run.handedOver &&
        !run.handingOver &&
        run.status != BatchHostStatus.queued &&
        sess != null &&
        !sess.isClosed &&
        (sess.foreground != null ||
            (sess.backend != null && !sess.backend!.isClosed));
    return [
      if (!_runner.isRunning && run.status == BatchHostStatus.failed)
        Btn.text(
          text: libL10n.retry,
          onTap: () => unawaited(_runner.startHosts([run.spi])),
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
    List<HostBatchRun> runs, {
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
                        color: run.status == BatchHostStatus.failed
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

  Widget _buildDetailPane(HostBatchRun run, {required bool wide}) {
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

  Color _statusColor(BuildContext context, BatchHostStatus status) {
    final scheme = Theme.of(context).colorScheme;
    return switch (status) {
      BatchHostStatus.queued => scheme.outline,
      BatchHostStatus.running => scheme.primary,
      BatchHostStatus.done =>
        context.isDark ? const Color(0xFF4ADE80) : const Color(0xFF15803D),
      BatchHostStatus.failed => scheme.error,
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
  final BatchStepStatus status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = context.isDark;
    final (bg, fg) = switch (status) {
      BatchStepStatus.ok => (
        const Color(0xFF22C55E).withValues(alpha: dark ? 0.16 : 0.12),
        dark ? const Color(0xFF4ADE80) : const Color(0xFF15803D),
      ),
      BatchStepStatus.sent => (
        scheme.tertiaryContainer,
        scheme.onTertiaryContainer,
      ),
      BatchStepStatus.running => (scheme.secondaryContainer, scheme.primary),
      BatchStepStatus.failed => (
        scheme.errorContainer,
        scheme.onErrorContainer,
      ),
      BatchStepStatus.skipped => (
        scheme.surfaceContainer,
        scheme.outline,
      ),
      BatchStepStatus.queued => (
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
          BatchStepStatus.skipped =>
            '$index. $name · ${l10n.snippetBatchSkipped}',
          BatchStepStatus.sent => '$index. $name · ${l10n.snippetBatchSent}',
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
