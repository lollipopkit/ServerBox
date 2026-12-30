import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/view/widget/plugin_charts.dart';
import 'package:server_box/view/widget/plugin_image.dart';
import 'package:server_box/view/widget/plugin_reactive/primitives.dart';
import 'package:server_box/view/widget/sort_menu_button.dart';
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

final class _InputBinding {
  final TextEditingController controller;
  final FocusNode focusNode;
  String lastPluginValue;

  _InputBinding(String initial)
    : controller = TextEditingController(text: initial),
      focusNode = FocusNode(),
      lastPluginValue = initial;

  void dispose() {
    controller.clear();
    controller.dispose();
    focusNode.dispose();
  }
}

/// Compact static renderer for validated [PluginUiNode] trees embedded inside
/// server detail cards.
///
/// Avoids nested [CardX] shells, uses tabular numeric typography matching
/// native detail cards, keeps text non-selectable so parent card taps pass
/// through, and shares layout primitives with `plugin_reactive/`.
class PluginUiView extends StatefulWidget {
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

  @override
  State<PluginUiView> createState() => _PluginUiViewState();
}

class _PluginUiViewState extends State<PluginUiView> {
  final Map<String, _InputBinding> _inputs = {};

  @override
  void initState() {
    super.initState();
    _syncInputBindings(widget.root);
  }

