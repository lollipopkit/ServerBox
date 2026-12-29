import 'dart:async';
import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/plugin_store.dart';
import 'package:server_box/view/widget/plugin_image.dart';
import 'package:server_box/view/widget/plugin_reactive/collections.dart';
import 'package:server_box/view/widget/plugin_reactive/controls.dart';
import 'package:server_box/view/widget/plugin_reactive/display.dart';
import 'package:server_box/view/widget/plugin_reactive/scopes.dart';
import 'package:server_box/view/widget/plugin_ui.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

/// Sliver-aware dispatcher for top-level scrollable plugin pages.
///
/// Turns `Column`, `Cond`, `ItemList`, and `DataTable` into native slivers so
/// long lists (hundreds of services or processes) virtualize smoothly inside
/// the page's single [CustomScrollView] with no fixed-height nested scroll box.
final class ReactiveSliverNode extends StatelessWidget {
  final String sessionId;
  final PluginUiNode node;
  final ValueListenable<bool> userBusy;
  final PluginActionDispatcher dispatch;
  final double bottomSpacing;
  final bool isTrailing;

  const ReactiveSliverNode({
    super.key,
    required this.sessionId,
    required this.node,
    required this.userBusy,
    required this.dispatch,
    this.bottomSpacing = 0,
    this.isTrailing = true,
  });

  @override
  Widget build(BuildContext context) => switch (node) {
    PluginUiColumn(:final spacing, :final children) => children.isEmpty
        ? const SliverToBoxAdapter(child: SizedBox.shrink())
        : BoundSliverSequence(
            sessionId: sessionId,
            nodes: children,
            gap: clampReactiveSpacing(spacing, fallback: 10),
            userBusy: userBusy,
            dispatch: dispatch,
            bottomSpacing: bottomSpacing,
            isTrailing: isTrailing,
          ),
    PluginUiCond() => BoundSliverSequence(
      sessionId: sessionId,
      nodes: [node],
      gap: 10,
      userBusy: userBusy,
      dispatch: dispatch,
      bottomSpacing: bottomSpacing,
      isTrailing: isTrailing,
    ),
    PluginUiItemList() => BoundItemList(
      sessionId: sessionId,
      node: node as PluginUiItemList,
      userBusy: userBusy,
      dispatch: dispatch,
      asSliver: true,
      bottomSpacing: bottomSpacing,
      isTrailing: isTrailing,
    ),
    PluginUiDataTable() => BoundDataTable(
      sessionId: sessionId,
      node: node as PluginUiDataTable,
      dispatch: dispatch,
      asSliver: true,
      bottomSpacing: bottomSpacing,
    ),
    PluginUiEmpty() => BoundEmpty(
      sessionId: sessionId,
      node: node as PluginUiEmpty,
      userBusy: userBusy,
      dispatch: dispatch,
      asSliver: true,
      fillRemaining: isTrailing,
      bottomSpacing: bottomSpacing,
    ),
    PluginUiHidden() => const SliverToBoxAdapter(child: SizedBox.shrink()),
    _ => sliverWithBottomGap(
      SliverToBoxAdapter(
        child: ReactiveNode(
          sessionId: sessionId,
          node: node,
          userBusy: userBusy,
          dispatch: dispatch,
        ),
      ),
      bottomSpacing,
    ),
  };
}

/// Dynamically flattens `Cond`/`Hidden`/empty-`ItemList` siblings so `isTrailing`
/// accurately tracks the last *visible* sliver at runtime (allowing centered
/// `SliverFillRemaining` empty placeholders inside multi-tab/multi-cond pages).
final class BoundSliverSequence extends ConsumerWidget {
  final String sessionId;
  final List<PluginUiNode> nodes;
  final double gap;
  final ValueListenable<bool> userBusy;
  final PluginActionDispatcher dispatch;
  final double bottomSpacing;
  final bool isTrailing;

  const BoundSliverSequence({
    super.key,
    required this.sessionId,
    required this.nodes,
    required this.gap,
    required this.userBusy,
    required this.dispatch,
    required this.bottomSpacing,
    required this.isTrailing,
  });

  static bool _hasRowMaps(Object? raw) {
    if (raw is! List<Object?>) return false;
    for (final e in raw) {
      if (e is Map<String, Object?>) return true;
    }
    return false;
  }

