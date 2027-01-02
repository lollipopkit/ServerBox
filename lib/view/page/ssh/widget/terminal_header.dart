import 'dart:ui' show ImageFilter;

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/fl_tty.dart';
import 'package:flutter/foundation.dart';
import 'package:icons_plus/icons_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/mosh.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/monitor_terminal.dart';
import 'package:server_box/data/terminal/session_manager.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/data/terminal/terminal_status.dart';
import 'package:server_box/data/terminal/terminal_title.dart';
import 'package:server_box/data/terminal/tmux/tmux_ids.dart';
import 'package:server_box/view/page/ssh/page/args.dart';
import 'package:server_box/view/page/ssh/widget/terminal_status_dot.dart';
import 'package:server_box/view/page/ssh/widget/terminal_status_sheet.dart';
import 'package:xterm_plus/core.dart';

/// Resolved session signals used to render [TerminalTitleFormat] and seed the
/// title format customizer preview.
typedef TerminalTitleSignals = ({
  String? workingDir,
  String? userName,
  String? binaryName,
  String? oscTitle,
});

/// Short transport/mode badge shared across terminal tabs, rail rows, and
/// standalone terminal routes.
String resolveTerminalProtocolLabel({
  TerminalSession? session,
  required TerminalSource source,
  Spi? spi,
}) {
  if (session?.tmux.client != null) return 'tmux';
  final backend = session?.backend;
  if (backend is MoshShellBackend) return 'Mosh';
  if (backend is MonitorShellBackend) return 'Monitor';
  if (backend is LocalShellBackend ||
      source is LocalSource ||
      (spi != null && SpiRouteQuery.isLocalServer(spi))) {
    return 'Local';
  }
  if (source is ConsoleSource) return 'Console';
  return 'SSH';
}

/// Local shell executable path fallback for non-rootfs local terminals.
String? resolveTerminalFallbackShellPath(
  TerminalSource source, {
  TerminalSession? session,
}) {
  if (session?.backend case final LocalShellBackend local when !local.inRootfs) {
    return local.activeShellPath;
  }
  return switch (source) {
    LocalSource(rootfs: false) => LocalShellBackend.shellPath,
    ServerSource(:final spi) when SpiRouteQuery.isLocalServer(spi) =>
      LocalShellBackend.shellPath,
    _ => null,
  };
}

/// Configured SSH username fallback for `~` shortening before a live session
/// reports its connected SSH user.
String? resolveTerminalFallbackUser(Spi? spi) =>
    spi == null ? null : SpiRouteQuery.primarySshUserOf(spi);

/// Extracts live directory, user, binary name, and OSC 0/2 title signals from
/// [session] with optional fallbacks when the session has not yet reported them.
TerminalTitleSignals resolveTerminalTitleSignals(
  TerminalSession? session, {
  String? fallbackUser,
  String? fallbackShellPath,
}) {
  final activePane = session?.tmux.activePane;
  // Prefer live OSC 7 cwd (cleared on pane switch, updates on same-pane `cd`
  // inside tmux) and fall back to tmux's `pane_current_path`.
  final liveDir = session?.workingDirectory;
  final tmuxPath = activePane?.currentPath;
  final workingDir = (liveDir != null && liveDir.isNotEmpty)
      ? liveDir
      : (tmuxPath != null && tmuxPath.isNotEmpty)
      ? tmuxPath
      : null;

  final liveTitle = session?.terminalTitle;
  final tmuxTitle = activePane?.title;
  final oscTitle = (liveTitle != null && liveTitle.isNotEmpty)
      ? liveTitle
      : (tmuxTitle != null && tmuxTitle.isNotEmpty)
      ? tmuxTitle
      : null;

  final headline = session?.status.headline;
  // Only active foreground states (`working` / `blocked`) identify the running
  // program; persistent `done` / `error` notices must not shadow `{bin}`.
  final activeStatusApp =
      headline != null &&
          (headline.state == ProgramState.working ||
              headline.state == ProgramState.blocked)
      ? headline.app
      : null;

  final effectiveShellPath = switch (session?.backend) {
    final LocalShellBackend local when !local.inRootfs => local.activeShellPath,
    _ => fallbackShellPath,
  };
  final binaryName = TerminalTitleFormat.resolveBinaryName(
    tmuxCommand: activePane?.currentCommand,
    statusApp: activeStatusApp,
    oscTitle: oscTitle,
    fallbackShellPath: effectiveShellPath,
  );
  final userName = session?.connectedUser ?? fallbackUser;
  return (
    workingDir: workingDir,
    userName: userName,
    binaryName: binaryName,
    oscTitle: oscTitle,
  );
}

