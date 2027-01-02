part of 'tab.dart';

/// Wide-screen top tab strip spanning the full terminal tab width:
/// collapsible sidebar toggle (hidden on Launchpad), horizontal session tabs,
/// inline `+` Launchpad button, and compact terminal actions.
final class _DeskTabStrip extends StatelessWidget
    implements PreferredSizeWidget {
  const _DeskTabStrip({
    required this.sessions,
    required this.search,
    required this.sortVersion,
    required this.railCollapsed,
    required this.onToggleRail,
    required this.onSelectTab,
    required this.onOpenLaunchpad,
    required this.onCloseTabId,
    required this.onQuickSwitch,
    required this.onSplitRight,
    required this.onSplitDown,
    required this.onToggleBroadcast,
    required this.onToggleMetrics,
    required this.onOpenSnippets,
    required this.onOpenAi,
    required this.sortAction,
    required this.settingsAction,
    required this.overflowActions,
  });

  static const double height = 42.0 + Hairline.thickness;
  static const double _kCompactToolsThreshold = 560.0;

  final SessionTabsController<_SshTabGroup> sessions;
  final InlineSearchController search;
  final Listenable sortVersion;
  final ValueListenable<bool> railCollapsed;
  final VoidCallback onToggleRail;
  final ValueChanged<int> onSelectTab;
  final VoidCallback onOpenLaunchpad;
  final ValueChanged<String> onCloseTabId;
  final VoidCallback onQuickSwitch;
  final VoidCallback onSplitRight;
  final VoidCallback onSplitDown;
  final VoidCallback onToggleBroadcast;
  final VoidCallback onToggleMetrics;
  final VoidCallback onOpenSnippets;
  final VoidCallback onOpenAi;
  final BarAction sortAction;
  final BarAction settingsAction;
  final List<ContextMenuAction> Function(
    SessionTab<_SshTabGroup> tab, {
    required bool compactTools,
  })
  overflowActions;

  @override
  Size get preferredSize => const Size.fromHeight(height);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hairline = Hairline.color(context);
    final metricsListenable = Stores.setting.termMetricsBar.listenable();
    final listenable = Listenable.merge([
      sessions,
      sortVersion,
      railCollapsed,
      metricsListenable,
    ]);

    return ListenBuilder(
      listenable: listenable,
      builder: () {
        final current = sessions.current;
        final isLaunchpad = current == null;
        return DecoratedBox(
          key: const ValueKey('desk-terminal-strip'),
          decoration: BoxDecoration(
            color: theme.scaffoldBackgroundColor,
            border: Border(
              bottom: BorderSide(color: hairline, width: Hairline.thickness),
            ),
          ),
          child: WindowControlsInset(
            child: SafeArea(
              bottom: false,
              child: SizedBox(
                height: 42,
                child: LayoutBuilder(
                  builder: (context, cons) {
                    final compactTools =
                        cons.maxWidth < _kCompactToolsThreshold;
                    final searchWidth = (cons.maxWidth * 0.28).clamp(
                      120.0,
                      210.0,
                    );
                    return Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        children: [
                          if (!isLaunchpad) ...[
                            _StripIconBtn(
                              key: const ValueKey('terminal-rail-toggle'),
                              icon: Icons.view_sidebar_outlined,
                              flipIconX: true,
                              tooltip: railCollapsed.value
                                  ? libL10n.open
                                  : libL10n.fold,
                              subtleActive: !railCollapsed.value,
                              onTap: onToggleRail,
                            ),
                            const SizedBox(width: 6),
                          ],
                          Expanded(
                            child: sessions.tabs.isEmpty
                                ? Align(
                                    alignment: AlignmentDirectional.centerStart,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                      ),
                                      child: Text(
                                        libL10n.terminal,
                                        style: const TextStyle(
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  )
                                : EdgeFadeRow(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 6,
                                    ),
                                    child: Row(
                                      children: [
                                        for (
                                          var i = 0;
                                          i < sessions.tabs.length;
                                          i++
                                        ) ...[
                                          if (i > 0) const SizedBox(width: 4),
                                          _DeskTabChip(
                                            tab: sessions.tabs[i],
                                            selected: sessions.index == i + 1,
                                            onTap: () => onSelectTab(i + 1),
                                            onClose: () => onCloseTabId(
                                              sessions.tabs[i].id,
                                            ),
                                          ),
                                        ],
                                        const SizedBox(width: 4),
                                        _StripIconBtn(
                                          key: const ValueKey(
                                            'terminal-new-tab',
                                          ),
                                          icon: Icons.add,
                                          tooltip: libL10n.select,
                                          active: isLaunchpad,
                                          onTap: onOpenLaunchpad,
                                        ),
                                      ],
                                    ),
                                  ),
                          ),
                          if (sessions.tabs.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              child: SizedBox(
                                height: 16,
                                child: VerticalDivider(
                                  width: Hairline.thickness,
                                  thickness: Hairline.thickness,
                                  color: hairline,
                                ),
                              ),
                            ),
                          if (isLaunchpad) ...[
                            SizedBox(
                              width: searchWidth,
                              child: SearchPill(
                                controller: search.text,
                                hint: libL10n.search,
                                compact: true,
                                onChanged: (v) =>
                                    search.value = v.isEmpty ? null : v,
                              ),
                            ),
                            const SizedBox(width: 4),
                            sortAction.button(),
                            settingsAction.button(),
                          ] else ...[
                            ListenBuilder(
                              listenable: current.data.revision,
                              builder: () {
                                final group = current.data;
                                final metricsOn = metricsListenable.value;
                                final canSplit =
                                    group.paneCount < kMaxTerminalPanesPerTab;
                                return Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    _StripIconBtn(
                                      key: const ValueKey(
                                        'terminal-quick-switch',
                                      ),
                                      icon: Icons.search,
                                      tooltip: l10n.workspaceQuickOpen,
                                      onTap: onQuickSwitch,
                                    ),
                                    const SizedBox(width: 2),
                                    _StripIconBtn(
                                      key: const ValueKey(
                                        'terminal-split-right',
                                      ),
                                      icon: Icons.vertical_split_outlined,
                                      tooltip: l10n.workspaceSplitRight,
                                      onTap: canSplit ? onSplitRight : null,
                                    ),
                                    if (!compactTools) ...[
                                      const SizedBox(width: 2),
                                      _StripIconBtn(
                                        key: const ValueKey(
                                          'terminal-split-down',
                                        ),
                                        icon: Icons.horizontal_split_outlined,
                                        tooltip: l10n.workspaceSplitDown,
                                        onTap: canSplit ? onSplitDown : null,
                                      ),
                                    ],
                                    const SizedBox(width: 2),
                                    _StripIconBtn(
                                      key: const ValueKey(
                                        'terminal-broadcast-btn',
                                      ),
                                      icon: Icons.podcasts,
                                      tooltip: group.broadcast
                                          ? l10n.workspaceSyncOff
                                          : l10n.workspaceSyncOn,
                                      warnActive: group.broadcast,
                                      onTap: onToggleBroadcast,
                                    ),
                                    if (!compactTools) ...[
                                      const SizedBox(width: 2),
                                      _StripIconBtn(
                                        icon: Icons.monitor_heart_outlined,
                                        tooltip: l10n.termMetricsBar,
                                        subtleActive: metricsOn,
                                        onTap: onToggleMetrics,
                                      ),
                                      const SizedBox(width: 2),
                                      _StripIconBtn(
                                        icon: Icons.code,
                                        tooltip: libL10n.snippet,
                                        onTap: onOpenSnippets,
                                      ),
                                    ],
                                    const SizedBox(width: 2),
                                    _StripIconBtn(
                                      icon: Icons.auto_awesome,
                                      tooltip: l10n.askAi,
                                      onTap: onOpenAi,
                                    ),
                                    const SizedBox(width: 2),
                                    ContextMenuButton(
                                      tooltip: libL10n.more,
                                      actions: () => overflowActions(
                                        current,
                                        compactTools: compactTools,
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

final class _DeskTabChip extends StatelessWidget {
  const _DeskTabChip({
    required this.tab,
    required this.selected,
    required this.onTap,
    required this.onClose,
  });

  final SessionTab<_SshTabGroup> tab;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    final hairline = Hairline.color(context);
    final group = tab.data;
    final activeBg = dark
        ? scheme.surfaceContainerHigh
        : scheme.surfaceContainerLowest;
    final hoverBg = dark
        ? scheme.surfaceContainer
        : scheme.onSurface.withValues(alpha: 0.06);

    return ListenBuilder(
      listenable: group.revision,
      builder: () => ListenBuilder(
        listenable: Listenable.merge([
          for (final p in group.panes.values) p.lifecycle,
        ]),
        builder: () {
          final pane = group.focusedPane;
          final liveColor = group.isLive ? _okColor(scheme) : scheme.error;
          return Hover(
            builder: (hovered) {
              final showClose = selected || hovered;
              return ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 210,
                  minHeight: 30,
                  maxHeight: 30,
                ),
                child: Material(
                  key: ValueKey('desk-tab-${tab.id}'),
                  color: selected
                      ? activeBg
                      : hovered
                      ? hoverBg
                      : Colors.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7),
                    side: selected
                        ? BorderSide(color: hairline, width: Hairline.thickness)
                        : BorderSide.none,
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onTap,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 9, right: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          TerminalStatusDot(
                            pane.session,
                            ringed: false,
                            idle: SideMarkDot(color: liveColor, ringed: false),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              group.displayTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: UIs.text12.copyWith(
                                color: selected
                                    ? scheme.onSurface
                                    : scheme.onSurfaceVariant,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          if (group.isMultiPane) ...[
                            const SizedBox(width: 6),
                            DecoratedBox(
                              decoration: BoxDecoration(
                                color: selected
                                    ? scheme.primaryContainer
                                    : scheme.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                child: Text(
                                  '${group.paneCount}',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: kTabularFigures,
                                    color: selected
                                        ? scheme.onPrimaryContainer
                                        : scheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(width: 4),
                          Opacity(
                            opacity: showClose ? 1.0 : 0.0,
                            child: IgnorePointer(
                              ignoring: !showClose,
                              child: Tooltip(
                                message:
                                    '${libL10n.close} ${group.displayTitle}',
                                child: InkWell(
                                  key: ValueKey('desk-tab-close-${tab.id}'),
                                  borderRadius: BorderRadius.circular(5),
                                  onTap: onClose,
                                  child: SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: Center(
                                      child: Icon(
                                        Icons.close,
                                        size: 13,
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

final class _StripIconBtn extends StatelessWidget {
  const _StripIconBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    this.active = false,
    this.subtleActive = false,
    this.warnActive = false,
    this.flipIconX = false,
    this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final bool active;
  final bool subtleActive;
  final bool warnActive;
  final bool flipIconX;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    final warn = _warnColor(scheme);
    final Color? bg = warnActive
        ? warn.withValues(alpha: 0.16)
        : active
        ? scheme.primaryContainer
        : subtleActive
        ? (dark ? scheme.surfaceContainerHigh : scheme.surfaceContainerHighest)
        : null;
    final Color fg = onTap == null
        ? scheme.onSurfaceVariant.withValues(alpha: 0.38)
        : warnActive
        ? warn
        : active
        ? scheme.onPrimaryContainer
        : subtleActive
        ? scheme.onSurface
        : scheme.onSurfaceVariant;

    Widget glyph = Icon(icon, size: 16, color: fg);
    if (flipIconX) {
      glyph = Transform.flip(flipX: true, child: glyph);
    }

    return Tooltip(
      message: tooltip,
      child: Material(
        color: bg ?? Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(width: 30, height: 30, child: Center(child: glyph)),
        ),
      ),
    );
  }
}

/// Narrow-screen floating-island header (Option D): blends seamlessly into the
/// terminal canvas with a full-capsule session switcher island (dot + title +
/// protocol pill + live count, swipeable & wholly tappable) paired with a
/// compact action capsule (Snippets, AI, More).
final class _PhoneSessionHeader extends StatefulWidget
    implements PreferredSizeWidget {
  const _PhoneSessionHeader({
    required this.sessions,
    required this.onTapPill,
    required this.onSwipePrev,
    required this.onSwipeNext,
    required this.onCyclePane,
    required this.onOpenSnippets,
    required this.onOpenAi,
    required this.overflowActions,
    this.onOpenTextView,
  });

  static const double height = 58.0;

  final SessionTabsController<_SshTabGroup> sessions;
  final VoidCallback onTapPill;
  final VoidCallback onSwipePrev;
  final VoidCallback onSwipeNext;
  final VoidCallback onCyclePane;
  final VoidCallback onOpenSnippets;
  final VoidCallback onOpenAi;
  final List<ContextMenuAction> Function(SessionTab<_SshTabGroup> tab)
  overflowActions;
  final VoidCallback? onOpenTextView;

  @override
  Size get preferredSize => const Size.fromHeight(height);

  @override
  State<_PhoneSessionHeader> createState() => _PhoneSessionHeaderState();
}

final class _PhoneSessionHeaderState extends State<_PhoneSessionHeader> {
  double _dragDelta = 0;

  void _onDragEnd(DragEndDetails details) {
    final delta = _dragDelta;
    _dragDelta = 0;
    if (widget.sessions.tabs.length <= 1) return;
    final velocity = details.primaryVelocity ?? 0;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final dir = rtl ? -1 : 1;
    final sv = velocity * dir;
    final sd = delta * dir;
    if (sv < -250 || sd <= -48) {
      widget.onSwipeNext();
    } else if (sv > 250 || sd >= 48) {
      widget.onSwipePrev();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenBuilder(
      listenable: widget.sessions,
      builder: () {
        final current = widget.sessions.current;
        if (current == null) {
          return CustomAppBar(
            title: Text(
              libL10n.terminal,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
          );
        }

        return TerminalLookScope(
          adaptTheme: false,
          builder: (context, look) {
            final theme = Theme.of(context);
            final scheme = theme.colorScheme;
            final hairline = Hairline.color(context);
            final hasBg = theme.scaffoldBackgroundColor.a == 0;
            final barBg = hasBg ? Colors.transparent : look.background;
            final islandBg = scheme.brightness == Brightness.dark
                ? scheme.surfaceContainerLow
                : scheme.surfaceContainerLowest;

            return ListenBuilder(
              listenable: current.data.revision,
              builder: () {
                final group = current.data;
                final pane = group.focusedPane;
                final ordered = group.orderedPanes;
                final paneIdx = ordered.indexWhere((p) => p.id == pane.id) + 1;

                return ListenBuilder(
                  listenable: pane.lifecycle,
                  builder: () {
                    final liveColor = group.isLive
                        ? _okColor(scheme)
                        : scheme.error;
                    return ColoredBox(
                      color: barBg,
                      child: WindowControlsInset(
                        child: SafeArea(
                          bottom: false,
                          child: SizedBox(
                            height: _PhoneSessionHeader.height,
                            child: Column(
                              children: [
                                Expanded(
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.translucent,
                                    onHorizontalDragStart: (_) => _dragDelta = 0,
                                    onHorizontalDragUpdate: (d) =>
                                        _dragDelta += d.delta.dx,
                                    onHorizontalDragEnd: _onDragEnd,
                                    onHorizontalDragCancel: () => _dragDelta = 0,
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                      ),
                                      child: Row(
                                        children: [
                                      Expanded(
                                        child: Material(
                                          key: const ValueKey(
                                            'phone-session-pill',
                                          ),
                                          color: islandBg,
                                          shape: StadiumBorder(
                                            side: BorderSide(
                                              color: hairline,
                                              width: Hairline.thickness,
                                            ),
                                          ),
                                          clipBehavior: Clip.antiAlias,
                                          child: InkWell(
                                            onTap: widget.onTapPill,
                                            child: ConstrainedBox(
                                              constraints: const BoxConstraints(
                                                minHeight: 36,
                                              ),
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.fromLTRB(
                                                      10,
                                                      3,
                                                      8,
                                                      3,
                                                    ),
                                                child: Row(
                                                  children: [
                                                    TerminalStatusDot(
                                                      pane.session,
                                                      ringed: false,
                                                      idle: SideMarkDot(
                                                        color: liveColor,
                                                        ringed: false,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 7),
                                                    Expanded(
                                                      child:
                                                          TerminalHeaderTitle(
                                                            session:
                                                                pane.session,
                                                            lifecycle:
                                                                pane.lifecycle,
                                                            serverName:
                                                                pane.name,
                                                            protocolLabel: () =>
                                                                pane.protocolLabel,
                                                            fallbackUser: () =>
                                                                pane.fallbackUser,
                                                            fallbackShellPath: pane
                                                                .fallbackShellPath,
                                                            compact: true,
                                                            showDisconnectedDot:
                                                                false,
                                                            trailingBadge: (s) =>
                                                                _ProtoPill(
                                                                  label: pane
                                                                      .protocolLabel,
                                                                  color: pane
                                                                      .protocolColor(
                                                                        s,
                                                                      ),
                                                                ),
                                                            onTapTitle: widget
                                                                .onTapPill,
                                                            paneLabel: (p) => pane
                                                                .pageKey
                                                                .currentState
                                                                ?.tmuxPaneLabel(
                                                                  p,
                                                                ),
                                                          ),
                                                    ),
                                                    const SizedBox(width: 6),
                                                    DecoratedBox(
                                                      decoration: BoxDecoration(
                                                        color: scheme
                                                            .primaryContainer,
                                                        borderRadius:
                                                            BorderRadius.circular(
                                                              999,
                                                            ),
                                                      ),
                                                      child: ConstrainedBox(
                                                        constraints:
                                                            const BoxConstraints(
                                                              minWidth: 20,
                                                              minHeight: 20,
                                                              maxHeight: 20,
                                                            ),
                                                        child: Padding(
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 6,
                                                              ),
                                                          child: Center(
                                                            widthFactor: 1,
                                                            child: Text(
                                                              '${widget.sessions.tabs.length}',
                                                              style: TextStyle(
                                                                fontSize: 10.5,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w700,
                                                                fontFeatures:
                                                                    kTabularFigures,
                                                                color: scheme
                                                                    .onPrimaryContainer,
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                      if (group.isMultiPane) ...[
                                        const SizedBox(width: 6),
                                        Material(
                                          key: const ValueKey(
                                            'phone-pane-cycle',
                                          ),
                                          color: islandBg,
                                          shape: StadiumBorder(
                                            side: BorderSide(
                                              color: hairline,
                                              width: Hairline.thickness,
                                            ),
                                          ),
                                          clipBehavior: Clip.antiAlias,
                                          child: InkWell(
                                            onTap: widget.onCyclePane,
                                            child: SizedBox(
                                              height: 36,
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 10,
                                                    ),
                                                child: Center(
                                                  child: Text(
                                                    '$paneIdx/${group.paneCount}',
                                                    style: TextStyle(
                                                      fontSize: 11,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      fontFeatures:
                                                          kTabularFigures,
                                                      color: scheme
                                                          .onSurfaceVariant,
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                      const SizedBox(width: 6),
                                      Material(
                                        color: islandBg,
                                        shape: StadiumBorder(
                                          side: BorderSide(
                                            color: hairline,
                                            width: Hairline.thickness,
                                          ),
                                        ),
                                        clipBehavior: Clip.antiAlias,
                                        child: SizedBox(
                                          height: 36,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 3,
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                if (widget.onOpenTextView
                                                    case final onTextView?)
                                                  _IslandIconBtn(
                                                    icon:
                                                        Icons.article_outlined,
                                                    tooltip: l10n.termTextView,
                                                    onTap: onTextView,
                                                  ),
                                                _IslandIconBtn(
                                                  key: const ValueKey(
                                                    'phone-snippets-btn',
                                                  ),
                                                  icon: Icons.code,
                                                  tooltip: libL10n.snippet,
                                                  onTap: widget.onOpenSnippets,
                                                ),
                                                _IslandIconBtn(
                                                  icon: Icons.auto_awesome,
                                                  tooltip: l10n.askAi,
                                                  onTap: widget.onOpenAi,
                                                ),
                                                ContextMenuButton(
                                                  tooltip: libL10n.more,
                                                  actions: () => widget
                                                      .overflowActions(current),
                                                  child: SizedBox(
                                                    width: 30,
                                                    height: 30,
                                                    child: Center(
                                                      child: Icon(
                                                        Icons.more_vert,
                                                        size: 17,
                                                        color: scheme
                                                            .onSurfaceVariant,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                                TerminalHeaderProgressHairline(
                                  session: pane.session,
                                  showIdleHairline: false,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                );
              },
            );
          },
        );
      },
    );
  }
}

final class _IslandIconBtn extends StatelessWidget {
  const _IslandIconBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: InkResponse(
        radius: 16,
        onTap: onTap,
        child: SizedBox(
          width: 30,
          height: 30,
          child: Center(
            child: Icon(icon, size: 17, color: scheme.onSurfaceVariant),
          ),
        ),
      ),
    );
  }
}

/// Narrow-screen Launchpad AppBar (index 0): shows a compact live-session
/// switcher pill opening the redesigned Live Session Deck sheet whenever
/// sessions are running, plus inline search, sort, and settings.
final class _PhoneLaunchpadBar extends StatelessWidget
    implements PreferredSizeWidget {
  const _PhoneLaunchpadBar({
    required this.sessions,
    required this.sortVersion,
    required this.search,
    required this.onOpenDeck,
    required this.sortAction,
    required this.searchAction,
    required this.settingsAction,
  });

  final SessionTabsController<_SshTabGroup> sessions;
  final Listenable sortVersion;
  final InlineSearchController search;
  final VoidCallback onOpenDeck;
  final BarAction sortAction;
  final BarAction searchAction;
  final BarAction settingsAction;

  @override
  Size get preferredSize => const Size.fromHeight(CustomAppBar.appBarHeight);

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hairline = Hairline.color(context);
    final listenable = Listenable.merge([sessions, sortVersion, search]);

    return ListenBuilder(
      listenable: listenable,
      builder: () {
        final searching = search.active;
        if (searching) {
          return WindowControlsInset(
            child: CustomAppBar(
              titleSpacing: 10,
              title: SearchPill(
                controller: search.text,
                hint: libL10n.search,
                autofocus: true,
                compact: true,
                onChanged: (v) => search.value = v,
                onClear: () => search.value = '',
              ),
              actions: [
                Btn.icon(
                  icon: const Icon(Icons.close, size: 19),
                  text: libL10n.close,
                  onTap: search.end,
                ),
                const SizedBox(width: 4),
              ],
            ),
          );
        }

        final count = sessions.tabs.length;
        final title = count > 0
            ? Material(
                key: const ValueKey('phone-launchpad-deck-pill'),
                color: scheme.surfaceContainerLow,
                shape: StadiumBorder(
                  side: BorderSide(color: hairline, width: Hairline.thickness),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: onOpenDeck,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          libL10n.terminal,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 6),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: scheme.primaryContainer,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minWidth: 19,
                              minHeight: 19,
                              maxHeight: 19,
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5.5,
                              ),
                              child: Center(
                                widthFactor: 1,
                                child: Text(
                                  '$count',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: kTabularFigures,
                                    color: scheme.onPrimaryContainer,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 16,
                          color: scheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            : Text(
                libL10n.terminal,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              );

        return WindowControlsInset(
          child: CustomAppBar(
            title: title,
            actions: [
              sortAction.button(),
              searchAction.button(),
              settingsAction.button(),
              const SizedBox(width: 4),
            ],
          ),
        );
      },
    );
  }
}

/// Collapsible, resizable left rail beside the terminal stage, placed *below*
/// the full-width top tab strip. Folding is driven by the top-left strip button
/// (or by dragging the divider past the minimum width), without a duplicate
/// floating `<` handle over the terminal seam.
final class _TerminalSideLayout extends StatefulWidget {
  const _TerminalSideLayout({
    required this.showSide,
    required this.collapsed,
    required this.listWidth,
    required this.onListWidthChanged,
    required this.onCollapsedChanged,
    required this.sideBuilder,
    required this.child,
  });

  final bool showSide;
  final bool collapsed;
  final double listWidth;
  final ValueChanged<double> onListWidthChanged;
  final ValueChanged<bool> onCollapsedChanged;
  final WidgetBuilder sideBuilder;
  final Widget child;

  static const double _kMinWidth = 160;
  static const double _kMaxWidth = 520;
  static const double _kPushToFold = 48;

  @override
  State<_TerminalSideLayout> createState() => _TerminalSideLayoutState();
}

final class _TerminalSideLayoutState extends State<_TerminalSideLayout>
    with SingleTickerProviderStateMixin {
  late double _width = widget.listWidth;
  late double _maxWidth = _TerminalSideLayout._kMaxWidth;

  late final _fold = AnimationController(
    vsync: this,
    duration: Durations.medium2,
    value: widget.collapsed ? 0 : 1,
  );
  late final _openness = CurvedAnimation(
    parent: _fold,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  @override
  void didUpdateWidget(covariant _TerminalSideLayout old) {
    super.didUpdateWidget(old);
    if (old.listWidth != widget.listWidth) _width = widget.listWidth;
    if (old.collapsed != widget.collapsed) {
      widget.collapsed ? _fold.reverse() : _fold.forward();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _fold.duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : Durations.medium2;
  }

  @override
  void dispose() {
    _openness.dispose();
    _fold.dispose();
    super.dispose();
  }

  void _onDrag(double dx) {
    if (widget.collapsed) return;
    final next = _width + dx;
    if (next < _TerminalSideLayout._kMinWidth - _TerminalSideLayout._kPushToFold) {
      widget.onCollapsedChanged(true);
      return;
    }
    setState(
      () => _width = next.clamp(_TerminalSideLayout._kMinWidth, _maxWidth),
    );
  }

  void _onDragEnd() {
    if (widget.collapsed) return;
    widget.onListWidthChanged(_width);
  }

  @override
  Widget build(BuildContext context) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return LayoutBuilder(
      builder: (context, cons) {
        _maxWidth = (cons.maxWidth / 2).clamp(
          _TerminalSideLayout._kMinWidth,
          _TerminalSideLayout._kMaxWidth,
        );
        final width = _width.clamp(_TerminalSideLayout._kMinWidth, _maxWidth);

        return AnimatedBuilder(
          animation: _openness,
          builder: (context, _) {
            final open = widget.showSide ? _openness.value : 0.0;
            final columnWidth = width * open;
            final seamWidth = Hairline.thickness * open;
            final renderSide = widget.showSide && open > 0;

            return Stack(
              fit: StackFit.expand,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (renderSide)
                      SizedBox(
                        width: columnWidth,
                        child: ClipRect(
                          child: OverflowBox(
                            alignment: AlignmentDirectional.centerStart,
                            minWidth: width,
                            maxWidth: width,
                            child: Builder(builder: widget.sideBuilder),
                          ),
                        ),
                      ),
                    if (renderSide)
                      if (open == 1)
                        const SizedBox(width: Hairline.thickness)
                      else
                        SizedBox(
                          width: seamWidth,
                          child: ColoredBox(
                            color: Hairline.color(context).withValues(
                              alpha:
                                  Hairline.color(context).a *
                                  (open * 2).clamp(0.0, 1.0),
                            ),
                            child: const SizedBox.expand(),
                          ),
                        ),
                    Expanded(
                      key: const ValueKey('terminal-stage'),
                      child: widget.child,
                    ),
                  ],
                ),
                if (renderSide && open == 1)
                  PositionedDirectional(
                    start:
                        (columnWidth + seamWidth / 2 - PaneDivider.hitWidth / 2)
                            .clamp(0.0, double.infinity),
                    top: 0,
                    bottom: 0,
                    child: PaneDivider(
                      onDrag: (dx) => _onDrag(isRtl ? -dx : dx),
                      onDragEnd: _onDragEnd,
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }
}