  List<PluginUiNode> _flattenVisible(WidgetRef ref, List<PluginUiNode> input) {
    final out = <PluginUiNode>[];
    for (final n in input) {
      if (n is PluginUiHidden) continue;
      if (n is PluginUiCond) {
        final matches = ref.watch(
          pluginValueProvider(
            (sessionId, n.key),
          ).select((slot) => matchesPluginCond(n, slot.value)),
        );
        final branch = matches ? n.then : n.otherwise;
        if (branch.isEmpty) continue;
        out.addAll(_flattenVisible(ref, branch));
        continue;
      }
      if (n is PluginUiItemList &&
          (n.emptyText == null || n.emptyText!.isEmpty)) {
        final hasRows = ref.watch(
          pluginValueProvider(
            (sessionId, n.itemsKey),
          ).select((slot) => _hasRowMaps(slot.value)),
        );
        if (!hasRows) continue;
      }
      out.add(n);
    }
    return out;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final visible = _flattenVisible(ref, nodes);
    if (visible.isEmpty) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }
    if (visible.length == 1) {
      return ReactiveSliverNode(
        sessionId: sessionId,
        node: visible.first,
        userBusy: userBusy,
        dispatch: dispatch,
        bottomSpacing: bottomSpacing,
        isTrailing: isTrailing,
      );
    }
    return SliverMainAxisGroup(
      slivers: [
        for (var i = 0; i < visible.length; i++)
          ReactiveSliverNode(
            sessionId: sessionId,
            node: visible[i],
            userBusy: userBusy,
            dispatch: dispatch,
            bottomSpacing: i == visible.length - 1 ? bottomSpacing : gap,
            isTrailing: isTrailing && i == visible.length - 1,
          ),
      ],
    );
  }
}

/// Stateless template dispatcher. Only leaf widgets that bind to a store/derived
/// key become [ConsumerWidget]s so state updates never rebuild sibling branches.
final class ReactiveNode extends StatelessWidget {
  final String sessionId;
  final PluginUiNode node;
  final ValueListenable<bool> userBusy;
  final PluginActionDispatcher dispatch;

