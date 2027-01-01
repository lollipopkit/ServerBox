import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:server_box/view/widget/chart/math.dart';

/// Prepared data for one plotted series.
final class ChartSeriesPlot {
  final String label;
  final Color color;
  final List<List<Offset>> runs;

  const ChartSeriesPlot({
    required this.label,
    required this.color,
    required this.runs,
  });

  /// All plotted points flattened across runs.
  Iterable<Offset> get points => runs.expand((r) => r);

  /// Whether at least one run has a lone point (drawn as a dot).
  bool get hasLonePoint => runs.any((r) => r.length == 1);
}

/// Immutable plot model shared by painting, interaction, and tests.
final class MetricChartPlotData {
  final List<ChartSeriesPlot> series;
  final ChartViewport viewport;
  final double axis;
  final double gutter;
  final bool smooth;
  final bool areaFill;
  final bool showEndDot;
  final bool showShortRunDots;
  final String Function(double) format;
  final String Function(double x)? formatX;
  final TextStyle tooltipFont;

  const MetricChartPlotData({
    required this.series,
    required this.viewport,
    required this.axis,
    required this.gutter,
    required this.smooth,
    required this.areaFill,
    required this.showEndDot,
    this.showShortRunDots = false,
    required this.format,
    this.formatX,
    required this.tooltipFont,
  });

  double get minX => viewport.minX;
  double get maxX => viewport.maxX;
  double get bottom => viewport.bottom;
  double get top => viewport.top;
  double get interval => viewport.interval;
  double get gridAlpha => chartGridLineAlpha(axis);

  /// Whether any dot is drawn (lone sample, [showEndDot], or [showShortRunDots]).
  bool get showsDots =>
      showEndDot ||
      series.any((s) => s.hasLonePoint) ||
      (showShortRunDots &&
          series.any((s) => s.runs.any((r) => r.length <= 2)));

  /// Tooltip text style inheriting only the theme's font families.
  TextStyle get tooltipTextStyle => TextStyle(
    fontFamily: tooltipFont.fontFamily,
    fontFamilyFallback: tooltipFont.fontFamilyFallback,
    fontSize: 11,
    fontWeight: FontWeight.w600,
    color: Colors.white,
  );
}

/// One tooltip entry resolved at the active pointer X.
typedef ChartTooltipItem = ({
  String label,
  Color color,
  double x,
  double y,
  double value,
});

/// Resolved tooltip geometry and entries for a pointer position.
typedef ChartTooltipSelection = ({
  double anchorX,
  double anchorY,
  double dataX,
  List<ChartTooltipItem> items,
});

