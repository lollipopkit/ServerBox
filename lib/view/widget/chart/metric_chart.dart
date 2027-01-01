import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/app/motion.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/widget/chart/math.dart';
import 'package:server_box/view/widget/chart/painter.dart';
import 'package:server_box/view/widget/chart/window_gaps.dart';

export 'package:server_box/view/widget/chart/math.dart';
export 'package:server_box/view/widget/chart/painter.dart';

/// One chart: the series drawn on its shared axis, and how to label that axis.
class MetricChartSpec {
  final List<HistorySeries> series;
  final String Function(double) format;

  /// The instant of each sample, shared by every series because they are
  /// index-aligned by construction. Empty plots against the sample index,
  /// which is what a chart with no window to honour wants.
  final List<int> times;

  /// The window the axis covers, whether or not the samples reach its edges.
  /// Null takes the extent of the data, as a chart with no [times] must.
  final ({int from, int to})? window;

  /// The stretches of [window] no sample falls in.
  final List<ChartBand> bands;

  /// How tall the plot is, which the focus card decides by how much room the
  /// window has: a shape is only readable in so little height.
  final double height;

  /// Whether [height] is the whole block rather than the plot.
  final bool fill;

  /// Whether the values are byte-based, so the axis should step in multiples
  /// of 1024 rather than of 10 — see [niceAxis].
  final bool binaryScale;

  /// How much of the chart's own chrome is drawn (`0..1`): the left scale,
  /// horizontal grid lines, outer label padding, and interactive tooltips.
  final double axis;

  /// Whether a single-series chart draws a vertical gradient wash under its
  /// line.
  final bool areaFill;

  /// Whether the newest sample point draws a terminal dot.
  final bool showEndDot;

  /// Whether `null` or non-finite samples break runs even when timestamps are
  /// uniformly spaced.
  final bool breakOnNull;

  /// Whether short runs (1–2 points) draw endpoint dots.
  final bool showShortRunDots;

  /// Optional secondary X-axis formatter displayed below tooltip values.
  final String Function(double x)? formatX;

  /// Optional explicit upper bound for the Y axis; falls back to `100` for
  /// percentage charts and auto-scales otherwise.
  final double? yMax;

  /// Whether live detail updates ease the viewport forward over 280ms.
  /// Disabled for static exports, multi-chart matrix grids, and reduced motion.
  final bool animate;

  /// When non-null, draws the legend even for a single rendered series unless
  /// that series' label is in this set (e.g. the card's own label or `Total`).
  final Set<String>? singleLegendExcept;

  /// Whether lines render with monotone cubic splines instead of straight
  /// segments. When null, reads [SettingStore.smoothChart].
  final bool? smooth;

  const MetricChartSpec({
    required this.series,
    required this.format,
    this.times = const [],
    this.window,
    this.bands = const [],
    this.binaryScale = false,
    this.height = 110,
    this.fill = false,
    this.axis = 1,
    this.areaFill = true,
    this.showEndDot = false,
    this.breakOnNull = false,
    this.showShortRunDots = false,
    this.formatX,
    this.yMax,
    this.animate = true,
    this.singleLegendExcept,
    this.smooth,
  });

  bool get hasData => series.any((s) => s.hasSpots);

  double? get ceiling => yMax ?? (format == ReadingFmt.pct ? 100 : null);
}

/// One chart plus the legend line carrying each series' latest value —
/// mirrors `monitor/frontend/src/components/LineChart.svelte`.
///
/// Uses a single lightweight `CustomPaint` renderer for both straight lines and
/// Fritsch–Carlson monotone cubic splines, with zero ticker overhead on card
/// sparklines (`axis < 1`) and short 280ms ease-out viewport transitions on
/// live detail charts.
class MetricChart extends StatelessWidget {
  const MetricChart(this.spec, {super.key});

  final MetricChartSpec spec;

