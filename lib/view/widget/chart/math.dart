import 'dart:math' as math;
import 'dart:ui';

import 'package:server_box/view/widget/chart/window_gaps.dart';

/// A stretch of the window with nothing in it, and why.
///
/// The axis is the window that was asked for, so a window the samples do not
/// fill has to say so rather than let the line span it: a chart that joins
/// 09:37 to now through a four-minute hole draws a machine that was idle, and
/// one that compresses three stored hours into a 24-hour axis lies about what
/// it is showing.
typedef ChartBand = ({int from, int to, String label});

/// Opacity of horizontal grid lines for a given chrome [axis] level (`0..1`).
double chartGridLineAlpha(double axis) => 0.12 * axis.clamp(0.0, 1.0);

/// One line. Reads straight off a [StatusHistory] ring buffer, whose gaps are
/// `null` for "not measured at that sample" — those points are skipped rather
/// than plotted as 0, so an interface that only just appeared doesn't drag the
/// line down to the axis.
class HistorySeries {
  final String label;
  final Color color;
  final List<double?> values;

  const HistorySeries(this.label, this.color, this.values);

  /// Whether there is anything to draw.
  bool get hasSpots => values.any((e) => e != null && e.isFinite);

  /// Splits [values] into contiguous runs against [times] (or sample indices
  /// when [times] is empty), skipping `null` and non-finite entries and
  /// breaking at sample indices in [breaks] ([sampleBreaks]) — and also at
  /// `null`/non-finite samples when [breakOnNull] is true.
  List<List<Offset>> runsAgainst(
    List<int> times, {
    Set<int> breaks = const {},
    bool breakOnNull = false,
  }) => splitChartRuns(
    values,
    times,
    breaks: breaks,
    breakOnNull: breakOnNull,
  );

  double? get latest {
    for (var i = values.length - 1; i >= 0; i--) {
      final v = values[i];
      if (v != null && v.isFinite) return v;
    }
    return null;
  }
}

/// Splits [values] into contiguous runs of finite samples, skipping `null` and
/// non-finite entries and breaking on sample indices in [breaks] (and on
/// `null`/non-finite entries when [breakOnNull] is true).
List<List<Offset>> splitChartRuns(
  List<double?> values,
  List<int> times, {
  Set<int> breaks = const {},
  bool breakOnNull = false,
}) {
  final runs = <List<Offset>>[];
  var current = <Offset>[];
  var broken = false;
  final length = times.isEmpty
      ? values.length
      : math.min(values.length, times.length);
  for (var i = 0; i < length; i++) {
    broken = broken || breaks.contains(i);
    final v = values[i];
    if (v == null || !v.isFinite) {
      if (breakOnNull) broken = true;
      continue;
    }
    if (broken && current.isNotEmpty) {
      runs.add(current);
      current = <Offset>[];
    }
    broken = false;
    final x = times.isEmpty ? i.toDouble() : times[i].toDouble();
    current.add(Offset(x, v));
  }
  if (current.isNotEmpty) runs.add(current);
  return runs;
}

