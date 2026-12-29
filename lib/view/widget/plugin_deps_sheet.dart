import 'dart:async';
import 'dart:collection';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/data/model/plugin/deps.dart';
import 'package:server_box/data/model/server/capabilities.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/ssh/page/page.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/progress_line.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

/// Host-level dependency status banner rendered above a plugin's UI.
///
/// Priority:
/// 1. Outdated required tools (danger banner with inspect action).
/// 2. Missing required tools (warning banner with install/command action).
/// 3. Missing auto-installable optional tools (compact single-line strip;
///    manual-only optional tools like `zpool` never trigger top-level noise).
class PluginDepsBanner extends StatelessWidget {
  final PluginDepCheckReport report;
  final VoidCallback onOpenSheet;

  const PluginDepsBanner({
    super.key,
    required this.report,
    required this.onOpenSheet,
  });

  @override
  Widget build(BuildContext context) {
    if (!report.hasAnyBanner) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final warnColor = PluginGlyphBadge.resolveTone(context, 'warn');

    if (report.outdatedRequiredCount > 0) {
      final first = report.items.firstWhere(
        (i) => i.required && i.isOutdated && !i.groupSatisfied,
        orElse: () => report.items.first,
      );
      final reason = switch (first.status) {
        PluginDepOutdated(:final reason) => reason,
        _ => '',
      };
      return CardX(
        radius: kSurfaceCardRadius,
        child: ListTile(
          leading: Icon(Icons.error_outline, color: scheme.error),
          title: Text(l10n.pluginDepsOutdatedRequired(first.tool)),
          subtitle: reason.isEmpty
              ? null
              : Text(reason, maxLines: 2, overflow: TextOverflow.ellipsis),
          trailing: Btn.text(
            text: libL10n.open,
            textStyle: TextStyle(
              color: scheme.error,
              fontWeight: FontWeight.w600,
            ),
            onTap: onOpenSheet,
          ),
          onTap: onOpenSheet,
        ),
      );
    }

    if (report.missingRequiredCount > 0) {
      final names = [
        for (final i in report.items)
          if (i.required && i.isMissing && !i.groupSatisfied) i.tool,
      ];
      return CardX(
        radius: kSurfaceCardRadius,
        child: ListTile(
          leading: Icon(Icons.inventory_2_outlined, color: warnColor),
          title: Text(l10n.pluginDepsMissingRequired(names.join(' / '))),
          subtitle: report.host.packageManager != null
              ? Text(
                  '${report.host.distroName} · ${report.host.packageManager}',
                  style: UIs.text12Grey,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                )
              : null,
          trailing: Btn.text(
            text: report.host.canAutoInstall
                ? l10n.pluginDepsInstallCount(report.missingRequiredCount)
                : l10n.pluginDepsCommand,
            textStyle: TextStyle(
              color: warnColor,
              fontWeight: FontWeight.w600,
            ),
            onTap: onOpenSheet,
          ),
          onTap: onOpenSheet,
        ),
      );
    }

    // Option A: compact single-line strip for auto-installable missing optional tools.
    final missingOpt = [
      for (final i in report.items)
        if (!i.required && !i.manualOnly && i.isMissing && !i.groupSatisfied)
          i.tool,
    ];
    if (missingOpt.isEmpty) return const SizedBox.shrink();

    return CardX(
      radius: kSurfaceCardRadius,
      child: InkWell(
        borderRadius: kSurfaceCardRadius,
        onTap: onOpenSheet,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            spacing: 8,
            children: [
              Icon(Icons.inventory_2_outlined, size: 18, color: warnColor),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      l10n.pluginDepsMissingOptionalCount(missingOpt.length),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    for (final tool in missingOpt.take(3))
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          tool,
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                          ),
                        ),
                      ),
                    if (missingOpt.length > 3)
                      Text(
                        '+${missingOpt.length - 3}',
                        style: UIs.text12Grey,
                      ),
                  ],
                ),
              ),
              Btn.text(
                text: l10n.pluginDepsInstallCount(missingOpt.length),
                textStyle: TextStyle(
                  color: scheme.primary,
                  fontWeight: FontWeight.w600,
                ),
                onTap: onOpenSheet,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Opens the unified host-mediated dependency inspection, command preview,
/// and streaming installation sheet for [pluginId] on [serverId].
///
/// Returns `true` when at least one automated installation succeeded (`exit 0`)
/// so callers can immediately re-probe dependencies and refresh the plugin UI.
Future<bool> showPluginDepsSheet(
  BuildContext context, {
  required String pluginId,
  required String pluginTitle,
  required String? serverId,
  required PluginDepCheckReport report,
  BigInt? expectedGeneration,
  String? expectedTargetIdentity,
  List<String> preselectTools = const [],
  PluginSudoPrompt? sudoPrompt,
  VoidCallback? onInstalled,
  VoidCallback? onExecutionFinished,
}) async {
  if (!context.mounted) return false;
  final result = await context.showSheet<bool>(
    title: '${l10n.pluginDeps} · $pluginTitle',
    child: _PluginDepsSheetBody(
      pluginId: pluginId,
      serverId: serverId,
      report: report,
      expectedGeneration: expectedGeneration,
      expectedTargetIdentity: expectedTargetIdentity,
      preselectTools: preselectTools,
      sudoPrompt: sudoPrompt,
      onInstalled: onInstalled,
      onExecutionFinished: onExecutionFinished,
    ),
  );
  return result == true;
}

enum _DepsPhase { select, running, succeeded, failed, cancelled }

class _PluginDepsSheetBody extends ConsumerStatefulWidget {
  final String pluginId;
  final String? serverId;
  final PluginDepCheckReport report;
  final BigInt? expectedGeneration;
  final String? expectedTargetIdentity;
  final List<String> preselectTools;
  final PluginSudoPrompt? sudoPrompt;
  final VoidCallback? onInstalled;
  final VoidCallback? onExecutionFinished;

  const _PluginDepsSheetBody({
    required this.pluginId,
    required this.serverId,
    required this.report,
    this.expectedGeneration,
    this.expectedTargetIdentity,
    required this.preselectTools,
    this.sudoPrompt,
    this.onInstalled,
    this.onExecutionFinished,
  });

  @override
  ConsumerState<_PluginDepsSheetBody> createState() =>
      _PluginDepsSheetBodyState();
}

class _PluginDepsSheetBodyState extends ConsumerState<_PluginDepsSheetBody> {
  static const _maxLogLines = 2000;
  static const _flushInterval = Duration(milliseconds: 50);

  late final Set<String> _selected;
  List<String> _plannedTools = const [];
  bool _planLoading = false;
  PluginDepInstallPlan? _plan;
  String? _planError;
  int _planSeq = 0;

  bool get _planMatchesSelection {
    if (_planLoading) return false;
    final current = [
      for (final item in widget.report.items)
        if (_selected.contains(item.tool)) item.tool,
    ];
    if (_plannedTools.length != current.length) return false;
    for (var i = 0; i < current.length; i++) {
      if (_plannedTools[i] != current[i]) return false;
    }
    return true;
  }

  _DepsPhase _phase = _DepsPhase.select;
  final ListQueue<String> _lineQueue = ListQueue<String>();
  List<String> _visibleLines = const [];
  final ScrollController _scroll = ScrollController();
  PluginCancelHandle? _cancel;
  Timer? _flushTimer;
  bool _dirty = false;
  bool _scrollScheduled = false;
  int? _exitCode;
  String? _runError;
  String? _executedCommand;
  bool _runTargetChanged = false;

  String? get _expectedTargetIdentity =>
      widget.expectedTargetIdentity ?? widget.report.targetIdentity;

  bool _isTargetChanged({bool watch = false}) {
    final expected = _expectedTargetIdentity;
    if (expected == null) return false;
    final sid = widget.serverId;
    if (sid == null || sid.isEmpty) return true;
    final current = watch
        ? ref.watch(
            serversProvider.select(
              (s) => PluginService.targetIdentityForState(s, sid),
            ),
          )
        : PluginService.targetIdentityForState(ref.read(serversProvider), sid);
    return current != expected;
  }

  @override
  void initState() {
    super.initState();
    _selected = _initialSelection();
    _planLoading = _selected.isNotEmpty;
    unawaited(_refreshPlan());
  }

  @override
  void dispose() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _cancel?.dispose();
    _cancel = null;
    _scroll.dispose();
    super.dispose();
  }

  bool _isSelectable(PluginDepItem item) {
    if (!item.isMissing) return false;
    if (item.groupSatisfied) return false;
    if (item.packages.isEmpty) return false;
    // On auto-installable hosts, manual-only items (e.g. zpool) show their own
    // inline copy command instead of entering the auto-install checkbox list.
    if (item.manualOnly && widget.report.host.canAutoInstall) return false;
    return true;
  }

  Set<String> _initialSelection() {
    final sel = <String>{};
    final items = widget.report.items;
    if (widget.preselectTools.isNotEmpty) {
      final pickedGroups = <String>{};
      final preselectedSet = widget.preselectTools.toSet();
      for (final tool in widget.preselectTools) {
        final item = items.where((i) => i.tool == tool).firstOrNull;
        if (item == null || !_isSelectable(item)) continue;
        final group = item.group;
        if (group != null) {
          if (!pickedGroups.add(group)) continue;
          final preferred = items.firstWhere(
            (x) =>
                x.group == group &&
                preselectedSet.contains(x.tool) &&
                x.recommended &&
                _isSelectable(x),
            orElse: () => item,
          );
          sel.add(preferred.tool);
        } else {
          sel.add(tool);
        }
      }
      if (sel.isNotEmpty) return sel;
    }
    final pickedGroups = <String>{};
    for (final item in items) {
      if (!_isSelectable(item)) continue;
      final group = item.group;
      if (group != null) {
        if (!pickedGroups.add(group)) continue;
        final preferred = items.firstWhere(
          (x) => x.group == group && x.recommended && _isSelectable(x),
          orElse: () => item,
        );
        sel.add(preferred.tool);
      } else {
        sel.add(item.tool);
      }
    }
    return sel;
  }

  void _toggleItem(PluginDepItem item) {
    if (!_isSelectable(item)) return;
    setState(() {
      final group = item.group;
      if (group != null) {
        final alreadySelected = _selected.contains(item.tool);
        for (final other in widget.report.items) {
          if (other.group == group) _selected.remove(other.tool);
        }
        // Optional grouped items can be deselected; required groups remain radio-selected.
        if (!(alreadySelected && !item.required)) {
          _selected.add(item.tool);
        }
      } else if (!_selected.add(item.tool)) {
        _selected.remove(item.tool);
      }
      _planLoading = _selected.isNotEmpty;
      _plan = null;
      _plannedTools = const [];
      _planError = null;
    });
    unawaited(_refreshPlan());
  }

  Future<void> _refreshPlan() async {
    final seq = ++_planSeq;
    final tools = [
      for (final item in widget.report.items)
        if (_selected.contains(item.tool)) item.tool,
    ];
    if (tools.isEmpty) {
      if (mounted && seq == _planSeq) {
        setState(() {
          _planLoading = false;
          _plannedTools = const [];
          _plan = null;
          _planError = null;
        });
      }
      return;
    }
    if (mounted && (!_planLoading || _plan != null)) {
      setState(() {
        _planLoading = true;
        _plan = null;
        _plannedTools = const [];
        _planError = null;
      });
    }
    try {
      final plan = await ref
          .read(pluginServiceProvider)
          .planDependencyInstall(
            pluginId: widget.pluginId,
            report: widget.report,
            selectedTools: tools,
            requireAuto: false,
            expectedGeneration: widget.expectedGeneration,
          );
      if (!mounted || seq != _planSeq) return;
      setState(() {
        _plan = plan;
        _plannedTools = tools;
        _planLoading = false;
        _planError = null;
      });
    } on ffi.PluginBridgeError catch (e) {
      if (!mounted || seq != _planSeq) return;
      setState(() {
        _plan = null;
        _plannedTools = const [];
        _planLoading = false;
        _planError = formatPluginBridgeError(e);
      });
    } catch (e) {
      if (!mounted || seq != _planSeq) return;
      setState(() {
        _plan = null;
        _plannedTools = const [];
        _planLoading = false;
        _planError = e.toString();
      });
    }
  }

  Spi? _terminalTargetSpi({bool watch = false}) {
    final sid = widget.serverId;
    if (sid == null || sid.isEmpty) return null;
    final spi = watch
        ? ref.watch(serversProvider.select((s) => s.servers[sid]))
        : ref.read(serversProvider).servers[sid];
    if (spi == null) return null;
    final agentAccess = watch
        ? ref.watch(serverProvider(sid).select((s) => s.agentAccess))
        : ref.read(serverProvider(sid)).agentAccess;
    return ServerCapabilities.ofSpi(spi, granted: agentAccess).terminal
        ? spi
        : null;
  }

  void _openInTerminal(String cmd) {
    if (_isTargetChanged()) {
      Toast.error(l10n.pluginDepsTargetChanged);
      return;
    }
    final spi = _terminalTargetSpi();
    if (spi == null || !mounted) return;
    final navCtx = context;
    navCtx.popSheet(false);
    unawaited(
      SSHPage.route.go(
        navCtx,
        SshPageArgs(
          source: ServerSource(spi),
          initCmd: cmd,
          initCmdSudo: cmd.contains('sudo '),
          notFromTab: true,
        ),
      ),
    );
  }

  void _appendLine(String line) {
    if (!mounted) return;
    if (_lineQueue.length >= _maxLogLines) {
      _lineQueue.removeFirst();
    }
    _lineQueue.addLast(line);
    _dirty = true;
    _flushTimer ??= Timer(_flushInterval, _flushLinesNow);
  }

  void _flushLinesNow() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (!_dirty || !mounted) return;
    _dirty = false;
    setState(() {
      _visibleLines = _lineQueue.toList(growable: false);
    });
    if (!_scrollScheduled) {
      _scrollScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollScheduled = false;
        if (!mounted || !_scroll.hasClients) return;
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      });
    }
  }

  Future<void> _startInstall() async {
    if (_phase == _DepsPhase.running) return;
    if (_isTargetChanged()) {
      setState(() {
        _phase = _DepsPhase.failed;
        _runTargetChanged = true;
        _executedCommand = null;
        _runError = l10n.pluginDepsTargetChanged;
      });
      return;
    }
    final plan = _plan;
    if (plan == null || !plan.canAutoInstall || !_planMatchesSelection) return;
    final tools = List<String>.from(_plannedTools);
    if (tools.isEmpty) return;

    setState(() {
      _phase = _DepsPhase.running;
      _lineQueue.clear();
      _visibleLines = const [];
      _exitCode = null;
      _runError = null;
      _runTargetChanged = false;
      _executedCommand = plan.displayCommand;
    });

    final svc = ref.read(pluginServiceProvider);
    final container = ProviderScope.containerOf(context, listen: false);
    final run = svc.startInstallDependencies(
      container: container,
      pluginId: widget.pluginId,
      serverId: widget.serverId,
      report: widget.report,
      selectedTools: tools,
      expectedGeneration: widget.expectedGeneration,
      expectedTargetIdentity: _expectedTargetIdentity,
      sudoPrompt: widget.sudoPrompt,
      onLine: _appendLine,
    );
    _cancel = run.cancel;
    try {
      final code = await run.exitCode;
      if (!mounted) return;
      _flushLinesNow();
      setState(() {
        _exitCode = code;
        _phase = code == 0 ? _DepsPhase.succeeded : _DepsPhase.failed;
      });
      if (code == 0) {
        widget.onInstalled?.call();
      }
    } on ffi.PluginBridgeError catch (e) {
      if (!mounted) return;
      _flushLinesNow();
      final isTargetChanged =
          e is ffi.PluginBridgeError_AppError &&
          e.code == PluginService.targetChangedErrorCode;
      setState(() {
        _phase = e is ffi.PluginBridgeError_Cancelled
            ? _DepsPhase.cancelled
            : _DepsPhase.failed;
        _runTargetChanged = isTargetChanged;
        if (isTargetChanged) _executedCommand = null;
        _runError = formatPluginBridgeError(e);
      });
    } catch (e) {
      if (!mounted) return;
      _flushLinesNow();
      setState(() {
        _phase = _DepsPhase.failed;
        _runError = e.toString();
      });
    } finally {
      _cancel?.dispose();
      _cancel = null;
      widget.onExecutionFinished?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Block accidental back/scrim dismissal while a package manager transaction
    // is running; users must explicitly press Cancel to abort.
    return PopScope(
      canPop: _phase != _DepsPhase.running,
      child: _phase != _DepsPhase.select
          ? _buildStreamingBody(context)
          : _buildSelectBody(context),
    );
  }

  Widget _buildSelectBody(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final host = widget.report.host;
    final plan = _plan;
    final targetChanged = _isTargetChanged(watch: true);
    final terminalSpi = targetChanged ? null : _terminalTargetSpi(watch: true);

    final sortedItems = [...widget.report.items]
      ..sort((a, b) {
        int rank(PluginDepItem x) {
          if (x.isOutdated && x.required) return 0;
          if (x.isMissing && x.required && !x.groupSatisfied) return 1;
          if (x.isMissing && !x.manualOnly && !x.groupSatisfied) return 2;
          if (x.isMissing && x.manualOnly && !x.groupSatisfied) return 3;
          if (x.isOutdated) return 4;
          return 5;
        }

        return rank(a).compareTo(rank(b));
      });

    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 540),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          // Host environment summary strip
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  host.distroName,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (host.packageManager case final pm?)
                  _StatusPill(
                    label: pm,
                    bg: scheme.primaryContainer,
                    fg: scheme.onPrimaryContainer,
                    monospace: true,
                  ),
                _StatusPill(
                  label: host.isRoot ? 'root' : 'sudo',
                  bg: scheme.surfaceContainerHighest,
                  fg: scheme.onSurfaceVariant,
                  monospace: true,
                ),
                if (!host.canAutoInstall)
                  _StatusPill(
                    label: l10n.pluginDepsManualOnly,
                    bg: PluginGlyphBadge.resolveTone(context, 'warn')
                        .withValues(alpha: 0.16),
                    fg: PluginGlyphBadge.resolveTone(context, 'warn'),
                  ),
              ],
            ),
          ),

          if (targetChanged)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.errorContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                l10n.pluginDepsTargetChanged,
                style: TextStyle(fontSize: 12, color: scheme.error),
              ),
            ),

          // Dependency checklist
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8,
                children: [
                  if (sortedItems.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: Center(
                        child: Text(
                          l10n.pluginDepsAllInstalled,
                          style: UIs.text13Grey,
                        ),
                      ),
                    )
                  else
                    for (final item in sortedItems)
                      _buildDepRow(context, item, terminalSpi: terminalSpi),
                ],
              ),
            ),
          ),

          // Live exact command preview (hidden while a new selection is being planned)
          if (plan != null &&
              _planMatchesSelection &&
              plan.displayCommand.isNotEmpty)
            Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 8, 10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLowest,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.6),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6,
                children: [
                  Row(
                    children: [
                      Text(
                        l10n.pluginDepsCommand,
                        style: UIs.text12Grey.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (_selected.length > plan.packages.length &&
                          plan.packages.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        _StatusPill(
                          label: l10n.pluginDepsDeduplicated(
                            plan.packages.length,
                          ),
                          bg: scheme.primaryContainer,
                          fg: scheme.onPrimaryContainer,
                        ),
                      ],
                      const Spacer(),
                      Btn.icon(
                        icon: const Icon(Icons.copy, size: 16),
                        text: libL10n.copy,
                        onTap: () {
                          Pfs.copy(plan.displayCommand);
                          Toast.show(libL10n.copy);
                        },
                      ),
                      if (terminalSpi != null)
                        Btn.icon(
                          icon: const Icon(Icons.terminal_rounded, size: 16),
                          text: l10n.pluginDepsOpenTerminal,
                          onTap: () => _openInTerminal(plan.displayCommand),
                        ),
                    ],
                  ),
                  SelectableText(
                    plan.displayCommand,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),

          if (_planError case final err?)
            Text(
              err,
              style: TextStyle(fontSize: 12, color: scheme.error),
            ),

          // Footer actions
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8,
            children: [
              Btn.cancel(),
              if (plan != null && plan.canAutoInstall)
                FilledButton.icon(
                  onPressed: _planMatchesSelection && !targetChanged
                      ? _startInstall
                      : null,
                  icon: const Icon(Icons.download_rounded, size: 17),
                  label: Text(
                    l10n.pluginDepsInstallCount(plan.packages.length),
                  ),
                )
              else if (plan != null && plan.displayCommand.isNotEmpty)
                FilledButton.tonalIcon(
                  onPressed: _planMatchesSelection
                      ? () {
                          Pfs.copy(plan.displayCommand);
                          Toast.show(libL10n.copy);
                        }
                      : null,
                  icon: const Icon(Icons.copy, size: 16),
                  label: Text(libL10n.copy),
                )
              else
                Btn.ok(
                  onTap: _planLoading ? null : () => context.popSheet(false),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildDepRow(
    BuildContext context,
    PluginDepItem item, {
    required Spi? terminalSpi,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final warnColor = PluginGlyphBadge.resolveTone(context, 'warn');
    final selectable = _isSelectable(item);
    final checked = _selected.contains(item.tool);
    final showInlineCmd =
        (item.isOutdated ||
            (item.manualOnly && widget.report.host.canAutoInstall)) &&
        item.manualCommand != null &&
        item.manualCommand!.isNotEmpty;

    final (statusLabel, statusBg, statusFg) = switch (item.status) {
      PluginDepInstalled() => (
        l10n.pluginDepsInstalled,
        Colors.green.withValues(alpha: 0.14),
        Colors.green,
      ),
      PluginDepOutdated() => (
        l10n.pluginDepsOutdated,
        scheme.error.withValues(alpha: 0.14),
        scheme.error,
      ),
      PluginDepMissing() when item.manualOnly => (
        l10n.pluginDepsManual,
        scheme.surfaceContainerHighest,
        scheme.onSurfaceVariant,
      ),
      PluginDepMissing() when item.required && !item.groupSatisfied => (
        l10n.pluginDepsRequired,
        warnColor.withValues(alpha: 0.16),
        warnColor,
      ),
      PluginDepMissing() => (
        l10n.pluginDepsOptional,
        scheme.surfaceContainerHighest,
        scheme.onSurfaceVariant,
      ),
    };

    return InkWell(
      borderRadius: BorderRadius.circular(11),
      onTap: selectable ? () => _toggleItem(item) : null,
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(
            color: checked
                ? scheme.primary
                : scheme.outlineVariant.withValues(alpha: 0.55),
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                item.isInstalled
                    ? Icons.check_circle_rounded
                    : !selectable
                    ? Icons.info_outline_rounded
                    : item.group != null
                    ? (checked
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked)
                    : (checked
                          ? Icons.check_box_rounded
                          : Icons.check_box_outline_blank_rounded),
                size: 19,
                color: item.isInstalled
                    ? Colors.green
                    : checked
                    ? scheme.primary
                    : scheme.onSurfaceVariant,
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 3,
                children: [
                  Row(
                    spacing: 6,
                    children: [
                      Flexible(
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 2,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              item.tool,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            if (item.packages.isNotEmpty)
                              Text(
                                '(${item.packages.join(', ')})',
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                  color: Colors.grey,
                                ),
                              ),
                            if (item.recommended && !item.isInstalled)
                              _StatusPill(
                                label: l10n.pluginDepsRecommended,
                                bg: scheme.primaryContainer,
                                fg: scheme.onPrimaryContainer,
                              ),
                          ],
                        ),
                      ),
                      _StatusPill(
                        label: statusLabel,
                        bg: statusBg,
                        fg: statusFg,
                      ),
                    ],
                  ),
                  if (item.purpose case final purpose? when purpose.isNotEmpty)
                    Text(purpose, style: UIs.text12Grey),
                  if (item.note case final note? when note.isNotEmpty)
                    Text(
                      note,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: item.isOutdated ? scheme.error : warnColor,
                      ),
                    ),
                  if (showInlineCmd)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Row(
                        spacing: 6,
                        children: [
                          Expanded(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerLowest,
                                borderRadius: BorderRadius.circular(7),
                              ),
                              child: SelectableText(
                                item.manualCommand!,
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ),
                          Btn.icon(
                            icon: const Icon(Icons.copy, size: 15),
                            text: libL10n.copy,
                            onTap: () {
                              Pfs.copy(item.manualCommand!);
                              Toast.show(libL10n.copy);
                            },
                          ),
                          if (terminalSpi != null)
                            Btn.icon(
                              icon: const Icon(
                                Icons.terminal_rounded,
                                size: 15,
                              ),
                              text: l10n.pluginDepsOpenTerminal,
                              onTap: () =>
                                  _openInTerminal(item.manualCommand!),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStreamingBody(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final running = _phase == _DepsPhase.running;
    final failed = _phase == _DepsPhase.failed;
    final targetChanged = _isTargetChanged(watch: true) || _runTargetChanged;
    final cmd = targetChanged ? '' : (_executedCommand ?? _plan?.displayCommand ?? '');
    final terminalSpi = targetChanged ? null : _terminalTargetSpi(watch: true);

    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 460),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          if (running) const ProgressLine(height: 2),
          Flexible(
            child: Container(
              width: double.infinity,
              constraints: const BoxConstraints(minHeight: 160),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(10),
              ),
              child: _visibleLines.isEmpty
                  ? Center(
                      child: running
                          ? LoadingRing.small
                          : Text(
                              _runError ?? '—',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                              ),
                            ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      itemCount: _visibleLines.length,
                      itemBuilder: (_, i) => SelectableText(
                        _visibleLines[i],
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          height: 1.35,
                        ),
                      ),
                    ),
            ),
          ),
          if (_runError case final err?)
            Text(err, style: TextStyle(fontSize: 12, color: scheme.error)),
          if (failed && _exitCode != null && _exitCode != 0)
            Text(
              l10n.pluginDepsInstallFailedHint,
              style: TextStyle(fontSize: 12, color: scheme.error),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8,
            children: [
              if (_exitCode case final code?) ...[
                _StatusPill(
                  label: l10n.pluginExitCode(code),
                  bg: (code == 0 ? Colors.green : scheme.error).withValues(
                    alpha: 0.14,
                  ),
                  fg: code == 0 ? Colors.green : scheme.error,
                  monospace: true,
                ),
                const Spacer(),
              ],
              if (failed && cmd.isNotEmpty)
                Btn.text(
                  text: libL10n.copy,
                  onTap: () {
                    Pfs.copy(cmd);
                    Toast.show(libL10n.copy);
                  },
                ),
              if (failed && terminalSpi != null && cmd.isNotEmpty)
                Btn.text(
                  text: l10n.pluginDepsOpenTerminal,
                  onTap: () => _openInTerminal(cmd),
                ),
              if (running)
                Btn.text(
                  text: libL10n.cancel,
                  onTap: () => _cancel?.cancel(),
                )
              else
                Btn.ok(
                  onTap: () =>
                      context.popSheet(_phase == _DepsPhase.succeeded),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  final String label;
  final Color bg;
  final Color fg;
  final bool monospace;

  const _StatusPill({
    required this.label,
    required this.bg,
    required this.fg,
    this.monospace = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: monospace ? 'monospace' : null,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }
}
