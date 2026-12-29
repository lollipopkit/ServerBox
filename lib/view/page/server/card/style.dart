import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/server/chart/math.dart';
import 'package:server_box/view/page/server/detail/window_gaps.dart';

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

/// Position of a row inside a contiguous rows-density group so adjacent rows
/// can merge visually into a single rounded [CardX] container.
enum RowCardPosition {
  single,
  first,
  middle,
  last;

  static RowCardPosition of(int index, int length) {
    if (length <= 1) return single;
    if (index <= 0) return first;
    if (index >= length - 1) return last;
    return middle;
  }

  bool get isFirst => this == single || this == first;
  bool get isLast => this == single || this == last;

  BorderRadius get rowRadius => switch (this) {
    single => CardX.borderRadius,
    first => const BorderRadius.vertical(top: Radius.circular(13)),
    middle => BorderRadius.zero,
    last => const BorderRadius.vertical(bottom: Radius.circular(13)),
  };
}

/// Lightweight single-hue rounded progress bar used across overview, cards,
/// rows, and grid tiles.
class MiniProgressBar extends StatelessWidget {
  const MiniProgressBar({
    super.key,
    required this.value,
    this.height = 3.5,
    this.color,
    this.backgroundColor,
    this.over = false,
    this.stale = false,
  });

  /// Fraction 0..1.
  final double value;
  final double height;
  final Color? color;
  final Color? backgroundColor;
  final bool over;
  final bool stale;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fill = stale
        ? StatePalette.idle
        : over
        ? StatePalette.warn
        : (color ?? ChartPalette.accent);
    final clamped = value.clamp(0.0, 1.0);

    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: Container(
        height: height,
        color: backgroundColor ?? scheme.surfaceContainerHighest,
        alignment: Alignment.centerLeft,
        child: clamped > 0
            ? FractionallySizedBox(
                widthFactor: clamped,
                child: Container(color: fill),
              )
            : null,
      ),
    );
  }
}

/// Compact vector sparkline painted directly on a [CustomPaint] canvas so dozens
/// of grid tiles stay cheap to lay out and repaint.
class MiniSparkline extends StatelessWidget {
  const MiniSparkline({
    super.key,
    required this.samples,
    required this.color,
    this.strokeWidth = 1.6,
    this.fill = false,
    this.showEndDot = false,
    this.maxSamples = 16,
    this.ceiling = 100.0,
    this.binary = false,
    this.times,
    this.timeWindow,
    this.smooth,
  });

  final List<double?> samples;
  final Color color;
  final double strokeWidth;
  final bool fill;
  final bool showEndDot;

  /// Maximum trailing samples to render; `null` draws the entire [samples]
  /// sequence so the sparkline matches a full-window companion chart.
  final int? maxSamples;
  final double? ceiling;
  final bool binary;

  /// Optional epoch-ms timestamps aligned with [samples]. When provided, points
  /// are placed proportionally along [timeWindow] (or the active span) just
  /// like [MetricChart].
  final List<int>? times;
  final ({int from, int to})? timeWindow;
  final bool? smooth;

  /// Whether the slice actually painted by [MiniSparkline] contains at least
  /// one finite sample.
  static bool hasDrawableSamples(
    List<double?> samples, [
    int? maxSamples = 16,
  ]) => hasDrawableSamplesIn(samples, maxSamples: maxSamples);

  /// Same as [hasDrawableSamples], also accounting for optional [times] length
  /// alignment when timestamps are supplied.
  static bool hasDrawableSamplesIn(
    List<double?> samples, {
    int? maxSamples = 16,
    List<int>? times,
  }) {
    final (start, end) = _MiniSparklinePainter._sliceBounds(
      samples,
      maxSamples,
      times,
    );
    for (var i = start; i < end; i++) {
      final v = samples[i];
      if (v != null && v.isFinite) return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    Widget paint(bool isSmooth) => RepaintBoundary(
      child: CustomPaint(
        painter: _MiniSparklinePainter(
          samples: samples,
          color: color,
          strokeWidth: strokeWidth,
          fill: fill,
          showEndDot: showEndDot,
          maxSamples: maxSamples,
          ceiling: ceiling,
          binary: binary,
          times: times,
          timeWindow: timeWindow,
          smooth: isSmooth,
        ),
        size: Size.infinite,
      ),
    );

    if (smooth != null || !getIt.isRegistered<SettingStore>()) {
      return paint(smooth ?? true);
    }
    return Stores.setting.smoothChart.listenable().listenVal(paint);
  }
}

class _MiniSparklinePainter extends CustomPainter {
  _MiniSparklinePainter({
    required List<double?> samples,
    required this.color,
    required this.strokeWidth,
    required this.fill,
    required this.showEndDot,
    required int? maxSamples,
    required this.ceiling,
    required this.binary,
    required List<int>? times,
    required this.timeWindow,
    required this.smooth,
  }) : _tail = _extractTail(samples, maxSamples, times),
       _tailTimes = _extractTailTimes(samples, maxSamples, times);

  /// Finite samples in slice order, with missing/non-finite entries kept as
  /// `null`. Index-only sparklines break runs at `null`; timestamped sparklines
  /// follow `MetricChart` by skipping isolated `null`s and breaking only on
  /// [sampleBreaks].
  final List<double?> _tail;
  final List<int>? _tailTimes;
  final Color color;
  final double strokeWidth;
  final bool fill;
  final bool showEndDot;
  final double? ceiling;
  final bool binary;
  final ({int from, int to})? timeWindow;
  final bool smooth;