/// Builds a Fritsch–Carlson monotone cubic Hermite (PCHIP) spline through
/// [points].
///
/// Unlike Catmull-Rom splines, every segment is mathematically guaranteed to
/// stay within `[min(y0, y1), max(y0, y1)]` (no overshoot on plateaus like
/// `[50, 99, 99, 50]`), while preserving smooth C1 tangents across monotonic
/// climbs and drops without flat stair-stepping at interior points.
Path buildMonotoneSmoothPath(List<Offset> points) {
  final path = Path();
  final pts = <Offset>[
    for (final p in points)
      if (p.dx.isFinite && p.dy.isFinite) p,
  ];
  final n = pts.length;
  if (n == 0) return path;
  path.moveTo(pts.first.dx, pts.first.dy);
  if (n == 1) return path;
  if (n == 2) {
    path.lineTo(pts[1].dx, pts[1].dy);
    return path;
  }

  const minDx = 1e-9;
  final h = List<double>.filled(n - 1, 0.0);
  final delta = List<double>.filled(n - 1, 0.0);
  for (var i = 0; i < n - 1; i++) {
    final dx = pts[i + 1].dx - pts[i].dx;
    h[i] = dx;
    if (dx.isFinite && dx > minDx) {
      final d = (pts[i + 1].dy - pts[i].dy) / dx;
      delta[i] = d.isFinite ? d : 0.0;
    }
  }

  final m = List<double>.filled(n, 0.0);
  m[0] = delta[0];
  m[n - 1] = delta[n - 2];
  for (var i = 1; i < n - 1; i++) {
    final d0 = delta[i - 1];
    final d1 = delta[i];
    if (d0 * d1 <= 0 || h[i - 1] <= minDx || h[i] <= minDx) {
      m[i] = 0.0;
    } else {
      // Brodlie weighted harmonic mean preserves monotonicity on non-uniform X.
      final w1 = 2 * h[i] + h[i - 1];
      final w2 = h[i] + 2 * h[i - 1];
      final denom = w1 / d0 + w2 / d1;
      final slope = denom.isFinite && denom != 0 ? (w1 + w2) / denom : 0.0;
      m[i] = slope.isFinite ? slope : 0.0;
    }
  }

  // Enforce Fritsch–Carlson monotonicity condition on every segment.
  for (var i = 0; i < n - 1; i++) {
    final d = delta[i];
    if (d == 0.0 || !d.isFinite || h[i] <= minDx) {
      m[i] = 0.0;
      m[i + 1] = 0.0;
      continue;
    }
    var a = m[i] / d;
    var b = m[i + 1] / d;
    if (!a.isFinite || a < 0) {
      a = 0;
      m[i] = 0;
    }
    if (!b.isFinite || b < 0) {
      b = 0;
      m[i + 1] = 0;
    }
    final sq = a * a + b * b;
    if (!sq.isFinite) {
      m[i] = 0;
      m[i + 1] = 0;
    } else if (sq > 9.0) {
      final tau = 3.0 / math.sqrt(sq);
      m[i] = tau * a * d;
      m[i + 1] = tau * b * d;
    }
  }

  for (var i = 0; i < n - 1; i++) {
    final p0 = pts[i];
    final p1 = pts[i + 1];
    final dx = h[i];
    if (!dx.isFinite || dx <= minDx || !m[i].isFinite || !m[i + 1].isFinite) {
      path.lineTo(p1.dx, p1.dy);
      continue;
    }
    final third = dx / 3.0;
    final loY = math.min(p0.dy, p1.dy);
    final hiY = math.max(p0.dy, p1.dy);
    final rawC1y = p0.dy + m[i] * third;
    final rawC2y = p1.dy - m[i + 1] * third;
    if (!rawC1y.isFinite || !rawC2y.isFinite) {
      path.lineTo(p1.dx, p1.dy);
      continue;
    }
    final c1y = rawC1y.clamp(loY, hiY).toDouble();
    final c2y = rawC2y.clamp(loY, hiY).toDouble();
    path.cubicTo(p0.dx + third, c1y, p1.dx - third, c2y, p1.dx, p1.dy);
  }
  return path;
}

/// Builds a straight-segment polyline path through [points].
Path buildStraightChartPath(List<Offset> points) {
  final path = Path();
  var started = false;
  for (final p in points) {
    if (!p.dx.isFinite || !p.dy.isFinite) continue;
    if (!started) {
      path.moveTo(p.dx, p.dy);
      started = true;
    } else {
      path.lineTo(p.dx, p.dy);
    }
  }
  return path;
}

/// Axis coordinate window for a chart plot.
final class ChartViewport {
  final double minX;
  final double maxX;
  final double bottom;
  final double top;
  final double interval;

