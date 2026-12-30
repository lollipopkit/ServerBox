import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:icons_plus/icons_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/inset.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/utils/tag_group.dart';
import 'package:server_box/data/model/app/app_link.dart';
import 'package:server_box/data/model/app/tag_entry.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/data/provider/tag_registry.dart';
import 'package:server_box/view/page/snippet/batch_run.dart';
import 'package:server_box/view/page/snippet/edit.dart';
import 'package:server_box/view/widget/app_link.dart';
import 'package:server_box/view/widget/edit_guard.dart';
import 'package:server_box/view/widget/group_title.dart';
import 'package:server_box/view/widget/pane_settings.dart';
import 'package:server_box/view/widget/search_pill.dart';
import 'package:server_box/view/widget/status/server_side_tile.dart';
import 'package:server_box/view/widget/tag_manager_sheet.dart';
import 'package:server_box/view/widget/tag_switcher.dart';

class SnippetListPage extends ConsumerStatefulWidget {
  const SnippetListPage({super.key});

  @override
  ConsumerState<SnippetListPage> createState() => _SnippetListPageState();
}

/// What the editor pane is on when it is not on a saved snippet.
const _newSnippet = #newSnippet;

/// An active split-pane editing session, paired with a stable [GlobalKey] so
/// the editor keeps its unsaved draft across wide/narrow transitions without
/// colliding with a closing detail route.
typedef _SnippetEditingSession = ({Object target, GlobalKey key});

final class _SnippetEditingNotifier extends Notifier<_SnippetEditingSession?> {
  _SnippetEditingNotifier(Object _);

  @override
  _SnippetEditingSession? build() => null;

  void edit(Object? target) {
    if (target == null) {
      state = null;
      return;
    }
    if (state?.target == target) return;
    state = (target: target, key: GlobalKey());
  }

  void close() => state = null;

  void clearIf(Object expected) {
    if (ref.mounted && state?.target == expected) state = null;
  }
}

final _snippetEditingProvider = NotifierProvider.autoDispose
    .family<_SnippetEditingNotifier, _SnippetEditingSession?, Object>(
      _SnippetEditingNotifier.new,
    );

