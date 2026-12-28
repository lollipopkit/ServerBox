import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/view/widget/group_title.dart';

/// The heading measures its name as `Text` draws it: with the inherited
/// style merged in, so a long summary leaves the rule its room.
void main() {
  testWidgets('an inherited style counts when the name is measured', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(600, 200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          // Wider than the heading's own style alone: what a configured
          // font does to the name.
          child: DefaultTextStyle(
            style: const TextStyle(wordSpacing: 60),
            child: GroupTitle(
              'a b c',
              right: 'x' * 200,
              padding: EdgeInsets.zero,
            ),
          ),
        ),
      ),
    );

    // No overflow, and the rule keeps its minimum.
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(Divider)).width, closeTo(17, 1));
  });

  testWidgets('GroupTitle with mark extends its divider to the full width', (
    tester,
  ) async {
    const totalWidth = 360.0;
    const hPad = 3.0;

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: totalWidth,
              child: GroupTitle(
                'Linux',
                mark: Text('Beta'),
                padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 7),
              ),
            ),
          ),
        ),
      ),
    );

    final dividerRect = tester.getRect(find.byType(Divider));
    expect(dividerRect.right, closeTo(totalWidth - hPad, 0.5));
    expect(dividerRect.width, greaterThan(totalWidth * 0.6));
  });

  testWidgets(
    'wide mark reserves title width and never overflows when narrow or scaled',
    (tester) async {
      for (final (width, scale) in [(120.0, 1.0), (220.0, 2.0), (320.0, 1.0)]) {
        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: width,
                    child: GroupTitle(
                      'Device & Linux Long Heading',
                      mark: const SizedBox(width: 200, height: 16),
                      tip: 'Help markdown',
                      onTap: () {},
                      right: 'x' * 80,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        expect(
          tester.takeException(),
          isNull,
          reason: 'width=$width scale=$scale',
        );
        expect(
          tester.getSize(find.text('DEVICE & LINUX LONG HEADING')).width,
          greaterThan(0),
          reason: 'title must remain visible at width=$width scale=$scale',
        );
        expect(
          tester.getSize(find.byType(Divider)).width,
          greaterThanOrEqualTo(16.5),
          reason: 'width=$width scale=$scale',
        );
      }
    },
  );

  testWidgets(
    'handles RTL layout, hit testing, unbounded minWidth, intrinsic sizing, and toggling right',
    (tester) async {
      var tapped = 0;

      Widget buildApp({required String? right, required TextDirection dir}) {
        return MaterialApp(
          home: Directionality(
            textDirection: dir,
            child: Scaffold(
              body: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 300,
                    child: GroupTitle(
                      'Linux',
                      mark: const Text('Beta'),
                      right: right,
                      onTap: () => tapped++,
                      padding: EdgeInsets.zero,
                    ),
                  ),
                  IntrinsicWidth(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 280),
                      child: const GroupTitle(
                        'Linux',
                        right: '6',
                        padding: EdgeInsets.zero,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(buildApp(right: '6', dir: TextDirection.rtl));
      expect(tester.takeException(), isNull);

      final titleRect = tester.getRect(find.text('LINUX').first);
      final rightRect = tester.getRect(find.text('6').first);
      expect(titleRect.left, greaterThan(rightRect.right));

      await tester.tap(find.text('LINUX').first);
      expect(tapped, 1);

      // Unbounded minWidth stretches rule instead of leaving a dead gap.
      final unboundedDivider = tester.getSize(find.byType(Divider).last);
      expect(unboundedDivider.width, greaterThan(150));

      // Toggling right from non-null to null updates layout cleanly.
      await tester.pumpWidget(buildApp(right: null, dir: TextDirection.ltr));
      expect(tester.takeException(), isNull);
      expect(
        tester.getRect(find.byType(Divider).first).right,
        closeTo(300.0, 0.5),
      );
    },
  );
}
