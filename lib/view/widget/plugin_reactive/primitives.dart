import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/plugin_image.dart';
import 'package:server_box/view/widget/plugin_reactive/scopes.dart';
import 'package:server_box/view/widget/progress_line.dart';
import 'package:server_box/view/widget/sort_menu_button.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

export 'package:server_box/view/widget/plugin_glyph.dart'
    show resolvePluginUiTone;

/// Maximum centered workspace width matching `ServerDetailPage`.
const kPluginWorkspaceMaxWidth = 1120.0;

/// Default vertical gap between sibling children in a plugin UI column.
const kPluginUiColumnSpacing = 10.0;

/// Clamps plugin-provided spacing values to a safe finite range.
double clampPluginUiSpacing(double? raw, {double fallback = 8}) =>
    raw != null && raw.isFinite ? raw.clamp(0.0, 64.0) : fallback;

/// Deduplicates plugin-provided option lists by value (first wins) so widgets
/// keyed by option value (`ChoiceWidget`, `SegmentedTabs`, `InputDropdown`)
/// never hit duplicate-key or duplicate-checked-item errors on untrusted input.
List<PluginUiOption> dedupePluginUiOptions(List<PluginUiOption> options) {
  final seen = <String>{};
  return [
    for (final o in options)
      if (seen.add(o.value)) o,
  ];
}

List<PluginUiSortOption> dedupePluginUiSortOptions(
  List<PluginUiSortOption> options,
) {
  final seen = <String>{};
  return [
    for (final o in options)
      if (seen.add(o.value)) o,
  ];
}

/// Resolves a semantic [PluginUiTone] to an optional accent color, returning
/// `null` for neutral/unset tones so shared widgets fall back to neutral style.
Color? resolvePluginUiAccent(BuildContext context, PluginUiTone? tone) =>
    tone == null || tone == PluginUiTone.neutral
    ? null
    : resolvePluginUiTone(context, tone);

/// Resolves a plugin semantic icon name to a Material [IconData].
IconData resolvePluginUiIcon(String name) => switch (name) {
  'timer' || 'schedule' => Icons.timer_outlined,
  'alarm' => Icons.alarm,
  'add_alarm' || 'alarm_add' => Icons.add_alarm,
  'alarm_off' => Icons.alarm_off,
  'notes' => Icons.notes,
  'more' || 'more_horiz' => Icons.more_horiz,
  'terminal' => Icons.terminal,
  'dns' || 'server' => Icons.dns_outlined,
  'memory' || 'memory_alt' => Icons.memory,
  'storage' => Icons.storage_outlined,
  'folder' => Icons.folder_outlined,
  'refresh' => Icons.refresh,
  'play' || 'play_arrow' => Icons.play_arrow_rounded,
  'pause' => Icons.pause_rounded,
  'stop' => Icons.stop_rounded,
  'power' || 'power_settings_new' => Icons.power_settings_new,
  'settings' => Icons.settings_outlined,
  'settings_applications' || 'services' => Icons.settings_applications_outlined,
  'description' => Icons.description_outlined,
  'warning' => Icons.warning_amber_rounded,
  'error' => Icons.error_outline,
  'check' || 'check_circle' => Icons.check_circle_outline,
  'info' => Icons.info_outlined,
  'code' => Icons.code,
  'search' => Icons.search,
  'add' => Icons.add,
  'close' => Icons.close,
  'delete' => Icons.delete_outline,
  'edit' => Icons.edit_outlined,
  'copy' => Icons.copy_outlined,
  'person' || 'user' => Icons.person_outline,
  'person_add' => Icons.person_add_outlined,
  'group' => Icons.group_outlined,
  'group_add' => Icons.group_add_outlined,
  'visibility' => Icons.visibility_outlined,
  'shield' => Icons.shield_outlined,
  'key' => Icons.key_outlined,
  'lock' => Icons.lock_outline,
  'tune' => Icons.tune,
  'layers' => Icons.layers_outlined,
  'network' || 'wifi' => Icons.wifi,
  'speed' => Icons.speed_rounded,
  'compare' || 'compare_arrows' => Icons.compare_arrows_rounded,
  _ => Icons.extension_outlined,
};

