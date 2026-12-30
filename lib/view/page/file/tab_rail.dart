part of 'tab.dart';

/// Scheme A left sidebar matching the Terminal and Snippet tabs: compact
/// `SearchPill` + sort/transfers bar + 1px hairline, `Browsing` open-pane list
/// with slot badges, `Servers` header, horizontal `TagOptionChip` strip, and
/// `StatusSideTile` server list with privacy-preserving hover address and
/// 1-click split button.
final class _FileSideRail extends ConsumerWidget {
  const _FileSideRail({
    required this.sessions,
    required this.visiblePaneIds,
    required this.refreshListenable,
    required this.sortAction,
    required this.search,
    required this.tag,
    required this.canSplitMore,
    required this.transfersOpen,
    required this.onToggleTransfers,
    required this.onLocal,
    required this.onServer,
    required this.onFocusTab,
    required this.onShowInNewPane,
    required this.onClose,
  });

  final SessionTabsController<FileSession> sessions;
  final List<String> visiblePaneIds;
  final Listenable refreshListenable;
  final BarAction sortAction;
  final InlineSearchController search;
  final ValueNotifier<String> tag;
  final bool canSplitMore;
  final bool transfersOpen;
  final VoidCallback onToggleTransfers;
  final void Function(bool newPane) onLocal;
  final void Function(Spi spi, bool newPane) onServer;
  final void Function(int index) onFocusTab;
  final void Function(int index) onShowInNewPane;
  final void Function(int index) onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(serversProvider);
    final tagRegistry = ref.watch(tagRegistryProvider(TagScope.server));
    final transfers = ref.watch(fileTransferProvider).transfers;
    final activeTransferCount = transfers
        .where((t) => t.status != FileTransferStage.finished && t.error == null)
        .length;
    final hasTransferError = transfers.any((t) => t.error != null);
    final browsableIds = [
      for (final id in state.serverOrder)
        if (state.servers[id] case final spi? when _canBrowse(ref, spi)) id,
    ];

