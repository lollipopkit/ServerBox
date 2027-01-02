part of 'tab.dart';

/// Renders a single [_SshTabGroup]'s 1..4 panes with resizable split seams,
/// per-pane headers (on wide layouts), and an optional broadcast input bar.
///
/// Every pane stays mounted under a stable [ValueKey] with a fixed wrapper tree
/// (`Positioned` -> `Offstage` -> `ExcludeFocus` -> `TickerMode`) so resizing
/// across breakpoints or toggling split/maximize never reparents [SSHPage] or
/// leaks focus into hidden panes.
final class _TermSplitArea extends StatefulWidget {
  const _TermSplitArea({
    required this.group,
    required this.tabFocus,
    required this.wide,
    required this.onFocusPane,
    required this.onClosePane,
    required this.onToggleMaximize,
    required this.onSetRatio,
    required this.onToggleBroadcast,
    required this.onTogglePaneBroadcast,
  });

  final _SshTabGroup group;
  final FocusNode tabFocus;
  final bool wide;
  final ValueChanged<String> onFocusPane;
  final ValueChanged<String> onClosePane;
  final ValueChanged<String> onToggleMaximize;
  final void Function(WsPath path, double ratio) onSetRatio;
  final VoidCallback onToggleBroadcast;
  final ValueChanged<String> onTogglePaneBroadcast;

  @override
  State<_TermSplitArea> createState() => _TermSplitAreaState();
}

final class _TermSplitAreaState extends State<_TermSplitArea> {
  final _resizing = ValueNotifier<bool>(false);
  bool _syncScheduled = false;

  @override
  void initState() {
    super.initState();
    widget.group.syncPaneVisibility(narrow: !widget.wide);
  }

