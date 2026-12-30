part of 'tab.dart';

extension _Sheets on _ServerPageState {
  Future<void> _showDensitySheet(List<StatusCardItem> items) async {
    final stored = ServerDensityPref.of(_tag.value);
    await showRowsSheet<void>(
      context,
      rows: (ctx) => [
        for (final density in ServerListDensity.values)
          SheetChoiceTile(
            icon: density.icon,
            title: density.label,
            selected: density == stored,
            onTap: () {
              Navigator.of(ctx).pop();
              _setDensity(density);
            },
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(17, 7, 17, 9),
          child: Text(
            '${libL10n.auto} · ${items.length} → '
            '${_resolvedDensity(ServerListDensity.auto, items).label}',
            style: UIs.text11Grey,
            textAlign: TextAlign.center,
          ),
        ),
      ],
    );
  }

  /// How to order the list.
  Future<void> _showSortSheet() => showServerSortSheet(context, _tag.value);

  /// Opens the live tag & category filter sheet with a direct entry to Manage tags.
  Future<void> _showTagSheet({bool includeKinds = true}) => showManagedTagSheet(
    context,
    scope: TagScope.server,
    current: _tag.value,
    kinds: includeKinds ? _kinds : null,
    showGroupByTag: includeKinds,
    onPick: (tag) => _tag.value = tag,
    emptyTip: l10n.tagsEmptyTip,
  );

  /// Every machine, for picking one without going back to the grid.
  ///
  /// Reuses the global [pickServerOr] sheet so search, per-tag sorting, tag
  /// filtering, distribution marks, and live summaries stay consistent across
  /// pure-server and mixed server/BMC/Uptimer lists.
  Future<void> _showItemSheet(
    List<StatusCardItem> filtered,
    StatusCardItem openItem,
  ) async {
    final serverItems = <String, ServerCardItem>{
      for (final item in filtered)
        if (item is ServerCardItem) item.id: item,
    };
    final nonServers = <StatusCardItem>[
      for (final item in filtered)
        if (item is! ServerCardItem) item,
    ];
    final picked = await pickServerOr<StatusCardItem>(
      context,
      where: (_, spi) => serverItems.containsKey(spi.id),
      selectedId: openItem is ServerCardItem ? openItem.id : null,
      initialTag: _tag.value,
      subtitleOf: (innerRef, spi) =>
          innerRef.watch(serverProvider(spi.id).select((s) => s.listLine)),
      extras: [
        for (final item in nonServers)
          ServerPickerExtra<StatusCardItem>(
            icon: switch (item) {
              ServerCardItem() => BoxIcons.bx_server,
              BmcCardItem() => Icons.developer_board,
              UptimerCardItem(:final monitor) => uptimerTypeIcon(monitor.type),
            },
            title: item.name,
            subtitle: switch (item) {
              ServerCardItem() => null,
              BmcCardItem() => item.displayAddr,
              UptimerCardItem() => item.displayAddr,
            },
            tags: item.tags,
            filterable: true,
            selected: item.cardKey == openItem.cardKey,
            value: item,
          ),
      ],
    );
    if (picked == null || !mounted) return;
    final target = switch (picked) {
      PickedServer(:final spi) => serverItems[spi.id] ?? ServerCardItem(spi),
      PickedExtra(:final value) => value,
    };
    _openDetail(target);
  }
}
