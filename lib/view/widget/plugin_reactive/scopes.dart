import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';

typedef PluginActionDispatcher =
    Future<void> Function(
      PluginUiActionSpec action, {
      Map<String, Object?>? row,
    });

double clampReactiveSpacing(double? raw, {required double fallback}) =>
    raw != null && raw.isFinite ? raw.clamp(0.0, 64.0) : fallback;

Widget sliverWithBottomGap(Widget sliver, double gap) =>
    gap.isFinite && gap > 0
        ? SliverPadding(padding: EdgeInsets.only(bottom: gap), sliver: sliver)
        : sliver;

bool rowShouldExpand(PluginUiNode node) =>
    node is PluginUiStat ||
    node is PluginUiInput ||
    node is PluginUiSearchBar ||
    node is PluginUiSelect ||
    node is PluginUiProgress ||
    node is PluginUiSparkline;

List<double>? parseNumericList(Object? raw) {
  if (raw is! List<Object?>) return null;
  final out = <double>[];
  for (final item in raw) {
    if (item is num && item.toDouble().isFinite) {
      out.add(item.toDouble());
    }
  }
  if (out.length > 300) {
    return out.sublist(out.length - 300);
  }
  return out;
}

bool isTruthyValue(Object? v) => switch (v) {
  null => false,
  final bool b => b,
  final num n => n != 0 && n.isFinite,
  final String s => s.isNotEmpty,
  final List<Object?> l => l.isNotEmpty,
  final Map<Object?, Object?> m => m.isNotEmpty,
  _ => true,
};

bool matchesPluginCond(PluginUiCond n, Object? val) => n.hasEquals
    ? val == n.equals
    : (n.truthy != null ? isTruthyValue(val) == n.truthy : isTruthyValue(val));

double? safeRatio(Object? raw) {
  double? v;
  if (raw is num) {
    v = raw.toDouble();
  } else if (raw is String) {
    v = double.tryParse(raw);
  }
  if (v == null || !v.isFinite) return null;
  return v.clamp(0.0, 1.0);
}

/// Infers subtle semantic chip tone from common status strings emitted by
/// plugins (matching `ReadoutVerdict` / `ServerDetailPage` visual rhythm).
PluginUiTone? inferBadgeTone(String text) {
  final lower = text.trim().toLowerCase();
  if (lower.isEmpty) return null;
  if (lower.contains('fail') ||
      lower.contains('error') ||
      lower.contains('crit') ||
      lower.startsWith('deny') ||
      lower.startsWith('reject')) {
    return PluginUiTone.danger;
  }
  if (lower.contains('warn') ||
      lower.contains('degrad') ||
      lower.startsWith('limit') ||
      lower.contains('pending')) {
    return PluginUiTone.warning;
  }
  if (lower == 'running' ||
      lower == 'active' ||
      lower == 'enabled' ||
      lower == 'ok' ||
      lower == 'healthy' ||
      lower == 'completed' ||
      lower.startsWith('smart ok') ||
      lower.startsWith('allow') ||
      lower.startsWith('passed')) {
    return PluginUiTone.success;
  }
  return null;
}

final class PluginTargetScope extends InheritedWidget {
  final String? serverId;
  final String? pluginId;
  final BigInt? pluginGeneration;
  final bool allowNetwork;
  final List<String> httpAllow;

  const PluginTargetScope({
    super.key,
    required this.serverId,
    this.pluginId,
    this.pluginGeneration,
    this.allowNetwork = false,
    this.httpAllow = const [],
    required super.child,
  });

  static PluginTargetScope? scopeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PluginTargetScope>();

  static String? maybeOf(BuildContext context) => scopeOf(context)?.serverId;

  @override
  bool updateShouldNotify(PluginTargetScope oldWidget) =>
      serverId != oldWidget.serverId ||
      pluginId != oldWidget.pluginId ||
      pluginGeneration != oldWidget.pluginGeneration ||
      allowNetwork != oldWidget.allowNetwork ||
      !listEquals(httpAllow, oldWidget.httpAllow);
}

/// Signals that descendant form controls (`Input`, `InputDropdown`) already sit
/// inside a [CardX] so they use `noWrap: true` instead of nesting a
/// second `CardX`.
final class PluginCardScope extends InheritedWidget {
  const PluginCardScope({super.key, required super.child});

  static bool isInsideCard(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PluginCardScope>() != null;

  @override
  bool updateShouldNotify(PluginCardScope oldWidget) => false;
}

final class RecessedFieldFrame extends StatelessWidget {
  final Widget child;

  const RecessedFieldFrame({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: scheme.onSurface.withValues(alpha: 0.035),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.25),
          width: 0.8,
        ),
      ),
      child: child,
    );
  }
}
