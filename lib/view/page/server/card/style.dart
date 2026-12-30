import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';

/// Primary metric displayed as the headline readout on Status grid tiles.
enum ServerGridFocusKind {
  cpu(ServerMetricKind.cpu),
  mem(ServerMetricKind.mem),
  disk(ServerMetricKind.disk),
  temp(ServerMetricKind.temp);

  const ServerGridFocusKind(this.metricKind);

  final ServerMetricKind metricKind;

  String get label => switch (this) {
    cpu => 'CPU',
    mem => shortMetricName(libL10n.memory),
    disk => shortMetricName(libL10n.disk),
    temp => shortMetricName(libL10n.temperature),
  };

  static ServerGridFocusKind fromName(String? raw) =>
      values.firstWhereOrNull((e) => e.name == raw) ?? cpu;
}

abstract final class ServerGridFocusPref {
  static ServerGridFocusKind get current => getIt.isRegistered<SettingStore>()
      ? ServerGridFocusKind.fromName(Stores.setting.serverGridMetric.fetch())
      : ServerGridFocusKind.cpu;

  static void put(ServerGridFocusKind kind) {
    if (!getIt.isRegistered<SettingStore>()) return;
    Stores.setting.serverGridMetric.put(kind.name);
  }
}

final _tabularWidthCache = <Object, double>{};
final _tabularDigitRe = RegExp(r'[0-9]');
const _kTabularWidthCacheLimit = 192;

/// Measures single-line [text] width with a bounded cache shared across server
/// cards and overview meters.
///
/// When [style] enables tabular figures, digits 0–9 share identical advance
/// width and are normalized to `'0'` so live percentage/rate readouts hit the
/// cache instead of laying out a fresh [TextPainter] on every poll tick.
double cachedTabularTextWidth(
  String? text,
  TextStyle? style,
  TextScaler scaler,
) {
  if (text == null || text.isEmpty) return 0;
  final normalized =
      style?.fontFeatures != null && style!.fontFeatures!.isNotEmpty
      ? text.replaceAll(_tabularDigitRe, '0')
      : text;
  final fontSize = style?.fontSize ?? 14.0;
  final key = (
    normalized,
    fontSize,
    style?.fontWeight,
    style?.fontFamily,
    style?.letterSpacing,
    scaler.scale(fontSize),
  );
  if (_tabularWidthCache[key] case final cached?) return cached;
  final painter = TextPainter(
    text: TextSpan(text: normalized, style: style),
    textScaler: scaler,
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  final width = painter.width;
  painter.dispose();
  if (_tabularWidthCache.length >= _kTabularWidthCacheLimit) {
    _tabularWidthCache.remove(_tabularWidthCache.keys.first);
  }
  _tabularWidthCache[key] = width;
  return width;
}