/// Shared text style resolver for `PluginUiText` nodes across static and
/// reactive renderers.
TextStyle pluginUiTextStyle(
  BuildContext context, {
  String? style,
  bool monospace = false,
  PluginUiTone? tone,
}) {
  final base = switch (style) {
    'title' => Theme.of(context).textTheme.titleMedium,
    'headline' => Theme.of(context).textTheme.titleLarge,
    'caption' => UIs.text12Grey,
    _ => Theme.of(context).textTheme.bodyMedium,
  };
  return (base ?? const TextStyle()).copyWith(
    fontFamily: monospace ? 'monospace' : null,
    color: tone == null ? null : resolvePluginUiTone(context, tone),
  );
}

/// Safe Markdown renderer for untrusted plugin output: blocks remote image
/// loading and restricts link taps to `http`/`https` schemes only.
final class PluginSafeMarkdown extends StatelessWidget {
  final String data;
  final bool selectable;

  const PluginSafeMarkdown({
    super.key,
    required this.data,
    this.selectable = true,
  });

  @override
  Widget build(BuildContext context) {
    final primaryColor = Theme.of(context).colorScheme.primary;
    return MarkdownBody(
      data: data,
      selectable: selectable,
      extensionSet: MarkdownUtils.extensionSet,
      styleSheet: MarkdownStyleSheet(a: TextStyle(color: primaryColor)),
      onTapLink: (_, href, _) async {
        if (href == null || href.isEmpty) return;
        final uri = Uri.tryParse(href);
        if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
          return;
        }
        await href.launchUrl();
      },
      imageBuilder: (uri, _, alt) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.image_outlined, size: 17),
          UIs.width7,
          Flexible(
            child: Text(alt?.isNotEmpty == true ? alt! : uri.toString()),
          ),
        ],
      ),
    );
  }
}

/// Shared vertical column primitive with unified spacing clamping and default
/// gap across static and reactive plugin UI renderers.
final class PluginUiColumnLayout extends StatelessWidget {
  final double? spacing;
  final List<Widget> children;

  const PluginUiColumnLayout({
    super.key,
    this.spacing,
    required this.children,
  });

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    spacing: clampPluginUiSpacing(spacing, fallback: kPluginUiColumnSpacing),
    children: children,
  );
}

/// Shared horizontal row primitive supporting `justify` (`start`/`between`/`end`)
/// and child expansion via [rowShouldExpand], falling back to a wrapping flow
/// when neither justify nor expandable children are present.
final class PluginUiRowLayout extends StatelessWidget {
  final double? spacing;
  final String? justify;
  final List<PluginUiNode> nodes;
  final Widget Function(BuildContext context, PluginUiNode node) itemBuilder;

  const PluginUiRowLayout({
    super.key,
    this.spacing,
    this.justify,
    required this.nodes,
    required this.itemBuilder,
  });

  @override
  Widget build(BuildContext context) {
    final gap = clampPluginUiSpacing(spacing, fallback: 8);
    final hasExpand = nodes.any(rowShouldExpand);
    if (justify == null && !hasExpand) {
      return Wrap(
        spacing: gap,
        runSpacing: gap,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [for (final c in nodes) itemBuilder(context, c)],
      );
    }
    return Row(
      mainAxisAlignment: switch (justify) {
        'between' => MainAxisAlignment.spaceBetween,
        'end' => MainAxisAlignment.end,
        _ => MainAxisAlignment.start,
      },
      crossAxisAlignment: CrossAxisAlignment.center,
      spacing: gap,
      children: [
        for (final c in nodes)
          if (rowShouldExpand(c))
            Expanded(child: itemBuilder(context, c))
          else if (hasExpand &&
              (c is PluginUiButton ||
                  c is PluginUiBadge ||
                  c is PluginUiSort))
            itemBuilder(context, c)
          else
            Flexible(child: itemBuilder(context, c)),
      ],
    );
  }
}

/// Shared responsive multi-column grid using explicit [Row] + [Expanded] cells
/// to avoid IEEE-754 rounding wrap breaks across 3/5/6-column layouts.
final class PluginUiGridLayout extends StatelessWidget {
  final int columns;
  final double? spacing;
  final List<PluginUiNode> nodes;
  final Widget Function(BuildContext context, PluginUiNode node) itemBuilder;

  const PluginUiGridLayout({
    super.key,
    required this.columns,
    this.spacing,
    required this.nodes,
    required this.itemBuilder,
  });