  @override
  void didUpdateWidget(covariant _TermSplitArea oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.wide != oldWidget.wide || widget.group != oldWidget.group) {
      _scheduleVisibilitySync();
    }
  }

  void _scheduleVisibilitySync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      if (!mounted) return;
      widget.group.syncPaneVisibility(narrow: !widget.wide);
    });
  }

  @override
  void dispose() {
    _resizing.dispose();
    super.dispose();
  }

  void _forwardTabFocus(bool hasFocus) {
    if (hasFocus && widget.tabFocus.hasPrimaryFocus) {
      widget.group.focusedPane.pageKey.currentState?.focusTerminal(
        keyboard: false,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final group = widget.group;
    return Focus(
      focusNode: widget.tabFocus,
      skipTraversal: true,
      onFocusChange: _forwardTabFocus,
      child: ListenBuilder(
        listenable: group.revision,
        builder: () {
          final showBroadcastBar = group.broadcast && group.isMultiPane;
          final overlay = TerminalTopOverlayScope.maybeOf(context);
          final narrowOverlayTop =
              showBroadcastBar && overlay != null && overlay.active
              ? overlay.totalInset
              : 0.0;
          return Column(
            children: [
              if (narrowOverlayTop > 0) SizedBox(height: narrowOverlayTop),
              if (showBroadcastBar)
                _BroadcastBar(
                  group: group,
                  onTogglePane: widget.onTogglePaneBroadcast,
                  onStop: widget.onToggleBroadcast,
                ),
              Expanded(
                child: TerminalTopOverlayScope(
                  statusBarInset: narrowOverlayTop > 0
                      ? 0
                      : (overlay?.statusBarInset ?? 0),
                  islandHeight: narrowOverlayTop > 0
                      ? 0
                      : (overlay?.islandHeight ?? 0),
                  child: MediaQuery.removePadding(
                    context: context,
                    removeTop: narrowOverlayTop > 0,
                    child: LayoutBuilder(
                      builder: (context, cons) {
                    final full = Offset.zero & cons.biggest;
                    final empty = full.isEmpty;

                    final Map<String, Rect> shown;
                    final List<WsSeam> seams;
                    final Rect fallbackRect;
                    if (empty) {
                      shown = const {};
                      seams = const [];
                      fallbackRect = const Rect.fromLTWH(0, 0, 320, 240);
                    } else {
                      final WsNode<String> effectiveTree;
                      if (!widget.wide) {
                        effectiveTree = WsLeaf(group.focusedPane.id);
                      } else if (group.maximizedPaneId != null &&
                          group.panes.containsKey(group.maximizedPaneId)) {
                        effectiveTree = WsLeaf(group.maximizedPaneId!);
                      } else {
                        effectiveTree = group.layout;
                      }
                      final laid = effectiveTree.layout(
                        full,
                        idOf: (id) => id,
                        gap: effectiveTree is WsSplit<String>
                            ? Hairline.thickness
                            : 0,
                      );
                      shown = {for (final p in laid.panes) p.id: p.rect};
                      seams = laid.seams;
                      fallbackRect = laid.panes.firstOrNull?.rect ?? full;
                    }
                    final multiShown = shown.length > 1;

                    return Stack(
                      children: [
                        for (final pane in group.orderedPanes)
                          _buildPositionedPane(
                            pane: pane,
                            rect: shown[pane.id],
                            fallbackRect: fallbackRect,
                            multiShown: multiShown,
                          ),
                        if (multiShown)
                          for (final seam in seams)
                            _TermSplitSeam(
                              key: ValueKey('seam-${seam.path.join('-')}'),
                              seam: seam,
                              resizing: _resizing,
                              onSetRatio: widget.onSetRatio,
                            ),
                      ],
                    );
                  },
                ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildPositionedPane({
    required _SshPane pane,
    required Rect? rect,
    required Rect fallbackRect,
    required bool multiShown,
  }) {
    final group = widget.group;
    final focused = pane.id == group.focusedPaneId;
    final hidden = rect == null;
    final targetRect = hidden
        ? (group.lastPaneRects[pane.id] ??= fallbackRect)
        : (group.lastPaneRects[pane.id] = rect);

    return Positioned.fromRect(
      key: ValueKey('pane-${pane.id}'),
      rect: targetRect,
      child: Offstage(
        offstage: hidden,
        child: ExcludeFocus(
          excluding: hidden,
          child: TickerMode(
            enabled: !hidden,
            child: _PaneSurface(
              key: ValueKey('pane-surface-${pane.id}'),
              pane: pane,
              wide: widget.wide,
              multiPane: group.isMultiPane,
              multiShown: multiShown,
              focused: focused,
              maximized: group.maximizedPaneId == pane.id,
              broadcastActive: group.broadcast && pane.broadcastIncluded,
              onFocus: () {
                widget.onFocusPane(pane.id);
                pane.pageKey.currentState?.focusTerminal(keyboard: false);
              },
              onToggleMaximize: () => widget.onToggleMaximize(pane.id),
              onClose: () => widget.onClosePane(pane.id),
            ),
          ),
        ),
      ),
    );
  }
}

final class _PaneSurface extends StatelessWidget {
  const _PaneSurface({
    super.key,
    required this.pane,
    required this.wide,
    required this.multiPane,
    required this.multiShown,
    required this.focused,
    required this.maximized,
    required this.broadcastActive,
    required this.onFocus,
    required this.onToggleMaximize,
    required this.onClose,
  });

  final _SshPane pane;
  final bool wide;
  final bool multiPane;
  final bool multiShown;
  final bool focused;
  final bool maximized;
  final bool broadcastActive;
  final VoidCallback onFocus;
  final VoidCallback onToggleMaximize;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final Color? borderColor = !multiShown
        ? null
        : broadcastActive
        ? _warnColor(scheme).withValues(alpha: 0.45)
        : focused
        ? scheme.primary.withValues(alpha: 0.35)
        : null;

    // Keep the wrapper tree identical across single-pane and multi-pane states
    // so toggling split/maximize never triggers a GlobalKey reparent of SSHPage.
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) {
        if (multiShown && !focused) onFocus();
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          Column(
            children: [
              if (wide && multiPane)
                _PaneHeader(
                  pane: pane,
                  multiPane: multiPane,
                  focused: focused,
                  maximized: maximized,
                  onTap: onFocus,
                  onToggleMaximize: onToggleMaximize,
                  onClose: onClose,
                )
              else
                const SizedBox.shrink(),
              Expanded(
                key: ValueKey('pane-body-${pane.id}'),
                child: pane.page,
              ),
            ],
          ),
          if (multiShown && borderColor != null)
            IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border.all(
                    color: borderColor,
                    width: Hairline.thickness,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Compact pane header shown on wide layouts above each terminal pane,
/// combining the customizable `{dir} · {bin}` title, protocol pill, on-demand
/// OSC 7501 status row, and progress hairline.
final class _PaneHeader extends StatelessWidget {
  const _PaneHeader({
    required this.pane,
    required this.multiPane,
    required this.focused,
    required this.maximized,
    required this.onTap,
    required this.onToggleMaximize,
    required this.onClose,
  });

  final _SshPane pane;
  final bool multiPane;
  final bool focused;
  final bool maximized;
  final VoidCallback onTap;
  final VoidCallback onToggleMaximize;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    final bg = dark
        ? (focused
              ? scheme.surfaceContainerLowest
              : Color.lerp(scheme.surfaceContainerLowest, Colors.black, 0.35)!)
        : (focused ? scheme.surfaceContainerLow : scheme.surfaceContainer);
    return Material(
      color: bg,
      child: InkWell(
        onTap: onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 32),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 2, 6, 2),
                child: Row(
                  children: [
                    Expanded(
                      child: TerminalHeaderTitle(
                        session: pane.session,
                        lifecycle: pane.lifecycle,
                        serverName: pane.name,
                        protocolLabel: () => pane.protocolLabel,
                        fallbackUser: () => pane.fallbackUser,
                        fallbackShellPath: pane.fallbackShellPath,
                        trailingBadge: (s) => _ProtoPill(
                          label: pane.protocolLabel,
                          color: pane.protocolColor(s),
                        ),
                        paneLabel: (p) =>
                            pane.pageKey.currentState?.tmuxPaneLabel(p),
                      ),
                    ),
                    if (multiPane) ...[
                      const SizedBox(width: 4),
                      Btn.icon(
                        icon: Icon(
                          maximized
                              ? Icons.close_fullscreen
                              : Icons.open_in_full,
                          size: 14,
                          color: maximized
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                        text: maximized
                            ? l10n.workspaceRestore
                            : l10n.workspaceMaximize,
                        onTap: onToggleMaximize,
                      ),
                      Btn.icon(
                        icon: Icon(
                          Icons.close,
                          size: 14,
                          color: scheme.onSurfaceVariant,
                        ),
                        text: l10n.workspaceClosePane,
                        onTap: onClose,
                      ),
                    ],
                  ],
                ),
              ),
            ),
            TerminalHeaderProgressHairline(session: pane.session),
          ],
        ),
      ),
    );
  }
}

/// Resizable split seam between two halves of a [WsSplit]: drag to resize,
/// double-tap to restore 50/50.
final class _TermSplitSeam extends StatefulWidget {
  const _TermSplitSeam({
    super.key,
    required this.seam,
    required this.resizing,
    required this.onSetRatio,
  });

  final WsSeam seam;
  final ValueNotifier<bool> resizing;
  final void Function(WsPath path, double ratio) onSetRatio;

  @override
  State<_TermSplitSeam> createState() => _TermSplitSeamState();
}

final class _TermSplitSeamState extends State<_TermSplitSeam> {
  bool _hover = false;
  bool _dragging = false;
  double _ratio = 0.5;

  @override
  void dispose() {
    if (_dragging) {
      widget.resizing.value = false;
    }
    super.dispose();
  }

  void _endDrag() {
    if (!_dragging) return;
    _dragging = false;
    widget.resizing.value = false;
  }

  @override
  Widget build(BuildContext context) {
    final seam = widget.seam;
    final row = seam.axis == WsAxis.row;
    final scheme = Theme.of(context).colorScheme;
    final hairline = Hairline.color(context);

    return Positioned.fromRect(
      rect: seam.rect,
      child: ValBuilder<bool>(
        listenable: widget.resizing,
        builder: (resizing) {
          final active = _hover || resizing;
          return MouseRegion(
            cursor: row
                ? SystemMouseCursors.resizeColumn
                : SystemMouseCursors.resizeRow,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onDoubleTap: () => widget.onSetRatio(seam.path, 0.5),
              onPanStart: (_) {
                _ratio = seam.ratio;
                _dragging = true;
                widget.resizing.value = true;
              },
              onPanUpdate: (d) {
                if (seam.extent <= 0) return;
                _ratio = WsSplit.clampRatio(
                  _ratio + (row ? d.delta.dx : d.delta.dy) / seam.extent,
                );
                widget.onSetRatio(seam.path, _ratio);
              },
              onPanEnd: (_) => _endDrag(),
              onPanCancel: _endDrag,
              child: Tooltip(
                message: l10n.workspaceSeamTip,
                waitDuration: const Duration(seconds: 1),
                child: Center(
                  child: AnimatedContainer(
                    duration: context.motion(Durations.short3),
                    width: row
                        ? (active ? 3 : Hairline.thickness)
                        : double.infinity,
                    height: row
                        ? double.infinity
                        : (active ? 3 : Hairline.thickness),
                    color: active ? scheme.primary : hairline,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Compact top banner shown only while multi-pane broadcast input is active.
final class _BroadcastBar extends StatelessWidget {
  const _BroadcastBar({
    required this.group,
    required this.onTogglePane,
    required this.onStop,
  });

  final _SshTabGroup group;
  final ValueChanged<String> onTogglePane;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final warn = _warnColor(scheme);
    return DecoratedBox(
      key: const ValueKey('terminal-broadcast-bar'),
      decoration: BoxDecoration(
        color: warn.withValues(alpha: 0.13),
        border: Border(
          bottom: BorderSide(
            color: warn.withValues(alpha: 0.32),
            width: Hairline.thickness,
          ),
        ),
      ),
      child: SizedBox(
        height: 32,
        child: Padding(
          padding: const EdgeInsets.only(left: 10, right: 4),
          child: Row(
            children: [
              Icon(Icons.podcasts, size: 14, color: warn),
              const SizedBox(width: 6),
              Expanded(
                child: EdgeFadeRow(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Text(
                        l10n.workspaceSyncBarPartial(
                          group.broadcastTargetCount,
                          group.paneCount,
                        ),
                        maxLines: 1,
                        style: UIs.text12.copyWith(
                          color: warn,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 8),
                      for (final (i, pane) in group.orderedPanes.indexed) ...[
                        if (i > 0) const SizedBox(width: 5),
                        _BroadcastTargetChip(
                          label: pane.name,
                          included: pane.broadcastIncluded,
                          color: warn,
                          onTap: () => onTogglePane(pane.id),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Btn.icon(
                icon: Icon(Icons.close, size: 15, color: warn),
                text: l10n.workspaceSyncOff,
                onTap: onStop,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

final class _BroadcastTargetChip extends StatelessWidget {
  const _BroadcastTargetChip({
    required this.label,
    required this.included,
    required this.color,
    required this.onTap,
  });

  final String label;
  final bool included;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: included ? color.withValues(alpha: 0.16) : Colors.transparent,
      shape: StadiumBorder(
        side: BorderSide(
          color: color.withValues(alpha: included ? 0.85 : 0.35),
          width: Hairline.thickness,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                included ? Icons.check : Icons.remove,
                size: 11,
                color: color.withValues(alpha: included ? 1.0 : 0.55),
              ),
              const SizedBox(width: 3),
              Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: color.withValues(alpha: included ? 1.0 : 0.55),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
