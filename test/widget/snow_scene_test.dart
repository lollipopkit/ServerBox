import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/view/widget/snow/view.dart';

void main() {
  Widget scene({
    bool enabled = true,
    bool snowing = true,
    bool still = false,
    VoidCallback? onTap,
    VoidCallback? onBuild,
  }) {
    final bar = GlobalKey();
    return MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: still),
          child: SnowScene(
            enabled: enabled,
            snowing: snowing,
            barKey: bar,
            child: Scaffold(
              body: Builder(
                builder: (_) {
                  onBuild?.call();
                  return const SizedBox.expand();
                },
              ),
              bottomNavigationBar: SizedBox(
                key: bar,
                height: 60,
                child: TextButton(onPressed: onTap, child: const Text('bar')),
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool ticking() => SchedulerBinding.instance.transientCallbackCount > 0;

  testWidgets('falls without building the page again, and lets taps through', (tester) async {
    var taps = 0, builds = 0;
    await tester.pumpWidget(scene(onTap: () => taps++, onBuild: () => builds++));
    for (var i = 0; i < 120; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(ticking(), isTrue);
    expect(builds, 1);
    await tester.tap(find.text('bar'));
    expect(taps, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('runs nothing while off or with motion reduced', (tester) async {
    await tester.pumpWidget(scene(enabled: false));
    await tester.pumpAndSettle();
    expect(ticking(), isFalse);
    await tester.pumpWidget(scene(still: true));
    await tester.pumpAndSettle();
    expect(ticking(), isFalse);
  });

  testWidgets('stops once the snow lies still', (tester) async {
    await tester.pumpWidget(scene());
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(scene(snowing: false));
    for (var i = 0; i < 1500 && ticking(); i++) {
      await tester.pump(const Duration(milliseconds: 33));
    }
    expect(ticking(), isFalse);
  });

  testWidgets('stops a minute after the last touch, and snows again on the next', (tester) async {
    await tester.pumpWidget(scene());
    Future<void> pass(Duration time) async {
      const frame = Duration(milliseconds: 33);
      for (var t = Duration.zero; t < time && ticking(); t += frame) {
        await tester.pump(frame);
      }
    }

    await pass(const Duration(seconds: 50));
    await tester.tapAt(const Offset(200, 200));
    await pass(const Duration(seconds: 50));
    expect(ticking(), isTrue, reason: 'the minute starts over with a touch');
    // The rest of the minute, and what is in the air coming down.
    await pass(const Duration(seconds: 60));
    expect(ticking(), isFalse);

    await tester.tapAt(const Offset(200, 200));
    await tester.pump();
    expect(ticking(), isTrue);
  });

  testWidgets('turned off and on again it falls, however long it was left', (tester) async {
    await tester.pumpWidget(scene());
    for (var i = 0; i < 4000 && ticking(); i++) {
      await tester.pump(const Duration(milliseconds: 33));
    }
    expect(ticking(), isFalse);
    await tester.pumpWidget(scene(enabled: false));
    await tester.pumpWidget(scene());
    for (var i = 0; i < 300; i++) {
      await tester.pump(const Duration(milliseconds: 33));
    }
    expect(ticking(), isTrue);
  });

  testWidgets('a minute is a minute at ten frames a second', (tester) async {
    await tester.pumpWidget(scene());
    // The minute, then what is in the air: slowed down with the frames.
    var frames = 0;
    while (ticking() && frames < 2000) {
      await tester.pump(const Duration(milliseconds: 100));
      frames++;
    }
    expect(ticking(), isFalse);
    expect(frames, lessThan(1500));
  });
}
