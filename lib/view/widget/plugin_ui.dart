import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/view/widget/plugin_charts.dart';
import 'package:server_box/view/widget/plugin_image.dart';
import 'package:server_box/view/widget/plugin_reactive/primitives.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

export 'package:server_box/view/widget/plugin_reactive/primitives.dart'
    show
        PluginSafeMarkdown,
        dedupePluginUiOptions,
        dedupePluginUiSortOptions,
        kPluginWorkspaceMaxWidth,
        resolvePluginUiAccent,
        resolvePluginUiIcon,
        resolvePluginUiTone;

/// Callback fired when a user interacts with a declarative plugin UI node.
typedef PluginUiActionCallback =
    void Function(String actionId, Map<String, Object?> payload);

/// Compact static renderer for validated [PluginUiNode] trees embedded inside
/// server detail cards.
///
/// Avoids nested [CardX] shells, uses tabular numeric typography matching
/// native detail cards, keeps text non-selectable so parent card taps pass
/// through, and shares layout primitives with `plugin_reactive/`.
class PluginUiView extends StatelessWidget {
  final PluginUiNode root;
  final PluginUiActionCallback? onAction;
  final bool busy;

  /// Optional target server ID used by zero-copy chart primitives
  /// (`Sparkline`, `TimeSeriesChart`, `HeatGrid`) to read `MetricStore`.
  final String? serverId;

  /// Optional plugin identity & `network` permission flag used by
  /// [PluginUiImage] and [PluginUiListTile.leadingImage].
  final String? pluginId;
  final BigInt? pluginGeneration;
  final bool allowNetwork;
  final List<String> httpAllow;

  const PluginUiView({
    super.key,
    required this.root,
    this.onAction,
    this.busy = false,
    this.serverId,
    this.pluginId,
    this.pluginGeneration,
    this.allowNetwork = false,
    this.httpAllow = const [],
  });

  void _emit(String id, [Map<String, Object?> extra = const {}]) {
    if (busy) return;
    onAction?.call(id, {'values': const <String, Object?>{}, ...extra});
  }

  /// Dispatches through the currently mounted [PluginUiView] so async sheet
  /// and menu callbacks observe the latest [busy] and [onAction] values after
  /// parent rebuilds.
  static void _emitLive(
    BuildContext context,
    String id, [
    Map<String, Object?> extra = const {},
  ]) {
    if (!context.mounted) return;
    final current = switch (context.widget) {
      final PluginUiView view => view,
      _ => context.findAncestorWidgetOfExactType<PluginUiView>(),
    };
    if (current == null || current.busy) return;
    current._emit(id, extra);
  }