/// Unified two-line terminal AppBar title shared across wide, narrow, and
/// standalone terminal pages:
/// - Line 1: customizable formatted title (default `{dir} · {bin}`), red dot
///   only when disconnected, optional trailing badge (e.g. protocol pill).
/// - Line 2: on-demand OSC 7501 / OSC 9;4 program status row (collapses to 0px
///   when idle or unreported), tappable to open [showTerminalStatusSheet] with
///   an inline dismiss button for persistent `done` / `error` reports.
final class TerminalHeaderTitle extends StatefulWidget {
  const TerminalHeaderTitle({
    super.key,
    required this.session,
    required this.serverName,
    required this.protocolLabel,
    this.lifecycle,
    this.fallbackUser,
    this.fallbackShellPath,
    this.trailingBadge,
    this.onTapTitle,
    this.paneLabel,
    this.compact = false,
    this.showDisconnectedDot = true,
    this.showStatusLine = true,
  });

  final ValueListenable<TerminalSession?> session;
  final ValueListenable<TermSessionLifecycle>? lifecycle;
  final String serverName;
  final String Function() protocolLabel;
  final String? Function()? fallbackUser;
  final String? fallbackShellPath;
  final Widget Function(ColorScheme scheme)? trailingBadge;
  final VoidCallback? onTapTitle;
  final String? Function(TmuxPaneId pane)? paneLabel;
  final bool compact;
  final bool showDisconnectedDot;
  final bool showStatusLine;

  @override
  State<TerminalHeaderTitle> createState() => _TerminalHeaderTitleState();
}

final class _TerminalHeaderTitleState extends State<TerminalHeaderTitle> {
  late Listenable _outerListenable;
  TerminalSession? _boundSession;
  Listenable? _sessionListenable;

  @override
  void initState() {
    super.initState();
    _rebuildOuterListenable();
    _syncSessionListenable(widget.session.value);
  }

