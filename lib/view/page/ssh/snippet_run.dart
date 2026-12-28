import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/model/app/tab.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/model/terminal/shell_backend.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/terminal.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/view/page/ssh/widget/mosh_status_banner.dart';
import 'package:server_box/view/page/ssh/widget/terminal_header.dart';
import 'package:server_box/view/page/ssh/widget/terminal_shortcuts.dart';
import 'package:server_box/view/widget/search_pill.dart';
import 'package:server_box/view/widget/terminal_look_scope.dart';
import 'package:xterm_plus/ui.dart' hide TerminalThemes;

/// Runs [snippet] on [spi] in a single-sheet Pick -> Confirm -> Run flow.
///
/// Returns the live [TerminalSession] when the user chooses to continue in the
/// terminal tab, or `null` when dismissed.
Future<TerminalSession?> showSnippetFlowSheet(
  BuildContext context, {
  required Spi spi,
  required List<Snippet> snippets,
  required Set<String> tags,
  Snippet? initialSnippet,
  bool untrusted = false,
}) async {
  return context.showSheet<TerminalSession?>(
    contentPadding: EdgeInsets.zero,
    actionsPadding: EdgeInsets.zero,
    child: _SnippetFlowSheet(
      spi: spi,
      snippets: snippets,
      tags: tags,
      initialSnippet: initialSnippet,
      untrusted: untrusted,
    ),
  );
}

enum _SnippetStep { pick, confirm, run }

enum _RunStatus { connecting, running, exited, failed }

final class _SnippetFlowSheet extends ConsumerStatefulWidget {
  const _SnippetFlowSheet({
    required this.spi,
    required this.snippets,
    required this.tags,
    this.initialSnippet,
    required this.untrusted,
  });

  final Spi spi;
  final List<Snippet> snippets;
  final Set<String> tags;
  final Snippet? initialSnippet;
  final bool untrusted;

  @override
  ConsumerState<_SnippetFlowSheet> createState() => _SnippetFlowSheetState();
}

final class _SnippetFlowSheetState extends ConsumerState<_SnippetFlowSheet> {
  final _searchCtrl = TextEditingController();
  late _SnippetStep _step =
      widget.initialSnippet != null ? _SnippetStep.confirm : _SnippetStep.pick;
  late Snippet? _selected = widget.initialSnippet;
  String _tag = TagSwitcher.kDefaultTag;
  String _query = '';
  String? _previewCmd;
  String? _previewError;
  List<({String key, String value})> _substitutions = const [];

  TerminalSession? _session;
  MonitorAccess? _granted;
  MonitorCapabilities? _agentCapabilities;
  ServerTransport? _activeTransport;
  final _running = ValueNotifier<bool>(false);
  final _elapsed = ValueNotifier<Duration>(Duration.zero);
  final _runStatus = ValueNotifier<_RunStatus>(_RunStatus.connecting);
  final _stopwatch = Stopwatch();
  Timer? _elapsedTimer;
  var _runGeneration = 0;
  var _handedOver = false;

  bool get _fromPicker => widget.initialSnippet == null;

  @override
  void initState() {
    super.initState();
    _running.addListener(_onRunningChanged);
    final initial = widget.initialSnippet;
    if (initial != null) {
      _prepareConfirm(initial, updateState: false);
    }
  }

  @override
  void dispose() {
    _running.removeListener(_onRunningChanged);
    _stopElapsedTimer();
    _searchCtrl.dispose();
    _running.dispose();
    _elapsed.dispose();
    _runStatus.dispose();
    if (!_handedOver) _session?.close();
    super.dispose();
  }

  void _stopElapsedTimer() {
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    if (_stopwatch.isRunning) {
      _stopwatch.stop();
      _elapsed.value = _stopwatch.elapsed;
    }
  }

  void _onRunningChanged() {
    if (!mounted) return;
    if (_running.value) {
      _runStatus.value = _RunStatus.running;
      _stopwatch
        ..reset()
        ..start();
      _elapsed.value = Duration.zero;
      _elapsedTimer ??= Timer.periodic(
        const Duration(milliseconds: 100),
        (_) {
          if (!mounted || !_running.value) return;
          _elapsed.value = _stopwatch.elapsed;
        },
      );
    } else if (_runStatus.value == _RunStatus.running) {
      _stopElapsedTimer();
      _runStatus.value = _RunStatus.exited;
    }
  }

  void _handleRunFailed() {
    if (!mounted) return;
    _stopElapsedTimer();
    _runStatus.value = _RunStatus.failed;
  }

