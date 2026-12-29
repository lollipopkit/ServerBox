import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/plugin_store.dart';
import 'package:server_box/view/widget/plugin_charts.dart';
import 'package:server_box/view/widget/plugin_image.dart';
import 'package:server_box/view/widget/plugin_reactive/scopes.dart';
import 'package:server_box/view/widget/plugin_ui.dart';
import 'package:server_box/view/widget/progress_line.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

final class BoundEmpty extends ConsumerWidget {
  final String sessionId;
  final PluginUiEmpty node;
  final ValueListenable<bool> userBusy;
  final PluginActionDispatcher dispatch;
  final bool asSliver;
  final bool fillRemaining;
  final double bottomSpacing;

  const BoundEmpty({
    super.key,
    required this.sessionId,
    required this.node,
    required this.userBusy,
    required this.dispatch,
    this.asSliver = false,
    this.fillRemaining = false,
    this.bottomSpacing = 0,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rawSub = node.subtitleKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.subtitleKey!))).value
                  ?.toString() ??
              node.subtitle)
        : node.subtitle;
    final sub = rawSub != null && rawSub.trim().isNotEmpty
        ? rawSub.trim()
        : null;
    final hasAction =
        node.action != null &&
        node.actionLabel != null &&
        node.actionLabel!.isNotEmpty;
    final isRemoteAction = node.action is PluginUiActionRemote;
    final actionWidget = !hasAction
        ? null
        : isRemoteAction
        ? userBusy.listenVal(
            (busy) => FilledButton.tonal(
              onPressed: busy ? null : () => unawaited(dispatch(node.action!)),
              child: Text(node.actionLabel!),
            ),
          )
        : FilledButton.tonal(
            onPressed: () => unawaited(dispatch(node.action!)),
            child: Text(node.actionLabel!),
          );
    final padBottom = fillRemaining && bottomSpacing.isFinite && bottomSpacing > 0
        ? 32.0 + bottomSpacing
        : 32.0;
    final mark = Padding(
      padding: EdgeInsets.fromLTRB(16, 32, 16, padBottom),
      child: EmptyMark(
        icon: resolvePluginUiIcon(node.icon ?? 'extension'),
        title: sub != null ? node.title : null,
        label: sub ?? node.title,
        action: actionWidget,
      ),
    );
    if (!asSliver) return mark;
    if (fillRemaining) {
      return SliverFillRemaining(hasScrollBody: false, child: mark);
    }
    return sliverWithBottomGap(SliverToBoxAdapter(child: mark), bottomSpacing);
  }
}

final class BoundSparkline extends ConsumerWidget {
  final String sessionId;
  final PluginUiSparkline node;

  const BoundSparkline({
    super.key,
    required this.sessionId,
    required this.node,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final storeVals = node.valuesKey != null
        ? parseNumericList(
            ref.watch(pluginValueProvider((sessionId, node.valuesKey!))).value,
          )
        : null;
    return PluginSparklineWidget(
      node: node,
      serverId: PluginTargetScope.maybeOf(context),
      storeValues: storeVals,
    );
  }
}

final class BoundTimeSeriesChart extends ConsumerWidget {
  final String sessionId;
  final PluginUiTimeSeriesChart node;

  const BoundTimeSeriesChart({
    super.key,
    required this.sessionId,
    required this.node,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final storeSeries = <List<double>?>[
      for (final s in node.series)
        s.valuesKey != null
            ? parseNumericList(
                ref.watch(pluginValueProvider((sessionId, s.valuesKey!))).value,
              )
            : null,
    ];
    return PluginTimeSeriesChartWidget(
      node: node,
      serverId: PluginTargetScope.maybeOf(context),
      storeSeriesValues: storeSeries,
    );
  }
}

final class BoundHeatGrid extends ConsumerWidget {
  final String sessionId;
  final PluginUiHeatGrid node;

  const BoundHeatGrid({
    super.key,
    required this.sessionId,
    required this.node,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    List<PluginUiHeatCell>? storeCells;
    if (node.cellsKey != null) {
      final raw = ref
          .watch(pluginValueProvider((sessionId, node.cellsKey!)))
          .value;
      if (raw is List<Object?>) {
        final parsed = <PluginUiHeatCell>[];
        for (final item in raw) {
          if (parsed.length >= 256) break;
          if (item is Map) {
            final rawVal = item['value'];
            final numVal = rawVal is num
                ? rawVal.toDouble()
                : double.tryParse(rawVal?.toString() ?? '');
            final value = (numVal != null && numVal.isFinite)
                ? numVal.clamp(0.0, 1.0)
                : 0.0;
            final rawDisplay = item['display'];
            parsed.add(
              PluginUiHeatCell(
                label: item['label']?.toString() ?? '',
                value: value,
                display: rawDisplay?.toString(),
                tone: PluginUiTone.tryParse(item['tone']),
              ),
            );
          }
        }
        storeCells = parsed;
      }
    }
    return PluginHeatGridWidget(
      node: node,
      serverId: PluginTargetScope.maybeOf(context),
      storeCells: storeCells,
    );
  }
}

final class BoundKvRow extends ConsumerWidget {
  final String sessionId;
  final PluginUiKvRow node;