  @override
  Widget build(BuildContext context) {
    final gap = clampPluginUiSpacing(spacing, fallback: 8);
    final maxCols = columns.clamp(1, 6);
    final hasFormControls = nodes.any(
      (c) => c is PluginUiInput || c is PluginUiSelect,
    );
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final int effectiveCols;
        if (!constraints.hasBoundedWidth) {
          effectiveCols = 1;
        } else if (hasFormControls && constraints.maxWidth < 420) {
          effectiveCols = 1;
        } else if (constraints.maxWidth < 360 && maxCols > 2) {
          effectiveCols = 2;
        } else {
          effectiveCols = maxCols;
        }
        if (effectiveCols <= 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            spacing: gap,
            children: [for (final c in nodes) itemBuilder(ctx, c)],
          );
        }
        final rowWidgets = <Widget>[];
        for (var i = 0; i < nodes.length; i += effectiveCols) {
          final end = i + effectiveCols < nodes.length
              ? i + effectiveCols
              : nodes.length;
          final missing = effectiveCols - (end - i);
          rowWidgets.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: gap,
              children: [
                for (var j = i; j < end; j++)
                  Expanded(child: itemBuilder(ctx, nodes[j])),
                for (var k = 0; k < missing; k++)
                  const Expanded(child: SizedBox.shrink()),
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: gap,
          children: rowWidgets,
        );
      },
    );
  }
}

