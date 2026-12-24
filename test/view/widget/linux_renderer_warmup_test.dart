import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/view/widget/linux_renderer_warmup.dart';

class _IdentityTracker extends StatefulWidget {
  const _IdentityTracker({required this.onInit});

  final VoidCallback onInit;

  @override
  State<_IdentityTracker> createState() => _IdentityTrackerState();
}

class _IdentityTrackerState extends State<_IdentityTracker> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

void main() {
  setUp(LinuxRendererWarmup.resetForTest);
  tearDown(LinuxRendererWarmup.resetForTest);

  testWidgets('skips warmup when disabled', (tester) async {
    LinuxRendererWarmup.enabledOverride = false;
    await tester.pumpWidget(
      const MaterialApp(
        home: LinuxRendererWarmup(child: SizedBox.expand()),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(LinuxRendererWarmup.debugWarmupFramesPainted, 0);
    expect(LinuxRendererWarmup.debugWarmedUp, isFalse);
  });

  testWidgets(
    'paints two warmup frames after first frame without remounting child',
    (tester) async {
      LinuxRendererWarmup.enabledOverride = true;
      var childInits = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: LinuxRendererWarmup(
            child: _IdentityTracker(onInit: () => childInits++),
          ),
        ),
      );
      // Initial frame renders normally without warmup work.
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 0);
      expect(LinuxRendererWarmup.debugWarmedUp, isFalse);

      // Warmup frame 1.
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 1);
      expect(LinuxRendererWarmup.debugWarmedUp, isFalse);

      // Warmup frame 2 paints and its post-frame callback completes warmup.
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 2);
      expect(LinuxRendererWarmup.debugWarmedUp, isTrue);

      // Settled frame paints no warmup layers.
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 2);
      expect(childInits, 1);

      // Mounting another instance in the same process does not re-run warmup.
      await tester.pumpWidget(
        const MaterialApp(
          home: LinuxRendererWarmup(
            key: ValueKey('second'),
            child: SizedBox.expand(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 2);
    },
  );

  testWidgets(
    'disposing mid-warmup allows a newly mounted instance to finish warmup',
    (tester) async {
      LinuxRendererWarmup.enabledOverride = true;

      await tester.pumpWidget(
        const MaterialApp(
          home: LinuxRendererWarmup(child: SizedBox.expand()),
        ),
      );
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 1);

      await tester.pumpWidget(const MaterialApp(home: SizedBox.expand()));
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmedUp, isFalse);

      // A newly mounted warmup widget still completes all steps cleanly.
      await tester.pumpWidget(
        const MaterialApp(
          home: LinuxRendererWarmup(
            key: ValueKey('remounted'),
            child: SizedBox.expand(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 3);
      expect(LinuxRendererWarmup.debugWarmedUp, isTrue);
    },
  );

  testWidgets(
    'waits until size reaches 24x24 before counting warmup frames',
    (tester) async {
      LinuxRendererWarmup.enabledOverride = true;
      final sizeNotifier = ValueNotifier<Size>(const Size.square(16));
      addTearDown(sizeNotifier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: ValueListenableBuilder<Size>(
              valueListenable: sizeNotifier,
              builder: (_, size, _) => SizedBox.fromSize(
                size: size,
                child: const LinuxRendererWarmup(child: SizedBox.expand()),
              ),
            ),
          ),
        ),
      );

      // Below 24x24: must not spin or mark warmed up prematurely.
      await tester.pumpAndSettle();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 0);
      expect(LinuxRendererWarmup.debugWarmedUp, isFalse);

      // Expanding into a visible window completes both warmup frames.
      sizeNotifier.value = const Size.square(64);
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 1);
      expect(LinuxRendererWarmup.debugWarmedUp, isFalse);

      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 2);
      expect(LinuxRendererWarmup.debugWarmedUp, isTrue);
    },
  );

  testWidgets(
    'handles transparent scaffold background, RTL switch, and non-zero offset',
    (tester) async {
      LinuxRendererWarmup.enabledOverride = true;

      Widget buildTree({
        required Color scaffoldBg,
        required TextDirection direction,
      }) => MaterialApp(
        theme: ThemeData(scaffoldBackgroundColor: scaffoldBg),
        home: Directionality(
          textDirection: direction,
          child: const Padding(
            padding: EdgeInsets.all(20),
            child: LinuxRendererWarmup(child: SizedBox.expand()),
          ),
        ),
      );

      await tester.pumpWidget(
        buildTree(scaffoldBg: Colors.transparent, direction: TextDirection.ltr),
      );
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 1);

      await tester.pumpWidget(
        buildTree(scaffoldBg: Colors.white, direction: TextDirection.rtl),
      );
      await tester.pump();
      expect(LinuxRendererWarmup.debugWarmupFramesPainted, 2);
      expect(LinuxRendererWarmup.debugWarmedUp, isTrue);
    },
  );
}
