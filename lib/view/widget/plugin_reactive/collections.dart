import 'dart:async';
import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/reactive_ui_store.dart';
import 'package:server_box/view/widget/chart/mini_charts.dart'
    show MiniProgressBar;
import 'package:server_box/view/widget/plugin_reactive/primitives.dart';
import 'package:server_box/view/widget/plugin_reactive/scopes.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

/// Virtualized, sortable, responsive DataTable backed by Riverpod derived rows.
///
/// Uses fixed [itemExtent] inside a bounded [ListView.builder] with collision-safe
/// `ValueKey` row identities so 1,000+ rows scroll smoothly and duplicate
/// `itemKey` values from untrusted plugins can never throw `Duplicate keys`.
final class BoundDataTable extends ConsumerWidget {
  static const _narrowBreakpoint = 600.0;
  static const _maxViewportHeight = 460.0;

  final String sessionId;
  final PluginUiDataTable node;
  final PluginActionDispatcher dispatch;
  final bool asSliver;
  final double bottomSpacing;

  const BoundDataTable({
    super.key,
    required this.sessionId,
    required this.node,
    required this.dispatch,
    this.asSliver = false,
    this.bottomSpacing = 0,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final itemsRaw = ref
        .watch(pluginValueProvider((sessionId, node.itemsKey)))
        .value;
    final rows = itemsRaw is List<Object?> ? itemsRaw : const <Object?>[];
    final sortKey = node.sortKeyBind != null
        ? ref
              .watch(pluginKeyProvider((sessionId, node.sortKeyBind!)))
              .value
              ?.toString()
        : null;
    final sortDescRaw = node.sortDescBind != null
        ? ref.watch(pluginKeyProvider((sessionId, node.sortDescBind!))).value
        : null;
    final sortDesc = sortDescRaw is bool ? sortDescRaw : false;

    final rowHeight = node.dense ? 40.0 : 48.0;

    // Precompute collision-safe keys in O(N) so unique rows preserve exact
    // identity across refreshes while duplicate itemKeys never crash Flutter.
    final seenCounts = <Object?, int>{};
    final rowKeys = List<Object>.generate(rows.length, (i) {
      final raw = rows[i];
      final base = raw is Map<String, Object?> ? raw[node.itemKey] : null;
      final candidate = base ?? '__idx_$i';
      final count = seenCounts[candidate] ?? 0;
      seenCounts[candidate] = count + 1;
      return count == 0 ? candidate : (candidate, count);
    }, growable: false);

    List<PluginUiDataColumn> resolveCols(double maxWidth) {
      final narrow = maxWidth < _narrowBreakpoint;
      var cols = narrow
          ? [
              for (final c in node.columns)
                if (!c.hideOnNarrow) c,
            ]
          : node.columns;
      if (cols.isEmpty && node.columns.isNotEmpty) {
        cols = [node.columns.first];
      }
      return cols;
    }

    Widget buildHeader(
      BuildContext ctx,
      List<PluginUiDataColumn> cols,
      Color hairline,
    ) => Material(
      type: MaterialType.transparency,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 15),
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(width: 0.7, color: hairline)),
        ),
        child: Row(
          spacing: 8,
          children: [
            for (final col in cols)
              Expanded(
                flex: col.flex,
                child: _buildHeaderCell(
                  ctx,
                  ref,
                  col,
                  active: sortKey == col.key,
                  desc: sortDesc,
                ),
              ),
          ],
        ),
      ),
    );

    Widget buildRow(
      BuildContext ctx,
      int index,
      List<PluginUiDataColumn> cols,
      ColorScheme scheme,
      Color hairline, {
      BorderRadius? borderRadius,
    }) {
      final raw = rows[index];
      final map = raw is Map<String, Object?>
          ? raw
          : <String, Object?>{'value': raw};
      return Material(
        key: ValueKey(rowKeys[index]),
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: borderRadius,
          onTap: node.rowAction == null
              ? null
              : () => unawaited(dispatch(node.rowAction!, row: map)),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 15),
            decoration: BoxDecoration(
              border: index == rows.length - 1
                  ? null
                  : Border(bottom: BorderSide(width: 0.6, color: hairline)),
            ),
            child: Row(
              spacing: 8,
              children: [
                for (final col in cols)
                  Expanded(
                    flex: col.flex,
                    child: _buildDataCell(ctx, col, map[col.key], scheme),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    if (asSliver) {
      return sliverWithBottomGap(
        SliverLayoutBuilder(
          builder: (ctx, constraints) {
            final cols = resolveCols(constraints.crossAxisExtent);
            final hairline = Hairline.color(ctx);
            final innerR = kSurfaceCardRadius.bottomLeft;
            return SliverCard(
              sliver: SliverMainAxisGroup(
                slivers: [
                  SliverToBoxAdapter(child: buildHeader(ctx, cols, hairline)),
                  if (rows.isEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Center(
                          child: Text(
                            node.emptyText ?? libL10n.empty,
                            style: UIs.text13Grey,
                          ),
                        ),
                      ),
                    )
                  else
                    SliverFixedExtentList.builder(
                      itemCount: rows.length,
                      itemExtent: rowHeight,
                      itemBuilder: (itemCtx, index) => buildRow(
                        itemCtx,
                        index,
                        cols,
                        Theme.of(itemCtx).colorScheme,
                        Hairline.color(itemCtx),
                        borderRadius: index == rows.length - 1
                            ? BorderRadius.vertical(bottom: innerR)
                            : null,
                      ),
                    ),
                ],
              ),
            );
          },
        ),
        bottomSpacing,
      );
    }

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final cols = resolveCols(constraints.maxWidth);
        final listHeight = rows.isEmpty
            ? 0.0
            : math.min(rows.length * rowHeight, _maxViewportHeight);
        final hairline = Hairline.color(ctx);
        return CardX(
          radius: kSurfaceCardRadius,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              buildHeader(ctx, cols, hairline),
              if (rows.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    node.emptyText ?? libL10n.empty,
                    style: UIs.text13Grey,
                  ),
                )
              else
                SizedBox(
                  height: listHeight,
                  child: ListView.builder(
                    primary: false,
                    padding: EdgeInsets.zero,
                    itemCount: rows.length,
                    itemExtent: rowHeight,
                    itemBuilder: (itemCtx, index) => buildRow(
                      itemCtx,
                      index,
                      cols,
                      Theme.of(itemCtx).colorScheme,
                      Hairline.color(itemCtx),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildHeaderCell(
    BuildContext context,
    WidgetRef ref,
    PluginUiDataColumn col, {
    required bool active,
    required bool desc,
  }) {
    final canSort = col.sortable && node.sortKeyBind != null;
    final label = Row(
      mainAxisAlignment: col.numeric
          ? MainAxisAlignment.end
          : MainAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      spacing: 2,
      children: [
        Flexible(
          child: Text(
            col.label.toUpperCase(),
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.5,
              color: active
                  ? Theme.of(context).colorScheme.primary
                  : Theme.of(context).colorScheme.outline,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (active)
          Icon(
            desc ? Icons.arrow_downward : Icons.arrow_upward,
            size: 13,
            color: Theme.of(context).colorScheme.primary,
          ),
      ],
    );
    final padded = Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: label,
    );
    if (!canSort) return padded;
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () {
        final notifier = ref.read(pluginStoreProvider(sessionId).notifier);
        if (active && node.sortDescBind != null) {
          notifier.toggleLocal(node.sortDescBind!);
        } else if (node.sortDescBind != null) {
          notifier.applyPatch({
            node.sortKeyBind!: col.key,
            node.sortDescBind!: col.numeric,
          });
        } else {
          notifier.setLocal(node.sortKeyBind!, col.key);
        }
      },
      child: padded,
    );
  }

  Widget _buildDataCell(
    BuildContext context,
    PluginUiDataColumn col,
    Object? value,
    ColorScheme scheme,
  ) {
    if (col.progress) {
      final ratio = safeRatio(value) ?? 0.0;
      return Row(
        spacing: 6,
        children: [
          Expanded(child: MiniProgressBar(value: ratio, height: 6)),
          Text(
            '${(ratio * 100).round()}%',
            style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
          ),
        ],
      );
    }
    final text = value?.toString() ?? '';
    if (col.badge && text.isNotEmpty) {
      return Align(
        alignment: col.numeric ? Alignment.centerRight : Alignment.centerLeft,
        child: StatusChip(
          text: text,
          color: resolvePluginUiAccent(context, inferBadgeTone(text)),
          monospace: col.monospace || col.numeric,
          compact: true,
        ),
      );
    }
    return Text(
      text,
      textAlign: col.numeric ? TextAlign.end : TextAlign.start,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12.5,
        fontFamily: col.monospace ? 'monospace' : null,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}

final class BoundItemList extends ConsumerWidget {
  final String sessionId;
  final PluginUiItemList node;
  final ValueListenable<bool> userBusy;
  final PluginActionDispatcher dispatch;
  final bool asSliver;
  final double bottomSpacing;
  final bool isTrailing;

  const BoundItemList({
    super.key,
    required this.sessionId,
    required this.node,
    required this.userBusy,
    required this.dispatch,
    this.asSliver = false,
    this.bottomSpacing = 0,
    this.isTrailing = false,
  });

  static final _normalizedRowsCache =
      Expando<
        Map<String, (List<Map<String, Object?>>, List<Object>)>
      >('pluginItemListNormalized');

  static (List<Map<String, Object?>>, List<Object>) _resolveRowsAndKeys(
    Object? raw,
    String itemKey,
  ) {
    if (raw is! List<Object?>) {
      return const (<Map<String, Object?>>[], <Object>[]);
    }
    final perKey = _normalizedRowsCache[raw] ??= {};
    return perKey.putIfAbsent(itemKey, () {
      final rows = <Map<String, Object?>>[];
      for (final item in raw) {
        if (item is Map<String, Object?>) rows.add(item);
      }
      if (rows.isEmpty) {
        return const (<Map<String, Object?>>[], <Object>[]);
      }
      return (rows, _uniqueRowKeys(rows, itemKey));
    });
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final raw = ref.watch(pluginValueProvider((sessionId, node.itemsKey))).value;
    final (rows, rowKeys) = _resolveRowsAndKeys(raw, node.itemKey);
    if (rows.isEmpty) {
      if (node.emptyText == null || node.emptyText!.isEmpty) {
        return asSliver
            ? const SliverToBoxAdapter(child: SizedBox.shrink())
            : const SizedBox.shrink();
      }
      final padBottom =
          asSliver && isTrailing && bottomSpacing.isFinite && bottomSpacing > 0
          ? 32.0 + bottomSpacing
          : 32.0;
      final emptyMark = Padding(
        padding: EdgeInsets.fromLTRB(16, 32, 16, padBottom),
        child: EmptyMark(
          icon: resolvePluginUiIcon(node.emptyIcon ?? 'alarm_off'),
          label: node.emptyText!,
        ),
      );
      if (!asSliver) return emptyMark;
      if (isTrailing) {
        return SliverFillRemaining(hasScrollBody: false, child: emptyMark);
      }
      return sliverWithBottomGap(
        SliverToBoxAdapter(child: emptyMark),
        bottomSpacing,
      );
    }

    final hairline = Hairline.color(context);
    final bottomDivider = BoxDecoration(
      border: Border(
        bottom: BorderSide(color: hairline, width: Hairline.thickness),
      ),
    );

    if (asSliver) {
      final innerR = kSurfaceCardRadius.topLeft;
      return sliverWithBottomGap(
        SliverLayoutBuilder(
          builder: (_, cons) {
            final rowMaxW = cons.crossAxisExtent.isFinite
                ? cons.crossAxisExtent
                : 360.0;
            final wide = rowMaxW >= 680;
            return SliverCard(
              sliver: SliverList.builder(
                itemCount: rows.length,
                itemBuilder: (itemCtx, i) {
                  final BorderRadius? radius;
                  if (rows.length == 1) {
                    radius = kSurfaceCardRadius;
                  } else if (i == 0) {
                    radius = BorderRadius.vertical(top: innerR);
                  } else if (i == rows.length - 1) {
                    radius = BorderRadius.vertical(bottom: innerR);
                  } else {
                    radius = null;
                  }
                  return _buildRowTile(
                    itemCtx,
                    rows[i],
                    rowKey: rowKeys[i],
                    wide: wide,
                    rowMaxWidth: rowMaxW,
                    borderRadius: radius,
                    bottomDecoration: i < rows.length - 1 ? bottomDivider : null,
                  );
                },
              ),
            );
          },
        ),
        bottomSpacing,
      );
    }

    return LayoutBuilder(
      builder: (_, cons) {
        final rowMaxW = cons.maxWidth.isFinite ? cons.maxWidth : 360.0;
        final wide = rowMaxW >= 680;
        return CardX(
          radius: kSurfaceCardRadius,
          child: rows.length > 50
              // Bounded fallback only when embedded inside a non-sliver container.
              ? ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 560),
                  child: ListView.builder(
                    primary: false,
                    padding: EdgeInsets.zero,
                    itemCount: rows.length,
                    itemBuilder: (itemCtx, i) => _buildRowTile(
                      itemCtx,
                      rows[i],
                      rowKey: rowKeys[i],
                      wide: wide,
                      rowMaxWidth: rowMaxW,
                      bottomDecoration: i < rows.length - 1
                          ? bottomDivider
                          : null,
                    ),
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < rows.length; i++)
                      _buildRowTile(
                        context,
                        rows[i],
                        rowKey: rowKeys[i],
                        wide: wide,
                        rowMaxWidth: rowMaxW,
                        bottomDecoration: i < rows.length - 1
                            ? bottomDivider
                            : null,
                      ),
                  ],
                ),
        );
      },
    );
  }

  static List<Object> _uniqueRowKeys(
    List<Map<String, Object?>> rows,
    String itemKey,
  ) {
    final counts = <String, int>{};
    final out = List<Object>.filled(rows.length, const (false, -1));
    for (var i = 0; i < rows.length; i++) {
      final rawId = rows[i][itemKey];
      if (rawId == null) {
        out[i] = (false, i);
        continue;
      }
      final base = rawId.toString();
      final n = counts[base] ?? 0;
      counts[base] = n + 1;
      out[i] = (true, base, n);
    }
    return out;
  }

  Widget _buildRowTile(
    BuildContext context,
    Map<String, Object?> row, {
    required Object rowKey,
    required bool wide,
    required double rowMaxWidth,
    BorderRadius? borderRadius,
    Decoration? bottomDecoration,
  }) {
    final content = wide
        ? _buildWideRow(context, row, rowMaxWidth: rowMaxWidth)
        : _buildNarrowRow(context, row, rowMaxWidth: rowMaxWidth);
    Widget tile = node.rowAction == null
        ? content
        : Material(
            type: MaterialType.transparency,
            child: InkWell(
              borderRadius: borderRadius,
              onTap: () {
                if (userBusy.value) return;
                unawaited(dispatch(node.rowAction!, row: row));
              },
              child: content,
            ),
          );
    if (bottomDecoration != null) {
      tile = DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: bottomDecoration,
        child: tile,
      );
    }
    return KeyedSubtree(key: ValueKey<Object>(rowKey), child: tile);
  }

  bool _isEnabled(Map<String, Object?> row) {
    if (node.enabledField == null) return true;
    final v = row[node.enabledField!];
    return v is bool ? v : isTruthyValue(v);
  }

  String _str(Map<String, Object?> row, String? field) {
    if (field == null) return '';
    return row[field]?.toString() ?? '';
  }

  Widget _buildWideRow(
    BuildContext context,
    Map<String, Object?> row, {
    required double rowMaxWidth,
  }) {
    final enabled = _isEnabled(row);
    final title = _str(row, node.titleField);
    final subtitle = _str(row, node.subtitleField);
    final badge = _str(row, node.badgeField);
    final tag = _str(row, node.tagField);
    final meta = _str(row, node.metaField);
    final showBadge = badge.isNotEmpty && badge != title;
    final hasSwitch = node.enabledField != null && node.toggleAction != null;
    final showChevron =
        node.rowAction != null && !hasSwitch && node.menuActions.isEmpty;
    final chipMax = math.max(64.0, math.min(150.0, rowMaxWidth * 0.18));
    final metaMax = math.max(72.0, math.min(160.0, rowMaxWidth * 0.22));
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;

    return Padding(
      padding: const EdgeInsets.fromLTRB(15, 9, 12, 9),
      child: Row(
        children: [
          if (hasSwitch) ...[
            _buildSwitch(row, enabled: enabled),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w500,
                          color: enabled ? null : UIs.textGrey.color,
                        ),
                      ),
                    ),
                    if (showBadge) ...[
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: chipMax),
                        child: _buildExprChip(context, badge, enabled),
                      ),
                    ],
                    if (tag.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: chipMax),
                        child: _buildTag(context, tag),
                      ),
                    ],
                  ],
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2.5),
                  _buildSubtitle(context, subtitle, enabled),
                ],
              ],
            ),
          ),
          if (meta.isNotEmpty) ...[
            const SizedBox(width: 10),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: metaMax),
              child: Text(
                meta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: TextStyle(
                  fontSize: 11.5,
                  color: muted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
          if (node.menuActions.isNotEmpty) ...[
            const SizedBox(width: 6),
            _buildMenu(row),
          ] else if (showChevron) ...[
            const SizedBox(width: 4),
            Icon(
              Icons.chevron_right_rounded,
              size: 16,
              color: muted.withValues(alpha: 0.7),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildNarrowRow(
    BuildContext context,
    Map<String, Object?> row, {
    required double rowMaxWidth,
  }) {
    final enabled = _isEnabled(row);
    final title = _str(row, node.titleField);
    final subtitle = _str(row, node.subtitleField);
    final badge = _str(row, node.badgeField);
    final tag = _str(row, node.tagField);
    final meta = _str(row, node.metaField);
    final showBadge = badge.isNotEmpty && badge != title;
    final hasSwitch = node.enabledField != null && node.toggleAction != null;
    final hasChips = showBadge || tag.isNotEmpty;
    final hasFooter = hasChips || meta.isNotEmpty;
    final hasMenu = node.menuActions.isNotEmpty;
    final showChevron = node.rowAction != null && !hasSwitch && !hasMenu;
    // `_buildMenu` adds 10px touch padding around its 17px icon, so outer end
    // inset is 5px + 10px = 15px visual inset; lower rows add the same 10px
    // trailing inset to stay aligned with the icon above and the 15px left edge.
    final trailingInset = hasMenu ? 10.0 : 0.0;
    final innerW = math.max(0.0, rowMaxWidth - 30.0);
    final metaMax = math.max(0.0, math.min(185.0, innerW * 0.50));
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;

    return Padding(
      padding: EdgeInsetsDirectional.fromSTEB(
        15,
        hasSwitch || hasMenu ? 6 : 12,
        hasMenu ? 5 : 15,
        12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: enabled ? null : UIs.textGrey.color,
                  ),
                ),
              ),
              if (hasSwitch) ...[
                const SizedBox(width: 8),
                _buildSwitch(row, enabled: enabled),
              ],
              if (hasMenu) ...[
                const SizedBox(width: 2),
                _buildMenu(row),
              ] else if (showChevron) ...[
                const SizedBox(width: 4),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: muted.withValues(alpha: 0.7),
                ),
              ],
            ],
          ),
          if (subtitle.isNotEmpty) ...[
            const SizedBox(height: 2),
            Padding(
              padding: EdgeInsetsDirectional.only(end: trailingInset),
              child: _buildSubtitle(context, subtitle, enabled),
            ),
          ],
          if (hasFooter) ...[
            const SizedBox(height: 6),
            Padding(
              padding: EdgeInsetsDirectional.only(end: trailingInset),
              child: !hasChips
                  ? Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: Text(
                        meta,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: muted,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    )
                  : Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (showBadge)
                                _buildExprChip(context, badge, enabled),
                              if (tag.isNotEmpty) _buildTag(context, tag),
                            ],
                          ),
                        ),
                        if (meta.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: metaMax),
                            child: Text(
                              meta,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.end,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: muted,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSwitch(Map<String, Object?> row, {required bool enabled}) {
    return userBusy.listenVal(
      (busy) => SwitchX(
        value: enabled,
        onChanged: busy
            ? null
            : (next) {
                final act = node.toggleAction;
                if (act == null) return;
                unawaited(dispatch(act, row: {...row, '__value': next}));
              },
      ),
    );
  }

  Widget _buildMenu(Map<String, Object?> row) {
    return Semantics(
      button: true,
      label: libL10n.more,
      child: userBusy.listenVal(
        (busy) => ContextMenuButton(
          enabled: !busy,
          actions: () => [
            for (final item in node.menuActions)
              ContextMenuAction(
                text: item.label,
                icon: item.icon != null ? resolvePluginUiIcon(item.icon!) : null,
                destructive: item.destructive,
                onTap: () => unawaited(dispatch(item.action, row: row)),
              ),
          ],
          child: const Padding(
            padding: EdgeInsets.all(10),
            child: Icon(Icons.more_horiz, size: 17),
          ),
        ),
      ),
    );
  }

  Widget _buildSubtitle(BuildContext context, String text, bool enabled) {
    final scheme = Theme.of(context).colorScheme;
    final color = enabled
        ? scheme.onSurfaceVariant.withValues(alpha: 0.85)
        : UIs.textGrey.color;
    return Row(
      children: [
        if (node.subtitlePrefix case final prefix? when prefix.isNotEmpty) ...[
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 40),
            child: Text(
              prefix,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: node.subtitleMonospace ? 'monospace' : null,
                fontSize: 11.5,
                color: UIs.textGrey.color,
              ),
            ),
          ),
          const SizedBox(width: 6),
        ],
        Expanded(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: node.subtitleMonospace ? 'monospace' : null,
              fontSize: 11.5,
              color: color,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildExprChip(BuildContext context, String text, bool enabled) {
    return StatusChip(
      text: text,
      color: enabled
          ? resolvePluginUiAccent(context, inferBadgeTone(text))
          : null,
      monospace: true,
      compact: true,
    );
  }

  Widget _buildTag(BuildContext context, String text) {
    return Container(
      decoration: BoxDecoration(
        border: Border.all(
          color: Theme.of(
            context,
          ).colorScheme.outlineVariant.withValues(alpha: 0.35),
          width: 0.7,
        ),
        borderRadius: BorderRadius.circular(6),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: UIs.text11Grey.copyWith(
          fontSize: 10.5,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}