  @override
  void didUpdateWidget(covariant PluginUiView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.root, widget.root)) {
      _syncInputBindings(widget.root);
    }
  }

  @override
  void dispose() {
    for (final b in _inputs.values) {
      b.dispose();
    }
    _inputs.clear();
    super.dispose();
  }

  void _collectInputs(PluginUiNode node, Map<String, String> out) {
    switch (node) {
      case PluginUiInput(:final id, :final value):
        out[id] = value;
      case PluginUiColumn(:final children) ||
          PluginUiRow(:final children) ||
          PluginUiGrid(:final children) ||
          PluginUiCard(:final children) ||
          PluginUiSettingsGroup(:final children) ||
          PluginUiExpand(:final children):
        for (final c in children) {
          _collectInputs(c, out);
        }
      default:
        break;
    }
  }

  /// Synchronizes controllers outside `build()`, disposes removed fields so
  /// sensitive values never linger, and updates unfocused fields when the
  /// plugin provides a new value.
  void _syncInputBindings(PluginUiNode root) {
    final current = <String, String>{};
    _collectInputs(root, current);

    final staleIds = [
      for (final id in _inputs.keys)
        if (!current.containsKey(id)) id,
    ];
    for (final id in staleIds) {
      _inputs.remove(id)?.dispose();
    }

    for (final entry in current.entries) {
      final existing = _inputs[entry.key];
      if (existing == null) {
        _inputs[entry.key] = _InputBinding(entry.value);
      } else if (existing.lastPluginValue != entry.value) {
        existing.lastPluginValue = entry.value;
        if (!existing.focusNode.hasFocus &&
            existing.controller.text != entry.value) {
          existing.controller.text = entry.value;
        }
      }
    }
  }

  Map<String, Object?> _formSnapshot() => {
    for (final entry in _inputs.entries) entry.key: entry.value.controller.text,
  };

  void _emit(String id, [Map<String, Object?> extra = const {}]) {
    if (widget.busy) return;
    widget.onAction?.call(id, {'values': _formSnapshot(), ...extra});
  }

  Future<void> _emitWithConfirm(
    String id,
    Map<String, Object?> extra,
    PluginUiConfirmSpec? confirm,
  ) async {
    if (widget.busy) return;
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
      if (ok != true || !mounted || widget.busy) return;
    }
    _emit(id, extra);
  }

  @override
  Widget build(BuildContext context) => _buildNode(context, widget.root);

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
    final PluginUiListTile tile => _buildListTile(tile),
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
    final PluginUiButton btn => _buildButton(btn),
    final PluginUiInput input => _buildInput(input),
    PluginUiSwitch(:final id, :final label, :final subtitle, :final value) =>
      ListTile(
        title: Text(label),
        subtitle: subtitle == null ? null : Text(subtitle),
        trailing: SwitchX(
          value: value,
          onChanged: widget.busy ? null : (next) => _emit(id, {'value': next}),
        ),
        onTap: widget.busy ? null : () => _emit(id, {'value': !value}),
      ),
    PluginUiTable(:final columns, :final rows) => PluginUiTableWidget(
      columns: columns,
      rows: rows,
      compact: true,
    ),
    final PluginUiTabs tabs => _buildTabs(tabs),
    final PluginUiSelect select => _buildSelect(select),
    final PluginUiSort sort => _buildSort(sort),
    final PluginUiChipGroup chips => _buildChipGroup(chips),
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
      serverId: widget.serverId,
      compact: true,
    ),
    final PluginUiTimeSeriesChart n => PluginTimeSeriesChartWidget(
      node: n,
      serverId: widget.serverId,
      compact: true,
    ),
    final PluginUiHeatGrid n => PluginHeatGridWidget(
      node: n,
      serverId: widget.serverId,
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
        pluginId: widget.pluginId,
        pluginGeneration: widget.pluginGeneration,
        allowNetwork: widget.allowNetwork,
        httpAllow: widget.httpAllow,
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
    PluginUiItemList() ||
    PluginUiSearchBar() ||
    PluginUiDataTable() ||
    PluginUiCond() ||
    PluginUiHidden() => const SizedBox.shrink(),
    final PluginUiEmpty empty => _buildEmpty(context, empty),
  };

  Widget _buildListTile(PluginUiListTile node) {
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
      pluginId: widget.pluginId,
      pluginGeneration: widget.pluginGeneration,
      allowNetwork: widget.allowNetwork,
      httpAllow: widget.httpAllow,
      onTap: actionId == null
          ? null
          : () => unawaited(
              _emitWithConfirm(actionId, actionArgs, remote?.confirm),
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

  Widget _buildButton(PluginUiButton node) {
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
      onPressed: (node.disabled || widget.busy)
          ? null
          : () => unawaited(
              _emitWithConfirm(actionId, actionArgs, remote?.confirm),
            ),
    );
  }

  Widget _buildInput(PluginUiInput node) {
    final binding = _inputs.putIfAbsent(
      node.id,
      () => _InputBinding(node.value),
    );
    return Input(
      controller: binding.controller,
      node: binding.focusNode,
      label: node.label,
      hint: node.placeholder,
      obscureText: node.obscure,
      noWrap: true,
      onSubmitted: (v) => _emit(node.id, {'value': v}),
    );
  }

  Widget _buildTabs(PluginUiTabs node) {
    final unique = dedupePluginUiOptions(node.options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final effective = unique.any((o) => o.value == node.selected)
        ? node.selected
        : unique.first.value;
    return IgnorePointer(
      ignoring: widget.busy,
      child: LayoutBuilder(
        builder: (_, constraints) => SegmentedTabs<String>(
          expand: constraints.hasBoundedWidth,
          segments: [
            for (final opt in unique)
              SegmentedTab(value: opt.value, label: opt.label),
          ],
          selected: effective,
          onSelected: (next) {
            if (next != effective) _emit(node.id, {'value': next});
          },
        ),
      ),
    );
  }

  Widget _buildSelect(PluginUiSelect node) {
    final unique = dedupePluginUiOptions(node.options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final labelByValue = {for (final o in unique) o.value: o.label};
    final effective = labelByValue.containsKey(node.value)
        ? node.value
        : unique.first.value;
    return InputDropdown<String>(
      label: node.label ?? node.id,
      value: effective,
      items: [for (final o in unique) o.value],
      itemText: (v) => labelByValue[v] ?? v,
      noWrap: true,
      onChanged: widget.busy
          ? null
          : (picked) {
              if (!mounted) return;
              if (picked != node.value) _emit(node.id, {'value': picked});
            },
    );
  }

  Widget _buildSort(PluginUiSort node) {
    final unique = dedupePluginUiSortOptions(node.options);
    if (unique.isEmpty) return const SizedBox.shrink();
    return SortMenuButton<String>(
      value: node.value ?? unique.first.value,
      descending: node.descending,
      showDirection: node.descBind != null,
      options: [
        for (final o in unique)
          SortMenuOption<String>(
            value: o.value,
            label: o.label,
            icon: o.icon != null ? resolvePluginUiIcon(o.icon!) : null,
            defaultDescending: o.defaultDesc,
          ),
      ],
      onChanged: widget.busy
          ? null
          : (nextField, nextDesc) {
              if (!mounted) return;
              _emit(node.id, {'value': nextField, 'descending': nextDesc});
            },
    );
  }

  Widget _buildChipGroup(PluginUiChipGroup node) {
    final unique = dedupePluginUiOptions(node.options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final labelByValue = {for (final o in unique) o.value: o.label};
    final validValues = labelByValue.keys.toSet();
    final filtered = [
      for (final s in node.selected)
        if (validValues.contains(s)) s,
    ];
    final current = node.multi
        ? filtered
        : (filtered.isNotEmpty ? [filtered.first] : const <String>[]);
    final Widget choice;
    if (!node.multi) {
      final selectedValue = current.isNotEmpty ? current.first : null;
      choice = Align(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: 1.0,
        child: EdgeFadeRow(
          child: SegmentedTabs<String?>(
            selected: selectedValue,
            segments: [
              for (final o in unique)
                SegmentedTab<String?>(value: o.value, label: o.label),
            ],
            onSelected: (next) {
              if (widget.busy ||
                  !mounted ||
                  next == null ||
                  next == selectedValue) {
                return;
              }
              _emit(node.id, {'value': next});
            },
          ),
        ),
      );
    } else {
      choice = ChoiceWidget<String>(
        multi: true,
        clearable: true,
        items: [for (final o in unique) o.value],
        selected: current,
        display: (v) => labelByValue[v] ?? v,
        onChanged: (next) {
          if (widget.busy || !mounted) return;
          _emit(node.id, {'selected': next});
        },
      );
    }
    return widget.busy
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