  const ReactiveNode({
    super.key,
    required this.sessionId,
    required this.node,
    required this.userBusy,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context) => switch (node) {
    PluginUiColumn(:final spacing, :final children) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: clampReactiveSpacing(spacing, fallback: 10),
      children: [
        for (final c in children)
          ReactiveNode(
            sessionId: sessionId,
            node: c,
            userBusy: userBusy,
            dispatch: dispatch,
          ),
      ],
    ),
    PluginUiRow(:final spacing, :final justify, :final children) =>
      justify == null && !children.any(rowShouldExpand)
          ? Wrap(
              spacing: clampReactiveSpacing(spacing, fallback: 8),
              runSpacing: clampReactiveSpacing(spacing, fallback: 8),
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final c in children)
                  ReactiveNode(
                    sessionId: sessionId,
                    node: c,
                    userBusy: userBusy,
                    dispatch: dispatch,
                  ),
              ],
            )
          : Row(
              mainAxisAlignment: switch (justify) {
                'between' => MainAxisAlignment.spaceBetween,
                'end' => MainAxisAlignment.end,
                _ => MainAxisAlignment.start,
              },
              crossAxisAlignment: CrossAxisAlignment.center,
              spacing: clampReactiveSpacing(spacing, fallback: 8),
              children: [
                for (final c in children)
                  if (rowShouldExpand(c))
                    Expanded(
                      child: ReactiveNode(
                        sessionId: sessionId,
                        node: c,
                        userBusy: userBusy,
                        dispatch: dispatch,
                      ),
                    )
                  else if (children.any(rowShouldExpand) &&
                      (c is PluginUiButton ||
                          c is PluginUiBadge ||
                          c is PluginUiSort))
                    ReactiveNode(
                      sessionId: sessionId,
                      node: c,
                      userBusy: userBusy,
                      dispatch: dispatch,
                    )
                  else
                    Flexible(
                      child: ReactiveNode(
                        sessionId: sessionId,
                        node: c,
                        userBusy: userBusy,
                        dispatch: dispatch,
                      ),
                    ),
              ],
            ),
    PluginUiGrid(:final columns, :final spacing, :final children) =>
      LayoutBuilder(
        builder: (_, constraints) {
          final gap = clampReactiveSpacing(spacing, fallback: 8);
          final maxW = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : 360.0;
          final hasFormControls = children.any(
            (c) => c is PluginUiInput || c is PluginUiSelect,
          );
          final cols = hasFormControls && maxW < 420
              ? 1
              : columns.clamp(1, 6);
          final rawW = (maxW - gap * (cols - 1)) / cols;
          final itemW = math.max(0.0, rawW - 0.5);
          return Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              for (final c in children)
                SizedBox(
                  width: itemW,
                  child: ReactiveNode(
                    sessionId: sessionId,
                    node: c,
                    userBusy: userBusy,
                    dispatch: dispatch,
                  ),
                ),
            ],
          );
        },
      ),
    PluginUiCard(:final title, :final subtitle, :final children) => CardX(
      radius: kSurfaceCardRadius,
      child: PluginCardScope(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              if (title != null && title.isNotEmpty)
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              if (subtitle != null && subtitle.isNotEmpty)
                Text(subtitle, style: UIs.text12Grey),
              for (final c in children)
                ReactiveNode(
                  sessionId: sessionId,
                  node: c,
                  userBusy: userBusy,
                  dispatch: dispatch,
                ),
            ],
          ),
        ),
      ),
    ),
    PluginUiSettingsGroup(:final title, :final children) => () {
      final hairline = Hairline.color(context);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: title != null && title.isNotEmpty ? 6 : 0,
        children: [
          if (title != null && title.isNotEmpty)
            SectionHeader(label: title),
          CardX(
            radius: kSurfaceCardRadius,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: Hairline.thickness,
                      thickness: Hairline.thickness,
                      color: hairline,
                    ),
                  ReactiveNode(
                    sessionId: sessionId,
                    node: children[i],
                    userBusy: userBusy,
                    dispatch: dispatch,
                  ),
                ],
              ],
            ),
          ),
        ],
      );
    }(),
    PluginUiListTile(
      :final title,
      :final subtitle,
      :final leadingIcon,
      :final leadingImage,
      :final trailingText,
      :final actionId,
      :final action,
    ) =>
      () {
        final scope = PluginTargetScope.scopeOf(context);
        final allowNetwork = scope?.allowNetwork ?? false;
        final httpAllow = scope?.httpAllow ?? const <String>[];
        final hasValidLeadingImage =
            leadingImage != null &&
            parsePluginUiImageSrc(
                  leadingImage,
                  allowNetwork: allowNetwork,
                  httpAllow: httpAllow,
                ) !=
                null;
        return ListTile(
          leading: hasValidLeadingImage
              ? PluginImageWidget(
                  src: leadingImage,
                  pluginId: scope?.pluginId,
                  pluginGeneration: scope?.pluginGeneration,
                  allowNetwork: allowNetwork,
                  httpAllow: httpAllow,
                  alt: title,
                  width: 28,
                  height: 28,
                  fit: BoxFit.cover,
                  radius: 6,
                  fallback: leadingIcon != null
                      ? Icon(resolvePluginUiIcon(leadingIcon))
                      : null,
                )
              : leadingIcon != null
              ? Icon(resolvePluginUiIcon(leadingIcon))
              : null,
          title: Text(title),
          subtitle: subtitle != null ? Text(subtitle) : null,
          trailing: trailingText != null
              ? Text(trailingText, style: UIs.text12Grey)
              : (action != null || actionId != null
                    ? const Icon(Icons.chevron_right)
                    : null),
          onTap: action != null
              ? () => unawaited(dispatch(action))
              : (actionId != null
                    ? () => unawaited(
                        dispatch(PluginUiActionRemote(action: actionId)),
                      )
                    : null),
        );
      }(),
    final PluginUiKvRow n => BoundKvRow(sessionId: sessionId, node: n),
    final PluginUiStat n => BoundStat(sessionId: sessionId, node: n),
    final PluginUiBadge n => BoundBadge(sessionId: sessionId, node: n),
    final PluginUiText n => BoundText(sessionId: sessionId, node: n),
    PluginUiMarkdown(:final data) => PluginSafeMarkdown(data: data),
    final PluginUiLogView n => BoundLogView(sessionId: sessionId, node: n),
    final PluginUiProgress n => BoundProgress(sessionId: sessionId, node: n),
    final PluginUiButton n => BoundButton(
      sessionId: sessionId,
      node: n,
      userBusy: userBusy,
      dispatch: dispatch,
    ),
    final PluginUiInput n => BoundInput(sessionId: sessionId, node: n),
    final PluginUiSwitch n => BoundSwitch(
      sessionId: sessionId,
      node: n,
      dispatch: dispatch,
    ),
    PluginUiTable(:final columns, :final rows) => columns.isEmpty
        ? const SizedBox.shrink()
        : CardX(
            radius: kSurfaceCardRadius,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: DataTable(
                headingRowHeight: 34,
                dataRowMinHeight: 36,
                dataRowMaxHeight: 46,
                horizontalMargin: 15,
                columnSpacing: 18,
                dividerThickness: 0.7,
                columns: [
                  for (final col in columns)
                    DataColumn(
                      label: Text(
                        col.toUpperCase(),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.5,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                      ),
                    ),
                ],
                rows: [
                  for (final row in rows)
                    DataRow(
                      cells: [
                        for (var i = 0; i < columns.length; i++)
                          DataCell(
                            Text(
                              i < row.length ? row[i] : '',
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
    final PluginUiTabs n => BoundTabs(
      sessionId: sessionId,
      node: n,
      dispatch: dispatch,
    ),
    final PluginUiSelect n => BoundSelect(
      sessionId: sessionId,
      node: n,
      dispatch: dispatch,
    ),
    final PluginUiChipGroup n => BoundChipGroup(
      sessionId: sessionId,
      node: n,
      dispatch: dispatch,
    ),
    final PluginUiSearchBar n => BoundSearchBar(sessionId: sessionId, node: n),
    final PluginUiSort n => BoundSort(
      sessionId: sessionId,
      node: n,
      dispatch: dispatch,
    ),
    final PluginUiDataTable n => BoundDataTable(
      sessionId: sessionId,
      node: n,
      dispatch: dispatch,
    ),
    final PluginUiCond n => BoundCond(
      sessionId: sessionId,
      node: n,
      userBusy: userBusy,
      dispatch: dispatch,
    ),
    final PluginUiSectionHeader n => BoundSectionHeader(
      sessionId: sessionId,
      node: n,
    ),
    final PluginUiBanner n => BoundBanner(
      sessionId: sessionId,
      node: n,
      dispatch: dispatch,
    ),
    final PluginUiExpand n => BoundExpand(
      sessionId: sessionId,
      node: n,
      userBusy: userBusy,
      dispatch: dispatch,
    ),
    final PluginUiItemList n => BoundItemList(
      sessionId: sessionId,
      node: n,
      userBusy: userBusy,
      dispatch: dispatch,
    ),
    final PluginUiSparkline n => BoundSparkline(
      sessionId: sessionId,
      node: n,
    ),
    final PluginUiTimeSeriesChart n => BoundTimeSeriesChart(
      sessionId: sessionId,
      node: n,
    ),
    final PluginUiHeatGrid n => BoundHeatGrid(
      sessionId: sessionId,
      node: n,
    ),
    final PluginUiImage n => BoundImage(
      sessionId: sessionId,
      node: n,
    ),
    PluginUiDivider() => Divider(
      height: Hairline.thickness,
      thickness: Hairline.thickness,
      color: Hairline.color(context),
    ),
    PluginUiHidden() => const SizedBox.shrink(),
    final PluginUiEmpty n => BoundEmpty(
      sessionId: sessionId,
      node: n,
      userBusy: userBusy,
      dispatch: dispatch,
    ),
  };
}

final class BoundCond extends ConsumerWidget {
  final String sessionId;
  final PluginUiCond node;
  final ValueListenable<bool> userBusy;
  final PluginActionDispatcher dispatch;

  const BoundCond({
    super.key,
    required this.sessionId,
    required this.node,
    required this.userBusy,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final matches = ref.watch(
      pluginValueProvider((sessionId, node.key)).select(
        (slot) => matchesPluginCond(node, slot.value),
      ),
    );
    final branch = matches ? node.then : node.otherwise;
    if (branch.isEmpty) return const SizedBox.shrink();
    if (branch.length == 1) {
      return ReactiveNode(
        sessionId: sessionId,
        node: branch.first,
        userBusy: userBusy,
        dispatch: dispatch,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 10,
      children: [
        for (final child in branch)
          ReactiveNode(
            sessionId: sessionId,
            node: child,
            userBusy: userBusy,
            dispatch: dispatch,
          ),
      ],
    );
  }
}

final class BoundExpand extends ConsumerWidget {
  final String sessionId;
  final PluginUiExpand node;
  final ValueListenable<bool> userBusy;
  final PluginActionDispatcher dispatch;

  const BoundExpand({
    super.key,
    required this.sessionId,
    required this.node,
    required this.userBusy,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final subtitle = node.subtitleKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.subtitleKey!))).value
                  ?.toString() ??
              node.subtitle)
        : node.subtitle;
    return CardX(
      radius: kSurfaceCardRadius,
      child: ExpandTile(
        leading: node.icon != null
            ? Icon(
                resolvePluginUiIcon(node.icon!),
                size: 18,
                color: UIs.textGrey.color,
              )
            : null,
        title: Text(
          node.title,
          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
        ),
        subtitle: subtitle != null && subtitle.isNotEmpty
            ? Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: UIs.text12Grey,
              )
            : null,
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 13),
        children: [
          for (final c in node.children)
            ReactiveNode(
              sessionId: sessionId,
              node: c,
              userBusy: userBusy,
              dispatch: dispatch,
            ),
        ],
      ),
    );
  }
}
