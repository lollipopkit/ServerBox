part of 'tab.dart';

/// Result returned by the Live Session Deck sheet.
typedef _LiveDeckResult = ({
  String? tabId,
  bool close,
  bool openLaunchpad,
  Spi? openServer,
  bool openLocal,
});

/// Narrow-screen bottom sheet displaying all open terminal tabs as live preview
/// cards (with last-2-lines output tail, status dot, and protocol badge) plus
/// one-tap quick launch chips.
Future<_LiveDeckResult?> _showLiveSessionDeckSheet(
  BuildContext context, {
  required SessionTabsController<_SshTabGroup> sessions,
  required List<Spi> recentServers,
}) {
  return showResizableSheet<_LiveDeckResult>(
    context,
    restLimit: 0.72,
    builder: (ctx) => sessions.listenSessions(() {
      final hairline = Hairline.color(ctx);
      final tabs = List<SessionTab<_SshTabGroup>>.of(sessions.tabs);
      final activeId = sessions.current?.id;
      final openServerIds = {
        for (final tab in tabs)
          for (final pane in tab.data.panes.values) ?pane.spi?.id,
      };
      final quickServers = [
        for (final spi in recentServers)
          if (!openServerIds.contains(spi.id)) spi,
      ];
      final showLocal = LocalShellBackend.isSupported;

      return Column(
        key: const ValueKey('live-session-deck-sheet'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(17, 4, 10, 10),
            child: Row(
              children: [
                Text(
                  '${libL10n.terminal} (${tabs.length})',
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                Btn.icon(
                  icon: const Icon(Icons.add, size: 20),
                  text: libL10n.select,
                  onTap: () => ctx.popSheet<_LiveDeckResult>((
                    tabId: null,
                    close: false,
                    openLaunchpad: true,
                    openServer: null,
                    openLocal: false,
                  )),
                ),
              ],
            ),
          ),
          Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: hairline,
          ),
          Flexible(
            child: tabs.isEmpty
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 28),
                    child: EmptyPane(icon: Icons.terminal_outlined),
                  )
                : LayoutBuilder(
                    builder: (context, cons) {
                      final cols = cons.maxWidth >= 520 ? 3 : 2;
                      const gap = 9.0;
                      const padH = 13.0;
                      final rowCount = (tabs.length + cols - 1) ~/ cols;
                      return ListView(
                        shrinkWrap: true,
                        padding: const EdgeInsets.fromLTRB(padH, 11, padH, 16),
                        children: [
                          if (showLocal || quickServers.isNotEmpty) ...[
                            EdgeFadeRow(
                              child: Row(
                                children: [
                                  if (showLocal)
                                    _DeckQuickChip(
                                      label: libL10n.device,
                                      onTap: () =>
                                          ctx.popSheet<_LiveDeckResult>((
                                            tabId: null,
                                            close: false,
                                            openLaunchpad: false,
                                            openServer: null,
                                            openLocal: true,
                                          )),
                                    ),
                                  for (
                                    var i = 0;
                                    i < quickServers.length;
                                    i++
                                  ) ...[
                                    if (showLocal || i > 0)
                                      const SizedBox(width: 6),
                                    _DeckQuickChip(
                                      label: quickServers[i].name,
                                      onTap: () =>
                                          ctx.popSheet<_LiveDeckResult>((
                                            tabId: null,
                                            close: false,
                                            openLaunchpad: false,
                                            openServer: quickServers[i],
                                            openLocal: false,
                                          )),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(height: 11),
                          ],
                          for (var r = 0; r < rowCount; r++) ...[
                            if (r > 0) const SizedBox(height: gap),
                            IntrinsicHeight(
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  for (var c = 0; c < cols; c++) ...[
                                    if (c > 0) const SizedBox(width: gap),
                                    Expanded(
                                      child: r * cols + c < tabs.length
                                          ? _LiveDeckCard(
                                              tab: tabs[r * cols + c],
                                              selected:
                                                  tabs[r * cols + c].id ==
                                                  activeId,
                                              onTap: () =>
                                                  ctx.popSheet<_LiveDeckResult>(
                                                    (
                                                      tabId:
                                                          tabs[r * cols + c].id,
                                                      close: false,
                                                      openLaunchpad: false,
                                                      openServer: null,
                                                      openLocal: false,
                                                    ),
                                                  ),
                                              onClose: () =>
                                                  ctx.popSheet<_LiveDeckResult>(
                                                    (
                                                      tabId:
                                                          tabs[r * cols + c].id,
                                                      close: true,
                                                      openLaunchpad: false,
                                                      openServer: null,
                                                      openLocal: false,
                                                    ),
                                                  ),
                                            )
                                          : const SizedBox.shrink(),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
          ),
          SizedBox(height: MediaQuery.paddingOf(ctx).bottom > 0 ? 4 : 0),
        ],
      );
    }),
  );
}

final class _LiveDeckCard extends StatelessWidget {
  const _LiveDeckCard({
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
    final hairline = Hairline.color(context);
    final group = tab.data;
    return ListenBuilder(
      listenable: group.revision,
      builder: () {
        final pane = group.focusedPane;
        return ListenBuilder(
          listenable: Listenable.merge([pane.lifecycle, pane.session]),
          builder: () {
            final session = pane.session.value;
            return _TerminalOutputObserver(
              terminal: session?.terminal,
              builder: () => ListenBuilder(
                listenable: Listenable.merge([?session?.status]),
                builder: () {
                  final liveColor =
                      group.isLive ? _okColor(scheme) : scheme.error;
                  final preview =
                      pane.tailPreview ??
                      pane.publicDetail ??
                      pane.titleSignals.workingDir;
                  final protoLabel = group.isMultiPane
                      ? '${pane.protocolLabel} ×${group.paneCount}'
                      : pane.protocolLabel;
                  final headline = session?.status.headline;
                  final statusColor =
                      headline != null && headline.state != ProgramState.idle
                      ? headline.colorIn(scheme)
                      : null;

                  return Material(
                    key: ValueKey('deck-card-${tab.id}'),
                    color: selected
                        ? scheme.primary.withValues(alpha: 0.1)
                        : scheme.surfaceContainerLow,
                    shape: RoundedRectangleBorder(
                      borderRadius: CardX.borderRadius,
                      side: BorderSide(
                        color: selected ? scheme.primary : hairline,
                        width: selected ? 1.5 : Hairline.thickness,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      onTap: onTap,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 7, 4, 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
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
                                Expanded(
                                  child: Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          group.displayTitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 5),
                                      _ProtoPill(
                                        label: protoLabel,
                                        color: pane.protocolColor(scheme),
                                      ),
                                    ],
                                  ),
                                ),
                                Btn.icon(
                                  key: ValueKey('deck-close-${tab.id}'),
                                  icon: Icon(
                                    Icons.close,
                                    size: 15,
                                    color: scheme.onSurfaceVariant,
                                  ),
                                  text: libL10n.close,
                                  onTap: onClose,
                                ),
                              ],
                            ),
                            if (statusColor != null && headline != null) ...[
                              const SizedBox(height: 3),
                              Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: Text(
                                  headline.describe(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: UIs.text11Grey.copyWith(
                                    color: statusColor,
                                    fontWeight: FontWeight.w600,
                                    height: 1.2,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(height: 5),
                            Expanded(
                              child: Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: scheme.surfaceContainerLowest,
                                    borderRadius: BorderRadius.circular(7),
                                    border: Border.all(
                                      color: hairline,
                                      width: Hairline.thickness,
                                    ),
                                  ),
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      minHeight: 66,
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 5,
                                      ),
                                      child: Align(
                                        alignment:
                                            AlignmentDirectional.topStart,
                                        child: Text(
                                          preview ?? '—',
                                          maxLines: 5,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontFamily: 'monospace',
                                            fontSize: 10,
                                            height: 1.38,
                                            color: scheme.onSurfaceVariant,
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
                    ),
                  );
                },
              ),
            );
          },
        );
      },
    );
  }
}

/// Bridges `xterm_plus`'s [Terminal] (`Observable`) notifications into Flutter
/// rebuilds so live session previews refresh while the Deck sheet stays open.
final class _TerminalOutputObserver extends StatefulWidget {
  const _TerminalOutputObserver({
    required this.terminal,
    required this.builder,
  });

  final Terminal? terminal;
  final Widget Function() builder;

  @override
  State<_TerminalOutputObserver> createState() =>
      _TerminalOutputObserverState();
}

final class _TerminalOutputObserverState extends State<_TerminalOutputObserver> {
  @override
  void initState() {
    super.initState();
    widget.terminal?.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(covariant _TerminalOutputObserver oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.terminal, widget.terminal)) {
      oldWidget.terminal?.removeListener(_onChanged);
      widget.terminal?.addListener(_onChanged);
    }
  }

  @override
  void dispose() {
    widget.terminal?.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) => widget.builder();
}

final class _DeckQuickChip extends StatelessWidget {
  const _DeckQuickChip({
    required this.label,
    required this.onTap,
  });

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hairline = Hairline.color(context);
    return Material(
      color: scheme.surfaceContainerLow,
      shape: StadiumBorder(
        side: BorderSide(color: hairline, width: Hairline.thickness),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.add,
                size: 13,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Text(
                label,
                maxLines: 1,
                style: UIs.text12.copyWith(
                  fontWeight: FontWeight.w500,
                  color: scheme.onSurface,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Result returned by the `⌘K` Quick Switcher & Launcher sheet.
sealed class _QuickAction {
  const _QuickAction();
}

final class _QuickSelectTab extends _QuickAction {
  const _QuickSelectTab(this.tabId);
  final String tabId;
}

final class _QuickOpenServer extends _QuickAction {
  const _QuickOpenServer(this.spi, {this.split = false});
  final Spi spi;
  final bool split;
}

final class _QuickOpenLocal extends _QuickAction {
  const _QuickOpenLocal({this.split = false});
  final bool split;
}

final class _QuickRunSnippet extends _QuickAction {
  const _QuickRunSnippet(this.snippet);
  final Snippet snippet;
}

/// Bottom sheet quick switcher (`⌘K` / toolbar search) filtering open tabs,
/// servers/local shells (with optional split-right), and saved snippets.
Future<_QuickAction?> _showTerminalQuickSwitcherSheet(
  BuildContext context, {
  required SessionTabsController<_SshTabGroup> sessions,
  required List<Spi> servers,
  required List<Snippet> snippets,
  required bool canSplit,
}) {
  final ctrl = TextEditingController();
  final query = ValueNotifier<String>('');

  return showResizableSheet<_QuickAction>(
    context,
    restLimit: 0.78,
    builder: (ctx) => DisposeWith(
      notifiers: [ctrl, query],
      child: Column(
        key: const ValueKey('terminal-quick-switcher-sheet'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(13, 4, 13, 10),
            child: Input(
              controller: ctrl,
              autoFocus: true,
              hint: libL10n.search,
              icon: Icons.search,
              onChanged: (v) => query.value = v.trim().toLowerCase(),
            ),
          ),
          Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: Hairline.color(ctx),
          ),
          Flexible(
            child: sessions.listenSessions(
              () => ValBuilder<String>(
                listenable: query,
                builder: (needle) {
                final current = sessions.current;
                final activeId = current?.id;
                final hasServerTarget = current != null &&
                    (current.data.broadcast && current.data.isMultiPane
                        ? current.data.orderedPanes.any(
                            (p) => p.broadcastIncluded && p.spi != null,
                          )
                        : current.data.focusedPane.spi != null);
                final matchTabs = [
                  for (final tab in sessions.tabs)
                    if (needle.isEmpty ||
                        tab.data.displayTitle.toLowerCase().contains(needle))
                      tab,
                ];
                final matchServers = [
                  for (final spi in servers)
                    if (needle.isEmpty ||
                        spi.name.toLowerCase().contains(needle) ||
                        SpiRouteQuery.displayAddrOf(
                          spi,
                        ).toLowerCase().contains(needle))
                      spi,
                ];
                final showLocal =
                    LocalShellBackend.isSupported &&
                    (needle.isEmpty ||
                        libL10n.device.toLowerCase().contains(needle) ||
                        'local'.contains(needle));
                final matchSnippets = current == null
                    ? const <Snippet>[]
                    : [
                        for (final snip in snippets)
                          if ((!snip.needsServer || hasServerTarget) &&
                              (needle.isEmpty ||
                                  snip.name.toLowerCase().contains(needle) ||
                                  snip.script.toLowerCase().contains(needle)))
                            snip,
                      ];

                if (matchTabs.isEmpty &&
                    matchServers.isEmpty &&
                    !showLocal &&
                    matchSnippets.isEmpty) {
                  return EmptyPane(icon: Icons.search_off, label: needle);
                }

                return ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(13, 8, 13, 16),
                  children: [
                    if (matchTabs.isNotEmpty) ...[
                      GroupTitle(
                        libL10n.running,
                        right: '${matchTabs.length}',
                        padding: const EdgeInsets.fromLTRB(3, 2, 3, 6),
                      ),
                      for (final tab in matchTabs)
                        SheetChoiceTile(
                          leading: TerminalStatusDot(
                            tab.data.focusedPane.session,
                            ringed: false,
                            idle: SideMarkDot(
                              color: tab.data.isLive
                                  ? _okColor(Theme.of(ctx).colorScheme)
                                  : Theme.of(ctx).colorScheme.error,
                              ringed: false,
                            ),
                          ),
                          title: tab.data.displayTitle,
                          subtitle: tab.data.focusedPane.publicDetail,
                          selected: tab.id == activeId,
                          onTap: () => ctx.popSheet<_QuickAction>(
                            _QuickSelectTab(tab.id),
                          ),
                        ),
                    ],
                    if (showLocal || matchServers.isNotEmpty) ...[
                      GroupTitle(
                        libL10n.servers,
                        right: '${matchServers.length + (showLocal ? 1 : 0)}',
                        padding: EdgeInsets.fromLTRB(
                          3,
                          matchTabs.isEmpty ? 2 : 12,
                          3,
                          6,
                        ),
                      ),
                      if (showLocal)
                        SheetChoiceTile(
                          icon: Icons.terminal,
                          title: libL10n.device,
                          subtitle: _shortShellLabel(
                            LocalShellBackend.shellPath,
                          ),
                          selected: false,
                          action: canSplit
                              ? Btn.icon(
                                  icon: const Icon(
                                    Icons.vertical_split_outlined,
                                    size: 18,
                                  ),
                                  text: l10n.workspaceSplitRight,
                                  onTap: () => ctx.popSheet<_QuickAction>(
                                    const _QuickOpenLocal(split: true),
                                  ),
                                )
                              : null,
                          onTap: () => ctx.popSheet<_QuickAction>(
                            const _QuickOpenLocal(),
                          ),
                        ),
                      for (final spi in matchServers)
                        SheetChoiceTile(
                          leading:
                              distIcon(spi.id, size: 18) ??
                              SideInitialMark(label: spi.name),
                          title: spi.name,
                          subtitle: SpiRouteQuery.isLocalServer(spi)
                              ? _shortServerAddr(spi)
                              : null,
                          selected: false,
                          action: canSplit
                              ? Btn.icon(
                                  icon: const Icon(
                                    Icons.vertical_split_outlined,
                                    size: 18,
                                  ),
                                  text: l10n.workspaceSplitRight,
                                  onTap: () => ctx.popSheet<_QuickAction>(
                                    _QuickOpenServer(spi, split: true),
                                  ),
                                )
                              : null,
                          onTap: () => ctx.popSheet<_QuickAction>(
                            _QuickOpenServer(spi),
                          ),
                        ),
                    ],
                    if (matchSnippets.isNotEmpty) ...[
                      GroupTitle(
                        libL10n.snippet,
                        right: '${matchSnippets.length}',
                        padding: const EdgeInsets.fromLTRB(3, 12, 3, 6),
                      ),
                      for (final snip in matchSnippets.take(8))
                        SheetChoiceTile(
                          icon: Icons.code,
                          title: snip.name,
                          subtitle: snip.script,
                          selected: false,
                          onTap: () => ctx.popSheet<_QuickAction>(
                            _QuickRunSnippet(snip),
                          ),
                        ),
                    ],
                  ],
                );
              },
            ),
            ),
          ),
        ],
      ),
    ),
  );
}
