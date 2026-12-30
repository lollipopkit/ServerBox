import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/widget/chart/metric_chart.dart';
import 'package:server_box/view/widget/chart/mini_charts.dart';

import '../../helpers/test_db.dart';

void main() {
  group('niceAxis with a ceiling', () {
    test('a share held at 100% ends its axis at 100', () {
      final axis = niceAxis(trough: 100, peak: 100, binary: false, ceiling: 100);
      expect(axis.top, 100);
      expect(axis.bottom, lessThan(100));
    });

    test('a share near the top ends at 100 rather than past it', () {
      final axis = niceAxis(trough: 60, peak: 99, binary: false, ceiling: 100);
      expect(axis.top, 100);
    });

    test('without one, a flat line is centred as before', () {
      final axis = niceAxis(trough: 100, peak: 100, binary: false);
      expect(axis.top, greaterThan(100));
    });

    test('does not clamp data that genuinely exceeds ceiling or falls below 0', () {
      final above = niceAxis(trough: 105, peak: 110, binary: false, ceiling: 100);
      expect(above.top, greaterThanOrEqualTo(110));
      expect(above.bottom, lessThanOrEqualTo(105));

      final below = niceAxis(trough: -15, peak: -10, binary: false, ceiling: 100);
      expect(below.bottom, lessThanOrEqualTo(-15));
      expect(below.top, greaterThanOrEqualTo(-10));
    });

    test('handles inverted bounds and non-finite inputs safely', () {
      final swapped = niceAxis(trough: 40, peak: 10, binary: false, ceiling: 100);
      expect(swapped.bottom, lessThanOrEqualTo(10));
      expect(swapped.top, greaterThanOrEqualTo(40));

      final nan = niceAxis(trough: double.nan, peak: 10, binary: false);
      expect(nan.bottom.isFinite && nan.top.isFinite && nan.interval > 0, isTrue);

      final huge = niceAxis(
        trough: -double.maxFinite,
        peak: double.maxFinite,
        binary: true,
      );
      expect(huge.bottom.isFinite && huge.top.isFinite, isTrue);
    });

    test('nearly-flat readings keep a minimum span with interior grid ticks', () {
      final axis = niceAxis(trough: 9.14, peak: 9.19, binary: false, ceiling: 100);
      expect(axis.top - axis.bottom, greaterThanOrEqualTo(axis.interval * 3));
      expect(axis.bottom, lessThan(9.14));
      expect(axis.top, greaterThan(9.19));

      final nearZero = niceAxis(trough: 0.0, peak: 0.05, binary: false, ceiling: 100);
      expect(nearZero.bottom, 0.0);
      expect(nearZero.top - nearZero.bottom, greaterThanOrEqualTo(nearZero.interval * 3));
    });
  });

  group('chartGridLineAlpha', () {
    test('horizontal grid lines stay translucent and scale with axis', () {
      expect(chartGridLineAlpha(1.0), closeTo(0.12, 0.01));
      expect(chartGridLineAlpha(0.5), closeTo(0.06, 0.01));
      expect(chartGridLineAlpha(0.0), closeTo(0.0, 1e-6));
    });
  });

  group('MiniSparkline.hasDrawableSamples', () {
    test('checks only finite values within the painted tail slice', () {
      final staleTail = <double?>[10.0, 20.0, null, double.nan, double.infinity];
      expect(MiniSparkline.hasDrawableSamples(staleTail, 3), isFalse);
      expect(MiniSparkline.hasDrawableSamples(staleTail, 5), isTrue);
      expect(MiniSparkline.hasDrawableSamples(staleTail, 0), isFalse);
    });
  });

  group('MiniSparkline scaling', () {
    testWidgets('low-percentage readings auto-scale with ceiling as cap, not fixed 0..100', (
      tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 200,
              height: 28,
              child: MiniSparkline(
                samples: [0.4, 0.5, 0.8, 0.5, 1.4],
                color: Colors.blue,
                ceiling: 100.0,
              ),
            ),
          ),
        ),
      );
      final cp = tester.widget<CustomPaint>(
        find.descendant(
          of: find.byType(MiniSparkline),
          matching: find.byType(CustomPaint),
        ),
      );
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      cp.painter!.paint(canvas, const Size(200, 28));
      final picture = recorder.endRecording();
      final bytes = await tester.runAsync(() async {
        final img = await picture.toImage(200, 28);
        try {
          return await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        } finally {
          img.dispose();
        }
      });
      picture.dispose();

      // Find vertical pixel range actually painted. Under old 0..100 scaling,
      // 0.4..1.4% stayed flattened within the bottom ~2px; with niceAxis it
      // spans most of the 28px height.
      var topY = 28;
      var bottomY = -1;
      final data = bytes!.buffer.asUint8List();
      for (var y = 0; y < 28; y++) {
        for (var x = 0; x < 200; x++) {
          final alpha = data[(y * 200 + x) * 4 + 3];
          if (alpha > 20) {
            if (y < topY) topY = y;
            if (y > bottomY) bottomY = y;
          }
        }
      }
      expect(bottomY - topY, greaterThan(14));
    });

    testWidgets('MiniSparkline reacts to Stores.setting.smoothChart and respects explicit override', (
      tester,
    ) async {
      await openTestDb();
      addTearDown(closeTestDb);
      Stores.setting.smoothChart.put(true);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 120,
              height: 28,
              child: MiniSparkline(
                samples: [10, 50, 20, 80],
                color: Colors.blue,
              ),
            ),
          ),
        ),
      );
      CustomPainter readPainter() => tester
          .widget<CustomPaint>(
            find.descendant(
              of: find.byType(MiniSparkline),
              matching: find.byType(CustomPaint),
            ),
          )
          .painter!;

      final smoothPainter = readPainter();
      Stores.setting.smoothChart.put(false);
      await tester.pump();
      final straightPainter = readPainter();
      expect(straightPainter.shouldRepaint(smoothPainter), isTrue);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 120,
              height: 28,
              child: MiniSparkline(
                samples: [10, 50, 20, 80],
                color: Colors.blue,
                smooth: true,
              ),
            ),
          ),
        ),
      );
      expect(readPainter().shouldRepaint(smoothPainter), isFalse);
    });

    testWidgets('full-window sparkline with times keeps earlier step transitions visible', (
      tester,
    ) async {
      // Simulate a 60-sample window that sat at 20% for the first 36 samples
      // and jumped to 90% for the last 24 samples (which maxSamples=24 used to
      // clip off completely).
      final samples = <double?>[
        for (var i = 0; i < 36; i++) 20.0,
        for (var i = 0; i < 24; i++) 90.0,
      ];
      final times = <int>[for (var i = 0; i < 60; i++) i * 3000];
      expect(MiniSparkline.hasDrawableSamples(samples, null), isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 200,
              height: 28,
              child: MiniSparkline(
                samples: samples,
                times: times,
                timeWindow: (from: 0, to: 59 * 3000),
                color: Colors.blue,
                maxSamples: null,
                ceiling: 100.0,
              ),
            ),
          ),
        ),
      );

      final cp = tester.widget<CustomPaint>(
        find.descendant(
          of: find.byType(MiniSparkline),
          matching: find.byType(CustomPaint),
        ),
      );
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      cp.painter!.paint(canvas, const Size(200, 28));
      final picture = recorder.endRecording();
      final bytes = await tester.runAsync(() async {
        final img = await picture.toImage(200, 28);
        try {
          return await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        } finally {
          img.dispose();
        }
      });
      picture.dispose();

      // Measure painted vertical center on the left (x=40, ~20%) vs right (x=170, ~90%).
      double avgPaintedY(int x) {
        final data = bytes!.buffer.asUint8List();
        var sum = 0.0;
        var count = 0;
        for (var y = 0; y < 28; y++) {
          if (data[(y * 200 + x) * 4 + 3] > 20) {
            sum += y;
            count++;
          }
        }
        expect(count, greaterThan(0));
        return sum / count;
      }

      // Left (20%) must sit visibly lower on screen (larger Y) than right (90%).
      expect(avgPaintedY(40), greaterThan(avgPaintedY(170) + 12));
    });

    testWidgets('degenerate timeWindow falls back to actual timestamps and hasDrawableSamplesIn respects times length', (
      tester,
    ) async {
      expect(
        MiniSparkline.hasDrawableSamplesIn(
          const [null, null, 42.0],
          maxSamples: null,
          times: const [1000, 2000],
        ),
        isFalse,
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 200,
              height: 28,
              child: MiniSparkline(
                samples: [20.0, 20.0, 90.0, 90.0],
                times: [1000, 4000, 7000, 10000],
                timeWindow: (from: 5000, to: 5000),
                color: Colors.blue,
                maxSamples: null,
                ceiling: 100.0,
              ),
            ),
          ),
        ),
      );

      final cp = tester.widget<CustomPaint>(
        find.descendant(
          of: find.byType(MiniSparkline),
          matching: find.byType(CustomPaint),
        ),
      );
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      cp.painter!.paint(canvas, const Size(200, 28));
      final picture = recorder.endRecording();
      final bytes = await tester.runAsync(() async {
        final img = await picture.toImage(200, 28);
        try {
          return await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        } finally {
          img.dispose();
        }
      });
      picture.dispose();

      // Verify painting spreads horizontally (not collapsed onto one X column).
      var minX = 200;
      var maxX = -1;
      final data = bytes!.buffer.asUint8List();
      for (var y = 0; y < 28; y++) {
        for (var x = 0; x < 200; x++) {
          if (data[(y * 200 + x) * 4 + 3] > 20) {
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
          }
        }
      }
      expect(maxX - minX, greaterThan(150));
    });

    testWidgets('isolated single-sample dot keeps full horizontal padding without clipping', (
      tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 100,
              height: 28,
              child: MiniSparkline(
                samples: [42.0],
                color: Colors.blue,
                strokeWidth: 1.5,
                showEndDot: false,
              ),
            ),
          ),
        ),
      );
      final cp = tester.widget<CustomPaint>(
        find.descendant(
          of: find.byType(MiniSparkline),
          matching: find.byType(CustomPaint),
        ),
      );
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      cp.painter!.paint(canvas, const Size(100, 28));
      final picture = recorder.endRecording();
      final bytes = await tester.runAsync(() async {
        final img = await picture.toImage(100, 28);
        try {
          return await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        } finally {
          img.dispose();
        }
      });
      picture.dispose();

      // Radius 2.2px -> full diameter >= 4 painted pixels horizontally.
      var minX = 100;
      var maxX = -1;
      final data = bytes!.buffer.asUint8List();
      for (var y = 0; y < 28; y++) {
        for (var x = 0; x < 100; x++) {
          if (data[(y * 100 + x) * 4 + 3] > 20) {
            if (x < minX) minX = x;
            if (x > maxX) maxX = x;
          }
        }
      }
      expect(maxX - minX + 1, greaterThanOrEqualTo(4));
    });
  });
}
