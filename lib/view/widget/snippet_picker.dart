import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:icons_plus/icons_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/tag_entry.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart'
    show kTabularFigures;
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/data/provider/tag_registry.dart';
import 'package:server_box/view/widget/search_pill.dart';
import 'package:server_box/view/widget/status/server_side_tile.dart';
import 'package:server_box/view/widget/tag_manager_sheet.dart';

/// Opens the global snippet picker sheet — the snippet counterpart of
/// `pickServer` in `server_picker.dart`.
///
/// Features instant search across name, command, and note, tag filtering with
/// counts (including ungrouped), keyboard Enter-to-run / Esc-to-clear, and
/// one-tap selection with no extra confirmation button.
///
/// Set [allowServerMacros] to `false` when targeting a local shell that has no
/// server context (`${host}`, `${user}`, etc.).
Future<Snippet?> pickSnippet(
  BuildContext context, {
  String? title,
  bool allowServerMacros = true,
  String? initialTag,
  bool Function(Snippet snippet)? where,
}) {
  return showResizableSheet<Snippet>(
    context,
    restLimit: 0.72,
    builder: (_) => _SnippetPickerSheet(
      title: title,
      allowServerMacros: allowServerMacros,
      initialTag: initialTag,
      where: where,
    ),
  );
}

/// Filters [eligible] snippets by [activeTag] and case-insensitive [query]
/// across name, script, and note.
List<Snippet> filterSnippets(
  Iterable<Snippet> eligible, {
  required String activeTag,
  required String query,
}) {
  final needle = query.trim().toLowerCase();
  return [
    for (final s in eligible)
      if (matchesTagFilter(activeTag, s.tags) &&
          (needle.isEmpty ||
              s.name.toLowerCase().contains(needle) ||
              s.script.toLowerCase().contains(needle) ||
              (s.note?.toLowerCase().contains(needle) ?? false)))
        s,
  ];
}

/// Reusable search + tag-strip + snippet list body shared by [pickSnippet] and
/// embedded flows such as `showSnippetFlowSheet`.
class SnippetPickerList extends StatelessWidget {
  const SnippetPickerList({
    super.key,
    required this.snippets,
    required this.tags,
    required this.activeTag,
    required this.onTagChanged,
    required this.searchController,
    required this.query,
    required this.onQueryChanged,
    required this.onSelect,
    this.onSubmit,
    this.searchFocusNode,
    this.tagCounts = const {},
    this.totalCount,
    this.ungroupedCount = 0,
    this.horizontalPadding = 16,
    this.compact = false,
    this.scrollable = true,
  });

  final List<Snippet> snippets;
  final List<String> tags;
  final String activeTag;
  final ValueChanged<String> onTagChanged;
  final TextEditingController searchController;
  final FocusNode? searchFocusNode;
  final String query;
  final ValueChanged<String> onQueryChanged;
  final ValueChanged<Snippet> onSelect;

  /// Called with the submitted search text when the user presses Enter inside
  /// the search field. Callers should recompute matches synchronously from the
  /// submitted text rather than relying on the previous build's [snippets].
  final ValueChanged<String>? onSubmit;
  final Map<String, int> tagCounts;
  final int? totalCount;
  final int ungroupedCount;
  final double horizontalPadding;
  final bool compact;
  final bool scrollable;

