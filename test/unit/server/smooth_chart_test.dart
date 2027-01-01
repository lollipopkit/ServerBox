import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/app/motion.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/widget/chart/metric_chart.dart';

import '../../helpers/test_db.dart';

Widget _wrapChart(
  Widget child, {
  bool disableAnimations = false,
  double width = 320,
}) {
  return MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: Builder(
        builder: (context) {
          context.setLibL10n();
          app_locale.l10n = AppLocalizations.of(context)!;
          return Scaffold(
            body: SizedBox(width: width, child: child),
          );
        },
      ),
    ),
  );
}

List<Offset> _samplePathPoints(Path path, {int stepsPerMetric = 40}) {
  final points = <Offset>[];
  for (final metric in path.computeMetrics()) {
    final len = metric.length;
    if (len <= 0) continue;
    for (var i = 0; i <= stepsPerMetric; i++) {
      final tangent = metric.getTangentForOffset(len * (i / stepsPerMetric));
      if (tangent != null) points.add(tangent.position);
    }
  }
  return points;
}

void main() {
  group('buildMonotoneSmoothPath (Fritsch–Carlson PCHIP)', () {
    test('handles empty, single, and two-point inputs', () {
      expect(buildMonotoneSmoothPath(const []).computeMetrics(), isEmpty);
      expect(
        buildMonotoneSmoothPath(const [Offset(12, 34)]).computeMetrics(),
        isEmpty,
      );
      final seg = buildMonotoneSmoothPath(const [Offset(0, 10), Offset(40, 50)]);
      final sampled = _samplePathPoints(seg, stepsPerMetric: 20);
      expect(sampled.first.dy, closeTo(10, 1e-4));
      expect(sampled.last.dy, closeTo(50, 1e-4));
    });

    test('flat line stays strictly constant at y', () {
      final path = buildMonotoneSmoothPath(const [
        Offset(0, 50),
        Offset(100, 50),
        Offset(200, 50),
      ]);
      final sampled = _samplePathPoints(path);
      expect(sampled, isNotEmpty);
      for (final p in sampled) {
        expect(p.dy, closeTo(50.0, 1e-6));
      }
    });

    test('never overshoots plateau [50, 99, 99, 50]', () {
      const pts = [
        Offset(0, 50),
        Offset(50, 99),
        Offset(100, 99),
        Offset(150, 50),
      ];
      final path = buildMonotoneSmoothPath(pts);
      final sampled = _samplePathPoints(path, stepsPerMetric: 100);
      expect(sampled, isNotEmpty);
      for (final p in sampled) {
        expect(p.dy, greaterThanOrEqualTo(50.0 - 1e-6));
        expect(p.dy, lessThanOrEqualTo(99.0 + 1e-6));
      }
    });

    test('preserves linear slope on monotonic ramp without stair-stepping', () {
      // A horizontal-tangent cubic flattens at interior points (producing
      // stair-step waves); Fritsch–Carlson keeps a straight linear ramp exact.
      const pts = [
        Offset(0, 10),
        Offset(40, 40),
        Offset(80, 70),
        Offset(120, 100),
      ];
      final path = buildMonotoneSmoothPath(pts);
      final sampled = _samplePathPoints(path, stepsPerMetric: 60);
      for (final p in sampled) {
        final expectedY = 10.0 + (p.dx / 120.0) * 90.0;
        expect(p.dy, closeTo(expectedY, 1e-3));
      }
    });

    test('sharp alternating spikes stay monotonic per segment on non-uniform X', () {
      const pts = [
        Offset(0, 10),
        Offset(25, 95),
        Offset(90, 5),
        Offset(115, 90),
        Offset(180, 20),
      ];
      final path = buildMonotoneSmoothPath(pts);
      final sampled = _samplePathPoints(path, stepsPerMetric: 120);
      for (final p in sampled) {
        expect(p.dy, greaterThanOrEqualTo(5.0 - 1e-5));
        expect(p.dy, lessThanOrEqualTo(95.0 + 1e-5));
      }
      // Verify monotonicity within each individual sub-interval.
      for (var i = 0; i < pts.length - 1; i++) {
        final x0 = pts[i].dx;
        final x1 = pts[i + 1].dx;
        final segPts = [
          for (final p in sampled)
            if (p.dx >= x0 + 1e-4 && p.dx <= x1 - 1e-4) p,
        ];
        final ascending = pts[i + 1].dy >= pts[i].dy;
        for (var j = 1; j < segPts.length; j++) {
          if (ascending) {
            expect(segPts[j].dy, greaterThanOrEqualTo(segPts[j - 1].dy - 1e-3));
          } else {
            expect(segPts[j].dy, lessThanOrEqualTo(segPts[j - 1].dy + 1e-3));
          }
        }
      }
    });
    test('handles NaN, Infinity, duplicate X, and subnormal dx without NaN paths', () {
      final path = buildMonotoneSmoothPath(const [
        Offset(0, 10),
        Offset(double.nan, 20),
        Offset(1e-320, 90),
        Offset(2e-320, 10),
        Offset(2e-320, 50),
        Offset(double.infinity, 30),
        Offset(50, 80),
        Offset(100, 40),
      ]);
      final bounds = path.getBounds();
      expect(bounds.left.isFinite, isTrue);
      expect(bounds.top.isFinite, isTrue);
      expect(bounds.right.isFinite, isTrue);
      expect(bounds.bottom.isFinite, isTrue);
      for (final p in _samplePathPoints(path, stepsPerMetric: 20)) {
        expect(p.dx.isFinite, isTrue);
        expect(p.dy.isFinite, isTrue);
      }
    });
  });

  group('splitChartRuns', () {
    test('bridges null and non-finite values and splits only on breaks', () {
      const values = <double?>[
        10,
        20,
        null,
        30,
        double.nan,
        40,
        double.infinity,
        50,
      ];
      const times = [100, 200, 300, 400, 500, 600, 700, 800];
      expect(splitChartRuns(values, times), const [
        [
          Offset(100, 10),
          Offset(200, 20),
          Offset(400, 30),
          Offset(600, 40),
          Offset(800, 50),
        ],
      ]);

      expect(
        splitChartRuns(values, times, breaks: const {2, 6}),
        const [
          [Offset(100, 10), Offset(200, 20)],
          [Offset(400, 30), Offset(600, 40)],
          [Offset(800, 50)],
        ],
      );
    });

    test('uses sample index when times is empty and clamps to shorter times', () {
      expect(
        splitChartRuns(const [5, null, 15, 25], const [], breaks: const {1}),
        const [
          [Offset(0, 5)],
          [Offset(2, 15), Offset(3, 25)],
        ],
      );
      expect(splitChartRuns(const [5, 10, 15], const [1000, 2000]), const [
        [Offset(1000, 5), Offset(2000, 10)],
      ]);
    });

    test('breakOnNull splits uniformly spaced runs across null and non-finite entries', () {
      expect(
        splitChartRuns(
          const [10, 20, null, 30, double.nan, 40],
          const [100, 200, 300, 400, 500, 600],
          breakOnNull: true,
        ),
        const [
          [Offset(100, 10), Offset(200, 20)],
          [Offset(400, 30)],
          [Offset(600, 40)],
        ],
      );
    });
  });

  group('SettingStore smoothChart default', () {
    setUp(openTestDb);
    tearDown(closeTestDb);

    test('defaults to true and persists updates', () {
      expect(Stores.setting.smoothChart.fetch(), isTrue);
      Stores.setting.smoothChart.put(false);
      expect(Stores.setting.smoothChart.fetch(), isFalse);
    });
  });

  group('MetricChart unified rendering and transitions', () {
    testWidgets('renders smooth and straight modes via unified MetricChartPlot', (
      tester,
    ) async {
      await getIt.reset();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [
                HistorySeries('Rx', Color(0xFF2196F3), [10, null, 50, 99, 99, 50]),
                HistorySeries('Tx', Color(0xFFFF9800), [5, 15, 25, null, 45, 30]),
              ],
              times: const [1000, 2000, 3000, 4000, 5000, 6000],
              window: (from: 1000, to: 7000),
              bands: const [(from: 6000, to: 7000, label: 'No data')],
              format: (v) => '${v.toStringAsFixed(0)}%',
              smooth: true,
              showEndDot: true,
            ),
          ),
        ),
      );
      await tester.pump();
      final smoothPlot = tester.widget<MetricChartPlot>(
        find.byType(MetricChartPlot),
      );
      expect(smoothPlot.data.smooth, isTrue);
      expect(find.text('Rx'), findsOneWidget);
      expect(find.text('Tx'), findsOneWidget);
      expect(find.text('No data'), findsOneWidget);

      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [20, 60])],
              format: (v) => '${v.toStringAsFixed(0)}%',
              smooth: false,
            ),
          ),
        ),
      );
      await tester.pump();
      final straightPlot = tester.widget<MetricChartPlot>(
        find.byType(MetricChartPlot),
      );
      expect(straightPlot.data.smooth, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('live updates ease viewport forward over 280ms and settle cleanly', (
      tester,
    ) async {
      await openTestDb();
      addTearDown(closeTestDb);
      Stores.setting.motionPref.put(MotionPref.full);

      MetricChartPainter readPainter() {
        final cp = tester.widget<CustomPaint>(
          find.descendant(
            of: find.byType(MetricChartPlot),
            matching: find.byType(CustomPaint),
          ).first,
        );
        return cp.painter! as MetricChartPainter;
      }

      MetricChartSpec spec(List<double?> vals, List<int> times) =>
          MetricChartSpec(
            series: [HistorySeries('CPU', const Color(0xFF2196F3), vals)],
            times: times,
            window: (from: times.first, to: times.last),
            format: (v) => '${v.toStringAsFixed(0)}%',
          );

      await tester.pumpWidget(
        _wrapChart(
          MetricChart(spec(const [10, 20, 30], const [1000, 4000, 7000])),
        ),
      );
      await tester.pump();
      expect(readPainter().currentViewport.maxX, 7000.0);

      // Rolling window advances forward: [1000..7000] -> [4000..10000].
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(spec(const [20, 30, 40], const [4000, 7000, 10000])),
        ),
      );
      await tester.pump();
      // Mid-transition (~140ms): viewport smoothly interpolated between 7000 and 10000.
      await tester.pump(const Duration(milliseconds: 140));
      final midVp = readPainter().currentViewport;
      expect(midVp.maxX, greaterThan(7000.0));
      expect(midVp.maxX, lessThan(10000.0));
      expect(midVp.minX, greaterThan(1000.0));
      expect(midVp.minX, lessThan(4000.0));

      // Settled after 280ms -> exact target viewport and ticker idle.
      await tester.pump(const Duration(milliseconds: 200));
      final endVp = readPainter().currentViewport;
      expect(endVp.minX, 4000.0);
      expect(endVp.maxX, 10000.0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('reduces motion immediately when motionPref switches to reduce', (
      tester,
    ) async {
      await openTestDb();
      addTearDown(closeTestDb);
      Stores.setting.motionPref.put(MotionPref.full);

      MetricChartPainter readPainter() {
        final cp = tester.widget<CustomPaint>(
          find.descendant(
            of: find.byType(MetricChartPlot),
            matching: find.byType(CustomPaint),
          ).first,
        );
        return cp.painter! as MetricChartPainter;
      }

      MetricChartSpec spec(List<double?> vals, List<int> times) =>
          MetricChartSpec(
            series: [HistorySeries('CPU', const Color(0xFF2196F3), vals)],
            times: times,
            window: (from: times.first, to: times.last),
            format: (v) => '${v.toStringAsFixed(0)}%',
          );

      await tester.pumpWidget(
        _wrapChart(MetricChart(spec(const [10, 20], const [1000, 4000]))),
      );
      await tester.pump();

      await tester.pumpWidget(
        _wrapChart(
          MetricChart(spec(const [10, 20, 30], const [1000, 4000, 7000])),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(readPainter().currentViewport.maxX, lessThan(7000.0));

      // Switching motionPref to reduce snaps straight to target immediately.
      Stores.setting.motionPref.put(MotionPref.reduce);
      await tester.pump();
      expect(readPainter().currentViewport.maxX, 7000.0);
    });

    testWidgets('static card plots (axis < 1) avoid interactive gesture/animation overhead', (
      tester,
    ) async {
      await getIt.reset();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [10, 40, 25])],
              format: (v) => '${v.toStringAsFixed(0)}%',
              axis: 0,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(MetricChartPlot), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(MetricChartPlot),
          matching: find.byType(GestureDetector),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(MetricChartPlot),
          matching: find.byType(MouseRegion),
        ),
        findsNothing,
      );
    });

    testWidgets('tap pins tooltip, second tap dismisses, hover updates, and horizontal drag does not hijack PageView', (
      tester,
    ) async {
      await getIt.reset();
      final pageCtrl = PageController();
      addTearDown(pageCtrl.dispose);

      await tester.pumpWidget(
        _wrapChart(
          SizedBox(
            height: 200,
            child: PageView(
              controller: pageCtrl,
              children: [
                MetricChart(
                  MetricChartSpec(
                    series: const [
                      HistorySeries('CPU', Color(0xFF2196F3), [25, 75]),
                    ],
                    times: const [1000, 2000],
                    format: (v) => '${v.toStringAsFixed(0)}%',
                    axis: 1,
                  ),
                ),
                const Center(child: Text('Page 2')),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      final chartBox = tester.getRect(find.byType(MetricChartPlot));
      final rightPoint = Offset(chartBox.right - 12, chartBox.center.dy);

      final tooltipScroll = find.byType(SingleChildScrollView);

      // Tap pins tooltip so mobile users can read it after lifting finger.
      await tester.tapAt(rightPoint);
      await tester.pump();
      expect(
        find.descendant(of: tooltipScroll, matching: find.text('CPU')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: tooltipScroll, matching: find.text('75%')),
        findsOneWidget,
      );

      // While pinned, mouse hover over another point must not steal or unpin it.
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.addPointer());
      await tester.pump();
      await tester.sendEventToBinding(
        pointer.hover(Offset(chartBox.left + 8, chartBox.center.dy)),
      );
      await tester.pump();
      expect(
        find.descendant(of: tooltipScroll, matching: find.text('75%')),
        findsOneWidget,
      );

      // Second tap at the same spot dismisses it.
      await tester.tapAt(rightPoint);
      await tester.pump();
      expect(tooltipScroll, findsNothing);

      // Mouse hover shows and exit hides once unpinned.
      await tester.sendEventToBinding(pointer.hover(rightPoint));
      await tester.pump();
      expect(
        find.descendant(of: tooltipScroll, matching: find.text('75%')),
        findsOneWidget,
      );

      await tester.sendEventToBinding(pointer.hover(Offset.zero));
      await tester.pump();
      expect(tooltipScroll, findsNothing);

      // Horizontal swipe must pass through to the parent PageView.
      await tester.drag(find.byType(MetricChartPlot), const Offset(-260, 0));
      await tester.pumpAndSettle();
      expect(find.text('Page 2'), findsOneWidget);
    });

    testWidgets('snaps without zooming when switching from history to live or 1-point to 2-point', (
      tester,
    ) async {
      await openTestDb();
      addTearDown(closeTestDb);
      Stores.setting.motionPref.put(MotionPref.full);

      MetricChartPainter readPainter() => tester
          .widget<CustomPaint>(
            find.descendant(
              of: find.byType(MetricChartPlot),
              matching: find.byType(CustomPaint),
            ).first,
          )
          .painter! as MetricChartPainter;

      // 1) History (animate: false) -> Live (animate: true) snaps immediately.
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [10, 20])],
              times: const [0, 86400000],
              window: (from: 0, to: 86400000),
              format: (v) => '${v.toStringAsFixed(0)}%',
              animate: false,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [30, 40])],
              times: const [86390000, 86403000],
              window: (from: 86390000, to: 86403000),
              format: (v) => '${v.toStringAsFixed(0)}%',
              animate: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(readPainter().currentViewport.minX, 86390000.0);
      expect(readPainter().currentViewport.maxX, 86403000.0);

      // 2) Single point -> 2 points snaps rather than animating a 1500x span jump.
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [15])],
              times: const [1000],
              format: (v) => '${v.toStringAsFixed(0)}%',
              animate: true,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [15, 25])],
              times: const [1000, 4000],
              window: (from: 1000, to: 4000),
              format: (v) => '${v.toStringAsFixed(0)}%',
              animate: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(readPainter().currentViewport.maxX, 4000.0);
    });

    testWidgets('multi-series tooltip matches exact timestamp, preserves reading on long label, and scrolls to all 12 rows', (
      tester,
    ) async {
      await getIt.reset();
      const longLabel =
          '/dev/mapper/vg_system-lv_swap_very_long_series_identifier_0123456789';
      final series = [
        const HistorySeries(longLabel, Color(0xFF2196F3), [10, 20, 30]),
        // Missing value at t=3000 must NOT pull t=2000 into the t=3000 tooltip.
        const HistorySeries('S1', Color(0xFFFF9800), [15, 25, null]),
        for (var i = 2; i < 12; i++)
          HistorySeries('Series-$i', const Color(0xFF4CAF50), [10.0 + i, 20.0 + i, 30.0 + i]),
      ];
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: series,
              times: const [1000, 2000, 3000],
              window: (from: 1000, to: 3000),
              format: (v) => '${v.toStringAsFixed(0)}%',
              height: 90,
              axis: 1,
            ),
          ),
        ),
      );
      await tester.pump();

      final box = tester.getRect(find.byType(MetricChartPlot));
      // Tap to pin at the last timestamp so we can inspect and scroll rows.
      await tester.tapAt(Offset(box.right - 2, box.center.dy));
      await tester.pump();

      final tooltipScroll = find.byType(SingleChildScrollView);
      expect(tooltipScroll, findsOneWidget);
      final tooltipRect = tester.getRect(tooltipScroll);

      // Exact timestamp match only: S1 has null at t=3000 so it must be omitted.
      expect(
        find.descendant(of: tooltipScroll, matching: find.text('S1')),
        findsNothing,
      );

      // Long label takes ellipsis while its reading ('30%') remains fully inside.
      final longLabelFinder = find.descendant(
        of: tooltipScroll,
        matching: find.text(longLabel),
      );
      final firstReadingFinder = find.descendant(
        of: tooltipScroll,
        matching: find.text('30%'),
      );
      expect(longLabelFinder, findsOneWidget);
      expect(firstReadingFinder, findsOneWidget);
      expect(
        tester.renderObject<RenderParagraph>(longLabelFinder).didExceedMaxLines,
        isTrue,
      );
      final readingRect = tester.getRect(firstReadingFinder);
      expect(readingRect.width, greaterThan(0));
      expect(readingRect.right, lessThanOrEqualTo(tooltipRect.right));

      // The 12th series starts clipped below the 90px chart tooltip and becomes
      // reachable inside the viewport once scrolled.
      final lastLabelFinder = find.descendant(
        of: tooltipScroll,
        matching: find.text('Series-11'),
      );
      final lastReadingFinder = find.descendant(
        of: tooltipScroll,
        matching: find.text('41%'),
      );
      expect(lastLabelFinder, findsOneWidget);
      expect(tester.getRect(lastLabelFinder).bottom, greaterThan(tooltipRect.bottom));

      await tester.drag(tooltipScroll, const Offset(0, -300));
      await tester.pumpAndSettle();

      final scrolledLastRect = tester.getRect(lastLabelFinder);
      final scrolledReadingRect = tester.getRect(lastReadingFinder);
      expect(scrolledLastRect.top, greaterThanOrEqualTo(tooltipRect.top));
      expect(scrolledLastRect.bottom, lessThanOrEqualTo(tooltipRect.bottom));
      expect(scrolledReadingRect.bottom, lessThanOrEqualTo(tooltipRect.bottom));
      expect(tester.takeException(), isNull);
    });

    testWidgets('long-press tooltip clears on PointerCancelEvent', (
      tester,
    ) async {
      await getIt.reset();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [25, 75])],
              times: const [1000, 2000],
              format: (v) => '${v.toStringAsFixed(0)}%',
              axis: 1,
            ),
          ),
        ),
      );
      await tester.pump();

      final box = tester.getRect(find.byType(MetricChartPlot));
      final target = Offset(box.right - 12, box.center.dy);
      final gesture = await tester.startGesture(target);
      await tester.pump(const Duration(milliseconds: 600));
      final tooltipScroll = find.byType(SingleChildScrollView);
      expect(
        find.descendant(of: tooltipScroll, matching: find.text('75%')),
        findsOneWidget,
      );

      await gesture.cancel();
      await tester.pump();
      expect(tooltipScroll, findsNothing);
    });

    testWidgets('long formatted tooltip reading wraps without clipping or overflow', (
      tester,
    ) async {
      await getIt.reset();
      const longUnit = '123456.78 megabits per second (peak burst avg)';
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [
                HistorySeries('Throughput', Color(0xFF2196F3), [10, 20]),
              ],
              times: const [1000, 2000],
              format: (_) => longUnit,
              height: 120,
              axis: 1,
            ),
          ),
        ),
      );
      await tester.pump();

      final box = tester.getRect(find.byType(MetricChartPlot));
      await tester.tapAt(Offset(box.right - 8, box.center.dy));
      await tester.pump();

      final tooltipScroll = find.byType(SingleChildScrollView);
      final readingFinder = find.descendant(
        of: tooltipScroll,
        matching: find.text(longUnit),
      );
      expect(readingFinder, findsOneWidget);
      final para = tester.renderObject<RenderParagraph>(readingFinder);
      expect(para.didExceedMaxLines, isFalse);
      // Multi-line wrap grows taller than a single 11pt line.
      expect(tester.getSize(readingFinder).height, greaterThan(20));
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders secondary formatX tooltip line and enables short-run dots', (
      tester,
    ) async {
      await getIt.reset();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [
                HistorySeries('', Color(0xFF2196F3), [42, 48]),
              ],
              times: const [1700000000, 1700000060],
              format: (v) => '${v.round()} ms',
              formatX: (x) => 'ts:${x.round()}',
              showShortRunDots: true,
              height: 120,
              axis: 1,
            ),
          ),
        ),
      );
      await tester.pump();

      final plot = tester.widget<MetricChartPlot>(find.byType(MetricChartPlot));
      expect(plot.data.showsDots, isTrue);

      final box = tester.getRect(find.byType(MetricChartPlot));
      await tester.tapAt(Offset(box.right - 8, box.center.dy));
      await tester.pump();

      final tooltipScroll = find.byType(SingleChildScrollView);
      expect(
        find.descendant(of: tooltipScroll, matching: find.text('48 ms')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: tooltipScroll, matching: find.text('ts:1700000060')),
        findsOneWidget,
      );
    });
  });
}