/// Resolves the nearest plotted samples to [localX] (relative to the plot area,
/// excluding the left axis gutter).
ChartTooltipSelection? resolveChartTooltip({
  required MetricChartPlotData data,
  required ChartViewport viewport,
  required double localX,
  required double plotWidth,
  required double plotHeight,
  List<ChartSeriesPlot>? seriesOverride,
}) {
  final spanX = viewport.maxX - viewport.minX;
  final spanY = viewport.top - viewport.bottom;
  if (plotWidth <= 0 ||
      plotHeight <= 0 ||
      !spanX.isFinite ||
      spanX <= 0 ||
      !spanY.isFinite ||
      spanY <= 0) {
    return null;
  }

  final activeSeries = seriesOverride ?? data.series;
  final clampedLocalX = localX.clamp(0.0, plotWidth);
  final targetX = viewport.minX + (clampedLocalX / plotWidth) * spanX;
  double? bestX;
  var bestDist = double.infinity;

  for (final s in activeSeries) {
    for (final run in s.runs) {
      for (final pt in run) {
        final px = ((pt.dx - viewport.minX) / spanX) * plotWidth;
        if (px < -0.5 || px > plotWidth + 0.5) continue;
        final dist = (pt.dx - targetX).abs();
        if (dist < bestDist) {
          bestDist = dist;
          bestX = pt.dx;
        }
      }
    }
  }
  if (bestX == null) return null;

  // All series share the same `times` axis, so match only samples at the exact
  // same instant (floating-point tolerance) so indicators stay aligned on the
  // vertical guide and missing samples are never substituted with distant ones.
  const tol = 1e-6;
  final items = <ChartTooltipItem>[];
  var sumY = 0.0;
  for (final s in activeSeries) {
    Offset? match;
    var matchDist = double.infinity;
    for (final run in s.runs) {
      for (final pt in run) {
        final px = ((pt.dx - viewport.minX) / spanX) * plotWidth;
        if (px < -0.5 || px > plotWidth + 0.5) continue;
        final d = (pt.dx - bestX).abs();
        if (d <= tol && d < matchDist) {
          matchDist = d;
          match = pt;
        }
      }
    }
    if (match == null) continue;
    final px = ((match.dx - viewport.minX) / spanX) * plotWidth;
    final py = (1.0 - (match.dy - viewport.bottom) / spanY) * plotHeight;
    if (!px.isFinite || !py.isFinite) continue;
    sumY += py.clamp(0.0, plotHeight);
    items.add((
      label: s.label,
      color: s.color,
      x: px,
      y: py,
      value: match.dy,
    ));
  }
  if (items.isEmpty) return null;
  final anchorX = (((bestX - viewport.minX) / spanX) * plotWidth).clamp(
    0.0,
    plotWidth,
  );
  return (
    anchorX: anchorX,
    anchorY: (sumY / items.length).clamp(0.0, plotHeight),
    dataX: bestX,
    items: items,
  );
}

/// Paints the axis, grid lines, curves/polylines, area fill, and dots on a
/// single canvas. When [animation] is provided, viewport transitions repaint
/// directly on the canvas without rebuilding any Flutter widgets.
class MetricChartPainter extends CustomPainter {
  MetricChartPainter({
    required this.data,
    required this.labelStyle,
    required this.textScaler,
    this.fromViewport,
    this.transitionSeries,
    this.animation,
  }) : super(repaint: animation);

  final MetricChartPlotData data;
  final TextStyle labelStyle;
  final TextScaler textScaler;
  final ChartViewport? fromViewport;

  /// Optional series list carrying leading off-window points during a forward
  /// slide so the left edge never flashes a 1-slot gap before settling.
  final List<ChartSeriesPlot>? transitionSeries;
  final ValueListenable<double>? animation;

  bool get _isAnimating =>
      fromViewport != null && animation != null && animation!.value < 1.0;

  ChartViewport get currentViewport {
    if (!_isAnimating) return data.viewport;
    return ChartViewport.lerp(fromViewport!, data.viewport, animation!.value);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final vp = currentViewport;
    final gutter = math.min(data.gutter, size.width);
    final plotWidth = size.width - gutter;
    if (plotWidth <= 0) return;

    if (data.axis > 0) {
      _paintAxisAndGrid(canvas, size, vp, gutter);
    }
    _paintSeries(canvas, size, vp, gutter, plotWidth);
  }