  const BoundKvRow({super.key, required this.sessionId, required this.node});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final val = node.valueKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.valueKey!))).value
                  ?.toString() ??
              node.value)
        : node.value;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          Text(node.label, style: UIs.text12Grey),
          Expanded(
            child: Text(
              val,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                fontFamily: node.monospace ? 'monospace' : null,
                color: Theme.of(context).colorScheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

final class BoundStat extends ConsumerWidget {
  final String sessionId;
  final PluginUiStat node;

  const BoundStat({super.key, required this.sessionId, required this.node});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final val = node.valueKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.valueKey!))).value
                  ?.toString() ??
              node.value)
        : node.value;
    final delta = node.deltaKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.deltaKey!))).value
                  ?.toString() ??
              node.delta)
        : node.delta;
    return StatTile(
      label: node.label,
      value: val,
      subtitle: delta,
      valueColor: resolvePluginUiAccent(context, node.tone),
    );
  }
}

final class BoundBadge extends ConsumerWidget {
  final String sessionId;
  final PluginUiBadge node;

  const BoundBadge({super.key, required this.sessionId, required this.node});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = node.textKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.textKey!))).value
                  ?.toString() ??
              node.text)
        : node.text;
    return Align(
      alignment: Alignment.centerLeft,
      widthFactor: 1.0,
      child: StatusChip(
        text: text,
        icon: node.icon == null ? null : resolvePluginUiIcon(node.icon!),
        color: resolvePluginUiAccent(context, node.tone),
      ),
    );
  }
}

final class BoundText extends ConsumerWidget {
  final String sessionId;
  final PluginUiText node;

  const BoundText({super.key, required this.sessionId, required this.node});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = node.textKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.textKey!))).value
                  ?.toString() ??
              node.text)
        : node.text;
    final base = switch (node.style) {
      'title' => Theme.of(context).textTheme.titleMedium,
      'headline' => Theme.of(context).textTheme.titleLarge,
      'caption' => UIs.text12Grey,
      _ => Theme.of(context).textTheme.bodyMedium,
    };
    return Text(
      text,
      style: (base ?? const TextStyle()).copyWith(
        fontFamily: node.monospace ? 'monospace' : null,
        color: node.tone == null
            ? null
            : resolvePluginUiTone(context, node.tone),
      ),
    );
  }
}

final class BoundLogView extends ConsumerWidget {
  final String sessionId;
  final PluginUiLogView node;

  const BoundLogView({super.key, required this.sessionId, required this.node});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    List<String> lines = node.lines;
    if (node.linesKey != null) {
      final raw = ref
          .watch(pluginValueProvider((sessionId, node.linesKey!)))
          .value;
      if (raw is List<Object?>) {
        lines = [for (final e in raw) e?.toString() ?? ''];
      }
    }
    return LogBox(
      text: lines.join('\n'),
      maxHeight: 220,
    );
  }
}

final class BoundProgress extends ConsumerWidget {
  final String sessionId;
  final PluginUiProgress node;

  const BoundProgress({super.key, required this.sessionId, required this.node});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final raw = node.valueKey != null
        ? ref.watch(pluginValueProvider((sessionId, node.valueKey!))).value
        : node.value;
    final value = safeRatio(raw);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        if (node.label != null) Text(node.label!, style: UIs.text12Grey),
        ProgressLine(value: value),
      ],
    );
  }
}

final class BoundSectionHeader extends ConsumerWidget {
  final String sessionId;
  final PluginUiSectionHeader node;

  const BoundSectionHeader({
    super.key,
    required this.sessionId,
    required this.node,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = node.countKey != null
        ? ref.watch(pluginValueProvider((sessionId, node.countKey!))).value
        : null;
    return SectionHeader(
      label: node.label,
      meta: count?.toString(),
    );
  }
}

final class BoundBanner extends ConsumerWidget {
  final String sessionId;
  final PluginUiBanner node;
  final PluginActionDispatcher dispatch;

  const BoundBanner({
    super.key,
    required this.sessionId,
    required this.node,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final title = node.titleKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.titleKey!))).value
                  ?.toString() ??
              node.title)
        : node.title;
    final trailing = node.trailingKey != null
        ? (ref.watch(pluginValueProvider((sessionId, node.trailingKey!))).value
                  ?.toString() ??
              node.trailing)
        : node.trailing;
    return NoticeBanner(
      icon: node.icon == null ? null : resolvePluginUiIcon(node.icon!),
      label: node.label,
      title: title,
      trailing: trailing,
      monospace: node.monospace,
      accent: resolvePluginUiAccent(context, node.tone ?? PluginUiTone.primary),
      onTap: node.action == null
          ? null
          : () => unawaited(dispatch(node.action!)),
    );
  }
}

final class BoundImage extends ConsumerWidget {
  final String sessionId;
  final PluginUiImage node;

  const BoundImage({super.key, required this.sessionId, required this.node});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scope = PluginTargetScope.scopeOf(context);
    final raw = node.srcKey != null
        ? ref.watch(pluginValueProvider((sessionId, node.srcKey!))).value
        : null;
    final src = raw is String && raw.isNotEmpty ? raw : node.src;
    return PluginImageWidget(
      src: src,
      pluginId: scope?.pluginId,
      pluginGeneration: scope?.pluginGeneration,
      allowNetwork: scope?.allowNetwork ?? false,
      httpAllow: scope?.httpAllow ?? const [],
      alt: node.alt,
      width: node.width,
      height: node.height,
      fit: resolvePluginImageFit(node.fit),
      radius: node.radius,
    );
  }
}