  Future<void> _emitWithConfirm(
    BuildContext context,
    String id,
    Map<String, Object?> extra,
    PluginUiConfirmSpec? confirm,
  ) async {
    if (busy) return;
    if (confirm != null) {
      final ok = await context.showSheet<bool>(
        title: confirm.title,
        child: Text(confirm.message),
        actions: confirm.confirmLabel != null
            ? [
                Btn.cancel(),
                Btn.text(
                  text: confirm.confirmLabel!,
                  textStyle: confirm.destructive
                      ? TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        )
                      : null,
                  onTap: () => context.popSheet(true),
                ),
              ]
            : (confirm.destructive ? Btnx.cancelRedOk : Btnx.cancelOk),
      );
      if (ok != true) return;
    }
    _emitLive(context, id, extra);
  }

  @override
  Widget build(BuildContext context) => _buildNode(context, root);

  Widget _buildNode(BuildContext context, PluginUiNode node) => switch (node) {
    PluginUiColumn(:final spacing, :final children) => PluginUiColumnLayout(
      spacing: spacing,
      children: [for (final c in children) _buildNode(context, c)],
    ),
    PluginUiRow(:final spacing, :final justify, :final children) =>
      PluginUiRowLayout(
        spacing: spacing,
        justify: justify,
        nodes: children,
        itemBuilder: _buildNode,
      ),
    PluginUiGrid(:final columns, :final spacing, :final children) =>
      PluginUiGridLayout(
        columns: columns,
        spacing: spacing,
        nodes: children,
        itemBuilder: _buildNode,
      ),
    PluginUiCard(:final title, :final subtitle, :final children) =>
      PluginUiCardShell(
        title: title,
        subtitle: subtitle,
        compact: true,
        children: [for (final c in children) _buildNode(context, c)],
      ),
    PluginUiSettingsGroup(:final title, :final children) =>
      PluginUiSettingsGroupShell(
        title: title,
        compact: true,
        children: [for (final c in children) _buildNode(context, c)],
      ),
    final PluginUiListTile tile => _buildListTile(context, tile),
    final PluginUiKvRow kv => _buildKvRow(kv),
    final PluginUiStat stat => _buildStat(context, stat),
    PluginUiBadge(:final text, :final icon, :final tone) => Align(
      alignment: Alignment.centerLeft,
      widthFactor: 1.0,
      child: StatusChip(
        text: text,
        icon: icon == null ? null : resolvePluginUiIcon(icon),
        color: resolvePluginUiAccent(context, tone),
        compact: true,
      ),
    ),
    PluginUiText(:final text, :final style, :final monospace, :final tone) =>
      Text(
        text,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: pluginUiTextStyle(
          context,
          style: style,
          monospace: monospace,
          tone: tone,
        ),
      ),
    PluginUiMarkdown(:final data) => PluginSafeMarkdown(
      data: data,
      selectable: false,
    ),
    PluginUiLogView(:final lines) => LogBox(
      text: lines.join('\n'),
      selectable: false,
      maxLines: 6,
    ),
    PluginUiProgress(:final value, :final label) => PluginUiProgressWidget(
      value: value,
      label: label,
    ),
    final PluginUiButton btn => _buildButton(context, btn),
    PluginUiSwitch(:final id, :final label, :final subtitle, :final value) =>
      ListTile(
        title: Text(label),
        subtitle: subtitle == null ? null : Text(subtitle),
        trailing: SwitchX(
          value: value,
          onChanged: busy
              ? null
              : (next) => _emitLive(context, id, {'value': next}),
        ),
        onTap: busy ? null : () => _emitLive(context, id, {'value': !value}),
      ),
    PluginUiTable(:final columns, :final rows) => PluginUiTableWidget(
      columns: columns,
      rows: rows,
      compact: true,
    ),
    final PluginUiTabs tabs => _buildTabs(context, tabs),
    final PluginUiSelect select => _buildSelect(context, select),
    final PluginUiSort sort => _buildSort(context, sort),
    final PluginUiChipGroup chips => _buildChipGroup(context, chips),
    PluginUiSectionHeader(:final label) => SectionHeader(label: label),
    PluginUiBanner(
      :final icon,
      :final label,
      :final title,
      :final trailing,
      :final monospace,
      :final tone,
    ) =>
      NoticeBanner(
        icon: icon == null ? null : resolvePluginUiIcon(icon),
        label: label,
        title: title,
        trailing: trailing,
        monospace: monospace,
        accent: resolvePluginUiAccent(context, tone ?? PluginUiTone.primary),
        compact: true,
      ),
    PluginUiExpand(:final title, :final subtitle, :final icon, :final children) =>
      PluginUiExpandShell(
        title: title,
        subtitle: subtitle,
        icon: icon,
        compact: true,
        children: [for (final c in children) _buildNode(context, c)],
      ),
    final PluginUiSparkline n => PluginSparklineWidget(
      node: n,
      serverId: serverId,
      compact: true,
    ),
    final PluginUiTimeSeriesChart n => PluginTimeSeriesChartWidget(
      node: n,
      serverId: serverId,
      compact: true,
    ),
    final PluginUiHeatGrid n => PluginHeatGridWidget(
      node: n,
      serverId: serverId,
      compact: true,
    ),
    PluginUiImage(
      :final src,
      :final alt,
      :final width,
      :final height,
      :final fit,
      :final radius,
    ) =>
      PluginImageWidget(
        src: src,
        pluginId: pluginId,
        pluginGeneration: pluginGeneration,
        allowNetwork: allowNetwork,
        httpAllow: httpAllow,
        alt: alt,
        width: width,
        height: height,
        fit: resolvePluginImageFit(fit),
        radius: radius,
      ),
    PluginUiDivider() => Divider(
      height: Hairline.thickness,
      thickness: Hairline.thickness,
      color: Hairline.color(context),
    ),
    PluginUiHidden() => const SizedBox.shrink(),
    PluginUiInput() ||
    PluginUiItemList() ||
    PluginUiSearchBar() ||
    PluginUiDataTable() ||
    PluginUiCond() => () {
      Loggers.app.warning(
        'PluginUiView skipped unsupported node ${node.runtimeType}',
      );
      return const SizedBox.shrink();
    }(),
    final PluginUiEmpty empty => _buildEmpty(context, empty),
  };

  Widget _buildListTile(BuildContext context, PluginUiListTile node) {
    final remote = node.action is PluginUiActionRemote
        ? node.action as PluginUiActionRemote
        : null;
    final actionId = node.actionId ?? remote?.action;
    final actionArgs = remote?.args ?? const <String, Object?>{};
    return PluginUiListTileWidget(
      title: node.title,
      subtitle: node.subtitle,
      leadingIcon: node.leadingIcon,
      leadingImage: node.leadingImage,
      trailingText: node.trailingText,
      showChevron: actionId != null,
      pluginId: pluginId,
      pluginGeneration: pluginGeneration,
      allowNetwork: allowNetwork,
      httpAllow: httpAllow,
      onTap: actionId == null
          ? null
          : () => unawaited(
              _emitWithConfirm(context, actionId, actionArgs, remote?.confirm),
            ),
    );
  }

  Widget _buildKvRow(PluginUiKvRow node) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          flex: 2,
          child: Text(
            node.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: UIs.text12Grey,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 3,
          child: Text(
            node.value,
            textAlign: TextAlign.end,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontFamily: node.monospace ? 'monospace' : null,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    ),
  );

  Widget _buildStat(BuildContext context, PluginUiStat node) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: Theme.of(
        context,
      ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      spacing: 2,
      children: [
        Text(
          node.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: UIs.text11Grey,
        ),
        Text(
          node.value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: resolvePluginUiTone(context, node.tone),
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        if (node.delta != null && node.delta!.isNotEmpty)
          Text(
            node.delta!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: UIs.text11Grey,
          ),
      ],
    ),
  );

  Widget _buildButton(BuildContext context, PluginUiButton node) {
    final remote = node.action is PluginUiActionRemote
        ? node.action as PluginUiActionRemote
        : null;
    final actionId = remote?.action ?? node.id;
    final actionArgs = remote?.args ?? const <String, Object?>{};
    return PluginUiButtonWidget(
      label: node.label,
      icon: node.icon,
      primary: node.primary,
      destructive: node.destructive,
      onPressed: (node.disabled || busy)
          ? null
          : () => unawaited(
              _emitWithConfirm(context, actionId, actionArgs, remote?.confirm),
            ),
    );
  }

  Widget _buildTabs(BuildContext context, PluginUiTabs node) => IgnorePointer(
    ignoring: busy,
    child: PluginUiTabsWidget(
      options: node.options,
      selected: node.selected,
      notifyUnchanged: false,
      onSelected: (next) => _emitLive(context, node.id, {'value': next}),
    ),
  );

  Widget _buildSelect(BuildContext context, PluginUiSelect node) =>
      PluginUiSelectWidget(
        label: node.label ?? node.id,
        value: node.value,
        options: node.options,
        noWrap: true,
        onChanged: busy
            ? null
            : (picked) {
                if (picked != node.value) {
                  _emitLive(context, node.id, {'value': picked});
                }
              },
      );

  Widget _buildSort(BuildContext context, PluginUiSort node) =>
      PluginUiSortWidget(
        options: node.options,
        value: node.value,
        descending: node.descending,
        showDirection: node.descBind != null,
        onChanged: busy
            ? null
            : (nextField, nextDesc) {
                _emitLive(context, node.id, {
                  'value': nextField,
                  'descending': nextDesc,
                });
              },
      );

  Widget _buildChipGroup(BuildContext context, PluginUiChipGroup node) {
    final choice = PluginUiChipGroupWidget(
      options: node.options,
      selected: node.selected,
      multi: node.multi,
      onSingleSelected: (next) => _emitLive(context, node.id, {'value': next}),
      onMultiChanged: (next) => _emitLive(context, node.id, {'selected': next}),
    );
    return busy
        ? ExcludeSemantics(
            child: Focus(
              canRequestFocus: false,
              descendantsAreFocusable: false,
              child: IgnorePointer(
                child: Opacity(opacity: 0.5, child: choice),
              ),
            ),
          )
        : choice;
  }

  Widget _buildEmpty(BuildContext context, PluginUiEmpty node) {
    final sub = node.subtitle != null && node.subtitle!.trim().isNotEmpty
        ? node.subtitle!.trim()
        : null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        spacing: 6,
        children: [
          Icon(
            resolvePluginUiIcon(node.icon ?? 'extension'),
            size: 15,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          Expanded(
            child: Text(
              sub != null ? '${node.title} · $sub' : node.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: UIs.text12Grey,
            ),
          ),
        ],
      ),
    );
  }
}