  void _paintAxisAndGrid(
    Canvas canvas,
    Size size,
    ChartViewport vp,
    double gutter,
  ) {
    final spanY = vp.top - vp.bottom;
    final interval = vp.interval;
    if (!spanY.isFinite || spanY <= 0 || !interval.isFinite || interval <= 0) {
      return;
    }

    final gridPaint = Paint()
      ..color = const Color(0xFF585B5E).withValues(alpha: data.gridAlpha)
      ..strokeWidth = 1.0;

    final tickYs = <({double v, double y})>[];
    // Draw ticks snapped to `data.viewport` target bounds so labels remain
    // round numbers even during a 280ms Y-axis transition.
    final baseBottom = data.viewport.bottom;
    final baseTop = data.viewport.top;
    for (var ticks = 0; ticks < 32; ticks++) {
      var v = baseBottom + ticks * interval;
      if (!v.isFinite || v > baseTop + interval * 1e-6) break;
      if (v.abs() < interval * 1e-9) v = 0.0;
      final frac = (v - vp.bottom) / spanY;
      if (frac < -1e-4 || frac > 1.0 + 1e-4) continue;
      final y = size.height * (1.0 - frac.clamp(0.0, 1.0));
      canvas.drawLine(Offset(gutter, y), Offset(size.width, y), gridPaint);
      if (gutter > 4) {
        tickYs.add((v: v, y: y));
      }
    }

    if (tickYs.isNotEmpty) {
      canvas.save();
      canvas.clipRect(
        Rect.fromLTWH(0, -16, math.max(0.0, gutter - 4), size.height + 32),
      );
      for (final tick in tickYs) {
        final tp = TextPainter(
          text: TextSpan(text: data.format(tick.v), style: labelStyle),
          textDirection: TextDirection.ltr,
          textScaler: textScaler,
          maxLines: 1,
        )..layout();
        final x = math.max(0.0, gutter - 8 - tp.width);
        tp.paint(canvas, Offset(x, tick.y - tp.height / 2));
        tp.dispose();
      }
      canvas.restore();
    }
  }

  void _paintSeries(
    Canvas canvas,
    Size size,
    ChartViewport vp,
    double gutter,
    double plotWidth,
  ) {
    final spanX = vp.maxX - vp.minX;
    final spanY = vp.top - vp.bottom;
    if (!spanX.isFinite || spanX <= 0 || !spanY.isFinite || spanY <= 0) {
      return;
    }

    final animating = _isAnimating;
    final padX = animating ? 0.0 : 4.0;
    canvas.save();
    canvas.clipRect(
      Rect.fromLTRB(
        gutter - padX,
        -3,
        gutter + plotWidth + padX,
        size.height + 3,
      ),
    );

    double xFor(double x) => gutter + ((x - vp.minX) / spanX) * plotWidth;
    double yFor(double y) => (1.0 - (y - vp.bottom) / spanY) * size.height;

    final activeSeries = (animating ? transitionSeries : null) ?? data.series;
    final singleSeries = activeSeries.length == 1;

    for (final s in activeSeries) {
      if (s.runs.isEmpty) continue;
      final color = s.color;
      final stroke = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;

      final fillPaint = singleSeries && data.areaFill
          ? (Paint()
              ..shader = LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  color.withValues(alpha: 0.20),
                  color.withValues(alpha: 0.0),
                ],
              ).createShader(
                Rect.fromLTWH(gutter, 0, plotWidth, size.height),
              ))
          : null;

      Paint? dotPaint;
      List<Offset>? lastRunPts;

      for (final run in s.runs) {
        if (run.isEmpty) continue;
        final pts = [for (final pt in run) Offset(xFor(pt.dx), yFor(pt.dy))];
        lastRunPts = pts;
        if (pts.length == 1) {
          dotPaint ??= Paint()..color = color;
          canvas.drawCircle(pts.first, data.showEndDot ? 2.6 : 2.0, dotPaint);
          continue;
        }
        final path = data.smooth
            ? buildMonotoneSmoothPath(pts)
            : buildStraightChartPath(pts);
        if (fillPaint != null) {
          final area = Path.from(path)
            ..lineTo(pts.last.dx, size.height)
            ..lineTo(pts.first.dx, size.height)
            ..close();
          canvas.drawPath(area, fillPaint);
        }
        canvas.drawPath(path, stroke);
        if (data.showShortRunDots && pts.length == 2) {
          dotPaint ??= Paint()..color = color;
          canvas.drawCircle(pts.first, 2.0, dotPaint);
          canvas.drawCircle(pts.last, 2.0, dotPaint);
        }
      }