  void _clearSearch() {
    searchController.clear();
    onQueryChanged('');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hairline = Hairline.color(context);
    final needle = query.trim().toLowerCase();
    final showTagStrip = tags.isNotEmpty || ungroupedCount > 0;
    final showInlineTag = isAllTagFilter(activeTag);

    final searchBar = Padding(
      padding: EdgeInsets.fromLTRB(
        horizontalPadding,
        compact ? 0 : 2,
        horizontalPadding,
        showTagStrip ? 8 : 10,
      ),
      child: CallbackShortcuts(
        bindings: {
          if (searchController.text.isNotEmpty)
            const SingleActivator(LogicalKeyboardKey.escape): _clearSearch,
        },
        child: SearchPill(
          controller: searchController,
          focusNode: searchFocusNode,
          hint: l10n.snippetSearchHint,
          compact: compact,
          enableSuggestions: false,
          onChanged: onQueryChanged,
          onSubmitted:
              onSubmit ??
              (snippets.isEmpty ? null : (_) => onSelect(snippets.first)),
          onClear: _clearSearch,
        ),
      ),
    );

    final tagStrip = showTagStrip
        ? Padding(
            key: const ValueKey('snippet-picker-tag-strip'),
            padding: const EdgeInsets.only(bottom: 10),
            child: SizedBox(
              width: double.infinity,
              child: EdgeFadeRow(
                padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
                child: Row(
                  spacing: 6,
                  children: [
                    TagOptionChip(
                      key: const ValueKey('snippet-picker-tag-all'),
                      label: libL10n.all,
                      leadingIcon: MingCute.hashtag_line,
                      showHashPrefix: false,
                      compact: compact,
                      selected: isAllTagFilter(activeTag),
                      count: totalCount,
                      showZeroCount: totalCount != null,
                      onTap: () => onTagChanged(TagSwitcher.kDefaultTag),
                    ),
                    for (final tag in tags)
                      TagOptionChip(
                        key: ValueKey('snippet-picker-tag-$tag'),
                        label: tag,
                        compact: compact,
                        selected: tag == activeTag,
                        count: tagCounts[tag],
                        onTap: () => onTagChanged(tag),
                      ),
                    if (ungroupedCount > 0)
                      TagOptionChip(
                        key: const ValueKey('snippet-picker-tag-ungrouped'),
                        label: l10n.ungrouped,
                        leadingIcon: Icons.label_off_outlined,
                        showHashPrefix: false,
                        compact: compact,
                        selected: isUngroupedTagFilter(activeTag),
                        count: ungroupedCount,
                        onTap: () => onTagChanged(kUngroupedTag),
                      ),
                  ],
                ),
              ),
            ),
          )
        : null;

    final Widget listBody;
    if (snippets.isEmpty) {
      listBody = Padding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          compact ? 4 : 20,
          horizontalPadding,
          compact ? 8 : 28,
        ),
        child: EmptyPane(
          icon: needle.isEmpty ? Icons.code : Icons.search_off,
          label: libL10n.empty,
        ),
      );
    } else {
      final cardList = DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: CardX.borderRadius,
          border: Border.all(color: hairline, width: Hairline.thickness),
        ),
        child: ClipRRect(
          borderRadius: CardX.borderRadius,
          child: ListView.separated(
            shrinkWrap: true,
            physics: scrollable
                ? null
                : const NeverScrollableScrollPhysics(),
            padding: EdgeInsets.zero,
            itemCount: snippets.length,
            separatorBuilder: (_, _) => Divider(
              height: Hairline.thickness,
              thickness: Hairline.thickness,
              color: hairline,
            ),
            itemBuilder: (context, index) => _SnippetPickerRow(
              snippet: snippets[index],
              showTag: showInlineTag,
              onTap: () => onSelect(snippets[index]),
            ),
          ),
        ),
      );
      listBody = Padding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          compact ? 0 : 10,
          horizontalPadding,
          compact ? 0 : 16,
        ),
        child: cardList,
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        searchBar,
        ?tagStrip,
        if (!compact)
          Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: hairline,
          ),
        if (scrollable) Flexible(child: listBody) else listBody,
      ],
    );
  }
}

final class _SnippetPickerRow extends StatelessWidget {
  const _SnippetPickerRow({
    required this.snippet,
    required this.showTag,
    required this.onTap,
  });

  final Snippet snippet;
  final bool showTag;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasVars = snippet.needsServer;
    final firstTag = showTag ? snippet.tags?.firstOrNull : null;
    final singleLineScript = snippet.script
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ');

    return InkWell(
      key: ValueKey('snippet-picker-row-${snippet.id}'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
        child: Row(
          children: [
            SideRowMark(
              size: 28,
              selected: hasVars,
              child: Icon(
                Icons.code,
                size: 15,
                color: hasVars ? scheme.primary : scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          snippet.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            height: 1.2,
                          ),
                        ),
                      ),
                      if (hasVars) ...[
                        const SizedBox(width: 6),
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: scheme.primary.withValues(
                              alpha: context.isDark ? 0.18 : 0.12,
                            ),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1.5,
                            ),
                            child: Text(
                              r'${…}',
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                color: scheme.primary,
                              ),
                            ),
                          ),
                        ),
                      ],
                      if (firstTag != null) ...[
                        const SizedBox(width: 5),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 108),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1.5,
                              ),
                              child: Text(
                                firstTag,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 10,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (singleLineScript.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      singleLineScript,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                        height: 1.25,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }
}