    return ListenBuilder(
      listenable: refreshListenable,
      builder: () {
        final needle = search.needle;
        final activeTag = tagRegistry.resolveFilter(tag.value);
        final orderedIds = ServerPickerSortPref.file.read().apply(
          browsableIds,
          state.servers,
        );
        final browsable = [
          for (final id in orderedIds) ?state.servers[id],
        ];
        final tagSummary = TagFilterSummary.of(
          browsable.map((s) => s.tags),
          registry: tagRegistry,
          includeEmptyRegistered: true,
          preserveActiveTag: activeTag,
        );
        final showTagStrip =
            tagSummary.visibleTags.isNotEmpty ||
            tagSummary.showUngrouped ||
            tagRegistry.entries.isNotEmpty;

        final filtered = [
          for (final spi in browsable)
            if (matchesTagFilter(activeTag, spi.tags))
              if (needle.isEmpty ||
                  spi.name.toLowerCase().contains(needle) ||
                  SpiRouteQuery.displayAddrOf(spi).toLowerCase().contains(needle))
                spi,
        ];
        final scheme = Theme.of(context).colorScheme;
        final multiPane = visiblePaneIds.length > 1;
        final showDevice = needle.isEmpty && isAllTagFilter(activeTag);

        return LayoutBuilder(
          builder: (context, constraints) {
            final showTransferCount = constraints.maxWidth >= 196;
            return Scaffold(
              appBar: CustomAppBar(
                titleSpacing: 0,
                title: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 8, end: 4),
                  child: SearchPill(
                    controller: search.text,
                    hint: libL10n.search,
                    compact: true,
                    onChanged: (v) => search.value = v.isEmpty ? null : v,
                  ),
                ),
                actions: [
                  sortAction.button(),
                  _GlobalTransfersButton(
                    activeCount: activeTransferCount,
                    hasError: hasTransferError,
                    selected: transfersOpen,
                    showCount: showTransferCount,
                    onTap: onToggleTransfers,
                  ),
                  const SizedBox(width: 4),
                ],
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(Hairline.thickness),
                  child: Divider(
                    height: Hairline.thickness,
                    thickness: Hairline.thickness,
                    color: Hairline.color(context),
                  ),
                ),
              ),
              body: ListView(
                padding: context.padBottom(
                  const EdgeInsets.fromLTRB(8, 8, 8, 16),
                ),
                children: [
                  if (sessions.tabs.isNotEmpty) ...[
                    GroupTitle(
                      libL10n.browsing,
                      right: '${sessions.tabs.length}',
                      padding: const EdgeInsets.fromLTRB(8, 2, 8, 6),
                    ),
                    for (var i = 0; i < sessions.tabs.length; i++)
                      _buildOpenSessionTile(
                        context,
                        tab: sessions.tabs[i],
                        sessionIndex: i + 1,
                        multiPane: multiPane,
                      ),
                  ],
                  if (showDevice) ...[
                    GroupTitle(
                      libL10n.device,
                      padding: EdgeInsets.fromLTRB(
                        8,
                        sessions.tabs.isEmpty ? 2 : 12,
                        8,
                        6,
                      ),
                    ),
                    StatusSideTile(
                      title: libL10n.device,
                      leadingWidth: 24,
                      leading: const SideRowMark(
                        child: Icon(Icons.smartphone, size: 14),
                      ),
                      trailingAction: canSplitMore
                          ? SideHoverButton(
                              icon: Icons.vertical_split_outlined,
                              tooltip: l10n.workspaceSplitRight,
                              onTap: () => onLocal(true),
                            )
                          : null,
                      showTrailingActionOnHover: true,
                      outerPadding: const EdgeInsets.only(bottom: 2),
                      contentPadding: const EdgeInsetsDirectional.fromSTEB(
                        9,
                        7,
                        6,
                        7,
                      ),
                      useSidebarTheme: true,
                      onTap: () => onLocal(false),
                      onMenu: (pos) => showContextMenu(
                        context,
                        [
                          ContextMenuAction(
                            icon: Icons.folder_open_outlined,
                            text: l10n.workspaceIntoFocused,
                            onTap: () => onLocal(false),
                          ),
                          if (canSplitMore)
                            ContextMenuAction(
                              icon: Icons.vertical_split_outlined,
                              text: l10n.workspaceNewPane,
                              onTap: () => onLocal(true),
                            ),
                        ],
                        title: pos == null ? libL10n.device : null,
                        at: pos,
                      ),
                    ),
                  ],
                  if (showTagStrip)
                    GroupTitle(
                      libL10n.servers,
                      right: '${filtered.length}',
                      padding: EdgeInsets.fromLTRB(
                        8,
                        (sessions.tabs.isEmpty && !showDevice) ? 2 : 12,
                        8,
                        6,
                      ),
                    )
                  else
                    Padding(
                      padding: EdgeInsetsDirectional.fromSTEB(
                        8,
                        (sessions.tabs.isEmpty && !showDevice) ? 2 : 12,
                        4,
                        6,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: GroupTitle(
                              libL10n.servers,
                              right: '${filtered.length}',
                              padding: EdgeInsets.zero,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Btn.icon(
                            text: l10n.tagManage,
                            padding: const EdgeInsets.all(4),
                            icon: Icon(
                              Icons.tune_rounded,
                              size: 15,
                              color: scheme.onSurfaceVariant,
                            ),
                            onTap: () => unawaited(
                              showTagManagerSheet(
                                context,
                                scope: TagScope.server,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (showTagStrip)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                      child: CompactTagFilterStrip(
                        tags: tagSummary.visibleTags,
                        activeTag: activeTag,
                        showUngrouped: tagSummary.showUngrouped,
                        onSelect: (t) => tag.value = t,
                        onManage: () => unawaited(
                          showTagManagerSheet(context, scope: TagScope.server),
                        ),
                      ),
                    ),
                  if (filtered.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: EmptyPane(
                        icon: needle.isEmpty
                            ? Icons.dns_outlined
                            : Icons.search_off,
                        label: needle.isEmpty ? null : needle,
                      ),
                    )
                  else
                    for (final spi in filtered) _buildServerRow(context, spi),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildOpenSessionTile(
    BuildContext context, {
    required SessionTab<FileSession> tab,
    required int sessionIndex,
    required bool multiPane,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final selected = sessions.index == sessionIndex;
    final slotIdx = visiblePaneIds.indexOf(tab.id);
    final isVisible = slotIdx >= 0;

    final mark = switch (tab.data) {
      LocalFileSession() => const Icon(Icons.smartphone, size: 14),
      ServerFileSession(:final spi) =>
        distIcon(spi.id, size: 15) ?? SideInitialMark(label: spi.name),
    };
    final ok = scheme.brightness == Brightness.dark
        ? const Color(0xFF34D399)
        : const Color(0xFF15803D);

    return ValBuilder(
      listenable: tab.data.pathNotifier,
      builder: (path) => StatusSideTile(
        key: ValueKey('open-${tab.id}'),
        title: tab.name,
        subtitle: path,
        monoSubtitle: true,
        leadingWidth: 24,
        leading: SideRowMark(
          selected: selected,
          badge: SideMarkDot(color: ok, ringed: false),
          child: mark,
        ),
        inlineBadge: multiPane && isVisible
            ? _SlotPill(slot: slotIdx + 1, active: selected)
            : null,
        trailingAction: SideHoverButton(
          icon: Icons.close,
          tooltip: libL10n.close,
          destructive: true,
          onTap: () => onClose(sessionIndex),
        ),
        showTrailingActionOnHover: true,
        showTrailingActionWhenSelected: true,
        liveBarColor: selected ? scheme.primary : null,
        outerPadding: const EdgeInsets.only(bottom: 2),
        contentPadding: const EdgeInsetsDirectional.fromSTEB(9, 7, 6, 7),
        useSidebarTheme: true,
        selected: selected,
        onTap: () => onFocusTab(sessionIndex),
        onMenu: (pos) => showContextMenu(
          context,
          [
            if (!isVisible && canSplitMore)
              ContextMenuAction(
                icon: Icons.vertical_split_outlined,
                text: l10n.workspaceNewPane,
                onTap: () => onShowInNewPane(sessionIndex),
              ),
            ContextMenuAction(
              icon: Icons.close,
              text: libL10n.close,
              destructive: true,
              onTap: () => onClose(sessionIndex),
            ),
          ],
          title: pos == null ? tab.name : null,
          at: pos,
        ),
      ),
    );
  }

  Widget _buildServerRow(BuildContext context, Spi spi) {
    return StatusSideTile(
      key: ValueKey('srv-${spi.id}'),
      title: spi.name,
      subtitle: SpiRouteQuery.displayAddrOf(spi),
      monoSubtitle: true,
      revealSubtitleOnHover: !SpiRouteQuery.isLocalServer(spi),
      leadingWidth: 24,
      leading: SideRowMark(
        child: distIcon(spi.id, size: 15) ?? SideInitialMark(label: spi.name),
      ),
      trailingAction: canSplitMore
          ? SideHoverButton(
              icon: Icons.vertical_split_outlined,
              tooltip: l10n.workspaceSplitRight,
              onTap: () => onServer(spi, true),
            )
          : null,
      showTrailingActionOnHover: true,
      outerPadding: const EdgeInsets.only(bottom: 2),
      contentPadding: const EdgeInsetsDirectional.fromSTEB(9, 7, 6, 7),
      useSidebarTheme: true,
      onTap: () => onServer(spi, false),
      onMenu: (pos) => showContextMenu(
        context,
        [
          ContextMenuAction(
            icon: Icons.folder_open_outlined,
            text: l10n.workspaceIntoFocused,
            onTap: () => onServer(spi, false),
          ),
          if (canSplitMore)
            ContextMenuAction(
              icon: Icons.vertical_split_outlined,
              text: l10n.workspaceNewPane,
              onTap: () => onServer(spi, true),
            ),
        ],
        title: pos == null ? spi.name : null,
        at: pos,
      ),
    );
  }
}
