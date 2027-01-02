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

/// Narrow-screen floating-island header (Active-Rich multi-session bar):
/// renders compact session pills beside a `+N ▾` overflow indicator (with
/// background status alert dots) and a compact right action island, plus an
/// on-demand frosted OSC 7501 / OSC 9;4 status sub-pill directly below.
final class _PhoneSessionHeader extends StatefulWidget
    implements PreferredSizeWidget {
  const _PhoneSessionHeader({
    required this.sessions,
    required this.onSelectTab,
    required this.onTapPill,
    required this.onSwipePrev,
    required this.onSwipeNext,
    required this.onCyclePane,
    required this.onOpenSnippets,
    required this.onOpenAi,
    required this.overflowActions,
    this.onOpenTextView,
  });

  static const double compactIslandHeight = 44.0;
  static const double subPillInset = TerminalStatusSubPill.pillHeight + 4.0;
  static const double height = compactIslandHeight + subPillInset;

  final SessionTabsController<_SshTabGroup> sessions;
  final ValueChanged<int> onSelectTab;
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

  /// Highest-urgency background OSC state color among hidden sessions folded
  /// behind the `+N ▾` indicator (`error` > `blocked` > `working`).
  Color? _hiddenAlertColor(
    List<SessionTab<_SshTabGroup>> hidden,
    ColorScheme scheme,
  ) {
    ProgramState? worst;
    Color? color;
    int rank(ProgramState s) => switch (s) {
      ProgramState.error => 3,
      ProgramState.blocked => 2,
      ProgramState.working => 1,
      ProgramState.done || ProgramState.idle => 0,
    };
    for (final tab in hidden) {
      final headline = tab.data.focusedPane.session.value?.status.headline;
      if (headline == null) continue;
      final r = rank(headline.state);
      if (r == 0) continue;
      if (worst == null || r > rank(worst)) {
        worst = headline.state;
        color = headline.colorIn(scheme);
      }
    }
    return color;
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

        final tabs = widget.sessions.tabs;
        final structuralListenables = <Listenable>[
          Stores.setting.sshBgImage.listenable(),
          for (final tab in tabs) ...[
            tab.data.revision,
            for (final p in tab.data.panes.values) p.session,
          ],
        ];

        return TerminalLookScope(
          adaptTheme: false,
          builder: (context, look) {
            final theme = Theme.of(context);
            final scheme = theme.colorScheme;
            final dark = scheme.brightness == Brightness.dark;
            final islandBg = dark
                ? scheme.surfaceContainerLow
                : scheme.surfaceContainerLowest;
            final activeIslandBg = dark
                ? scheme.surfaceContainerHigh
                : scheme.surfaceContainerLowest;

            return ListenBuilder(
              listenable: Listenable.merge(structuralListenables),
              builder: () {
                final hasBg =
                    theme.scaffoldBackgroundColor.a == 0 ||
                    Stores.setting.sshBgImage.fetch().isNotEmpty;
                final barBg = hasBg ? Colors.transparent : look.background;
                final paneListenables = <Listenable>[
                  for (final tab in tabs) ...[
                    tab.data.focusedPane.lifecycle,
                    if (tab.data.focusedPane.session.value case final s?)
                      s.status,
                  ],
                ];

                return ListenBuilder(
                  listenable: Listenable.merge(paneListenables),
                  builder: () {
                    final group = current.data;
                    final pane = group.focusedPane;
                    final ordered = group.orderedPanes;
                    final paneIdx =
                        ordered.indexWhere((p) => p.id == pane.id) + 1;
                    final held = pane.session.value;

                return TerminalAltScreenBuilder(
                  terminal: held?.terminal,
                  builder: (context, inAlt) {
                    final topSafe = MediaQuery.paddingOf(context).top;
                    final islandFill = inAlt
                        ? islandBg
                        : islandBg.withValues(alpha: dark ? 0.62 : 0.70);
                    final activeFill = inAlt
                        ? activeIslandBg
                        : activeIslandBg.withValues(alpha: dark ? 0.90 : 0.96);

                    Widget wrapIsland(
                      Widget child, {
                      Key? key,
                      bool emphasized = false,
                    }) {
                      final material = Material(
                        key: key,
                        color: emphasized ? activeFill : islandFill,
                        shape: const StadiumBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: child,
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

                    Widget buildActiveChip({required bool singleExpanded}) {
                      final liveColor = group.isLive
                          ? _okColor(scheme)
                          : scheme.error;
                      return wrapIsland(
                        key: const ValueKey('phone-session-pill'),
                        emphasized: true,
                        InkWell(
                          canRequestFocus: false,
                          onTap: widget.onTapPill,
                          child: SizedBox(
                            height: 36,
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(9, 0, 9, 0),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  TerminalStatusDot(
                                    pane.session,
                                    ringed: false,
                                    idle: SideMarkDot(
                                      color: liveColor,
                                      ringed: false,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Flexible(
                                    child: KeyedSubtree(
                                      key: const ValueKey(
                                        'terminal-header-title-tap',
                                      ),
                                      child: TerminalHeaderTitle(
                                        session: pane.session,
                                        lifecycle: pane.lifecycle,
                                        serverName: pane.name,
                                        protocolLabel: () => pane.protocolLabel,
                                        fallbackUser: () => pane.fallbackUser,
                                        fallbackShellPath:
                                            pane.fallbackShellPath,
                                        compact: true,
                                        showDisconnectedDot: false,
                                        showStatusLine: false,
                                        trailingBadge: singleExpanded
                                            ? (s) => _ProtoPill(
                                                label: pane.protocolLabel,
                                                color: pane.protocolColor(s),
                                              )
                                            : null,
                                        paneLabel: (p) => pane
                                            .pageKey
                                            .currentState
                                            ?.tmuxPaneLabel(p),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    }

                    Widget buildSiblingChip(
                      SessionTab<_SshTabGroup> tab,
                      int oneBasedIndex,
                    ) {
                      final sibGroup = tab.data;
                      final sibPane = sibGroup.focusedPane;
                      final sibLiveColor = sibGroup.isLive
                          ? _okColor(scheme)
                          : scheme.error;
                      final sibHeadline =
                          sibPane.session.value?.status.headline;
                      final sibProgress =
                          sibHeadline?.state == ProgramState.working
                          ? sibHeadline?.progress
                          : null;
                      final sibProgColor = sibHeadline?.colorIn(scheme);

                      return wrapIsland(
                        key: ValueKey('phone-session-chip-${tab.id}'),
                        Stack(
                          alignment: Alignment.bottomCenter,
                          children: [
                            InkWell(
                              canRequestFocus: false,
                              onTap: () => widget.onSelectTab(oneBasedIndex),
                              child: SizedBox(
                                height: 36,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                  ),
                                  child: MediaQuery.withClampedTextScaling(
                                    maxScaleFactor: 1.2,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.center,
                                      children: [
                                        TerminalStatusDot(
                                          sibPane.session,
                                          ringed: false,
                                          idle: SideMarkDot(
                                            color: sibLiveColor,
                                            ringed: false,
                                          ),
                                        ),
                                        const SizedBox(width: 5),
                                        Flexible(
                                          child: Text(
                                            sibGroup.displayTitle,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            strutStyle: const StrutStyle(
                                              fontSize: 12,
                                              height: 1.0,
                                              leading: 0,
                                              forceStrutHeight: true,
                                            ),
                                            style: TextStyle(
                                              fontSize: 12,
                                              height: 1.0,
                                              leadingDistribution:
                                                  TextLeadingDistribution.even,
                                              fontWeight: FontWeight.w500,
                                              color: scheme.onSurfaceVariant,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (sibProgress != null && sibProgColor != null)
                              Positioned(
                                left: 10,
                                right: 10,
                                bottom: 0,
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(2),
                                  child: SizedBox(
                                    height: 2,
                                    child: LinearProgressIndicator(
                                      value: sibProgress.clamp(0, 100) / 100,
                                      minHeight: 2,
                                      backgroundColor: sibProgColor.withValues(
                                        alpha: 0.16,
                                      ),
                                      color: sibProgColor,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    }

                    Widget buildIndicator({
                      required int hiddenCount,
                      required Color? alertColor,
                    }) {
                      final hasMore = hiddenCount > 0;
                      final iconOnly = !hasMore && alertColor == null;
                      final fg = hasMore
                          ? scheme.primary
                          : scheme.onSurfaceVariant;
                      return Tooltip(
                        message: libL10n.terminal,
                        child: wrapIsland(
                          key: const ValueKey('phone-sessions-indicator'),
                          InkWell(
                            canRequestFocus: false,
                            onTap: widget.onTapPill,
                            child: SizedBox(
                              height: 36,
                              width: iconOnly ? 36 : null,
                              child: Padding(
                                padding: iconOnly
                                    ? EdgeInsets.zero
                                    : const EdgeInsets.fromLTRB(9, 0, 6, 0),
                                child: MediaQuery.withClampedTextScaling(
                                  maxScaleFactor: 1.2,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      if (alertColor != null) ...[
                                        Container(
                                          key: const ValueKey(
                                            'phone-hidden-alert-dot',
                                          ),
                                          width: 6,
                                          height: 6,
                                          decoration: BoxDecoration(
                                            color: alertColor,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                      ],
                                      if (hasMore)
                                        Text(
                                          '+$hiddenCount',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w700,
                                            fontFeatures: kTabularFigures,
                                            color: fg,
                                          ),
                                        ),
                                      Icon(
                                        Icons.keyboard_arrow_down_rounded,
                                        size: 16,
                                        color: fg,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    }

                    Widget buildSessionsStrip() {
                      return LayoutBuilder(
                        builder: (context, cons) {
                          const gap = 5.0;
                          const activeTargetMax = 152.0;
                          const activeMinW = 108.0;
                          const siblingTargetMax = 94.0;
                          const siblingMinW = 64.0;
                          final textScale = MediaQuery.textScalerOf(
                            context,
                          ).clamp(maxScaleFactor: 1.2).scale(1.0);

                          if (tabs.length <= 1) {
                            return Row(
                              children: [
                                Flexible(
                                  child: buildActiveChip(
                                    singleExpanded: cons.maxWidth >= 145,
                                  ),
                                ),
                                const SizedBox(width: gap),
                                buildIndicator(
                                  hiddenCount: 0,
                                  alertColor: null,
                                ),
                              ],
                            );
                          }

                          final reserveForMore = 62.0 * textScale;
                          final budget = (cons.maxWidth - reserveForMore - gap)
                              .clamp(0.0, double.infinity);
                          final maxSiblings =
                              ((budget - activeMinW) / (siblingMinW + gap))
                                  .floor()
                                  .clamp(0, tabs.length - 1);
                          final visibleCount = 1 + maxSiblings;

                          final activeZeroIdx = tabs.indexWhere(
                            (t) => t.id == current.id,
                          );
                          final visible = <SessionTab<_SshTabGroup>>[
                            ...tabs.take(visibleCount),
                          ];
                          if (activeZeroIdx >= visibleCount) {
                            visible[visibleCount - 1] = tabs[activeZeroIdx];
                          }
                          final visibleIds = {for (final t in visible) t.id};
                          final hidden = [
                            for (final t in tabs)
                              if (!visibleIds.contains(t.id)) t,
                          ];
                          final alertColor = _hiddenAlertColor(hidden, scheme);
                          final baseIndicatorReserve =
                              hidden.isNotEmpty || alertColor != null
                              ? (hidden.length >= 10 ? 72.0 : 62.0)
                              : 36.0;
                          final indicatorReserve =
                              baseIndicatorReserve * textScale;
                          final usable =
                              (cons.maxWidth - indicatorReserve - gap).clamp(
                                0.0,
                                double.infinity,
                              );

                          if (visible.length == 1 ||
                              usable < activeMinW + siblingMinW + gap) {
                            final allHidden = [
                              for (final t in tabs)
                                if (t.id != current.id) t,
                            ];
                            return Row(
                              children: [
                                Expanded(
                                  child: buildActiveChip(singleExpanded: false),
                                ),
                                const SizedBox(width: gap),
                                buildIndicator(
                                  hiddenCount: allHidden.length,
                                  alertColor: _hiddenAlertColor(
                                    allHidden,
                                    scheme,
                                  ),
                                ),
                              ],
                            );
                          }

                          final sibCount = visible.length - 1;
                          final rawSibMax =
                              (usable - activeMinW - gap * sibCount) / sibCount;
                          final sibMaxW = rawSibMax.clamp(
                            48.0,
                            siblingTargetMax,
                          );
                          final activeMaxW =
                              (usable - gap * sibCount - sibMaxW * sibCount)
                                  .clamp(activeMinW, activeTargetMax);

                          return Row(
                            children: [
                              for (var i = 0; i < visible.length; i++) ...[
                                if (i > 0) const SizedBox(width: gap),
                                if (visible[i].id == current.id)
                                  Flexible(
                                    child: ConstrainedBox(
                                      constraints: BoxConstraints(
                                        maxWidth: activeMaxW,
                                      ),
                                      child: buildActiveChip(
                                        singleExpanded: false,
                                      ),
                                    ),
                                  )
                                else
                                  Flexible(
                                    flex: 0,
                                    child: ConstrainedBox(
                                      constraints: BoxConstraints(
                                        maxWidth: sibMaxW,
                                      ),
                                      child: buildSiblingChip(
                                        visible[i],
                                        tabs.indexOf(visible[i]) + 1,
                                      ),
                                    ),
                                  ),
                              ],
                              const SizedBox(width: gap),
                              buildIndicator(
                                hiddenCount: hidden.length,
                                alertColor: alertColor,
                              ),
                            ],
                          );
                        },
                      );
                    }

                    return Stack(
                      children: [
                        if (!inAlt)
                          Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            height: topSafe + 24,
                            child: _TopProgressiveBlur(
                              tint: hasBg ? Colors.transparent : barBg,
                              statusBarInset: topSafe,
                            ),
                          ),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (topSafe > 0)
                              IgnorePointer(
                                child: SizedBox(height: topSafe),
                              ),
                            WindowControlsInset(
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  10,
                                  4,
                                  10,
                                  2,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    GestureDetector(
                                      behavior: HitTestBehavior.translucent,
                                      onHorizontalDragStart: (_) =>
                                          _dragDelta = 0,
                                      onHorizontalDragUpdate: (d) =>
                                          _dragDelta += d.delta.dx,
                                      onHorizontalDragEnd: _onDragEnd,
                                      onHorizontalDragCancel: () =>
                                          _dragDelta = 0,
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: buildSessionsStrip(),
                                          ),
                                          if (group.isMultiPane) ...[
                                            const SizedBox(width: 6),
                                            wrapIsland(
                                              key: const ValueKey(
                                                'phone-pane-cycle',
                                              ),
                                              InkWell(
                                                canRequestFocus: false,
                                                onTap: widget.onCyclePane,
                                                child: SizedBox(
                                                  height: 36,
                                                  child: Padding(
                                                    padding:
                                                        const EdgeInsets.symmetric(
                                                          horizontal: 10,
                                                        ),
                                                    child:
                                                        MediaQuery.withClampedTextScaling(
                                                          maxScaleFactor: 1.2,
                                                          child: Center(
                                                            child: Text(
                                                              '$paneIdx/${group.paneCount}',
                                                              style: TextStyle(
                                                                fontSize: 11,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w700,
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
                                            ),
                                          ],
                                          const SizedBox(width: 6),
                                          wrapIsland(
                                            SizedBox(
                                              height: 36,
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 3,
                                                    ),
                                                child: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    if (widget.onOpenTextView
                                                        case final onTextView?)
                                                      _IslandIconBtn(
                                                        icon: Icons
                                                            .article_outlined,
                                                        tooltip:
                                                            l10n.termTextView,
                                                        onTap: onTextView,
                                                      ),
                                                    _IslandIconBtn(
                                                      key: const ValueKey(
                                                        'phone-snippets-btn',
                                                      ),
                                                      icon: Icons.code,
                                                      tooltip: libL10n.snippet,
                                                      onTap: widget
                                                          .onOpenSnippets,
                                                    ),
                                                    _IslandIconBtn(
                                                      icon: Icons.auto_awesome,
                                                      tooltip: l10n.askAi,
                                                      onTap: widget.onOpenAi,
                                                    ),
                                                    _OverlayOverflowButton(
                                                      key: const ValueKey(
                                                        'phone-overflow-btn',
                                                      ),
                                                      tooltip: libL10n.more,
                                                      actions: () => widget
                                                          .overflowActions(
                                                            current,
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
                                    TerminalStatusSubPill(
                                      session: pane.session,
                                      inAlt: inAlt,
                                      paneLabel: (p) => pane
                                          .pageKey
                                          .currentState
                                          ?.tmuxPaneLabel(p),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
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

/// Progressive (variable-radius) frosted blur behind the transparent status bar
/// and floating islands: stacked top-anchored [BackdropFilter] bands compound
/// smoothly from a soft `sigma ~ 0.7` feather below the islands up to a heavy
/// frosted blur behind the status bar icons, without `ShaderMask` saveLayers
/// isolating the backdrop pass.
final class _TopProgressiveBlur extends StatelessWidget {
  const _TopProgressiveBlur({
    required this.tint,
    required this.statusBarInset,
  });

  final Color tint;
  final double statusBarInset;

  static const _bands = <({double fraction, double sigma})>[
    (fraction: 1.00, sigma: 0.5),
    (fraction: 0.82, sigma: 0.8),
    (fraction: 0.64, sigma: 1.3),
    (fraction: 0.46, sigma: 2.0),
    (fraction: 0.28, sigma: 2.8),
  ];

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, cons) {
          final totalH = cons.maxHeight;
          if (totalH <= 0) return const SizedBox.shrink();
          return Stack(
            fit: StackFit.expand,
            children: [
              for (final band in _bands)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: (totalH * band.fraction).clamp(1.0, totalH),
                  child: ClipRect(
                    child: BackdropFilter(
                      filter: ImageFilter.blur(
                        sigmaX: band.sigma,
                        sigmaY: band.sigma,
                        tileMode: TileMode.clamp,
                      ),
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
              if (tint.a > 0)
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [
                        0.0,
                        statusBarInset > 0
                            ? (statusBarInset / totalH).clamp(0.18, 0.72)
                            : 0.38,
                        1.0,
                      ],
                      colors: [
                        tint.withValues(alpha: 0.28),
                        tint.withValues(alpha: 0.12),
                        tint.withValues(alpha: 0.0),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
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
        canRequestFocus: false,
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

/// Same-route overflow menu rendered through [OverlayPortal] + [ExcludeFocus]
/// instead of pushing a [PopupRoute], so opening the menu or toggling options
/// (such as the metrics bar) never steals focus from the terminal or collapses
/// the mobile soft keyboard.
final class _OverlayOverflowButton extends StatefulWidget {
  const _OverlayOverflowButton({
    super.key,
    required this.actions,
    required this.tooltip,
  });

  final List<ContextMenuAction> Function() actions;
  final String tooltip;

  @override
  State<_OverlayOverflowButton> createState() => _OverlayOverflowButtonState();
}

final class _OverlayOverflowButtonState extends State<_OverlayOverflowButton>
    with SingleTickerProviderStateMixin {
  final _portal = OverlayPortalController();
  late final _anim = AnimationController(
    vsync: this,
    duration: ContextMenuUi.duration,
    reverseDuration: Durations.short2,
  );
  late final _curved = CurvedAnimation(
    parent: _anim,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );
  late final _scale = Tween<double>(begin: 0.92, end: 1.0).animate(_curved);
  List<ContextMenuAction> _actions = const [];
  Rect _anchorRect = Rect.zero;
  bool _open = false;

  @override
  void dispose() {
    TerminalTransientOverlay.unregister(_close);
    _curved.dispose();
    _anim.dispose();
    super.dispose();
  }

  void _toggle() {
    if (_open) {
      _close();
    } else {
      _openMenu();
    }
  }

  void _measureAnchor() {
    final box = context.findRenderObject() as RenderBox?;
    if (box != null && box.hasSize && box.attached) {
      _anchorRect = box.localToGlobal(Offset.zero) & box.size;
    }
  }

  void _openMenu() {
    final items = widget.actions();
    if (items.isEmpty) return;
    _measureAnchor();
    if (_anchorRect == Rect.zero) return;
    _actions = items;
    TerminalTransientOverlay.register(_close);
    setState(() => _open = true);
    _portal.show();
    if (MediaQuery.disableAnimationsOf(context)) {
      _anim.value = 1.0;
    } else {
      _anim.forward(from: 0.0);
    }
  }

  void _close({VoidCallback? runAfter}) {
    if (!_open) return;
    TerminalTransientOverlay.unregister(_close);
    setState(() => _open = false);
    if (runAfter != null || MediaQuery.disableAnimationsOf(context)) {
      _anim.value = 0.0;
      if (_portal.isShowing) _portal.hide();
      runAfter?.call();
      return;
    }
    _anim.reverse().whenComplete(() {
      if (!mounted) return;
      if (!_open && _portal.isShowing) _portal.hide();
    });
  }

  Widget _buildOverlay(BuildContext context) {
    _measureAnchor();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final menuTheme = PopupMenuTheme.of(context);
    final mq = MediaQuery.of(context);
    final minTop = mq.padding.top + 8;
    final maxTop = math.max(minTop, mq.size.height - 64);
    final top = (_anchorRect.bottom + 6).clamp(minTop, maxTop);
    final bottomReserve = mq.viewInsets.bottom + mq.padding.bottom + 12;
    final availableH = math.max(48.0, mq.size.height - top - bottomReserve);
    final maxH = math.min(480.0, availableH);
    final menuMaxW = math.max(120.0, math.min(260.0, mq.size.width - 20));
    final menuMinW = math.min(168.0, menuMaxW);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final maxEdge = math.max(10.0, mq.size.width - menuMinW - 10);
    final edgeOffset = isRtl
        ? _anchorRect.left.clamp(10.0, maxEdge)
        : (mq.size.width - _anchorRect.right).clamp(10.0, maxEdge);

    return IgnorePointer(
      ignoring: !_open,
      child: ExcludeFocus(
        child: Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: _close,
            ),
            Positioned(
              top: top,
              left: isRtl ? edgeOffset : null,
              right: isRtl ? null : edgeOffset,
              child: FadeTransition(
                opacity: _curved,
                child: ScaleTransition(
                  alignment: isRtl ? Alignment.topLeft : Alignment.topRight,
                  scale: _scale,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minWidth: menuMinW,
                      maxWidth: menuMaxW,
                      maxHeight: maxH,
                    ),
                    child: Material(
                      color: menuTheme.color ?? scheme.surfaceContainerHigh,
                      surfaceTintColor: Colors.transparent,
                      elevation: menuTheme.elevation ?? 4,
                      shape:
                          menuTheme.shape ??
                          const RoundedRectangleBorder(
                            borderRadius: CardX.borderRadius,
                          ),
                      clipBehavior: Clip.antiAlias,
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(ContextMenuUi.pad),
                        child: IntrinsicWidth(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final action in _actions)
                                ContextMenuRow(
                                  action: action,
                                  onTap: (run) => _close(runAfter: run),
                                ),
                            ],
                          ),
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !_open,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _open) TerminalTransientOverlay.consumeBack();
      },
      child: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: _buildOverlay,
        child: Tooltip(
          message: widget.tooltip,
          child: InkResponse(
            canRequestFocus: false,
            radius: 16,
            onTap: _toggle,
            child: SizedBox(
              width: 30,
              height: 30,
              child: Center(
                child: Icon(
                  Icons.more_vert,
                  size: 17,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Publishes [TerminalTopOverlayScope] to the terminal stage without ever
/// changing the widget tree depth around [child], so toggling wide/narrow or
/// switching sessions never reparents [SSHPageState].
final class _NarrowOverlayScopeBridge extends StatefulWidget {
  const _NarrowOverlayScopeBridge({
    required this.active,
    required this.statusBarInset,
    required this.group,
    required this.child,
  });

  final bool active;
  final double statusBarInset;
  final _SshTabGroup? group;
  final Widget child;

  @override
  State<_NarrowOverlayScopeBridge> createState() =>
      _NarrowOverlayScopeBridgeState();
}

final class _NarrowOverlayScopeBridgeState
    extends State<_NarrowOverlayScopeBridge> {
  ValueListenable<TerminalSession?>? _boundSlot;
  TerminalSession? _boundSession;
  bool _hasSecondLine = false;

  @override
  void initState() {
    super.initState();
    widget.group?.revision.addListener(_onGroupRevision);
    _bindSlot(widget.group?.focusedPane.session, notify: false);
  }

  @override
  void didUpdateWidget(covariant _NarrowOverlayScopeBridge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.group, widget.group)) {
      oldWidget.group?.revision.removeListener(_onGroupRevision);
      widget.group?.revision.addListener(_onGroupRevision);
      _bindSlot(widget.group?.focusedPane.session, notify: false);
    }
  }

  @override
  void dispose() {
    widget.group?.revision.removeListener(_onGroupRevision);
    _boundSlot?.removeListener(_onSessionSlotChanged);
    _boundSession?.status.removeListener(_onStatusChanged);
    super.dispose();
  }

  void _onGroupRevision() {
    _bindSlot(widget.group?.focusedPane.session, notify: true);
  }

  void _onSessionSlotChanged() {
    _bindSession(_boundSlot?.value, notify: true);
  }

  void _bindSlot(
    ValueListenable<TerminalSession?>? nextSlot, {
    required bool notify,
  }) {
    if (!identical(_boundSlot, nextSlot)) {
      _boundSlot?.removeListener(_onSessionSlotChanged);
      _boundSlot = nextSlot;
      _boundSlot?.addListener(_onSessionSlotChanged);
    }
    _bindSession(_boundSlot?.value, notify: notify);
  }

  void _bindSession(TerminalSession? next, {required bool notify}) {
    if (!identical(_boundSession, next)) {
      _boundSession?.status.removeListener(_onStatusChanged);
      _boundSession = next;
      _boundSession?.status.addListener(_onStatusChanged);
    }
    _updateSecondLine(notify: notify);
  }

  void _onStatusChanged() => _updateSecondLine(notify: true);

  void _updateSecondLine({required bool notify}) {
    final headline = _boundSession?.status.headline;
    final next = headline != null && headline.state != ProgramState.idle;
    if (next == _hasSecondLine) return;
    if (notify && mounted) {
      setState(() => _hasSecondLine = next);
    } else {
      _hasSecondLine = next;
    }
  }

  @override
  Widget build(BuildContext context) {
    return TerminalTopOverlayScope(
      statusBarInset: widget.active ? widget.statusBarInset : 0,
      islandHeight: !widget.active
          ? 0
          : (_hasSecondLine
                ? _PhoneSessionHeader.height
                : _PhoneSessionHeader.compactIslandHeight),
      child: widget.child,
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
    final listenable = Listenable.merge([sessions, sortVersion, search]);

    return ListenBuilder(
      listenable: listenable,
      builder: () {
        final searching = search.active;
        if (searching) {
          return CustomAppBar(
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
          );
        }

        final count = sessions.tabs.length;
        final title = count > 0
            ? MediaQuery.withClampedTextScaling(
                maxScaleFactor: 1.2,
                child: Material(
                  key: const ValueKey('phone-launchpad-deck-pill'),
                  color: scheme.surfaceContainerLow,
                  shape: const StadiumBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: onOpenDeck,
                    child: SizedBox(
                      height: 32,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 7, 0),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Flexible(
                              child: Text(
                                libL10n.terminal,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                strutStyle: const StrutStyle(
                                  fontSize: 13.5,
                                  height: 1.0,
                                  leading: 0,
                                  forceStrutHeight: true,
                                ),
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  height: 1.0,
                                  leadingDistribution:
                                      TextLeadingDistribution.even,
                                  fontWeight: FontWeight.w600,
                                ),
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
                                      strutStyle: const StrutStyle(
                                        fontSize: 10.5,
                                        height: 1.0,
                                        leading: 0,
                                        forceStrutHeight: true,
                                      ),
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        height: 1.0,
                                        leadingDistribution:
                                            TextLeadingDistribution.even,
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

        return CustomAppBar(
          title: title,
          actions: [
            sortAction.button(),
            searchAction.button(),
            settingsAction.button(),
            const SizedBox(width: 4),
          ],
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
  double? _dragWidth;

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
    final unclamped = math.min((_dragWidth ?? _width) + dx, _maxWidth);
    _dragWidth = unclamped;
    if (unclamped <
        _TerminalSideLayout._kMinWidth - _TerminalSideLayout._kPushToFold) {
      _dragWidth = null;
      widget.onCollapsedChanged(true);
      return;
    }
    final clamped = unclamped.clamp(_TerminalSideLayout._kMinWidth, _maxWidth);
    if (clamped != _width) {
      setState(() => _width = clamped);
    }
  }

  void _onDragEnd() {
    _dragWidth = null;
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