final class _SnippetPickerSheet extends ConsumerStatefulWidget {
  const _SnippetPickerSheet({
    this.title,
    required this.allowServerMacros,
    this.initialTag,
    this.where,
  });

  final String? title;
  final bool allowServerMacros;
  final String? initialTag;
  final bool Function(Snippet snippet)? where;

  @override
  ConsumerState<_SnippetPickerSheet> createState() =>
      _SnippetPickerSheetState();
}

final class _SnippetPickerSheetState extends ConsumerState<_SnippetPickerSheet> {
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  late String _tag = widget.initialTag ?? TagSwitcher.kDefaultTag;
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  List<Snippet> _eligibleOf(List<Snippet> allRaw) => [
    for (final s in allRaw)
      if ((widget.allowServerMacros || !s.needsServer) &&
          (widget.where?.call(s) ?? true))
        s,
  ];

  void _handleSubmit(String submittedText) {
    final allRaw = ref.read(snippetProvider).snippets;
    final registry = ref.read(tagRegistryProvider(TagScope.snippet));
    final eligible = _eligibleOf(allRaw);
    final summary = TagFilterSummary.of(
      eligible.map((s) => s.tags),
      registry: registry,
    );
    final activeTag = summary.resolveVisibleTag(_tag);
    final matches = filterSnippets(
      eligible,
      activeTag: activeTag,
      query: submittedText,
    );
    if (matches.isEmpty) return;
    context.popSheet<Snippet>(matches.first);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final allRaw = ref.watch(snippetProvider.select((s) => s.snippets));
    final registry = ref.watch(tagRegistryProvider(TagScope.snippet));

    final eligible = _eligibleOf(allRaw);

    final summary = TagFilterSummary.of(
      eligible.map((s) => s.tags),
      registry: registry,
    );
    final activeTag = summary.resolveVisibleTag(_tag);
    if (activeTag != _tag) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _tag != activeTag) setState(() => _tag = activeTag);
      });
    }

    final tagCounts = <String, int>{};
    var ungroupedCount = 0;
    for (final s in eligible) {
      final t = s.tags;
      if (t == null || t.isEmpty) {
        ungroupedCount++;
      } else {
        for (final tag in t) {
          tagCounts[tag] = (tagCounts[tag] ?? 0) + 1;
        }
      }
    }

    final filtered = filterSnippets(
      eligible,
      activeTag: activeTag,
      query: _query,
    );

    return Column(
      key: const ValueKey('snippet-picker-sheet'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(17, 2, 8, 8),
          child: Row(
            children: [
              Text(
                widget.title ?? libL10n.snippet,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (eligible.isNotEmpty) ...[
                const SizedBox(width: 7),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 1.5,
                    ),
                    child: Text(
                      '${filtered.length}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        fontFeatures: kTabularFigures,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ],
              const Spacer(),
              Btn.icon(
                icon: const Icon(Icons.close_rounded, size: 19),
                text: libL10n.close,
                onTap: () => context.popSheet<Snippet>(null),
              ),
            ],
          ),
        ),
        Flexible(
          child: SnippetPickerList(
            snippets: filtered,
            tags: summary.visibleTags,
            tagCounts: tagCounts,
            totalCount: eligible.length,
            ungroupedCount: summary.showUngrouped ? ungroupedCount : 0,
            activeTag: activeTag,
            onTagChanged: (t) => setState(() => _tag = t),
            searchController: _searchCtrl,
            searchFocusNode: _searchFocus,
            query: _query,
            onQueryChanged: (v) => setState(() => _query = v),
            onSelect: (s) => context.popSheet<Snippet>(s),
            onSubmit: _handleSubmit,
          ),
        ),
      ],
    );
  }
}
