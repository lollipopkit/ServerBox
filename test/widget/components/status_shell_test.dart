import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/widget/status/density.dart';
import 'package:server_box/view/widget/status/sizes.dart';
import 'package:server_box/view/widget/status/status_shell.dart';

void main() {
  Widget wrap(Widget child, {double width = 600}) => MaterialApp(
    home: Scaffold(
      body: Center(
        child: SizedBox(width: width, child: child),
      ),
    ),
  );

  testWidgets('ServerCardCheck toggles checked and unchecked icons', (
    tester,
  ) async {
    await tester.pumpWidget(wrap(const ServerCardCheck(selected: true)));
    expect(find.byIcon(Icons.check_box), findsOneWidget);

    await tester.pumpWidget(wrap(const ServerCardCheck(selected: false)));
    expect(find.byIcon(Icons.check_box_outline_blank), findsOneWidget);
  });

  testWidgets('StatusDensityCard handles taps, long press, highlighted rows, and accent border', (
    tester,
  ) async {
    var tapped = 0;
    var longPressed = 0;

    await tester.pumpWidget(
      wrap(
        StatusDensityCard(
          density: ServerListDensity.cards,
          leftAccentColor: StatePalette.failed,
          onTap: () => tapped++,
          onLongPress: () => longPressed++,
          child: const Padding(
            padding: EdgeInsets.all(12),
            child: Text('Sample card'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Sample card'));
    await tester.longPress(find.text('Sample card'));
    expect(tapped, 1);
    expect(longPressed, 1);

    await tester.pumpWidget(
      wrap(
        StatusDensityCard(
          density: ServerListDensity.rows,
          highlighted: true,
          rowPosition: RowCardPosition.middle,
          onTap: () => tapped++,
          child: const Text('Highlighted row'),
        ),
      ),
    );
    expect(find.text('Highlighted row'), findsOneWidget);
  });

  testWidgets('StatusMark renders status tones', (
    tester,
  ) async {
    await tester.pumpWidget(
      wrap(
        const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            StatusMark(icon: Icon(Icons.memory), dotColor: StatePalette.failed),
            StatusMark(icon: Icon(Icons.warning), dotColor: StatePalette.warn),
            StatusMark(icon: Icon(Icons.pause), dotColor: StatePalette.idle),
          ],
        ),
      ),
    );

    expect(find.byIcon(Icons.memory), findsOneWidget);
    expect(find.byIcon(Icons.warning), findsOneWidget);
    expect(find.byIcon(Icons.pause), findsOneWidget);
    expect(find.byType(Opacity), findsNothing);
    final idleTheme = tester.widget<IconTheme>(
      find.ancestor(
        of: find.byIcon(Icons.pause),
        matching: find.byType(IconTheme),
      ).first,
    );
    expect(idleTheme.data.color?.a, closeTo(0.55, 0.01));
  });

  testWidgets('StatusCardActionSlot invokes onPressed only when not in selection mode', (
    tester,
  ) async {
    var pressed = 0;

    await tester.pumpWidget(
      wrap(
        StatusCardActionSlot(
          semanticLabel: 'Refresh',
          onPressed: () => pressed++,
          child: const Icon(Icons.refresh, size: 16),
        ),
      ),
    );

    expect(find.byType(Tooltip), findsOneWidget);
    await tester.tap(find.byIcon(Icons.refresh));
    expect(pressed, 1);

    // In bulk selection mode (`selected != null`), the action is not tappable.
    await tester.pumpWidget(
      wrap(
        StatusCardActionSlot(
          semanticLabel: 'Refresh',
          selected: true,
          onPressed: () => pressed++,
          child: const Icon(Icons.refresh, size: 16),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.refresh));
    expect(pressed, 1);
  });

  testWidgets('StatusCardShell renders card fields and selection state', (tester) async {
    await tester.pumpWidget(
      wrap(
        const StatusCardShell(
          name: 'node-1',
          subtitle: '10.0.0.1',
          mark: Icon(Icons.dns),
          dotColor: StatePalette.running,
          action: Icon(Icons.more_vert),
          selected: true,
          rightText: '99.9%',
          body: Text('Card body'),
        ),
      ),
    );

    expect(find.text('node-1'), findsOneWidget);
    expect(find.text('10.0.0.1'), findsOneWidget);
    expect(find.text('99.9%'), findsOneWidget);
    expect(find.text('Card body'), findsOneWidget);
    expect(find.byType(ServerCardCheck), findsOneWidget);
  });

  testWidgets('StatusRowShell switches between narrow and wide layouts', (
    tester,
  ) async {
    Widget buildRow(double width) => wrap(
      StatusRowShell(
        name: 'edge-1',
        subtitle: 'eu-west',
        leadingIcon: const Icon(Icons.cloud, size: 14),
        dotColor: StatePalette.running,
        rowPosition: RowCardPosition.middle,
        middleBuilder: (_) => const Text('middle-metrics'),
        extraWideColumnsBuilder: (_) => const [Text('extra-col')],
        narrowBottom: const Text('narrow-bottom'),
        rightWord: '42ms',
        rightColor: StatePalette.running,
        action: const Icon(Icons.chevron_right),
      ),
      width: width,
    );

    // Narrow (< rowNarrowBreakpoint)
    await tester.pumpWidget(
      buildRow(ServerCardSizes.rowNarrowBreakpoint - 40),
    );
    expect(find.text('edge-1'), findsOneWidget);
    expect(find.text('narrow-bottom'), findsOneWidget);
    expect(find.text('extra-col'), findsNothing);
    expect(find.text('42ms'), findsOneWidget);

    // Wide
    await tester.pumpWidget(
      buildRow(ServerCardSizes.rowNarrowBreakpoint + 120),
    );
    expect(find.text('edge-1'), findsOneWidget);
    expect(find.text('eu-west'), findsOneWidget);
    expect(find.text('middle-metrics'), findsOneWidget);
    expect(find.text('extra-col'), findsOneWidget);
    expect(find.byIcon(Icons.cloud), findsOneWidget);
  });

  testWidgets('StatusGridTileShell renders compact and full layouts', (
    tester,
  ) async {
    // Compact
    await tester.pumpWidget(
      wrap(
        StatusGridTileShell(
          compact: true,
          dotColor: StatePalette.running,
          borderColor: StatePalette.warn,
          title: StatusGridTileShell.defaultTitle('compact-host'),
          valueText: '12%',
          action: const Icon(Icons.refresh, size: 14),
          bottom: const SizedBox.shrink(),
        ),
        width: 220,
      ),
    );
    expect(find.text('compact-host'), findsOneWidget);
    expect(find.text('12%'), findsOneWidget);
    expect(find.byIcon(Icons.refresh), findsOneWidget);

    // Full
    await tester.pumpWidget(
      wrap(
        StatusGridTileShell(
          dotColor: StatePalette.running,
          title: StatusGridTileShell.defaultTitle('sample-host'),
          tagText: 'PROD',
          valueText: '64%',
          rightNote: '4C',
          bottom: const Text('bottom-bar'),
        ),
        width: 220,
      ),
    );
    expect(find.text('sample-host'), findsOneWidget);
    expect(find.text('PROD'), findsOneWidget);
    expect(find.text('64%'), findsOneWidget);
    expect(find.text('4C'), findsOneWidget);
    expect(find.text('bottom-bar'), findsOneWidget);
  });

  testWidgets('StatusGridTileShell scales without overflow and aligns row height', (
    tester,
  ) async {
    final mobile = ServerCardSizes.tileHeightFor(
      const TextScaler.linear(1.0),
      mobile: true,
    );
    expect(mobile, ServerCardSizes.tileTouch);

    for (final scale in const [1.0, 2.5, 3.0, 4.5]) {
      final scaler = TextScaler.linear(scale);
      final expected = ServerCardSizes.tileHeightFor(scaler, mobile: false);
      await tester.pumpWidget(
        wrap(
          MediaQuery(
            data: MediaQueryData(textScaler: scaler),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: StatusGridTileShell(
                    dotColor: StatePalette.running,
                    title: StatusGridTileShell.defaultTitle('srv-1'),
                    tagText: 'CPU',
                    valueText: '42%',
                    rightNote: '4C',
                    bottom: const SizedBox(height: 3.5),
                  ),
                ),
                Expanded(
                  child: StatusGridTileShell(
                    dotColor: StatePalette.running,
                    selected: true,
                    title: StatusGridTileShell.defaultTitle('up-1'),
                    tagText: 'HTTP',
                    valueText: '99.9%',
                    rightNote: '18ms',
                    bottom: const SizedBox(height: 6),
                  ),
                ),
              ],
            ),
          ),
          width: ServerCardSizes.gridColumn * 2,
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'scale=$scale');
      final heights = tester
          .widgetList<StatusGridTileShell>(find.byType(StatusGridTileShell))
          .map((w) => tester.getSize(find.byWidget(w)).height)
          .toList();
      expect(heights[0], closeTo(expected, 0.01), reason: 'scale=$scale');
      expect(heights[1], closeTo(expected, 0.01), reason: 'scale=$scale');

      if (scale == 1.0) {
        final firstTileRect = tester.getRect(
          find.byType(StatusGridTileShell).first,
        );
        // Short tail labels stay flush-right and leave >50% width for title/value.
        expect(
          tester.getRect(find.text('CPU')).right,
          closeTo(firstTileRect.right - 11, 0.01),
        );
        expect(
          tester.getRect(find.text('4C')).right,
          closeTo(firstTileRect.right - 11, 0.01),
        );
        expect(
          tester.getRect(find.text('srv-1')).width,
          greaterThan((firstTileRect.width - 22) * 0.5),
        );
        expect(
          tester.getRect(find.text('42%')).width,
          greaterThan((firstTileRect.width - 22) * 0.5),
        );
      }
    }

    // Tall bottom widget grows past tileHeight without clipping or overflow.
    const tallScaler = TextScaler.linear(3.0);
    final baseAt3x = ServerCardSizes.tileHeightFor(tallScaler, mobile: false);
    await tester.pumpWidget(
      wrap(
        MediaQuery(
          data: const MediaQueryData(textScaler: tallScaler),
          child: StatusGridTileShell(
            dotColor: StatePalette.running,
            title: StatusGridTileShell.defaultTitle('tall-host'),
            tagText: 'PROD',
            valueText: '64%',
            rightNote: '4C',
            bottom: const Text('bottom-bar'),
          ),
        ),
        width: ServerCardSizes.gridColumn,
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final tallRect = tester.getRect(find.byType(StatusGridTileShell));
    expect(tallRect.height, greaterThan(baseAt3x));
    expect(
      tester.getRect(find.text('bottom-bar')).bottom,
      lessThanOrEqualTo(tallRect.bottom),
    );

    // Compact tile grows with text scale and matches tileCompactHeightFor.
    final compactExpected = ServerCardSizes.tileCompactHeightFor(tallScaler);
    await tester.pumpWidget(
      wrap(
        MediaQuery(
          data: const MediaQueryData(textScaler: tallScaler),
          child: StatusGridTileShell(
            compact: true,
            dotColor: StatePalette.running,
            title: StatusGridTileShell.defaultTitle('offline-host'),
            valueText: 'Offline',
            bottom: const SizedBox.shrink(),
          ),
        ),
        width: ServerCardSizes.gridColumn,
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(
      tester.getSize(find.byType(StatusGridTileShell)).height,
      closeTo(compactExpected, 0.01),
    );
  });

  testWidgets('StatusNoticeBanner renders child and handles optional onTap', (
    tester,
  ) async {
    var tapped = 0;

    await tester.pumpWidget(
      wrap(const StatusNoticeBanner(child: Text('Read-only notice'))),
    );
    expect(find.text('Read-only notice'), findsOneWidget);
    expect(find.byType(InkWell), findsNothing);

    await tester.pumpWidget(
      wrap(
        StatusNoticeBanner(
          onTap: () => tapped++,
          child: const Text('Clickable notice'),
        ),
      ),
    );
    await tester.tap(find.text('Clickable notice'));
    expect(tapped, 1);
  });
}