  String _hostLabel() {
    final host = SpiRouteQuery.primarySshHostOf(widget.spi);
    if (host == null || host == widget.spi.name) {
      return widget.spi.name;
    }
    return '${widget.spi.name} · $host';
  }

  bool _prepareConfirm(Snippet snippet, {bool updateState = true}) {
    try {
      final result = snippet.previewWithSpi(widget.spi);
      if (updateState) {
        setState(() {
          _selected = snippet;
          _previewCmd = result.preview;
          _previewError = null;
          _substitutions = result.substitutions;
          _step = _SnippetStep.confirm;
        });
      } else {
        _selected = snippet;
        _previewCmd = result.preview;
        _previewError = null;
        _substitutions = result.substitutions;
      }
      return true;
    } on SnippetException catch (e) {
      if (updateState) {
        Toast.error(e.message);
      } else {
        _selected = snippet;
        _previewCmd = null;
        _previewError = e.message;
        _substitutions = const [];
      }
      return false;
    } catch (e, s) {
      if (updateState) rethrow;
      Loggers.app.warning('Failed to preview snippet ${snippet.id}', e, s);
      _selected = snippet;
      _previewCmd = null;
      _previewError = e.toString();
      _substitutions = const [];
      return false;
    }
  }

  void _startRun() {
    final snippet = _selected;
    if (snippet == null || _previewError != null) return;
    _stopElapsedTimer();
    _stopwatch.reset();
    _session?.close();

    final server = ref.read(serverProvider(widget.spi.id));
    final session = TerminalSession(source: ServerSource(widget.spi))
      ..adopt(
        server.client,
        granted: server.agentAccess,
        agentCapabilities: server.agentCapabilities,
        activeTransport: server.activeTransport,
        viaHop: server.clientViaHop,
        activeRouteNodeId: server.activeRouteNodeId,
      );

    _granted = server.agentAccess;
    _agentCapabilities = server.agentCapabilities;
    _activeTransport = server.activeTransport;
    _session = session;
    _elapsed.value = Duration.zero;
    _runStatus.value = _RunStatus.connecting;
    _running.value = false;
    _runGeneration += 1;
    setState(() => _step = _SnippetStep.run);
  }

  void _backToPick() {
    _stopElapsedTimer();
    _stopwatch.reset();
    _session?.close();
    _session = null;
    _selected = null;
    _previewCmd = null;
    _substitutions = const [];
    _elapsed.value = Duration.zero;
    _runStatus.value = _RunStatus.connecting;
    _previewError = null;
    _running.value = false;
    setState(() => _step = _SnippetStep.pick);
  }

  void _continueInTerminal() {
    final session = _session;
    if (_handedOver || !mounted || session == null) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _stopElapsedTimer();
    _handedOver = true;
    context.popSheet(session);
  }

  void _copyOutput() {
    final session = _session;
    if (session == null) return;
    final text = session.terminal.buffer.getText().trimRight();
    if (text.isEmpty) {
      Toast.show(libL10n.empty);
      return;
    }
    Pfs.copy(text);
    Toast.success(libL10n.success);
  }

  List<Snippet> get _filteredSnippets {
    final needle = _query.trim().toLowerCase();
    return [
      for (final s in widget.snippets)
        if ((_tag == TagSwitcher.kDefaultTag ||
                (s.tags?.contains(_tag) ?? false)) &&
            (needle.isEmpty ||
                s.name.toLowerCase().contains(needle) ||
                s.script.toLowerCase().contains(needle)))
          s,
    ];
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildHeader(context),
          const Divider(height: 1),
          Flexible(
            child: AnimatedSizeX(
              duration: context.motion(const Duration(milliseconds: 180)),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: switch (_step) {
                _SnippetStep.pick => _buildPickBody(context),
                _SnippetStep.confirm => _buildConfirmBody(context),
                _SnippetStep.run => _buildRunBody(context),
              },
            ),
          ),
          if (_step != _SnippetStep.pick) ...[
            const Divider(height: 1),
            _buildFooter(context),
          ],
        ],
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final snippet = _selected;
    final showBack = _fromPicker && _step != _SnippetStep.pick;
    final totalSteps = _fromPicker ? 3 : 2;
    final activeIdx = switch (_step) {
      _SnippetStep.pick => 0,
      _SnippetStep.confirm => _fromPicker ? 1 : 0,
      _SnippetStep.run => _fromPicker ? 2 : 1,
    };