  static (int start, int end) _sliceBounds(
    List<double?> samples,
    int? limit,
    List<int>? times,
  ) {
    if (samples.isEmpty || (limit != null && limit <= 0)) return (0, 0);
    final end = times != null && times.isNotEmpty
        ? math.min(samples.length, times.length)
        : samples.length;
    final start = limit == null ? 0 : math.max(0, end - limit);
    return (start, end);
  }

  /// Snapshots the tail eagerly so in-place mutable buffers (such as
  /// `StatusHistory`'s `Fifo`) always trigger repaints when new polls land.
  static List<double?> _extractTail(
    List<double?> samples,
    int? limit,
    List<int>? times,
  ) {
    final (start, end) = _sliceBounds(samples, limit, times);
    if (end <= start) return const [];
    return [
      for (var i = start; i < end; i++)
        if (samples[i] case final v? when v.isFinite) v else null,
    ];
  }

  static List<int>? _extractTailTimes(
    List<double?> samples,
    int? limit,
    List<int>? times,
  ) {
    if (times == null || times.isEmpty) return null;
    final (start, end) = _sliceBounds(samples, limit, times);
    if (end <= start) return null;
    return [for (var i = start; i < end; i++) times[i]];
  }

  @override
  void paint(Canvas canvas, Size size) {
    final valid = _tail.nonNulls.toList();
    if (size.width <= 0 || size.height <= 0 || valid.isEmpty) return;

    final minRaw = valid.reduce(math.min);
    final peak = valid.reduce(math.max);
    final axis = niceAxis(
      trough: minRaw,
      peak: peak,
      binary: binary,
      ceiling: ceiling,
    );
    final minVal = axis.bottom;
    final maxVal = axis.top;
    final range = maxVal - minVal;
    if (!range.isFinite || range <= 0) return;

    final dotRadius = showEndDot ? 2.5 : 2.2;
    final padX = math.min(math.max(strokeWidth / 2, dotRadius), size.width / 4);
    final padY = math.min(2.5, size.height / 4);
    final plotW = math.max(1.0, size.width - padX * 2);
    final plotH = math.max(1.0, size.height - padY * 2);

    double yFor(double v) =>
        padY + (1 - ((v - minVal) / range).clamp(0.0, 1.0)) * plotH;

    final n = _tail.length;
    final tailTimes = _tailTimes;
    final runs = <List<Offset>>[];
    var minY = size.height;

    if (tailTimes != null && tailTimes.length == n) {
      final firstFinite = _tail.indexWhere((v) => v != null);
      final validWindow =
          timeWindow != null && timeWindow!.to > timeWindow!.from;
      final minX = (validWindow ? timeWindow!.from : tailTimes[firstFinite])
          .toDouble();
      final maxX = (validWindow ? timeWindow!.to : tailTimes.last).toDouble();
      final spanX = maxX - minX;
      double xForTime(double t) => spanX.isFinite && spanX > 0
          ? padX + ((t - minX) / spanX) * plotW
          : (padX + plotW).clamp(0.0, size.width);

      final rawRuns = splitChartRuns(
        _tail,
        tailTimes,
        breaks: sampleBreaks(tailTimes),
      );
      for (final rawRun in rawRuns) {
        final mapped = <Offset>[];
        for (final pt in rawRun) {
          final y = yFor(pt.dy);
          if (y < minY) minY = y;
          mapped.add(Offset(xForTime(pt.dx), y));
        }
        if (mapped.isNotEmpty) runs.add(mapped);
      }
    } else {
      double xForIndex(int i) =>
          n == 1 ? (padX + plotW).clamp(0.0, size.width) : padX + i * plotW / (n - 1);

      // Consecutive measured polls, each drawn on its own.
      var run = <Offset>[];
      for (var i = 0; i < n; i++) {
        final v = _tail[i];
        if (v == null) {
          if (run.isNotEmpty) runs.add(run);
          run = <Offset>[];
        } else {
          final y = yFor(v);
          if (y < minY) minY = y;
          run.add(Offset(xForIndex(i), y));
        }
      }
      if (run.isNotEmpty) runs.add(run);
    }
    if (runs.isEmpty) return;

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fillPaint = fill
        ? (Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                color.withValues(alpha: 0.20),
                color.withValues(alpha: 0.0),
              ],
            ).createShader(Rect.fromLTRB(0, minY, size.width, size.height)))
        : null;
    Paint? dotPaint;

    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width, size.height));
    for (final points in runs) {
      if (points.length == 1) {
        dotPaint ??= Paint()..color = color;
        final isEndDot =
            showEndDot && _tail.last != null && identical(points, runs.last);
        canvas.drawCircle(points.first, isEndDot ? 2.5 : 2.2, dotPaint);
        continue;
      }
      final path = smooth
          ? buildMonotoneSmoothPath(points)
          : buildStraightChartPath(points);
      if (fillPaint != null) {
        final area = Path.from(path)
          ..lineTo(points.last.dx, size.height)
          ..lineTo(points.first.dx, size.height)
          ..close();
        canvas.drawPath(area, fillPaint);
      }
      canvas.drawPath(path, stroke);
    }
    if (showEndDot && _tail.last != null && runs.last.length > 1) {
      dotPaint ??= Paint()..color = color;
      canvas.drawCircle(runs.last.last, 2.5, dotPaint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_MiniSparklinePainter old) =>
      old.color != color ||
      old.strokeWidth != strokeWidth ||
      old.fill != fill ||
      old.showEndDot != showEndDot ||
      old.ceiling != ceiling ||
      old.binary != binary ||
      old.smooth != smooth ||
      old.timeWindow != timeWindow ||
      !_sameValues(old._tail, _tail) ||
      !_sameInts(old._tailTimes, _tailTimes);

  static bool _sameValues(List<double?> a, List<double?> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _sameInts(List<int>? a, List<int>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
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