  @override
  Widget build(BuildContext context) {
    final activeSeries = <HistorySeries>[];
    final activeRuns = <List<List<Offset>>>[];
    final breaks = sampleBreaks(spec.times);
    for (final s in spec.series) {
      final runs = s.runsAgainst(
        spec.times,
        breaks: breaks,
        breakOnNull: spec.breakOnNull,
      );
      if (runs.isEmpty) continue;
      activeSeries.add(s);
      activeRuns.add(runs);
    }
    if (activeSeries.isEmpty) return UIs.placeholder;

    final hasStore = getIt.isRegistered<SettingStore>();
    if (spec.smooth == null && hasStore) {
      return Stores.setting.smoothChart.listenable().listenVal(
        (smooth) => _buildBody(
          context,
          activeSeries: activeSeries,
          activeRuns: activeRuns,
          breaks: breaks,
          smooth: smooth,
        ),
      );
    }
    return _buildBody(
      context,
      activeSeries: activeSeries,
      activeRuns: activeRuns,
      breaks: breaks,
      smooth: spec.smooth ?? true,
    );
  }

  Widget _buildBody(
    BuildContext context, {
    required List<HistorySeries> activeSeries,
    required List<List<List<Offset>>> activeRuns,
    required Set<int> breaks,
    required bool smooth,
  }) {
    final clampedAxis = spec.axis.clamp(0.0, 1.0);
    final viewport = computeChartViewport(
      seriesRuns: activeRuns,
      binaryScale: spec.binaryScale,
      ceiling: spec.ceiling,
      window: spec.window,
    );
    final textScale = MediaQuery.textScalerOf(context).scale(12) / 12;
    final gutter =
        axisWidth(
          viewport.bottom,
          viewport.top,
          viewport.interval,
          spec.format,
          textScale: textScale,
        ) *
        clampedAxis;
    final data = MetricChartPlotData(
      series: [
        for (var i = 0; i < activeSeries.length; i++)
          ChartSeriesPlot(
            label: activeSeries[i].label,
            color: activeSeries[i].color,
            runs: activeRuns[i],
          ),
      ],
      viewport: viewport,
      axis: clampedAxis,
      gutter: gutter,
      smooth: smooth,
      areaFill: spec.areaFill,
      showEndDot: spec.showEndDot,
      showShortRunDots: spec.showShortRunDots,
      format: spec.format,
      formatX: spec.formatX,
      tooltipFont: Theme.of(context).textTheme.bodyMedium!,
    );

    final hasLegend =
        spec.axis >= 1 &&
        (activeSeries.length > 1 ||
            (activeSeries.length == 1 &&
                spec.singleLegendExcept != null &&
                !spec.singleLegendExcept!.contains(activeSeries.single.label)));

    final deferAnim =
        spec.animate &&
        clampedAxis >= 1 &&
        Scrollable.recommendDeferredLoadingForContext(context);
    final canAnimate =
        spec.animate &&
        clampedAxis >= 1 &&
        !deferAnim &&
        !spec.breakOnNull &&
        breaks.isEmpty &&
        spec.bands.isEmpty;

    final plot = RepaintBoundary(
      child: MetricChartPlot(
        data: data,
        bands: spec.bands,
        animate: canAnimate,
      ),
    );

    final body = Padding(
      padding: EdgeInsets.lerp(
        EdgeInsets.zero,
        EdgeInsets.fromLTRB(0, 15, 0, hasLegend ? 0 : 15),
        clampedAxis,
      )!,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          spec.fill ? Expanded(child: plot) : SizedBox(height: spec.height, child: plot),
          if (hasLegend) ...[
            UIs.height13,
            Wrap(
              spacing: 13,
              runSpacing: 3,
              children: [
                for (final s in activeSeries)
                  if (s.latest != null)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: s.color,
                            shape: BoxShape.circle,
                          ),
                        ),
                        UIs.width7,
                        Flexible(
                          child: Text(
                            s.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: UIs.text12Grey,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(spec.format(s.latest!), style: UIs.text12Grey),
                      ],
                    ),
              ],
            ),
          ],
        ],
      ),
    );
    return spec.fill ? SizedBox(height: spec.height, child: body) : body;
  }
}

/// Renders the plot area of a [MetricChart].
///
/// Static/card plots (`axis < 1` and `!animate`) render as a lightweight
/// stateless widget with zero `AnimationController` or motion-listener
/// overhead; interactive detail plots (`axis >= 1`) support hover/tap/long-press
/// tooltips and short 280ms ease-out viewport transitions on live updates.
class MetricChartPlot extends StatelessWidget {
  const MetricChartPlot({
    super.key,
    required this.data,
    this.bands = const [],
    this.animate = false,
  });