      if (data.showEndDot && lastRunPts != null && lastRunPts.length > 1) {
        dotPaint ??= Paint()..color = color;
        canvas.drawCircle(lastRunPts.last, 2.6, dotPaint);
      }
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(MetricChartPainter old) =>
      old.data.viewport != data.viewport ||
      old.data.axis != data.axis ||
      old.data.gutter != data.gutter ||
      old.data.smooth != data.smooth ||
      old.data.areaFill != data.areaFill ||
      old.data.showEndDot != data.showEndDot ||
      old.data.showShortRunDots != data.showShortRunDots ||
      old.data.format != data.format ||
      old.data.formatX != data.formatX ||
      old.labelStyle != labelStyle ||
      old.textScaler != textScaler ||
      old.fromViewport != fromViewport ||
      old.animation != animation ||
      !_sameSeries(
        old.transitionSeries ?? old.data.series,
        transitionSeries ?? data.series,
      ) ||
      !_sameSeries(old.data.series, data.series);

  static bool _sameSeries(
    List<ChartSeriesPlot> a,
    List<ChartSeriesPlot> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].color != b[i].color || a[i].runs.length != b[i].runs.length) {
        return false;
      }
      for (var r = 0; r < a[i].runs.length; r++) {
        final ra = a[i].runs[r];
        final rb = b[i].runs[r];
        if (ra.length != rb.length) return false;
        for (var p = 0; p < ra.length; p++) {
          if (ra[p] != rb[p]) return false;
        }
      }
    }
    return true;
  }
}

/// Paints the vertical guide line and highlighted point markers for an active
/// tooltip selection.
class ChartTooltipIndicatorPainter extends CustomPainter {
  ChartTooltipIndicatorPainter({
    required this.anchorX,
    required this.items,
    required this.dotBorderColor,
  });

  final double anchorX;
  final List<ChartTooltipItem> items;
  final Color dotBorderColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    canvas.save();
    canvas.clipRect(Rect.fromLTRB(-5, -5, size.width + 5, size.height + 5));

    final linePaint = Paint()
      ..color = const Color(0xFF585B5E).withValues(alpha: 0.35)
      ..strokeWidth = 1.0;
    canvas.drawLine(
      Offset(anchorX, 0),
      Offset(anchorX, size.height),
      linePaint,
    );

    final borderPaint = Paint()
      ..color = dotBorderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;

    for (final item in items) {
      if (!item.x.isFinite || !item.y.isFinite) continue;
      if (item.y < -5 || item.y > size.height + 5) continue;
      final center = Offset(item.x, item.y);
      canvas.drawCircle(center, 4.0, Paint()..color = item.color);
      canvas.drawCircle(center, 4.0, borderPaint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(ChartTooltipIndicatorPainter old) {
    if (old.anchorX != anchorX ||
        old.dotBorderColor != dotBorderColor ||
        old.items.length != items.length) {
      return true;
    }
    for (var i = 0; i < items.length; i++) {
      if (old.items[i] != items[i]) return true;
    }
    return false;
  }
}

/// Positions a tooltip bubble above [anchorY] (flipping below when cramped)
/// while clamping horizontally and vertically inside the plot bounds.
class ChartTooltipLayoutDelegate extends SingleChildLayoutDelegate {
  const ChartTooltipLayoutDelegate({
    required this.anchorX,
    required this.anchorY,
  });

  final double anchorX;
  final double anchorY;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final maxX = math.max(0.0, size.width - childSize.width);
    final maxY = math.max(0.0, size.height - childSize.height);
    final dx = (anchorX - childSize.width / 2).clamp(0.0, maxX);
    var dy = anchorY - childSize.height - 10;
    if (dy < 0) dy = anchorY + 10;
    dy = dy.clamp(0.0, maxY);
    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(ChartTooltipLayoutDelegate old) =>
      old.anchorX != anchorX || old.anchorY != anchorY;
}