Widget _pluginUiSurface(
  BuildContext context, {
  required bool compact,
  required Widget child,
}) {
  if (compact) {
    return Material(
      color: Theme.of(
        context,
      ).colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
  return CardX(radius: kSurfaceCardRadius, child: child);
}

/// Shared card container for `PluginUiCard` across compact detail cards and
/// full-page reactive views.
final class PluginUiCardShell extends StatelessWidget {
  final String? title;
  final String? subtitle;
  final bool compact;
  final List<Widget> children;

  const PluginUiCardShell({
    super.key,
    this.title,
    this.subtitle,
    this.compact = false,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final body = Padding(
      padding: compact
          ? const EdgeInsets.all(10)
          : const EdgeInsets.fromLTRB(16, 14, 16, 13),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          if (title != null && title!.isNotEmpty)
            Text(
              title!,
              style: TextStyle(
                fontSize: compact ? 13 : 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          if (subtitle != null && subtitle!.isNotEmpty)
            Text(subtitle!, style: UIs.text12Grey),
          ...children,
        ],
      ),
    );
    return _pluginUiSurface(
      context,
      compact: compact,
      child: compact ? body : PluginCardScope(child: body),
    );
  }
}

/// Shared grouped settings container with hairline dividers between rows.
final class PluginUiSettingsGroupShell extends StatelessWidget {
  final String? title;
  final bool compact;
  final List<Widget> children;

  const PluginUiSettingsGroupShell({
    super.key,
    this.title,
    this.compact = false,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final hairline = Hairline.color(context);
    final hasTitle = title != null && title!.isNotEmpty;
    final list = Column(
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
          children[i],
        ],
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: hasTitle ? 6 : 0,
      children: [
        if (hasTitle) SectionHeader(label: title!),
        _pluginUiSurface(context, compact: compact, child: list),
      ],
    );
  }
}

/// Shared collapsible section shell for `PluginUiExpand`.
final class PluginUiExpandShell extends StatelessWidget {
  final String title;
  final String? subtitle;
  final String? icon;
  final bool compact;
  final List<Widget> children;

  const PluginUiExpandShell({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.compact = false,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final tile = ExpandTile(
      leading: icon != null
          ? Icon(resolvePluginUiIcon(icon!), size: 18, color: UIs.textGrey.color)
          : null,
      title: Text(
        title,
        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
      ),
      subtitle: subtitle != null && subtitle!.isNotEmpty
          ? Text(
              subtitle!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: UIs.text12Grey,
            )
          : null,
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 13),
      children: children,
    );
    return _pluginUiSurface(context, compact: compact, child: tile);
  }
}

/// Shared list tile primitive with validated leading image (falling back to
/// semantic icon), unified `UIs.text12Grey` trailing typography, and disclosure
/// chevron when actionable.
final class PluginUiListTileWidget extends StatelessWidget {
  final String title;
  final String? subtitle;
  final String? leadingIcon;
  final String? leadingImage;
  final String? trailingText;
  final VoidCallback? onTap;
  final bool showChevron;
  final String? pluginId;
  final BigInt? pluginGeneration;
  final bool allowNetwork;
  final List<String> httpAllow;

  const PluginUiListTileWidget({
    super.key,
    required this.title,
    this.subtitle,
    this.leadingIcon,
    this.leadingImage,
    this.trailingText,
    this.onTap,
    this.showChevron = false,
    this.pluginId,
    this.pluginGeneration,
    this.allowNetwork = false,
    this.httpAllow = const [],
  });

  @override
  Widget build(BuildContext context) {
    final hasValidLeadingImage =
        leadingImage != null &&
        parsePluginUiImageSrc(
              leadingImage!,
              allowNetwork: allowNetwork,
              httpAllow: httpAllow,
            ) !=
            null;
    return ListTile(
      leading: hasValidLeadingImage
          ? PluginImageWidget(
              src: leadingImage,
              pluginId: pluginId,
              pluginGeneration: pluginGeneration,
              allowNetwork: allowNetwork,
              httpAllow: httpAllow,
              alt: title,
              width: 28,
              height: 28,
              fit: BoxFit.cover,
              radius: 6,
              fallback: leadingIcon != null
                  ? Icon(resolvePluginUiIcon(leadingIcon!))
                  : null,
            )
          : leadingIcon != null
          ? Icon(resolvePluginUiIcon(leadingIcon!))
          : null,
      title: Text(title),
      subtitle: subtitle != null ? Text(subtitle!) : null,
      trailing: trailingText != null
          ? Text(trailingText!, style: UIs.text12Grey)
          : (showChevron ? const Icon(Icons.chevron_right) : null),
      onTap: onTap,
    );
  }
}

/// Shared progress indicator with optional label.
final class PluginUiProgressWidget extends StatelessWidget {
  final double? value;
  final String? label;

  const PluginUiProgressWidget({super.key, this.value, this.label});

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    spacing: 4,
    children: [
      if (label != null && label!.isNotEmpty)
        Text(label!, style: UIs.text12Grey),
      ProgressLine(value: value),
    ],
  );
}

/// Shared button primitive mapping primary/destructive/tonal plugin buttons to
/// native Material 3 buttons.
final class PluginUiButtonWidget extends StatelessWidget {
  final String label;
  final String? icon;
  final bool primary;
  final bool destructive;
  final VoidCallback? onPressed;

  const PluginUiButtonWidget({
    super.key,
    required this.label,
    this.icon,
    this.primary = false,
    this.destructive = false,
    this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final errColor = Theme.of(context).colorScheme.error;
    if (primary) {
      final style = destructive
          ? FilledButton.styleFrom(
              backgroundColor: errColor,
              foregroundColor: Theme.of(context).colorScheme.onError,
            )
          : null;
      return icon != null
          ? FilledButton.icon(
              style: style,
              onPressed: onPressed,
              icon: Icon(resolvePluginUiIcon(icon!), size: 18),
              label: Text(label),
            )
          : FilledButton(
              style: style,
              onPressed: onPressed,
              child: Text(label),
            );
    }
    if (destructive) {
      final style = OutlinedButton.styleFrom(
        foregroundColor: errColor,
        side: BorderSide(color: errColor.withValues(alpha: 0.5)),
      );
      return icon != null
          ? OutlinedButton.icon(
              style: style,
              onPressed: onPressed,
              icon: Icon(resolvePluginUiIcon(icon!), size: 18),
              label: Text(label),
            )
          : OutlinedButton(
              style: style,
              onPressed: onPressed,
              child: Text(label),
            );
    }
    if (icon != null) {
      return FilledButton.tonalIcon(
        onPressed: onPressed,
        icon: Icon(resolvePluginUiIcon(icon!), size: 18),
        label: Text(label),
      );
    }
    return FilledButton.tonal(
      onPressed: onPressed,
      child: Text(label),
    );
  }
}

/// Shared segmented-tabs control presentation used by both reactive and
/// card-embedded plugin views.
final class PluginUiTabsWidget extends StatelessWidget {
  final List<PluginUiOption> options;
  final String? selected;
  final ValueChanged<String> onSelected;
  final bool notifyUnchanged;

  const PluginUiTabsWidget({
    super.key,
    required this.options,
    required this.selected,
    required this.onSelected,
    this.notifyUnchanged = true,
  });

  @override
  Widget build(BuildContext context) {
    final unique = dedupePluginUiOptions(options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final effective = unique.any((o) => o.value == selected)
        ? selected!
        : unique.first.value;
    return LayoutBuilder(
      builder: (_, constraints) => SegmentedTabs<String>(
        expand: constraints.hasBoundedWidth,
        segments: [
          for (final o in unique)
            SegmentedTab(value: o.value, label: o.label),
        ],
        selected: effective,
        onSelected: (next) {
          if (!notifyUnchanged && next == effective) return;
          onSelected(next);
        },
      ),
    );
  }
}

/// Shared dropdown select presentation used by both reactive and card-embedded
/// plugin views.
final class PluginUiSelectWidget extends StatelessWidget {
  final String label;
  final String? value;
  final List<PluginUiOption> options;
  final bool noWrap;
  final ValueChanged<String>? onChanged;

  const PluginUiSelectWidget({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    this.noWrap = true,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final unique = dedupePluginUiOptions(options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final labelByValue = {for (final o in unique) o.value: o.label};
    final effective = labelByValue.containsKey(value)
        ? value!
        : unique.first.value;
    return InputDropdown<String>(
      label: label,
      value: effective,
      items: [for (final o in unique) o.value],
      itemText: (v) => labelByValue[v] ?? v,
      noWrap: noWrap,
      onChanged: onChanged,
    );
  }
}

/// Shared sort-menu control presentation used by both reactive and
/// card-embedded plugin views.
final class PluginUiSortWidget extends StatelessWidget {
  final List<PluginUiSortOption> options;
  final String? value;
  final bool descending;
  final bool showDirection;
  final void Function(String field, bool descending)? onChanged;

  const PluginUiSortWidget({
    super.key,
    required this.options,
    required this.value,
    required this.descending,
    required this.showDirection,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final unique = dedupePluginUiSortOptions(options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final effective = unique.any((o) => o.value == value)
        ? value!
        : unique.first.value;
    return SortMenuButton<String>(
      value: effective,
      descending: descending,
      showDirection: showDirection,
      options: [
        for (final o in unique)
          SortMenuOption<String>(
            value: o.value,
            label: o.label,
            icon: o.icon != null ? resolvePluginUiIcon(o.icon!) : null,
            defaultDescending: o.defaultDesc,
          ),
      ],
      onChanged: onChanged,
    );
  }
}

/// Shared single/multi-select chip group presentation used by both reactive
/// and card-embedded plugin views.
final class PluginUiChipGroupWidget extends StatelessWidget {
  final List<PluginUiOption> options;
  final List<String> selected;
  final bool multi;
  final ValueChanged<String>? onSingleSelected;
  final ValueChanged<List<String>>? onMultiChanged;

  const PluginUiChipGroupWidget({
    super.key,
    required this.options,
    required this.selected,
    required this.multi,
    this.onSingleSelected,
    this.onMultiChanged,
  });

  @override
  Widget build(BuildContext context) {
    final unique = dedupePluginUiOptions(options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final labelByValue = {for (final o in unique) o.value: o.label};
    final validValues = labelByValue.keys.toSet();
    final filtered = [
      for (final s in selected)
        if (validValues.contains(s)) s,
    ];
    if (!multi) {
      final currentSingle = filtered.isNotEmpty ? filtered.first : null;
      return Align(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: 1.0,
        child: EdgeFadeRow(
          child: SegmentedTabs<String?>(
            selected: currentSingle,
            segments: [
              for (final o in unique)
                SegmentedTab<String?>(value: o.value, label: o.label),
            ],
            onSelected: (next) {
              if (next == null || next == currentSingle) return;
              onSingleSelected?.call(next);
            },
          ),
        ),
      );
    }
    return ChoiceWidget<String>(
      multi: true,
      clearable: true,
      items: [for (final o in unique) o.value],
      selected: filtered,
      display: (v) => labelByValue[v] ?? v,
      onChanged: (next) => onMultiChanged?.call(next),
    );
  }
}

/// Shared static table primitive with uppercase headers and tabular numeric
/// cell typography.
final class PluginUiTableWidget extends StatelessWidget {
  final List<String> columns;
  final List<List<String>> rows;
  final bool compact;

  const PluginUiTableWidget({
    super.key,
    required this.columns,
    required this.rows,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    if (columns.isEmpty) return const SizedBox.shrink();
    final table = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: DataTable(
        headingRowHeight: 34,
        dataRowMinHeight: 36,
        dataRowMaxHeight: 46,
        horizontalMargin: compact ? 12 : 15,
        columnSpacing: compact ? 16 : 18,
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
                      maxLines: compact ? 1 : null,
                      overflow: compact ? TextOverflow.ellipsis : null,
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
    );
    if (compact) return table;
    return CardX(radius: kSurfaceCardRadius, child: table);
  }
}