  final MetricChartPlotData data;
  final List<ChartBand> bands;
  final bool animate;

  @override
  Widget build(BuildContext context) {
    final Widget plot = data.axis >= 1
        ? _InteractiveMetricChartPlot(data: data, animate: animate)
        : _StaticMetricChartPlot(data: data);

    if (bands.isEmpty || data.maxX <= data.minX) return plot;
    return buildBandedChart(
      plot,
      bands: bands,
      minX: data.minX,
      maxX: data.maxX,
      axisWidth: data.gutter,
    );
  }
}

class _StaticMetricChartPlot extends StatelessWidget {
  const _StaticMetricChartPlot({required this.data});

  final MetricChartPlotData data;

  @override
  Widget build(BuildContext context) {
    final labelColor =
        (UIs.text12Grey.color ?? Theme.of(context).colorScheme.onSurfaceVariant)
            .withValues(alpha: data.axis);
    return CustomPaint(
      painter: MetricChartPainter(
        data: data,
        labelStyle: UIs.text12Grey.copyWith(color: labelColor),
        textScaler: MediaQuery.textScalerOf(context),
      ),
      size: Size.infinite,
    );
  }
}

class _InteractiveMetricChartPlot extends StatefulWidget {
  const _InteractiveMetricChartPlot({
    required this.data,
    required this.animate,
  });

  final MetricChartPlotData data;
  final bool animate;

  @override
  State<_InteractiveMetricChartPlot> createState() =>
      _InteractiveMetricChartPlotState();
}