  const ChartViewport({
    required this.minX,
    required this.maxX,
    required this.bottom,
    required this.top,
    required this.interval,
  });

  static ChartViewport lerp(ChartViewport a, ChartViewport b, double t) {
    final k = t.clamp(0.0, 1.0);
    return ChartViewport(
      minX: a.minX + (b.minX - a.minX) * k,
      maxX: a.maxX + (b.maxX - a.maxX) * k,
      bottom: a.bottom + (b.bottom - a.bottom) * k,
      top: a.top + (b.top - a.top) * k,
      // Snap tick step at target so grid labels stay on clean round numbers.
      interval: b.interval,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ChartViewport &&
      other.minX == minX &&
      other.maxX == maxX &&
      other.bottom == bottom &&
      other.top == top &&
      other.interval == interval;

  @override
  int get hashCode => Object.hash(minX, maxX, bottom, top, interval);
}

/// The axis of a chart of what this app watched itself: from the first reading
/// it draws to the last sample taken.
///
/// [until] is the clock, given once the readings have stopped. That distance
/// is the one worth seeing, and it is the only time the axis runs past the
/// last sample.
({int from, int to})? watchedWindow(
  List<int> times,
  List<HistorySeries> series, {
  int? until,
}) {
  if (times.isEmpty) return null;
  int? from;
  for (final s in series) {
    final length = math.min(s.values.length, times.length);
    for (var i = 0; i < length; i++) {
      final v = s.values[i];
      if (v == null || !v.isFinite) continue;
      if (from == null || times[i] < from) from = times[i];
      break;
    }
  }
  if (from == null) return null;
  final last = times.last;
  return (from: from, to: until != null && until > last ? until : last);
}

/// Picks an axis whose ticks land on round numbers.
///
/// [binary] selects the progression. Byte rates are formatted in powers of
/// 1024, so stepping in multiples of 1024 gives "512 KB/s" instead of
/// "488.3 KB/s".
({double bottom, double top, double interval}) niceAxis({
  required double trough,
  required double peak,
  required bool binary,
  double? ceiling,
}) {
  final minInterval = binary ? 1.0 : 0.1;

  if (!peak.isFinite || !trough.isFinite) {
    return binary
        ? (bottom: 0.0, top: 1024.0, interval: 256.0)
        : (bottom: 0.0, top: 1.0, interval: 0.25);
  }

  final minData = math.min(trough, peak);
  final maxData = math.max(trough, peak);
  final rawSpan = maxData - minData;
  if (!rawSpan.isFinite) {
    return binary
        ? (bottom: 0.0, top: 1024.0, interval: 256.0)
        : (bottom: 0.0, top: 1.0, interval: 0.25);
  }

  const targetTicks = 4;
  var lo = minData;
  var hi = maxData;

  final minSpan = math.max(
    math.max(minData.abs(), maxData.abs()) * 0.1,
    minInterval * targetTicks,
  );
  if (rawSpan < minSpan) {
    final pad = (minSpan - rawSpan) / 2;
    lo -= pad;
    hi += pad;
    if (minData >= 0 && lo < 0) {
      hi -= lo;
      lo = 0;
    }
    if (ceiling != null && maxData <= ceiling && hi > ceiling) {
      lo -= hi - ceiling;
      hi = ceiling;
    }
  }

  final raw = (hi - lo) / targetTicks;
  final fallbackTop = ceiling ?? 100.0;
  if (!lo.isFinite || !hi.isFinite || !raw.isFinite || raw <= 0) {
    return (bottom: 0, top: fallbackTop, interval: fallbackTop / 4);
  }

  double interval;
  if (binary) {
    var unit = 1.0;
    while ((unit * 1024).isFinite && unit * 1024 <= raw) {
      unit *= 1024;
    }
    const steps = [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024];
    final norm = raw / unit;
    interval = steps.firstWhere((s) => s >= norm, orElse: () => 1024) * unit;
  } else {
    final exp = (math.log(raw) / math.ln10).floorToDouble();
    final mag = math.pow(10, exp).toDouble();
    if (!mag.isFinite || mag <= 0) {
      return (bottom: 0, top: fallbackTop, interval: fallbackTop / 4);
    }
    const steps = [1.0, 2.0, 2.5, 5.0, 10.0];
    final norm = raw / mag;
    interval = steps.firstWhere((s) => s >= norm, orElse: () => 10.0) * mag;
  }
  if (interval < minInterval) interval = minInterval;
  if (!interval.isFinite || interval <= 0) {
    return (bottom: 0, top: fallbackTop, interval: fallbackTop / 4);
  }

  var bottom = (lo / interval).floorToDouble() * interval;
  if (minData >= 0 && bottom < 0) bottom = 0;
  var top = (hi / interval).ceilToDouble() * interval;
  if (ceiling != null && maxData <= ceiling && top > ceiling) top = ceiling;
  if (top <= bottom) top = bottom + interval;
  if (!bottom.isFinite || !top.isFinite || !interval.isFinite || interval <= 0) {
    return (bottom: 0, top: fallbackTop, interval: fallbackTop / 4);
  }
  return (bottom: bottom, top: top, interval: interval);
}

/// Width to reserve for the left axis, from the labels it will actually draw.
double axisWidth(
  double bottom,
  double top,
  double interval,
  String Function(double) format, {
  double textScale = 1.0,
}) {
  if (!bottom.isFinite || !top.isFinite || !interval.isFinite || interval <= 0) {
    return 44.0;
  }
  final scale = textScale.isFinite && textScale > 0 ? textScale : 1.0;
  var longest = 0;
  for (var ticks = 0; ticks < 32; ticks++) {
    var v = bottom + ticks * interval;
    if (!v.isFinite || v > top + interval / 2) break;
    if (v.abs() < interval * 1e-9) v = 0.0;
    final len = format(v).length;
    if (len > longest) longest = len;
  }
  return (longest * 7.0 * scale + 10).clamp(32.0, 96.0);
}

/// Computes the target [ChartViewport] from prepared [seriesRuns] and optional
/// [window].
ChartViewport computeChartViewport({
  required List<List<List<Offset>>> seriesRuns,
  required bool binaryScale,
  double? ceiling,
  ({int from, int to})? window,
}) {
  var peak = double.negativeInfinity;
  var trough = double.infinity;
  var dataMinX = double.infinity;
  var dataMaxX = double.negativeInfinity;
  double? firstX;
  var allSameX = true;

  for (final runs in seriesRuns) {
    for (final run in runs) {
      for (final pt in run) {
        if (pt.dy > peak) peak = pt.dy;
        if (pt.dy < trough) trough = pt.dy;
        if (pt.dx < dataMinX) dataMinX = pt.dx;
        if (pt.dx > dataMaxX) dataMaxX = pt.dx;
        if (firstX == null) {
          firstX = pt.dx;
        } else if (pt.dx != firstX) {
          allSameX = false;
        }
      }
    }
  }

  final scale = niceAxis(
    trough: trough,
    peak: peak,
    binary: binaryScale,
    ceiling: ceiling,
  );

  double minX;
  double maxX;
  if (window != null && window.to > window.from) {
    minX = window.from.toDouble();
    maxX = window.to.toDouble();
  } else if (allSameX && firstX != null) {
    minX = firstX - 1;
    maxX = firstX + 1;
  } else if (dataMinX.isFinite && dataMaxX.isFinite && dataMaxX > dataMinX) {
    minX = dataMinX;
    maxX = dataMaxX;
  } else {
    minX = 0;
    maxX = 1;
  }

  return ChartViewport(
    minX: minX,
    maxX: maxX,
    bottom: scale.bottom,
    top: scale.top,
    interval: scale.interval,
  );
}