    final title = switch (_step) {
      _SnippetStep.pick => libL10n.snippet,
      _SnippetStep.confirm || _SnippetStep.run => snippet?.name ?? libL10n.snippet,
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      child: Row(
        children: [
          if (showBack) ...[
            Btn.icon(
              icon: const Icon(Icons.chevron_left_rounded, size: 22),
              text: l10n.back,
              padding: const EdgeInsets.all(6),
              onTap: _backToPick,
            ),
            const SizedBox(width: 2),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(
                    context,
                  ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 3),
                if (_step == _SnippetStep.run)
                  ListenableBuilder(
                    listenable: Listenable.merge([_runStatus, _elapsed]),
                    builder: (_, _) {
                      final status = _runStatus.value;
                      final elapsed = _elapsed.value;
                      final color = switch (status) {
                        _RunStatus.connecting => scheme.outline,
                        _RunStatus.running => scheme.primary,
                        _RunStatus.exited =>
                          context.isDark
                              ? const Color(0xFF4ADE80)
                              : const Color(0xFF16A34A),
                        _RunStatus.failed => scheme.error,
                      };
                      final elapsedSec = (elapsed.inMilliseconds / 1000)
                          .toStringAsFixed(1);
                      final label = switch (status) {
                        _RunStatus.connecting => l10n.waitConnection,
                        _RunStatus.running =>
                          '${libL10n.running} · ${elapsedSec}s',
                        _RunStatus.exited =>
                          '${l10n.snippetExited} · ${elapsedSec}s',
                        _RunStatus.failed =>
                          elapsed > Duration.zero
                              ? '${libL10n.fail} · ${elapsedSec}s'
                              : libL10n.fail,
                      };
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: color,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: UIs.text11Grey.copyWith(
                                color: status == _RunStatus.failed
                                    ? scheme.error
                                    : null,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  )
                else
                  Consumer(
                    builder: (context, ref, _) {
                      final conn = ref.watch(
                        serverProvider(widget.spi.id).select((s) => s.conn),
                      );
                      final dotColor = switch (conn) {
                        ServerConn.connected || ServerConn.loading =>
                          context.isDark
                              ? const Color(0xFF4ADE80)
                              : const Color(0xFF16A34A),
                        ServerConn.connecting =>
                          context.isDark
                              ? const Color(0xFFFBBF24)
                              : const Color(0xFFB45309),
                        ServerConn.failed => scheme.error,
                        ServerConn.disconnected ||
                        ServerConn.finished => scheme.outline,
                      };
                      return Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: dotColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                _hostLabel(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 10.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
              ],
            ),
          ),
          const SizedBox(width: 4),
          ExcludeSemantics(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < totalSteps; i++)
                  AnimatedContainer(
                    duration: context.motion(const Duration(milliseconds: 160)),
                    margin: const EdgeInsets.symmetric(horizontal: 2),
                    width: i == activeIdx ? 14 : 5,
                    height: 5,
                    decoration: BoxDecoration(
                      color: i == activeIdx
                          ? scheme.primary
                          : scheme.outlineVariant,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
              ],
            ),
          ),
          if (_step == _SnippetStep.run)
            Btn.icon(
              icon: const Icon(Icons.copy_rounded, size: 17),
              text: libL10n.copy,
              padding: const EdgeInsets.all(6),
              onTap: _copyOutput,
            ),
          Btn.icon(
            icon: const Icon(Icons.close_rounded, size: 19),
            text: libL10n.close,
            padding: const EdgeInsets.all(6),
            onTap: () => context.popSheet(null),
          ),
        ],
      ),
    );
  }

  Widget _buildPickBody(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final items = _filteredSnippets;
    final media = context.mediaQuery;
    final availH = (media.size.height - media.viewInsets.bottom) * 0.52;
    final maxH = availH.clamp(120.0, 420.0);

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxH),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(13, 11, 13, 13),
        child: LayoutBuilder(
          builder: (context, cons) {
            final content = Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SearchPill(
                  controller: _searchCtrl,
                  hint: l10n.snippetSearchHint,
                  compact: true,
                  onChanged: (v) => setState(() => _query = v),
                  onClear: () {
                    _searchCtrl.clear();
                    setState(() => _query = '');
                  },
                ),
                if (widget.tags.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  EdgeFadeRow(
                    child: Row(
                      children: [
                        for (final tag in [
                          TagSwitcher.kDefaultTag,
                          ...widget.tags,
                        ]) ...[
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ChoiceChip(
                              label: Text(
                                tag == TagSwitcher.kDefaultTag
                                    ? libL10n.all
                                    : tag,
                              ),
                              selected: _tag == tag,
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) => setState(() => _tag = tag),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 9),
                if (items.isEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 28),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(13),
                      border: Border.all(color: Hairline.color(context)),
                    ),
                    alignment: Alignment.center,
                    child: Text(libL10n.empty, style: UIs.text13Grey),
                  )
                else
                  Flexible(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainer,
                        borderRadius: BorderRadius.circular(13),
                        border: Border.all(color: Hairline.color(context)),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(13),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: items.length,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final snippet = items[index];
                            final firstTag = snippet.tags?.firstOrNull;
                            final hasVars = snippet.needsServer;
                            return InkWell(
                              onTap: () => _prepareConfirm(snippet),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Flexible(
                                                child: Text(
                                                  snippet.name,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    fontSize: 13.5,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                              ),
                                              if (hasVars) ...[
                                                const SizedBox(width: 6),
                                                Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 5,
                                                        vertical: 2,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: scheme.primary
                                                        .withValues(
                                                          alpha: context.isDark
                                                              ? 0.18
                                                              : 0.12,
                                                        ),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          5,
                                                        ),
                                                  ),
                                                  child: Text(
                                                    r'${…}',
                                                    style: TextStyle(
                                                      fontFamily: 'monospace',
                                                      fontSize: 10,
                                                      color: scheme.primary,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                              if (firstTag != null) ...[
                                                const SizedBox(width: 5),
                                                ConstrainedBox(
                                                  constraints:
                                                      const BoxConstraints(
                                                        maxWidth: 108,
                                                      ),
                                                  child: Container(
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 5,
                                                          vertical: 2,
                                                        ),
                                                    decoration: BoxDecoration(
                                                      color: scheme
                                                          .surfaceContainerHighest,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                            5,
                                                          ),
                                                    ),
                                                    child: Text(
                                                      firstTag,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        fontFamily: 'monospace',
                                                        fontSize: 10,
                                                        color: scheme
                                                            .onSurfaceVariant,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ],
                                          ),
                                          const SizedBox(height: 3),
                                          Text(
                                            snippet.script.replaceAll(
                                              '\n',
                                              ' ',
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontFamily: 'monospace',
                                              fontSize: 11,
                                              color: scheme.onSurfaceVariant,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Icon(
                                      Icons.chevron_right_rounded,
                                      size: 18,
                                      color: scheme.outline,
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
              ],
            );
            if (cons.maxHeight < 170) {
              return SingleChildScrollView(child: content);
            }
            return content;
          },
        ),
      ),
    );
  }

  Widget _buildConfirmBody(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final error = _previewError;
    final preview = _previewCmd ?? '';
    return SingleChildScrollView(
      padding: const EdgeInsets.all(13),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (error != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 17,
                    color: scheme.onErrorContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      error,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: scheme.onErrorContainer,
                      ),
                    ),
                  ),
                ],
              ),
            )
          else ...[
            if (widget.untrusted) ...[
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.amber.withValues(
                    alpha: context.isDark ? 0.16 : 0.14,
                  ),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 17,
                      color: context.isDark
                          ? const Color(0xFFFBBF24)
                          : const Color(0xFFB86200),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        l10n.snippetUntrustedWarn,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: context.isDark
                              ? const Color(0xFFFBBF24)
                              : const Color(0xFFB86200),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],
            DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xFF0F0D10),
                borderRadius: BorderRadius.circular(13),
                border: Border.all(color: Hairline.color(context)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                    child: Row(
                      children: [
                        Text(
                          'sh',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: Colors.white.withValues(alpha: 0.52),
                          ),
                        ),
                        const Spacer(),
                        InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () {
                            Pfs.copy(preview);
                            Toast.success(libL10n.success);
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            child: Text(
                              libL10n.copy,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(
                    height: 1,
                    color: Colors.white.withValues(alpha: 0.08),
                  ),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 240),
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(12),
                      child: SelectableText(
                        preview,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          height: 1.5,
                          color: Color(0xFFEFE8EB),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (_substitutions.isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final sub in _substitutions)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainer,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: Hairline.color(context)),
                      ),
                      child: Text.rich(
                        TextSpan(
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                          children: [
                            TextSpan(
                              text: sub.key,
                              style: TextStyle(
                                color: scheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            TextSpan(
                              text: ' → ${sub.value}',
                              style: TextStyle(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildRunBody(BuildContext context) {
    final session = _session;
    final snippet = _selected;
    if (session == null || snippet == null) return UIs.placeholder;
    final gen = _runGeneration;
    return Padding(
      padding: const EdgeInsets.fromLTRB(11, 11, 11, 11),
      child: _SnippetRunView(
        key: ValueKey(gen),
        session: session,
        snippet: snippet,
        spi: widget.spi,
        granted: _granted,
        agentCapabilities: _agentCapabilities,
        activeTransport: _activeTransport,
        onAgentCapabilities: (caps) {
          if (!mounted || gen != _runGeneration) return;
          ref
              .read(serverProvider(widget.spi.id).notifier)
              .recordAgentCapabilities(widget.spi, caps);
        },
        onTransportConnected: (transport) {
          if (!mounted || gen != _runGeneration) return;
          ref
              .read(serverProvider(widget.spi.id).notifier)
              .recordActiveTransport(widget.spi, transport);
        },
        running: _running,
        fillWidth: true,
        onFailed: () {
          if (!mounted || gen != _runGeneration) return;
          _handleRunFailed();
        },
      ),
    );
  }

  Widget _buildFooter(BuildContext context) {
    final canRun = _previewError == null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      child: switch (_step) {
        _SnippetStep.pick => UIs.placeholder,
        _SnippetStep.confirm => OverflowBar(
          alignment: MainAxisAlignment.spaceBetween,
          overflowAlignment: OverflowBarAlignment.end,
          spacing: 8,
          overflowSpacing: 8,
          children: [
            Btn.text(
              text: libL10n.cancel,
              onTap: _fromPicker ? _backToPick : () => context.popSheet(null),
            ),
            if (canRun && widget.untrusted)
              CountDownBtn(
                onTap: _startRun,
                text: libL10n.run,
                afterColor: Colors.red,
              )
            else
              _FooterPrimaryBtn(
                onTap: canRun ? _startRun : null,
                icon: Icons.play_arrow_rounded,
                text: libL10n.run,
                gap: 4,
              ),
          ],
        ),
        _SnippetStep.run => ValBuilder<bool>(
          listenable: _running,
          builder: (isRunning) => OverflowBar(
            alignment: MainAxisAlignment.spaceBetween,
            overflowAlignment: OverflowBarAlignment.end,
            spacing: 8,
            overflowSpacing: 8,
            children: [
              Btn.text(
                text: l10n.snippetRunAgain,
                onTap: _startRun,
              ),
              _FooterPrimaryBtn(
                onTap: isRunning ? _continueInTerminal : null,
                icon: Icons.terminal_rounded,
                text: l10n.continueInTerminal,
                gap: 6,
              ),
            ],
          ),
        ),
      },
    );
  }
}

final class _FooterPrimaryBtn extends StatelessWidget {
  const _FooterPrimaryBtn({
    required this.icon,
    required this.text,
    required this.onTap,
    this.gap = 6,
  });

  final IconData icon;
  final String text;
  final VoidCallback? onTap;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    final fg = enabled ? scheme.onPrimary : scheme.onSurface;
    final radius = BorderRadius.circular(999);
    return Material(
      color: enabled
          ? scheme.primary
          : scheme.onSurface.withValues(alpha: 0.12),
      borderRadius: radius,
      clipBehavior: Clip.antiAlias,
      child: Btn.row(
        onTap: onTap,
        icon: Icon(icon, size: 17, color: fg),
        text: text,
        textStyle: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w500,
          color: fg,
        ),
        gap: gap,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        mainAxisSize: MainAxisSize.min,
        borderRadius: radius,
      ),
    );
  }
}

/// Runs [snippet] on [spi] in a terminal, without leaving the page.
///
/// Returns the session when the user asked to carry on with it in the terminal
/// tab, and null when they were done — in which case the shell is closed, and
/// the connection with it if this dialog is what opened it.
///
/// The session is made here rather than inside the dialog because it is the
/// answer: the dialog can only say "keep this", and moving a terminal to a tab
/// is the calling page's job — a dialog that navigated for itself would be
/// popping a navigator it is not on.
Future<TerminalSession?> showSnippetRun(
  BuildContext context,
  WidgetRef ref, {
  required Spi spi,
  required Snippet snippet,
}) async {
  final server = ref.read(serverProvider(spi.id));
  final granted = server.agentAccess;
  final agentCapabilities = server.agentCapabilities;
  final activeTransport = server.activeTransport;
  final session = TerminalSession(source: ServerSource(spi))
    ..adopt(
      server.client,
      granted: granted,
      agentCapabilities: agentCapabilities,
      activeTransport: activeTransport,
      viaHop: server.clientViaHop,
      activeRouteNodeId: server.activeRouteNodeId,
    );

  // Whether there is a shell to carry on with: none until one is bound, and
  // none once it has ended. Disposed with the dialog, whose button listens to
  // it while the dialog animates out — see [DisposeWith].
  final running = ValueNotifier(false);

  final carryOn = await context.showSheet<bool>(
    title: snippet.name,
    contentPadding: const EdgeInsets.fromLTRB(11, 11, 11, 0),
    child: DisposeWith(
      notifiers: [running],
      child: _SnippetRunView(
        session: session,
        snippet: snippet,
        spi: spi,
        granted: granted,
        agentCapabilities: agentCapabilities,
        activeTransport: activeTransport,
        onAgentCapabilities: (caps) {
          if (!context.mounted) return;
          ref
              .read(serverProvider(spi.id).notifier)
              .recordAgentCapabilities(spi, caps);
        },
        onTransportConnected: (transport) {
          if (!context.mounted) return;
          ref
              .read(serverProvider(spi.id).notifier)
              .recordActiveTransport(spi, transport);
        },
        running: running,
      ),
    ),
    actions: [
      ListenBuilder(
        listenable: running,
        builder: () => Btn.text(
          onTap: running.value ? () => context.popSheet(true) : null,
          text: l10n.continueInTerminal,
        ),
      ),
      Btn.ok(onTap: () => context.popSheet(false)),
    ],
  );

  if (carryOn == true) return session;
  session.close();
  return null;
}

final class SnippetRunPageArgs {
  const SnippetRunPageArgs({required this.spi, required this.snippet});

  final Spi spi;
  final Snippet snippet;
}

/// The same run, as a page rather than a dialog.
///
/// Where the snippet being run is the thing already on screen — the editor —
/// a dialog would float a terminal over the script it came from and cover it.
/// Pushed into the pane instead, so the editor is one back gesture away and
/// the output gets the whole surface.
class SnippetRunPage extends ConsumerStatefulWidget {
  const SnippetRunPage({super.key, required this.args});

  final SnippetRunPageArgs args;

  @override
  ConsumerState<SnippetRunPage> createState() => _SnippetRunPageState();

  static const route = AppRouteArg<void, SnippetRunPageArgs>(
    page: SnippetRunPage.new,
    path: '/snippets/run',
  );
}

class _SnippetRunPageState extends ConsumerState<SnippetRunPage> {
  late final MonitorAccess? _granted;
  late final MonitorCapabilities? _agentCapabilities;
  late final ServerTransport? _activeTransport;
  late final TerminalSession _session;
  final _running = ValueNotifier(false);

  /// Whether the session has been given to the terminal tab. It outlives this
  /// page then, and closing it on the way out would hang up the shell the user
  /// just asked to keep.
  var _handedOver = false;

  @override
  void initState() {
    super.initState();
    final server = ref.read(serverProvider(widget.args.spi.id));
    _granted = server.agentAccess;
    _agentCapabilities = server.agentCapabilities;
    _activeTransport = server.activeTransport;
    _session = TerminalSession(source: ServerSource(widget.args.spi))
      ..adopt(
        server.client,
        granted: _granted,
        agentCapabilities: _agentCapabilities,
        activeTransport: _activeTransport,
        viaHop: server.clientViaHop,
        activeRouteNodeId: server.activeRouteNodeId,
      );
  }

  @override
  void dispose() {
    if (!_handedOver) _session.close();
    _running.dispose();
    super.dispose();
  }

  void _continueInTerminal() {
    _handedOver = true;
    ref
        .read(terminalRequestsProvider.notifier)
        .add(widget.args.spi, session: _session);
    ref.read(homeTabRequestProvider.notifier).go(AppTab.ssh);
    // Popped as well as handed over: the terminal is somewhere else now, and
    // coming back to the snippet should show the editor rather than a page
    // whose shell has moved out of it.
    context.pop();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: CustomAppBar(
        // Which machine this is happening on, under the name of what is
        // running. The page was reached by choosing a server, and by the time
        // output is scrolling that choice is off screen.
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.args.snippet.name),
            Text(widget.args.spi.name, style: UIs.text12Grey),
          ],
        ),
        centerTitle: false,
        actions: [
          ListenBuilder(
            listenable: _running,
            builder: () => Btn.text(
              onTap: _running.value ? _continueInTerminal : null,
              text: l10n.continueInTerminal,
            ),
          ),
        ],
      ),
      body: _SnippetRunView(
        session: _session,
        snippet: widget.args.snippet,
        spi: widget.args.spi,
        granted: _granted,
        agentCapabilities: _agentCapabilities,
        activeTransport: _activeTransport,
        onAgentCapabilities: (caps) {
          if (!mounted) return;
          ref
              .read(serverProvider(widget.args.spi.id).notifier)
              .recordAgentCapabilities(widget.args.spi, caps);
        },
        onTransportConnected: (transport) {
          if (!mounted) return;
          ref
              .read(serverProvider(widget.args.spi.id).notifier)
              .recordActiveTransport(widget.args.spi, transport);
        },
        running: _running,
        expand: true,
      ),
    );
  }
}

/// The terminal and the shell it is waiting on, in a dialog or on a page.
class _SnippetRunView extends StatefulWidget {
  const _SnippetRunView({
    super.key,
    required this.session,
    required this.snippet,
    required this.spi,
    required this.granted,
    this.agentCapabilities,
    this.activeTransport,
    this.onAgentCapabilities,
    this.onTransportConnected,
    required this.running,
    this.expand = false,
    this.fillWidth = false,
    this.onFailed,
  });

  final TerminalSession session;
  final Snippet snippet;

  /// The server the script is formatted against — `${ip}` and friends. Taken
  /// from the caller rather than off the session, which no longer promises to
  /// be about a server at all.
  final Spi spi;

  final MonitorAccess? granted;
  final MonitorCapabilities? agentCapabilities;
  final ServerTransport? activeTransport;
  final void Function(MonitorCapabilities caps)? onAgentCapabilities;
  final void Function(ServerTransport transport)? onTransportConnected;
  final ValueNotifier<bool> running;

  /// Take whatever room there is, rather than the box a dialog can afford.
  final bool expand;

  /// Fill the parent's width while keeping the bounded dialog height.
  final bool fillWidth;

  /// Invoked when connecting, opening a shell, or launching the snippet fails.
  final VoidCallback? onFailed;

  @override
  State<_SnippetRunView> createState() => _SnippetRunViewState();
}

class _SnippetRunViewState extends State<_SnippetRunView> {
  late final _controller = TerminalController();
  final _focusNode = FocusNode();
  final _termKey = GlobalKey<TerminalViewState>();
  final _ctrlACShortcuts = TerminalCtrlACHandler();

  TerminalSession get _sess => widget.session;

  /// Held rather than torn off at each use: this is compared against what the
  /// session currently holds, and two tear-offs of one method need not be the
  /// same object.
  late final void Function(ShellSession) _onDone = _handleDone;

  void _handleDone(ShellSession _) => _stopped();

  @override
  void initState() {
    super.initState();
    _sess.onForegroundDone = _onDone;
    unawaited(_run());
  }

  @override
  void dispose() {
    // The session outlives this view when it is on its way to a tab, so only
    // this view's own callback is withdrawn — and it must be, because the
    // notifier it writes to is disposed with the dialog. The page that
    // receives the session installs one of its own.
    if (identical(_sess.onForegroundDone, _onDone)) {
      _sess.onForegroundDone = null;
    }
    _ctrlACShortcuts.dispose();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// Connect if needed, open a shell, then type the snippet into it.
  ///
  /// Failures are written into the terminal rather than raised as a dialog
  /// over this one: the terminal is what the user is already looking at, and
  /// it is where the same failure would appear in a tab.
  Future<void> _run() async {
    try {
      final adopted = _sess.backend != null;
      if (!adopted) {
        _sess.writeLn(l10n.waitConnection);
        await _sess.connect(
          granted: widget.granted,
          agentCapabilities: widget.agentCapabilities,
          activeTransport: widget.activeTransport,
          context: mounted ? context : null,
          onAgentCapabilities: widget.onAgentCapabilities,
          onTransportConnected: widget.onTransportConnected,
        );
      }

      ShellSession? shell;
      try {
        shell = await _sess.openShell();
      } catch (e) {
        // Dismissing closes the session; nothing else stops this setup.
        if (_sess.isClosed) rethrow;
        // If opening a shell fails (whether on an adopted backend or a newly
        // connected Monitor backend whose PTY request failed), exclude the
        // failed transport and fall back to the remaining configured transport.
        final failedTransport = _sess.backendTransport;
        if (SpiRouteQuery.fallbackTransportOf(widget.spi) == null ||
            isTransportFailoverBlocked(e) ||
            failedTransport == null) {
          rethrow;
        }
        // Check whether a borrowed SSH client still responds before dropping
        // the backend so a single refused shell channel does not close the
        // poller's live shared connection.
        final currentBackend = _sess.backend;
        var backendAlive = false;
        if (currentBackend != null && !currentBackend.isClosed) {
          try {
            await currentBackend.ping().timeout(const Duration(seconds: 2));
            backendAlive = true;
          } catch (_) {
            backendAlive = false;
          }
        }
        if (_sess.isClosed) rethrow;
        _sess.dropBackend(alive: backendAlive);
        _sess.writeLn(l10n.waitConnection);
        await _sess.connect(
          granted: widget.granted,
          agentCapabilities: widget.agentCapabilities,
          activeTransport: widget.activeTransport,
          excludeTransports: {failedTransport},
          context: mounted ? context : null,
          onAgentCapabilities: widget.onAgentCapabilities,
          onTransportConnected: widget.onTransportConnected,
        );
        shell = await _sess.openShell();
      }
      if (shell == null) {
        _sess.writeLn(libL10n.fail);
        _failed();
        return;
      }
      if (_sess.isClosed) {
        shell.close();
        return;
      }
      _sess.bindForeground(shell);
      // Handed over only from here: the terminal tab takes a session as it
      // is, and starts no shell for one that has none yet.
      if (mounted) widget.running.value = true;

      // Entered, unlike the terminal page's own snippet paths: there the user
      // is at a prompt and can finish the line themselves, whereas this dialog
      // exists to run the thing and show what it printed.
      //
      // A `${sleep N}` step can outlive its shell, and what is left is not
      // typed into one that replaced it. Not `mounted`: continued in the
      // terminal tab, the session and its shell carry on there, the snippet
      // with them; closed, the session goes and its shell with it.
      await widget.snippet.runInTerm(
        _sess.terminal,
        widget.spi,
        autoEnter: true,
        alive: () => identical(_sess.foreground, shell),
        // Moved into a workspace that mirrors its input, it still runs on the
        // one server it was started for.
        typeWith: _sess.typeAsApp,
      );
    } catch (e, s) {
      Loggers.app.warning('Snippet run failed', e, s);
      _sess.writeLn('${libL10n.fail}: $e');
      _failed();
    }
  }

  /// Reports failure before clearing [running] so listeners see the error
  /// instead of treating it as a normal exit.
  void _failed() {
    if (!mounted) return;
    widget.onFailed?.call();
    widget.running.value = false;
  }

  /// Nothing left to carry on with. Only while this view is still up: the
  /// notifier belongs to the dialog and goes with it.
  void _stopped() {
    if (!mounted) return;
    widget.running.value = false;
  }

  @override
  Widget build(BuildContext context) {
    final media = context.mediaQuery;
    // Tall enough to read a command's output in, and never taller than the
    // window it is floating over.
    final width = (media.size.width * .9).clamp(0.0, 520.0);
    final height = (media.size.height * .5).clamp(0.0, 380.0);

    return TerminalLookScope(
      builder: (context, look) {
        return SizedBox(
          width: widget.expand
              ? null
              : (widget.fillWidth ? double.infinity : width),
          height: widget.expand ? null : height,
          child: ClipRRect(
            // Square on a page: the corners belong to the dialog it is inside, and
            // rounding a surface that reaches the window's edges only shows the
            // colour behind it.
            borderRadius: BorderRadius.circular(widget.expand ? 0 : 7),
            child: ColoredBox(
              color: look.opaqueBackground,
              child: Stack(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 5,
                    ),
                    child: TerminalView(
                      _sess.terminal,
                      key: _termKey,
                      controller: _controller,
                      focusNode: _focusNode,
                      textStyle: TerminalLook.styleOf(context),
                      theme: look.theme,
                      backgroundOpacity: 0,
                      keyboardType: TextInputType.text,
                      keyboardAppearance: look.brightness,
                      deleteDetection: isMobile,
                      onCopied: () {
                        if (mounted) _controller.clearSelection();
                      },
                      onCopyFailed: (e, s) {
                        if (mounted) {
                          context.showErrSheet(e, s, libL10n.copy);
                        }
                      },
                      onSelectAll: () => _termKey
                          .currentState
                          ?.laidOutRenderTerminal
                          ?.selectAll(),
                      onPaste: () => unawaited(
                        pasteIntoTerminal(
                          termKey: _termKey,
                          isLocal: isLocalHostTerminalSource(_sess.source),
                          shellPath: resolveTerminalFallbackShellPath(
                            _sess.source,
                            session: _sess,
                          ),
                          session: _sess,
                        ),
                      ),
                      onKeyEvent: (focusNode, event) => _ctrlACShortcuts.handle(
                        focusNode: focusNode,
                        event: event,
                        controller: _controller,
                        termKey: _termKey,
                      ),
                      autofocus: false,
                      hideScrollBar: false,
                      predictionOverlay: _sess.predictionOverlay,
                    ),
                  ),
                  Positioned(
                    top: 6,
                    left: 8,
                    right: 8,
                    child: MoshStatusBanner(
                      linkStatus: _sess.moshLinkStatus,
                      onRebind: () => _sess.moshSession?.rebind(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