class _InteractiveMetricChartPlotState
    extends State<_InteractiveMetricChartPlot>
    with SingleTickerProviderStateMixin {
  static const _transitionDuration = Duration(milliseconds: 280);

  late final AnimationController _ctrl;
  late final CurvedAnimation _curve;
  final _tooltipScrollCtrl = ScrollController();
  ChartViewport? _fromViewport;
  List<ChartSeriesPlot>? _transitionSeries;
  bool _reduceMotion = false;
  ValueListenable<MotionPref>? _motionListenable;

  /// Active pointer X relative to the plot area (excluding left axis gutter).
  double? _pointerX;
  bool _pinnedByTap = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: _transitionDuration,
      value: 1.0,
    );
    _curve = CurvedAnimation(parent: _ctrl, curve: Curves.easeOutCubic);
    if (getIt.isRegistered<SettingStore>()) {
      _motionListenable = Stores.setting.motionPref.listenable()
        ..addListener(_onMotionPrefChanged);
    }
  }

  bool _readReduceMotion() {
    final systemReduce = context.reduceMotion;
    return getIt.isRegistered<SettingStore>()
        ? Stores.setting.motionPref.fetch().reduces(system: systemReduce)
        : systemReduce;
  }

  void _onMotionPrefChanged() {
    if (!mounted) return;
    final next = _readReduceMotion();
    if (next == _reduceMotion) return;
    setState(() {
      _reduceMotion = next;
      if (_reduceMotion) _snapTransition();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = _readReduceMotion();
    if (next != _reduceMotion) {
      _reduceMotion = next;
      if (_reduceMotion) _snapTransition();
    }
  }

  @override
  void didUpdateWidget(_InteractiveMetricChartPlot old) {
    super.didUpdateWidget(old);
    final oldSeries = old.data.series;
    final newSeries = widget.data.series;
    final sameLabels = _sameSeriesLabels(oldSeries, newSeries);
    if (!sameLabels) {
      _pointerX = null;
      _pinnedByTap = false;
    }

    if (!old.animate || !widget.animate || _reduceMotion || !sameLabels) {
      _snapTransition();
      return;
    }

    final oldVp = old.data.viewport;
    final newVp = widget.data.viewport;
    final viewportChanged = oldVp != newVp;
    if (!viewportChanged) {
      if (_ctrl.isAnimating && _transitionSeries != null) {
        // Keep in-flight transition data fresh if series values/colors changed.
        _transitionSeries = _stitchLeadingEdge(
          _transitionSeries!,
          newSeries,
          _fromViewport?.minX ?? oldVp.minX,
        );
      }
      return;
    }

    // Avoid jarring zoom animations when moving from a single synthesized 2ms
    // point viewport `[x-1, x+1]` to a multi-sample window, or across huge
    // range jumps.
    final oldWasSinglePoint = oldSeries.every((s) => s.points.length <= 1);
    final oldSpan = oldVp.maxX - oldVp.minX;
    final newSpan = newVp.maxX - newVp.minX;
    final hugeSpanJump =
        oldSpan > 0 && newSpan > 0 && (newSpan / oldSpan > 4.0 || oldSpan / newSpan > 4.0);

    // Animate forward live progression (and concurrent Y-axis rescale),
    // snapping immediately on time-range jumps backwards or resets.
    final isForwardProgress =
        !oldWasSinglePoint &&
        !hugeSpanJump &&
        newVp.maxX >= oldVp.maxX &&
        newVp.minX >= oldVp.minX &&
        (newVp.maxX > oldVp.maxX ||
            newVp.bottom != oldVp.bottom ||
            newVp.top != oldVp.top);

    if (isForwardProgress) {
      // Preserve in-flight visual position and leading anchors if another
      // sample arrives mid-ease.
      final sourceSeries =
          _ctrl.isAnimating ? (_transitionSeries ?? oldSeries) : oldSeries;
      final startVp = _currentViewport(oldVp);
      _fromViewport = startVp;
      _transitionSeries = newVp.minX > startVp.minX
          ? _stitchLeadingEdge(sourceSeries, newSeries, startVp.minX)
          : null;
      _ctrl.forward(from: 0.0);
    } else {
      _snapTransition();
    }
  }

  @override
  void dispose() {
    _motionListenable?.removeListener(_onMotionPrefChanged);
    _tooltipScrollCtrl.dispose();
    _curve.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  ChartViewport _currentViewport(ChartViewport fallbackTarget) {
    final from = _fromViewport;
    if (from == null || _ctrl.value >= 1.0) return fallbackTarget;
    return ChartViewport.lerp(from, fallbackTarget, _curve.value);
  }

  void _snapTransition() {
    _fromViewport = null;
    _transitionSeries = null;
    if (_ctrl.isAnimating || _ctrl.value != 1.0) {
      _ctrl.value = 1.0;
    }
  }

  /// Prepends recently evicted leading points onto the transition series so a
  /// rolling ring-buffer advance slides cleanly past the left edge with zero
  /// gap and smooth boundary tangents. Never merges across broken runs.
  static List<ChartSeriesPlot> _stitchLeadingEdge(
    List<ChartSeriesPlot> oldSeries,
    List<ChartSeriesPlot> newSeries,
    double fromMinX,
  ) {
    return [
      for (var i = 0; i < newSeries.length; i++)
        () {
          final oldS = oldSeries[i];
          final newS = newSeries[i];
          if (oldS.runs.length != 1 || newS.runs.isEmpty) return newS;
          final oldRun = oldS.runs.single;
          final newFirstRun = newS.runs.first;
          if (oldRun.isEmpty || newFirstRun.isEmpty) return newS;
          final cutoffX = newFirstRun.first.dx;
          // Retain up to 2 anchor points just left of `fromMinX` so segments
          // straddling the left boundary and PCHIP tangents stay continuous.
          var firstKeep = oldRun.length;
          for (var j = 0; j < oldRun.length; j++) {
            if (oldRun[j].dx >= fromMinX) {
              firstKeep = math.max(0, j - 2);
              break;
            }
          }
          if (firstKeep == oldRun.length) {
            firstKeep = math.max(0, oldRun.length - 2);
          }
          final lead = <Offset>[
            for (var j = firstKeep; j < oldRun.length; j++)
              if (oldRun[j].dx < cutoffX) oldRun[j],
          ];
          if (lead.isEmpty) return newS;
          return ChartSeriesPlot(
            label: newS.label,
            color: newS.color,
            runs: [
              [...lead, ...newFirstRun],
              ...newS.runs.skip(1),
            ],
          );
        }(),
    ];
  }

  static bool _sameSeriesLabels(
    List<ChartSeriesPlot> a,
    List<ChartSeriesPlot> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].label != b[i].label) return false;
    }
    return true;
  }

  void _setPointer(double? x, {bool pinned = false}) {
    if (_pointerX == x && _pinnedByTap == pinned) return;
    setState(() {
      _pointerX = x;
      _pinnedByTap = pinned;
    });
  }

  void _toggleTapPointer(double x) {
    if (_pinnedByTap && _pointerX != null && (_pointerX! - x).abs() < 16) {
      _setPointer(null, pinned: false);
    } else {
      _setPointer(x, pinned: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.data;
    final labelColor =
        (UIs.text12Grey.color ?? Theme.of(context).colorScheme.onSurfaceVariant)
            .withValues(alpha: data.axis);
    final labelStyle = UIs.text12Grey.copyWith(color: labelColor);
    final textScaler = MediaQuery.textScalerOf(context);

    return LayoutBuilder(
      builder: (context, cons) {
        final totalWidth = cons.maxWidth;
        final totalHeight = cons.maxHeight;
        if (!totalWidth.isFinite ||
            totalWidth <= 0 ||
            !totalHeight.isFinite ||
            totalHeight <= 0) {
          return UIs.placeholder;
        }
        final gutter = math.min(data.gutter, totalWidth);
        final plotWidth = totalWidth - gutter;
        if (plotWidth <= 0) return UIs.placeholder;

        return Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              child: CustomPaint(
                painter: MetricChartPainter(
                  data: data,
                  labelStyle: labelStyle,
                  textScaler: textScaler,
                  fromViewport: _fromViewport,
                  transitionSeries: _transitionSeries,
                  animation: _curve,
                ),
              ),
            ),
            Positioned(
              left: gutter,
              top: 0,
              right: 0,
              bottom: 0,
              child: TapRegion(
                onTapOutside: (_) {
                  if (_pointerX != null) _setPointer(null);
                },
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerCancel: (_) {
                    if (!_pinnedByTap && _pointerX != null) _setPointer(null);
                  },
                  child: MouseRegion(
                    onHover: (e) {
                      if (!_pinnedByTap) _setPointer(e.localPosition.dx);
                    },
                    onExit: (_) {
                      if (!_pinnedByTap) _setPointer(null);
                    },
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      // Tap toggles a readable pinned tooltip on mobile;
                      // long-press scrubs continuously without stealing
                      // horizontal Tab/PageView swipes or iOS edge-back.
                      onTapUp: (d) => _toggleTapPointer(d.localPosition.dx),
                      onLongPressStart: (d) => _setPointer(d.localPosition.dx),
                      onLongPressMoveUpdate: (d) =>
                          _setPointer(d.localPosition.dx),
                      onLongPressEnd: (_) => _setPointer(null),
                      child: _pointerX == null
                          ? const SizedBox.expand()
                          : AnimatedBuilder(
                              animation: _curve,
                              builder: (context, _) {
                                final animating =
                                    _fromViewport != null && _ctrl.value < 1.0;
                                final vp = _currentViewport(data.viewport);
                                final tooltip = resolveChartTooltip(
                                  data: data,
                                  viewport: vp,
                                  localX: _pointerX!,
                                  plotWidth: plotWidth,
                                  plotHeight: totalHeight,
                                  seriesOverride: animating
                                      ? _transitionSeries
                                      : null,
                                );
                                if (tooltip == null) {
                                  return const SizedBox.expand();
                                }
                                return Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    Positioned.fill(
                                      child: CustomPaint(
                                        painter: ChartTooltipIndicatorPainter(
                                          anchorX: tooltip.anchorX,
                                          items: tooltip.items,
                                          dotBorderColor: Theme.of(
                                            context,
                                          ).colorScheme.surface,
                                        ),
                                      ),
                                    ),
                                    Positioned.fill(
                                      child: CustomSingleChildLayout(
                                        delegate: ChartTooltipLayoutDelegate(
                                          anchorX: tooltip.anchorX,
                                          anchorY: tooltip.anchorY,
                                        ),
                                        child: Container(
                                          constraints: BoxConstraints(
                                            maxWidth: math.min(
                                              220.0,
                                              plotWidth,
                                            ),
                                            maxHeight: totalHeight,
                                          ),
                                          decoration: BoxDecoration(
                                            color: const Color(0xE6263238),
                                            borderRadius: BorderRadius.circular(
                                              8,
                                            ),
                                          ),
                                          child: RawScrollbar(
                                            controller: _tooltipScrollCtrl,
                                            thumbVisibility: true,
                                            thickness: 2.5,
                                            radius: const Radius.circular(2),
                                            thumbColor: Colors.white38,
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 4,
                                              horizontal: 1.5,
                                            ),
                                            child: SingleChildScrollView(
                                              controller: _tooltipScrollCtrl,
                                              primary: false,
                                              physics:
                                                  const ClampingScrollPhysics(),
                                              padding: const EdgeInsets.all(5),
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  for (final item
                                                      in tooltip.items)
                                                    if (item.label.isEmpty)
                                                      Text(
                                                        data.format(item.value),
                                                        style: data
                                                            .tooltipTextStyle,
                                                      )
                                                    else
                                                      MergeSemantics(
                                                        child: Row(
                                                          mainAxisSize:
                                                              MainAxisSize.min,
                                                          crossAxisAlignment:
                                                              CrossAxisAlignment
                                                                  .start,
                                                          children: [
                                                            Flexible(
                                                              child: Text(
                                                                item.label,
                                                                maxLines: 1,
                                                                overflow:
                                                                    TextOverflow
                                                                        .ellipsis,
                                                                style: data
                                                                    .tooltipTextStyle,
                                                              ),
                                                            ),
                                                            const SizedBox(
                                                              width: 4,
                                                            ),
                                                            ConstrainedBox(
                                                              constraints: BoxConstraints(
                                                                maxWidth: math.max(
                                                                  0.0,
                                                                  (math.min(
                                                                            220.0,
                                                                            plotWidth,
                                                                          ) -
                                                                          14.0) *
                                                                      0.65,
                                                                ),
                                                              ),
                                                              child: Text(
                                                                data.format(
                                                                  item.value,
                                                                ),
                                                                style: data
                                                                    .tooltipTextStyle,
                                                              ),
                                                            ),
                                                          ],
                                                        ),
                                                      ),
                                                  if (data.formatX?.call(
                                                        tooltip.dataX,
                                                      )
                                                      case final xLabel?
                                                      when xLabel.isNotEmpty)
                                                    Padding(
                                                      padding:
                                                          const EdgeInsets.only(
                                                            top: 2,
                                                          ),
                                                      child: Text(
                                                        xLabel,
                                                        style: data
                                                            .tooltipTextStyle
                                                            .copyWith(
                                                              fontSize: 10,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w400,
                                                              color: Colors
                                                                  .white70,
                                                            ),
                                                      ),
                                                    ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                );
                              },
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The chart with the empty stretches of its window marked on it.
///
/// Drawn over the plot so the label can sit in the band: what makes a gap
/// readable is the sentence in it, and an unlabelled grey rectangle is just a
/// second background.
Widget buildBandedChart(
  Widget chart, {
  required List<ChartBand> bands,
  required double minX,
  required double maxX,
  required double axisWidth,
}) {
  return LayoutBuilder(
    builder: (context, cons) {
      final plotWidth = cons.maxWidth - axisWidth;
      if (plotWidth <= 0) return chart;
      double atX(int x) =>
          axisWidth + plotWidth * ((x - minX) / (maxX - minX)).clamp(0.0, 1.0);

      final scheme = Theme.of(context).colorScheme;
      return Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(child: chart),
          for (final band in bands)
            () {
              final left = atX(band.from);
              final right = atX(band.to);
              final againstDataOnLeft = band.from > minX;
              return Positioned(
                left: left,
                width: (right - left).clamp(0.0, plotWidth),
                top: 0,
                bottom: 0,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.onSurface.withValues(alpha: 0.04),
                      border: Border(
                        left: againstDataOnLeft
                            ? BorderSide(color: scheme.outlineVariant)
                            : BorderSide.none,
                        right: againstDataOnLeft
                            ? BorderSide.none
                            : BorderSide(color: scheme.outlineVariant),
                      ),
                    ),
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        child: Text(
                          band.label,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: UIs.text11Grey,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            }(),
        ],
      );
    },
  );
}