  @override
  void didUpdateWidget(covariant TerminalHeaderTitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session ||
        oldWidget.lifecycle != widget.lifecycle) {
      _rebuildOuterListenable();
      _syncSessionListenable(widget.session.value);
    }
  }

  void _rebuildOuterListenable() {
    _outerListenable = Listenable.merge([
      widget.session,
      ?widget.lifecycle,
      Stores.setting.termTitleFormat.listenable(),
    ]);
  }

  Listenable? _syncSessionListenable(TerminalSession? held) {
    if (identical(held, _boundSession)) return _sessionListenable;
    _boundSession = held;
    _sessionListenable = held == null
        ? null
        : Listenable.merge([held.titleMeta, held.status, held.tmux]);
    return _sessionListenable;
  }

  @override
  Widget build(BuildContext context) {
    return ListenBuilder(
      listenable: _outerListenable,
      builder: () {
        final held = widget.session.value;
        final inner = _syncSessionListenable(held);
        if (inner == null) return _buildContent(context, null);
        return ListenBuilder(
          listenable: inner,
          builder: () => _buildContent(context, held),
        );
      },
    );
  }

  Widget _buildContent(BuildContext context, TerminalSession? held) {
    final scheme = Theme.of(context).colorScheme;
    final isLive =
        widget.lifecycle?.value.status != TermSessionStatus.disconnected;
    final proto = widget.protocolLabel();
    final signals = resolveTerminalTitleSignals(
      held,
      fallbackUser: widget.fallbackUser?.call(),
      fallbackShellPath: widget.fallbackShellPath,
    );
    final template = Stores.setting.termTitleFormat.fetch();
    final titleText = TerminalTitleFormat.format(
      template: template,
      serverName: widget.serverName,
      protocol: proto,
      workingDir: signals.workingDir,
      userName: signals.userName,
      binaryName: signals.binaryName,
      oscTitle: signals.oscTitle,
    );

    final status = held?.status;
    final headline = status?.headline;
    final statusColor = headline?.colorIn(scheme);
    final hasStatusLine =
        widget.showStatusLine &&
        status != null &&
        headline != null &&
        headline.state != ProgramState.idle &&
        statusColor != null;

    // Avoid duplicating the protocol label when the template already renders `{proto}`.
    final badge = template.contains('{proto}')
        ? null
        : widget.trailingBadge?.call(scheme);
    final duration = context.motion(Durations.short3);

    Widget line1 = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!isLive && widget.showDisconnectedDot) ...[
          Container(
            key: const ValueKey('terminal-disconnected-dot'),
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: scheme.error,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 7),
        ],
        Flexible(
          child: Text(
            titleText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            strutStyle: widget.compact
                ? const StrutStyle(
                    fontSize: 12.5,
                    height: 1.0,
                    leading: 0,
                    forceStrutHeight: true,
                  )
                : null,
            style: TextStyle(
              fontSize: widget.compact ? 12.5 : 13.5,
              fontWeight: FontWeight.w600,
              height: widget.compact ? 1.0 : 1.2,
              leadingDistribution: TextLeadingDistribution.even,
            ),
          ),
        ),
        if (badge != null) ...[
          const SizedBox(width: 6),
          badge,
        ],
      ],
    );

    if (widget.onTapTitle != null) {
      line1 = InkWell(
        key: const ValueKey('terminal-header-title-tap'),
        canRequestFocus: false,
        onTap: widget.onTapTitle,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 1),
          child: line1,
        ),
      );
    }

    // Keep the MediaQuery wrapper stable across `hasStatusLine` transitions so
    // `AnimatedSizeX` preserves state and animates smoothly without font jumps.
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          line1,
          AnimatedSizeX(
            duration: duration,
            curve: Curves.easeOutCubic,
            alignment: AlignmentDirectional.topStart,
            child: hasStatusLine
                ? _StatusSecondLine(
                    status: status,
                    headline: headline,
                    color: statusColor,
                    paneLabel: widget.paneLabel,
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

final class _StatusSecondLine extends StatelessWidget {
  const _StatusSecondLine({
    required this.status,
    required this.headline,
    required this.color,
    this.paneLabel,
  });

  final TerminalStatus status;
  final TerminalStatusHeadline headline;
  final Color color;
  final String? Function(TmuxPaneId pane)? paneLabel;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final progress = headline.progress;
    final detailTitle = headline.report?.title ?? headline.app;
    final msg = headline.report?.msg;
    final detailParts = <String>[
      if (detailTitle != null && detailTitle.isNotEmpty) detailTitle,
      if (msg != null && msg.isNotEmpty && msg != detailTitle) msg,
    ];
    final extraCount = status.reportCount - 1;
    final canDismiss = headline.state.persists && headline.recordId != null;

    final Widget indicator =
        headline.state == ProgramState.working && progress != null
        ? SizedBox.square(
            dimension: 10,
            child: CircularProgressIndicator(
              value: progress.clamp(0, 100) / 100,
              strokeWidth: 1.8,
              color: color,
              backgroundColor: color.withValues(alpha: 0.24),
            ),
          )
        : Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          );

    return Padding(
      padding: const EdgeInsets.only(top: 1.5),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showExtraPill = extraCount > 0 && constraints.maxWidth >= 96;
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Semantics(
                  button: true,
                  label: headline.describe(),
                  child: InkWell(
                    key: const ValueKey('terminal-status-line'),
                    borderRadius: BorderRadius.circular(5),
                    onTap: () => showTerminalStatusSheet(
                      context,
                      status,
                      paneLabel: paneLabel,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        indicator,
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text.rich(
                            TextSpan(
                              children: [
                                TextSpan(
                                  text: headline.compactStateLabel,
                                  style: UIs.text11Grey.copyWith(
                                    color: color,
                                    fontWeight: FontWeight.w600,
                                    height: 1.15,
                                  ),
                                ),
                                if (detailParts.isNotEmpty)
                                  TextSpan(
                                    text: ' · ${detailParts.join(' · ')}',
                                    style: UIs.text11Grey.copyWith(
                                      height: 1.15,
                                    ),
                                  ),
                              ],
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (showExtraPill) ...[
                          const SizedBox(width: 5),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 0.5,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '+$extraCount',
                              style: TextStyle(
                                fontSize: 9.5,
                                height: 1.1,
                                fontWeight: FontWeight.w600,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              if (canDismiss) ...[
                const SizedBox(width: 4),
                Semantics(
                  button: true,
                  label: libL10n.clear,
                  child: Tooltip(
                    message: libL10n.clear,
                    child: InkWell(
                      key: const ValueKey('terminal-status-dismiss'),
                      customBorder: const CircleBorder(),
                      onTap: () => status.dismiss(
                        headline.recordId!,
                        pane: headline.pane,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(5),
                        child: Icon(
                          MingCute.close_line,
                          size: 13,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// On-demand floating frosted sub-pill for OSC 7501 / OSC 9;4 status reports
/// on narrow layouts. Collapses to 0px when idle, and spans the available row
/// width when active so long program messages, progress bars, `+N` badges, and
/// inline dismiss buttons remain unobstructed beside multi-session top pills.
final class TerminalStatusSubPill extends StatelessWidget {
  const TerminalStatusSubPill({
    super.key,
    required this.session,
    required this.inAlt,
    this.paneLabel,
  });

  static const double pillHeight = 26.0;

  final ValueListenable<TerminalSession?> session;
  final bool inAlt;
  final String? Function(TmuxPaneId pane)? paneLabel;

  @override
  Widget build(BuildContext context) {
    final duration = context.motion(Durations.short3);
    return ListenBuilder(
      listenable: session,
      builder: () {
        final status = session.value?.status;
        if (status == null) {
          return AnimatedSizeX(
            duration: duration,
            curve: Curves.easeOutCubic,
            alignment: AlignmentDirectional.topStart,
            child: const SizedBox.shrink(),
          );
        }
        return ListenBuilder(
          listenable: status,
          builder: () {
            final scheme = Theme.of(context).colorScheme;
            final headline = status.headline;
            final color = headline?.colorIn(scheme);
            final visible =
                headline != null &&
                headline.state != ProgramState.idle &&
                color != null;
            return AnimatedSizeX(
              duration: duration,
              curve: Curves.easeOutCubic,
              alignment: AlignmentDirectional.topStart,
              child: visible
                  ? Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: _buildPill(
                        context,
                        scheme: scheme,
                        status: status,
                        headline: headline,
                        color: color,
                      ),
                    )
                  : const SizedBox.shrink(),
            );
          },
        );
      },
    );
  }

  Widget _buildPill(
    BuildContext context, {
    required ColorScheme scheme,
    required TerminalStatus status,
    required TerminalStatusHeadline headline,
    required Color color,
  }) {
    final dark = scheme.brightness == Brightness.dark;
    final baseBg = dark
        ? scheme.surfaceContainerLow
        : scheme.surfaceContainerLowest;
    final fill = inAlt ? baseBg : baseBg.withValues(alpha: dark ? 0.74 : 0.80);
    final progress = headline.progress;
    final detailTitle = headline.report?.title ?? headline.app;
    final msg = headline.report?.msg;
    final detailParts = <String>[
      if (detailTitle != null && detailTitle.isNotEmpty) detailTitle,
      if (msg != null && msg.isNotEmpty && msg != detailTitle) msg,
    ];
    final extraCount = status.reportCount - 1;
    final canDismiss = headline.state.persists && headline.recordId != null;
    final showProgress =
        headline.state == ProgramState.working ||
        headline.state == ProgramState.blocked;
    final progressValue = progress != null
        ? progress.clamp(0, 100) / 100
        : (headline.state == ProgramState.blocked ? 1.0 : null);

    final Widget indicator =
        headline.state == ProgramState.working && progress != null
        ? SizedBox.square(
            dimension: 11,
            child: CircularProgressIndicator(
              value: progress.clamp(0, 100) / 100,
              strokeWidth: 1.8,
              color: color,
              backgroundColor: color.withValues(alpha: 0.24),
            ),
          )
        : Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          );

    final inner = Stack(
      alignment: Alignment.bottomCenter,
      children: [
        MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.2,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Flexible(
                child: Semantics(
                  button: true,
                  label: headline.describe(),
                  child: InkWell(
                    key: const ValueKey('terminal-status-line'),
                    canRequestFocus: false,
                    onTap: () => showTerminalStatusSheet(
                      context,
                      status,
                      paneLabel: paneLabel,
                    ),
                    child: SizedBox(
                      height: pillHeight,
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          9,
                          0,
                          canDismiss ? 4 : 9,
                          0,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            indicator,
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(
                                      text: headline.compactStateLabel,
                                      style: UIs.text11Grey.copyWith(
                                        color: color,
                                        fontWeight: FontWeight.w700,
                                        height: 1.0,
                                        leadingDistribution:
                                            TextLeadingDistribution.even,
                                      ),
                                    ),
                                    if (detailParts.isNotEmpty)
                                      TextSpan(
                                        text: ' · ${detailParts.join(' · ')}',
                                        style: UIs.text11Grey.copyWith(
                                          color: scheme.onSurfaceVariant,
                                          height: 1.0,
                                          leadingDistribution:
                                              TextLeadingDistribution.even,
                                        ),
                                      ),
                                  ],
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (extraCount > 0) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  '+$extraCount',
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    height: 1.1,
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (canDismiss)
                Semantics(
                  button: true,
                  label: libL10n.clear,
                  child: Tooltip(
                    message: libL10n.clear,
                    child: InkWell(
                      key: const ValueKey('terminal-status-dismiss'),
                      canRequestFocus: false,
                      onTap: () => status.dismiss(
                        headline.recordId!,
                        pane: headline.pane,
                      ),
                      child: SizedBox(
                        width: 26,
                        height: pillHeight,
                        child: Center(
                          child: Icon(
                            MingCute.close_line,
                            size: 12.5,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (showProgress)
          Positioned(
            left: 10,
            right: 10,
            bottom: 0,
            child: IgnorePointer(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: SizedBox(
                  height: TerminalHeaderProgressHairline.height,
                  child: LinearProgressIndicator(
                    key: const ValueKey('terminal-status-progress'),
                    value: progressValue,
                    minHeight: TerminalHeaderProgressHairline.height,
                    backgroundColor: color.withValues(alpha: 0.16),
                    color: color,
                  ),
                ),
              ),
            ),
          ),
      ],
    );

    final material = Material(
      key: const ValueKey('terminal-status-sub-pill'),
      color: fill,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: inner,
    );
    if (inAlt) return material;
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: material,
      ),
    );
  }
}

/// Fixed 2px AppBar bottom slot that renders a subtle hairline at rest and
/// overlays a progress bar while OSC 7501 / OSC 9;4 reports `working` or
/// `blocked`, taking zero extra height.
final class TerminalHeaderProgressHairline extends StatelessWidget
    implements PreferredSizeWidget {
  const TerminalHeaderProgressHairline({
    super.key,
    required this.session,
    this.showIdleHairline = true,
  });

  static const double height = 2.0;

  final ValueListenable<TerminalSession?> session;
  final bool showIdleHairline;

  @override
  Size get preferredSize => const Size.fromHeight(height);

  @override
  Widget build(BuildContext context) {
    return ListenBuilder(
      listenable: session,
      builder: () {
        final status = session.value?.status;
        if (status == null) return _idleHairline(context);
        return ListenBuilder(
          listenable: status,
          builder: () {
            final headline = status.headline;
            final scheme = Theme.of(context).colorScheme;
            final color = headline?.colorIn(scheme);
            final showProgress =
                headline != null &&
                color != null &&
                (headline.state == ProgramState.working ||
                    headline.state == ProgramState.blocked);
            if (!showProgress) return _idleHairline(context);
            final value = headline.progress != null
                ? headline.progress!.clamp(0, 100) / 100
                : (headline.state == ProgramState.blocked ? 1.0 : null);
            return SizedBox(
              height: height,
              child: LinearProgressIndicator(
                key: const ValueKey('terminal-status-progress'),
                value: value,
                minHeight: height,
                backgroundColor: Hairline.color(context),
                color: color,
              ),
            );
          },
        );
      },
    );
  }

  Widget _idleHairline(BuildContext context) {
    if (!showIdleHairline) return const SizedBox.shrink();
    return SizedBox(
      height: height,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Divider(
          height: Hairline.thickness,
          thickness: Hairline.thickness,
          color: Hairline.color(context),
        ),
      ),
    );
  }
}