class _SnippetListPageState extends ConsumerState<SnippetListPage>
    with AutomaticKeepAliveClientMixin {
  final _stateKey = Object();
  final _tag = ''.vn;

  /// The bar's search: what is typed, and whether the bar is a field at all.
  final _search = InlineSearchController();

  bool _multiMode = false;
  final _selectedIds = <String>[];

  Widget _editor(GlobalKey key, Snippet? editing) => SnippetEditPage(
    key: key,
    args: SnippetEditPageArgs(snippet: editing),
  );

  void _toggleMultiMode({String? initialId}) {
    setState(() {
      if (_multiMode) {
        _multiMode = false;
        _selectedIds.clear();
      } else {
        _multiMode = true;
        _selectedIds.clear();
        if (initialId != null) _selectedIds.add(initialId);
      }
    });
  }

  void _toggleSelected(String id) {
    setState(() {
      if (!_selectedIds.remove(id)) {
        _selectedIds.add(id);
      }
    });
  }

  void _moveSelectedById(String id, int delta) {
    final index = _selectedIds.indexOf(id);
    final target = index + delta;
    if (index < 0 || target < 0 || target >= _selectedIds.length) return;
    setState(() {
      _selectedIds.removeAt(index);
      _selectedIds.insert(target, id);
    });
  }

  void _toggleSelectVisible(List<Snippet> filtered) {
    if (filtered.isEmpty) return;
    final allSelected = filtered.every((s) => _selectedIds.contains(s.id));
    setState(() {
      if (allSelected) {
        final visible = {for (final s in filtered) s.id};
        _selectedIds.removeWhere(visible.contains);
      } else {
        for (final s in filtered) {
          if (!_selectedIds.contains(s.id)) _selectedIds.add(s.id);
        }
      }
    });
  }

  _SnippetEditingNotifier get _editingNotifier =>
      ref.read(_snippetEditingProvider(_stateKey).notifier);

  void _closeDetail() => _editingNotifier.close();

  void _openTagManager() => unawaited(
    showTagManagerSheet(context, scope: TagScope.snippet),
  );

  @override
  void dispose() {
    _tag.dispose();
    _search.dispose();
    super.dispose();
  }

  void _onTagRegistryChanged(TagRegistryState? prev, TagRegistryState next) {
    final rename = next.lastRename;
    if (rename != null &&
        rename != prev?.lastRename &&
        _tag.value == rename.from) {
      _tag.value = next.resolveFilter(rename.to);
      return;
    }
    final resolved = next.resolveFilter(_tag.value);
    if (resolved != _tag.value) {
      _tag.value = resolved;
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    ref.listen(tagRegistryProvider(TagScope.snippet), _onTagRegistryChanged);
    ref.listen(snippetProvider, (_, next) {
      if (_selectedIds.isEmpty) return;
      final liveIds = {for (final s in next.snippets) s.id};
      if (_selectedIds.any((id) => !liveIds.contains(id))) {
        setState(() => _selectedIds.removeWhere((id) => !liveIds.contains(id)));
      }
    });
    final session = ref.watch(_snippetEditingProvider(_stateKey));
    final editingKey = session?.target;
    final snippets = ref.watch(snippetProvider).snippets;
    final tagRegistry = ref.watch(tagRegistryProvider(TagScope.snippet));
    final editing = switch (editingKey) {
      final String id => snippets.firstWhereOrNull((e) => e.id == id),
      _ => null,
    };
    final activeSession =
        session != null && (editingKey == _newSnippet || editing != null)
        ? session
        : null;
    final hasDetail = activeSession != null;
    final byId = {for (final s in snippets) s.id: s};
    final selectedSnippets = [for (final id in _selectedIds) ?byId[id]];
    // A snippet deleted from under the pane. Cleared next frame rather than
    // now, because this runs during a build.
    if (editingKey case final String missing when editing == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _editingNotifier.clearIf(missing);
      });
    }

    return PaneSettings.listenAll((paneWidth, paneCollapsed) {
      return _tag.listenVal((tag) {
        return AdaptivePanes.detail(
          listWidth: paneWidth,
          onListWidthChanged: PaneSettings.saveWidth,
          collapsed: paneCollapsed,
          onCollapsedChanged: PaneSettings.saveCollapsed,
          collapseTooltip: libL10n.fold,
          expandTooltip: libL10n.open,
          detailId: activeSession?.key,
          onCloseDetail: _multiMode
              ? () => _toggleMultiMode()
              : (hasDetail ? _closeDetail : null),
          // Keep the editor mounted in an IndexedStack while batch mode is
          // active so unsaved drafts in SnippetEditPage are never discarded,
          // and exclude focus from the inactive branch to prevent stray input.
          detailBuilder: (_) => IndexedStack(
            index: _multiMode ? 1 : 0,
            children: [
              ExcludeFocus(
                excluding: _multiMode,
                child: activeSession == null
                    ? _SnippetEmptyCanvas(onCreate: () => _edit(null, true))
                    : _editor(activeSession.key, editing),
              ),
              ExcludeFocus(
                excluding: !_multiMode,
                child: _SnippetBatchOrderPane(
                  snippets: selectedSnippets,
                  onMove: _moveSelectedById,
                  onRemove: _toggleSelected,
                  onClose: _toggleMultiMode,
                  onRun: () => unawaited(
                    launchSnippetsRun(context, ref, selectedSnippets),
                  ),
                ),
              ),
            ],
          ),
          listBuilder: (_, split) {
            final list = _buildScaffold(
              snippets,
              tagRegistry,
              tag,
              split,
              editingKey,
              selectedSnippets,
            );
            // A Stack also without a draft, so that the list keeps its place
            // when there is one or no longer.
            return Stack(
              children: [
                list,
                if (!split && activeSession != null)
                  Offstage(
                    child: TickerMode(
                      enabled: false,
                      child: ExcludeFocus(
                        child: SizedBox(
                          width: 600,
                          height: 600,
                          child: _editor(activeSession.key, editing),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        );
      });
    });
  }

  Widget _buildScaffold(
    List<Snippet> snippets,
    TagRegistryState tagRegistry,
    String tag,
    bool split,
    Object? editingKey,
    List<Snippet> selectedSnippets,
  ) {
    return ListenBuilder(
      listenable: _search,
      builder: () {
        final needle = _search.needle;
        final tagCounts = <String, int>{};
        var ungroupedCount = 0;
        for (final s in snippets) {
          final itemTags = s.tags;
          if (itemTags == null || itemTags.isEmpty) {
            ungroupedCount++;
          } else {
            for (final t in itemTags.toSet()) {
              tagCounts[t] = (tagCounts[t] ?? 0) + 1;
            }
          }
        }
        final visibleTags = <String>[
          for (final t in tagRegistry.enabledNames)
            if (tagCounts.containsKey(t)) t,
          for (final t in tagCounts.keys)
            if (tagRegistry.isEnabled(t) &&
                !tagRegistry.enabledNames.contains(t))
              t,
        ];
        final activeTag = tagRegistry.resolveFilter(tag);
        if (activeTag != tag) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _tag.value != activeTag) _tag.value = activeTag;
          });
        }

        final stripTags = <String>[
          ...visibleTags,
          if (!isAllTagFilter(activeTag) &&
              !isUngroupedTagFilter(activeTag) &&
              !visibleTags.contains(activeTag))
            activeTag,
        ];
        final showUngrouped =
            tagRegistry.hasUngroupedFilter &&
            (isUngroupedTagFilter(activeTag) ||
                (ungroupedCount > 0 &&
                    (stripTags.isNotEmpty || ungroupedCount < snippets.length)));
        final showTagStrip =
            split &&
            (stripTags.isNotEmpty ||
                showUngrouped ||
                tagRegistry.entries.isNotEmpty);

        final filtered = [
          for (final snippet in snippets)
            if (matchesTagFilter(activeTag, snippet.tags))
              // Match script and note as well as name: snippets are often
              // remembered by the command inside them.
              if (needle.isEmpty ||
                  snippet.name.toLowerCase().contains(needle) ||
                  snippet.script.toLowerCase().contains(needle) ||
                  (snippet.note?.toLowerCase().contains(needle) ?? false))
                snippet,
        ];

        return PopScope(
          canPop: split || !_multiMode,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && !split && _multiMode) {
              _toggleMultiMode();
            }
          },
          child: Scaffold(
            appBar: split
                ? _buildWideRailBar(
                    context,
                    showTagManage: !showTagStrip,
                    filtered: filtered,
                  )
                : _buildNarrowBar(tagRegistry, activeTag, filtered: filtered),
            body: Stack(
              children: [
                Positioned.fill(
                  child: _buildSnippetList(
                    filtered,
                    tagRegistry: tagRegistry,
                    visibleTags: stripTags,
                    showUngrouped: showUngrouped,
                    showTagStrip: showTagStrip,
                    activeTag: activeTag,
                    split: split,
                    searching: needle.isNotEmpty,
                    editingKey: editingKey,
                  ),
                ),
                if (!split && _multiMode)
                  Positioned(
                    left: 10,
                    right: 10,
                    bottom: context
                        .padBottom(const EdgeInsets.only(bottom: 10))
                        .bottom,
                    child: _SnippetBatchDock(
                      snippets: selectedSnippets,
                      onRemove: _toggleSelected,
                      onRun: () => unawaited(
                        launchSnippetsRun(context, ref, selectedSnippets),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  PreferredSizeWidget _buildWideRailBar(
    BuildContext context, {
    required bool showTagManage,
    required List<Snippet> filtered,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return CustomAppBar(
      title: SearchPill(
        controller: _search.text,
        hint: libL10n.search,
        compact: true,
        onChanged: (v) => _search.value = v.isEmpty ? null : v,
      ),
      actions: [
        if (_multiMode && filtered.isNotEmpty)
          Btn.text(
            text: libL10n.all,
            onTap: () => _toggleSelectVisible(filtered),
          ),
        Btn.icon(
          text: l10n.snippetBatchSelect,
          icon: Icon(
            Icons.checklist_rounded,
            size: 19,
            color: _multiMode ? scheme.primary : null,
          ),
          onTap: _toggleMultiMode,
        ),
        if (showTagManage && !_multiMode)
          Btn.icon(
            text: l10n.tagManage,
            icon: const Icon(Icons.tune_rounded, size: 17),
            onTap: _openTagManager,
          ),
        if (!_multiMode)
          Btn.icon(
            text: libL10n.add,
            icon: const Icon(Icons.add),
            onTap: () => _edit(null, true),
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
    );
  }

  PreferredSizeWidget _buildNarrowBar(
    TagRegistryState registry,
    String activeTag, {
    required List<Snippet> filtered,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return SwitcherBar(
      search: _search,
      switcher: tagSwitcherLabel(
        tags: registry.enabledNames,
        current: activeTag,
        onTap: () => unawaited(
          showManagedTagSheet(
            context,
            scope: TagScope.snippet,
            current: activeTag,
            onPick: (t) => _tag.value = t,
          ),
        ),
      ),
      actions: [
        if (_multiMode && filtered.isNotEmpty)
          BarAction(
            icon: Icons.select_all_rounded,
            label: libL10n.all,
            onTap: () => _toggleSelectVisible(filtered),
          ),
        BarAction(
          icon: Icons.checklist_rounded,
          label: l10n.snippetBatchSelect,
          color: _multiMode ? scheme.primary : null,
          onTap: _toggleMultiMode,
        ),
        BarAction(
          icon: Icons.search,
          label: libL10n.search,
          onTap: _search.start,
        ),
        if (!_multiMode)
          BarAction(
            icon: Icons.add,
            label: libL10n.add,
            onTap: () => _edit(null, false),
          ),
      ],
    );
  }

  /// Opens [snippet] — or a new one when null — beside the list, or over it
  /// when there is no room for a second column.
  Future<void> _edit(Snippet? snippet, bool split) async {
    final target = snippet?.id ?? _newSnippet;
    final session = ref.read(_snippetEditingProvider(_stateKey));
    final open = session?.target;
    if (split) {
      if (target == open) return;
      // Scope the check to the active session's editor so a closing route
      // animating out cannot answer for it.
      if (open != null &&
          !await EditGuard.mayReplace(session?.key.currentContext)) {
        return;
      }
      if (!mounted) return;
      _editingNotifier.edit(target);
      return;
    }
    // Two editors of one snippet would overwrite each other, the one kept out
    // of sight once the window widens again. It goes, if it may.
    if (target == open) {
      if (!await EditGuard.mayReplace(session?.key.currentContext) ||
          !mounted) {
        return;
      }
      _editingNotifier.clearIf(target);
    }
    await SnippetEditPage.route.go(
      context,
      args: snippet == null ? null : SnippetEditPageArgs(snippet: snippet),
    );
  }

  Future<void> _runSnippet(Snippet snippet) =>
      launchSnippetsRun(context, ref, [snippet]);

  Future<void> _confirmDelete(Snippet snippet) async {
    final confirmed = await context.showSheet<bool>(
      title: libL10n.attention,
      child: Text(
        libL10n.askContinue(
          '${libL10n.delete} ${libL10n.snippet}(${snippet.name})',
        ),
      ),
      actions: Btn.ok(red: true).toList,
    );
    if (confirmed != true || !mounted) return;
    ref.read(snippetProvider.notifier).delete(snippet.id);
    _editingNotifier.clearIf(snippet.id);
  }

  List<ContextMenuAction> _snippetMenu(Snippet snippet) => [
    ContextMenuAction(
      icon: Icons.play_arrow_rounded,
      text: libL10n.run,
      onTap: () => unawaited(_runSnippet(snippet)),
    ),
    ContextMenuAction(
      icon: Icons.checklist_rounded,
      text: l10n.snippetBatchSelect,
      onTap: () {
        if (!_multiMode) {
          _toggleMultiMode(initialId: snippet.id);
        } else {
          _toggleSelected(snippet.id);
        }
      },
    ),
    ContextMenuAction(
      icon: Icons.link,
      text: l10n.copyLink,
      onTap: () => AppLinkUi.copy(SnippetLink(snippet.id)),
    ),
    ContextMenuAction(
      icon: Icons.delete_outline,
      text: libL10n.delete,
      destructive: true,
      onTap: () => unawaited(_confirmDelete(snippet)),
    ),
  ];

  Widget _buildSnippetList(
    List<Snippet> filtered, {
    required TagRegistryState tagRegistry,
    required List<String> visibleTags,
    required bool showUngrouped,
    required bool showTagStrip,
    required String activeTag,
    required bool split,
    required bool searching,
    required Object? editingKey,
  }) {
    if (filtered.isEmpty) {
      final empty = (!searching && !isAllTagFilter(activeTag))
          ? EmptyPane(
              icon: isUngroupedTagFilter(activeTag)
                  ? Icons.label_off_outlined
                  : MingCute.hashtag_line,
              title: isUngroupedTagFilter(activeTag)
                  ? l10n.ungrouped
                  : '#$activeTag',
              label: isUngroupedTagFilter(activeTag)
                  ? libL10n.empty
                  : l10n.tagEmptyState(activeTag),
              action: Btn.text(
                text: libL10n.clear,
                onTap: () => _tag.value = TagSwitcher.kDefaultTag,
              ),
            )
          : EmptyPane(
              icon: searching ? Icons.search_off : Icons.code_outlined,
              label: searching ? _search.needle : null,
            );
      if (!showTagStrip) return empty;
      return Column(
        children: [
          _buildTagStrip(
            visibleTags: visibleTags,
            showUngrouped: showUngrouped,
            activeTag: activeTag,
          ),
          Expanded(child: empty),
        ],
      );
    }

    if (split) {
      final groups = groupByTag(
        filtered,
        (e) => e.tags,
        tagOrder: tagRegistry.allNames,
      );
      return ListView(
        padding: context.padBottom(const EdgeInsets.fromLTRB(8, 8, 8, 16)),
        children: [
          if (showTagStrip)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
              child: _buildTagStripContent(
                visibleTags: visibleTags,
                showUngrouped: showUngrouped,
                activeTag: activeTag,
              ),
            ),
          for (var g = 0; g < groups.length; g++) ...[
            if (groups[g].label case final label?)
              GroupTitle(
                label,
                right: '${groups[g].items.length}',
                padding: EdgeInsets.fromLTRB(8, g == 0 ? 2 : 12, 8, 6),
              ),
            for (final snippet in groups[g].items)
              _buildWideRailTile(context, snippet, editingKey),
          ],
        ],
      );
    }

    return MasonryList.builder(
      padding: context.padBottom(
        _multiMode
            ? MasonryList.kPadding + const EdgeInsets.only(bottom: 72)
            : MasonryList.kPadding,
      ),
      itemCount: filtered.length,
      itemBuilder: (_, index) => _buildNarrowItem(context, filtered[index]),
    );
  }

  Widget _buildTagStrip({
    required List<String> visibleTags,
    required bool showUngrouped,
    required String activeTag,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: _buildTagStripContent(
        visibleTags: visibleTags,
        showUngrouped: showUngrouped,
        activeTag: activeTag,
      ),
    );
  }

  Widget _buildTagStripContent({
    required List<String> visibleTags,
    required bool showUngrouped,
    required String activeTag,
  }) {
    return EdgeFadeRow(
      child: Row(
        spacing: 6,
        children: [
          TagOptionChip(
            label: libL10n.all,
            showHashPrefix: false,
            compact: true,
            selected: isAllTagFilter(activeTag),
            onTap: () => _tag.value = TagSwitcher.kDefaultTag,
          ),
          for (final tag in visibleTags)
            TagOptionChip(
              label: tag,
              showHashPrefix: false,
              compact: true,
              selected: tag == activeTag,
              onTap: () => _tag.value = tag,
            ),
          if (showUngrouped)
            TagOptionChip(
              label: l10n.ungrouped,
              leadingIcon: Icons.label_off_outlined,
              showHashPrefix: false,
              compact: true,
              selected: isUngroupedTagFilter(activeTag),
              onTap: () => _tag.value = kUngroupedTag,
            ),
          Btn.icon(
            text: l10n.tagManage,
            icon: Icon(
              Icons.tune_rounded,
              size: 15,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            onTap: _openTagManager,
          ),
        ],
      ),
    );
  }

  Widget _buildWideRailTile(
    BuildContext context,
    Snippet snippet,
    Object? editingKey,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final orderIndex = _selectedIds.indexOf(snippet.id);
    final selected = _multiMode ? orderIndex >= 0 : editingKey == snippet.id;
    final autoCount = snippet.autoRunOn?.length ?? 0;
    final preview = _snippetPreviewLine(snippet);

    return StatusSideTile(
      key: ValueKey(snippet.id),
      title: snippet.name,
      subtitle: preview,
      monoSubtitle: snippet.script.trim().isNotEmpty,
      leadingWidth: 24,
      leading: _multiMode
          ? _BatchOrderMark(order: orderIndex >= 0 ? orderIndex + 1 : null)
          : SideRowMark(
              selected: selected,
              child: const Icon(Icons.terminal, size: 14),
            ),
      inlineBadge: autoCount > 0 ? _AutoRunPill(count: autoCount) : null,
      trailingAction: _multiMode
          ? null
          : SideHoverButton(
              icon: Icons.play_arrow_rounded,
              iconSize: 16,
              tooltip: libL10n.run,
              primary: true,
              onTap: () => unawaited(_runSnippet(snippet)),
            ),
      showTrailingActionOnHover: true,
      showTrailingActionWhenSelected: true,
      liveBarColor: selected ? scheme.primary : null,
      outerPadding: const EdgeInsets.only(bottom: 4),
      contentPadding: const EdgeInsetsDirectional.fromSTEB(9, 7, 6, 7),
      useSidebarTheme: true,
      selected: selected,
      onTap: _multiMode
          ? () => _toggleSelected(snippet.id)
          : () => _edit(snippet, true),
      onMenu: (pos) => showContextMenu(
        context,
        _snippetMenu(snippet),
        title: pos == null ? snippet.name : null,
        at: pos,
      ),
    );
  }

  Widget _buildNarrowItem(BuildContext context, Snippet snippet) {
    final scheme = Theme.of(context).colorScheme;
    final orderIndex = _selectedIds.indexOf(snippet.id);
    final checked = _multiMode && orderIndex >= 0;
    final autoCount = snippet.autoRunOn?.length ?? 0;
    final preview = _snippetPreviewLine(snippet);
    return CardX(
      child: ListTile(
        selected: checked,
        selectedTileColor: scheme.secondaryContainer.withValues(alpha: 0.42),
        contentPadding: const EdgeInsetsDirectional.fromSTEB(13, 2, 6, 2),
        leading: _multiMode
            ? _BatchOrderMark(
                order: orderIndex >= 0 ? orderIndex + 1 : null,
                size: 26,
              )
            : Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(7),
                ),
                alignment: Alignment.center,
                child: Icon(
                  Icons.terminal,
                  size: 15,
                  color: scheme.onSurfaceVariant,
                ),
              ),
        title: Row(
          children: [
            Flexible(
              child: Text(
                snippet.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (autoCount > 0) ...[
              const SizedBox(width: 6),
              _AutoRunPill(count: autoCount),
            ],
          ],
        ),
        subtitle: preview == null
            ? null
            : Text(
                preview,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: UIs.text12Grey.copyWith(
                  fontFamily: snippet.script.trim().isNotEmpty
                      ? 'monospace'
                      : null,
                ),
              ),
        trailing: _multiMode
            ? null
            : Btn.icon(
                text: libL10n.run,
                icon: Icon(
                  Icons.play_arrow_rounded,
                  size: 18,
                  color: scheme.primary,
                ),
                onTap: () => unawaited(_runSnippet(snippet)),
              ),
        onTap: _multiMode
            ? () => _toggleSelected(snippet.id)
            : () => _edit(snippet, false),
        onLongPress: () => showContextMenu(
          context,
          _snippetMenu(snippet),
          title: snippet.name,
        ),
      ),
    ).onSecondary(
      (pos) => showContextMenu(context, _snippetMenu(snippet), at: pos),
    );
  }

  @override
  bool get wantKeepAlive => true;
}

String? _snippetPreviewLine(Snippet snippet) {
  for (final line in snippet.script.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  final note = snippet.note?.trim();
  return (note != null && note.isNotEmpty) ? note : null;
}

final class _AutoRunPill extends StatelessWidget {
  const _AutoRunPill({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = dark ? const Color(0xFF34D399) : const Color(0xFF15803D);
    return Tooltip(
      message: l10n.autoRun,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
        decoration: BoxDecoration(
          color: fg.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.bolt_rounded, size: 10.5, color: fg),
            const SizedBox(width: 1.5),
            Text(
              '$count',
              maxLines: 1,
              softWrap: false,
              style: TextStyle(
                fontSize: 9.5,
                height: 1.15,
                fontWeight: FontWeight.w600,
                color: fg,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

final class _SnippetEmptyCanvas extends StatelessWidget {
  const _SnippetEmptyCanvas({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final hairline = Hairline.color(context);
    return Scaffold(
      appBar: CustomAppBar(
        title: Text(
          libL10n.snippet,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(Hairline.thickness),
          child: Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: hairline,
          ),
        ),
      ),
      body: EmptyPane(
        icon: Icons.code_outlined,
        action: FilledButton.tonal(
          onPressed: onCreate,
          child: Text(libL10n.add),
        ),
      ),
    );
  }
}

final class _BatchOrderMark extends StatelessWidget {
  const _BatchOrderMark({required this.order, this.size = 22});

  final int? order;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final checked = order != null;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: checked ? scheme.primary : Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        border: checked ? null : Border.all(color: scheme.outline, width: 1.5),
      ),
      alignment: Alignment.center,
      child: checked
          ? Text(
              '$order',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: scheme.onPrimary,
              ),
            )
          : null,
    );
  }
}

final class _SnippetBatchOrderPane extends StatelessWidget {
  const _SnippetBatchOrderPane({
    required this.snippets,
    required this.onMove,
    required this.onRemove,
    required this.onClose,
    required this.onRun,
  });

  final List<Snippet> snippets;
  final void Function(String id, int delta) onMove;
  final void Function(String id) onRemove;
  final VoidCallback onClose;
  final VoidCallback onRun;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hairline = Hairline.color(context);
    return Scaffold(
      appBar: CustomAppBar(
        // Exits batch mode directly rather than through PaneScope.closeDetailOf,
        // which would ask the hidden editor's PopGuard in the IndexedStack.
        leading: BackButton(onPressed: onClose),
        title: Text(
          '${l10n.snippetBatchOrder} (${snippets.length})',
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        actions: [
          Btn.icon(
            text: libL10n.close,
            icon: const Icon(Icons.close_rounded, size: 19),
            onTap: onClose,
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 10),
            child: FilledButton.icon(
              onPressed: snippets.isEmpty ? null : onRun,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.play_arrow_rounded, size: 17),
              label: Text(l10n.snippetBatchRunServers(snippets.length)),
            ),
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(Hairline.thickness),
          child: Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: hairline,
          ),
        ),
      ),
      body: snippets.isEmpty
          ? Center(
              child: EmptyPane(
                icon: Icons.checklist_rounded,
                label: libL10n.empty,
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.all(16),
              itemCount: snippets.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (context, index) {
                final item = snippets[index];
                return CardX(
                  child: Padding(
                    padding: const EdgeInsets.all(11),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            _BatchOrderMark(order: index + 1),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Btn.icon(
                              text: libL10n.moveUp,
                              icon: const Icon(Icons.keyboard_arrow_up, size: 18),
                              onTap: index > 0
                                  ? () => onMove(item.id, -1)
                                  : null,
                            ),
                            Btn.icon(
                              text: libL10n.moveDown,
                              icon: const Icon(
                                Icons.keyboard_arrow_down,
                                size: 18,
                              ),
                              onTap: index + 1 < snippets.length
                                  ? () => onMove(item.id, 1)
                                  : null,
                            ),
                            Btn.icon(
                              text: libL10n.delete,
                              icon: const Icon(Icons.close, size: 16),
                              onTap: () => onRemove(item.id),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerLowest,
                            borderRadius: BorderRadius.circular(9),
                            border: Border.all(color: hairline),
                          ),
                          child: Text(
                            item.script,
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12,
                              height: 1.45,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}

final class _SnippetBatchDock extends StatelessWidget {
  const _SnippetBatchDock({
    required this.snippets,
    required this.onRemove,
    required this.onRun,
  });

  final List<Snippet> snippets;
  final void Function(String id) onRemove;
  final VoidCallback onRun;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      elevation: 6,
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(15),
        side: BorderSide(color: scheme.primary.withValues(alpha: 0.4)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            Expanded(
              child: snippets.isEmpty
                  ? Text(libL10n.empty, style: UIs.text12Grey)
                  : EdgeFadeRow(
                      child: Row(
                        spacing: 6,
                        children: [
                          for (var i = 0; i < snippets.length; i++)
                            InputChip(
                              visualDensity: VisualDensity.compact,
                              avatar: CircleAvatar(
                                backgroundColor: scheme.primary,
                                child: Text(
                                  '${i + 1}',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onPrimary,
                                  ),
                                ),
                              ),
                              label: Text(
                                snippets[i].name,
                                style: const TextStyle(fontSize: 12),
                              ),
                              onDeleted: () => onRemove(snippets[i].id),
                            ),
                        ],
                      ),
                    ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: snippets.isEmpty ? null : onRun,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
              ),
              child: Text(l10n.snippetBatchRunServers(snippets.length)),
            ),
          ],
        ),
      ),
    );
  }
}
