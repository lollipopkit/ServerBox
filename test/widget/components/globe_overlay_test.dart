import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/server/geo.dart';
import 'package:server_box/view/widget/globe/overlay.dart';
import 'package:server_box/view/widget/globe/projection.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  GeoCoord coord(double lat, double lon) => GeoCoord.tryNew(lat, lon)!;

  group('placeGlobeItems', () {
    const size = Size(600, 500);
    const center = Offset(300, 220);
    const cardSize = Size(120, 44);

    GlobeProjection makeProjection() => GlobeProjection(
      const GlobeCamera(lat: 0, lon: 0, center: center, radius: 140),
    );

    test('returns empty list when no items are visible', () {
      final projection = makeProjection();
      expect(
        placeGlobeItems(
          items: const [],
          projection: projection,
          size: size,
          center: center,
          cardSize: cardSize,
          unplacedHeight: 0,
          actionSize: Size.zero,
        ),
        isEmpty,
      );

      final hidden = placeGlobeItems(
        items: [
          GlobeItem(
            id: 'far-side',
            coord: coord(0, 180),
            color: Colors.red,
            card: const SizedBox.shrink(),
          ),
        ],
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
      );
      expect(hidden, isEmpty);
    });

    test('keeps placed cards above unplacedHeight band and off corner action', () {
      final projection = makeProjection();
      const unplacedHeight = 110.0;
      const actionSize = Size(80, 40);
      final actionRect = Rect.fromLTWH(
        size.width - kGlobeActionInset - actionSize.width,
        kGlobeActionInset,
        actionSize.width,
        actionSize.height,
      );

      final placements = placeGlobeItems(
        items: [
          GlobeItem(
            id: 'a',
            coord: coord(0, 0),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
          GlobeItem(
            id: 'b',
            coord: coord(-35, 25),
            color: Colors.blue,
            card: const SizedBox.shrink(),
          ),
          GlobeItem(
            id: 'c',
            coord: coord(45, 45),
            color: Colors.orange,
            card: const SizedBox.shrink(),
          ),
        ],
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: unplacedHeight,
        actionSize: actionSize,
      );

      expect(placements, hasLength(3));
      for (final p in placements) {
        expect(p.rect.bottom, lessThanOrEqualTo(size.height - unplacedHeight + 0.01));
        expect(p.rect.overlaps(actionRect), isFalse);
      }
    });

    test('caps visible items to maxLabels front-to-back without counting far side', () {
      final projection = makeProjection();
      final placements = placeGlobeItems(
        items: [
          GlobeItem(
            id: 'center',
            coord: coord(0, 0),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
          GlobeItem(
            id: 'near',
            coord: coord(0, 30),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
          GlobeItem(
            id: 'limb',
            coord: coord(0, 75),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
          GlobeItem(
            id: 'behind',
            coord: coord(0, 180),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
        ],
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: 2,
      );

      expect(placements.map((p) => p.id), ['center', 'near']);
    });

    test('selectedId always gets the first slot when visible, even at maxLabels 0', () {
      final projection = makeProjection();
      final items = [
        GlobeItem(
          id: 'center',
          coord: coord(0, 0),
          color: Colors.green,
          card: const SizedBox.shrink(),
        ),
        GlobeItem(
          id: 'near',
          coord: coord(0, 30),
          color: Colors.green,
          card: const SizedBox.shrink(),
        ),
        GlobeItem(
          id: 'limb',
          coord: coord(0, 75),
          color: Colors.green,
          card: const SizedBox.shrink(),
        ),
        GlobeItem(
          id: 'behind',
          coord: coord(0, 180),
          color: Colors.green,
          card: const SizedBox.shrink(),
        ),
      ];

      final capped = placeGlobeItems(
        items: items,
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: 2,
        selectedId: 'limb',
      );
      expect(capped.map((p) => p.id), ['limb', 'center']);

      final zeroNone = placeGlobeItems(
        items: items,
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: 0,
      );
      expect(zeroNone, isEmpty);

      final zeroSelected = placeGlobeItems(
        items: items,
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: 0,
        selectedId: 'limb',
      );
      expect(zeroSelected.map((p) => p.id), ['limb']);

      final zeroHiddenSelected = placeGlobeItems(
        items: items,
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: 0,
        selectedId: 'behind',
      );
      expect(zeroHiddenSelected, isEmpty);

      final negativeNone = placeGlobeItems(
        items: items,
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: -2,
      );
      expect(negativeNone, isEmpty);

      final negativeSelected = placeGlobeItems(
        items: items,
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: -2,
        selectedId: 'limb',
      );
      expect(negativeSelected.map((p) => p.id), ['limb']);
    });

    test('continuous rotation keeps surviving cards smooth without large jumps', () {
      const desktop = Size(900, 900);
      const desktopCenter = Offset(450, 450);
      const desktopCard = Size(136, 46);
      final nodes = <(String, double, double)>[
        ('tyo', 35.68, 139.77),
        ('hkg', 22.32, 114.17),
        ('hgh', 30.27, 120.15),
        ('txg', 24.15, 120.67),
        ('tvs', 25.03, 121.56),
        ('syd', -33.87, 151.21),
        ('lax', 34.05, -118.24),
        ('slc', 40.76, -111.89),
        ('yul', 45.50, -73.57),
        ('swf', 41.50, -74.10),
        ('fra', 50.11, 8.68),
        ('fra-ix', 50.12, 8.70),
        ('ams', 52.37, 4.90),
        ('cvt', 52.41, -1.51),
        ('16lab', 37.57, 126.98),
        ('sin', 1.35, 103.82),
        ('icn', 37.46, 126.44),
        ('kix', 34.43, 135.24),
        ('sjc', 37.34, -121.89),
        ('sea', 47.61, -122.33),
        ('ord', 41.88, -87.63),
        ('jfk', 40.71, -74.01),
        ('mia', 25.76, -80.19),
        ('gru', -23.55, -46.63),
        ('lhr', 51.51, -0.13),
        ('cdg', 48.86, 2.35),
        ('zrh', 47.37, 8.54),
        ('arn', 59.33, 18.07),
        ('dxb', 25.20, 55.27),
        ('bom', 19.08, 72.88),
      ];
      final items = [
        for (final (id, lat, lon) in nodes)
          GlobeItem(
            id: id,
            coord: coord(lat, lon),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
      ];

      final cap = globeLabelCapacity(size: desktop, cardSize: desktopCard);
      var prevCenters = <String, Offset>{};
      var prevAnchors = <String, Offset>{};
      var sticky = <String>{};
      var maxJump = 0.0;
      String? worstJump;

      for (var step = 0; step < 120; step++) {
        final lon = 120.0 - step * 0.5;
        final proj = GlobeProjection(
          GlobeCamera(
            lat: 30,
            lon: lon,
            center: desktopCenter,
            radius: desktop.shortestSide / 2 * kGlobeBaseRadiusFraction,
          ),
        );
        final placements = placeGlobeItems(
          items: items,
          projection: proj,
          size: desktop,
          center: desktopCenter,
          cardSize: desktopCard,
          unplacedHeight: 0,
          actionSize: const Size(40, 40),
          maxLabels: cap,
          stickyIds: sticky,
          previousCenters: prevCenters.isEmpty ? null : prevCenters,
          previousAnchors: prevAnchors.isEmpty ? null : prevAnchors,
        );

        for (var i = 0; i < placements.length; i++) {
          for (var j = i + 1; j < placements.length; j++) {
            expect(
              placements[i].rect.overlaps(placements[j].rect),
              isFalse,
              reason:
                  'step $step overlap between ${placements[i].id} and ${placements[j].id}',
            );
          }
        }

        final currentIds = {for (final p in placements) p.id};
        if (prevCenters.isNotEmpty) {
          final entered = currentIds.difference(sticky);
          final exited = sticky.difference(currentIds);
          for (final p in placements) {
            final prev = prevCenters[p.id];
            if (prev == null) continue;
            final jump = (p.rect.center - prev).distance;
            if (jump > maxJump) {
              maxJump = jump;
              final aDelta = prevAnchors[p.id] == null
                  ? Offset.zero
                  : p.anchor - prevAnchors[p.id]!;
              worstJump =
                  '${p.id} at step $step (${jump.toStringAsFixed(1)}px, '
                  'prev=$prev -> now=${p.rect.center}, aDelta=$aDelta, '
                  'entered=$entered, exited=$exited)';
            }
          }
        }

        prevCenters = {for (final p in placements) p.id: p.rect.center};
        prevAnchors = {for (final p in placements) p.id: p.anchor};
        sticky = {for (final p in placements) p.id};
      }

      expect(
        maxJump,
        lessThan(24.0),
        reason: 'worst single-step card jump was $worstJump',
      );
    });

    test('stickyIds keeps slightly shallower cards near centre but releases near the limb', () {
      final projection = makeProjection();
      // `front` at lon 20 deg (depth ≈ 0.94), `sticky` at lon 25 deg (depth ≈ 0.91).
      // Difference is 0.03 < kGlobeCardKeepHysteresis (0.10), so `sticky` stays.
      final kept = placeGlobeItems(
        items: [
          GlobeItem(
            id: 'front',
            coord: coord(0, 20),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
          GlobeItem(
            id: 'sticky',
            coord: coord(0, 25),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
        ],
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: 1,
        stickyIds: const {'sticky'},
      );
      expect(kept.map((p) => p.id), ['sticky']);

      // Near the limb (lon 88 deg, depth ≈ 0.035), hysteresis fades with
      // horizonFadeAt so a fresher card at lon 84 deg (depth ≈ 0.105) wins.
      final released = placeGlobeItems(
        items: [
          GlobeItem(
            id: 'fresher',
            coord: coord(0, 84),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
          GlobeItem(
            id: 'limb-sticky',
            coord: coord(0, 88),
            color: Colors.green,
            card: const SizedBox.shrink(),
          ),
        ],
        projection: projection,
        size: size,
        center: center,
        cardSize: cardSize,
        unplacedHeight: 0,
        actionSize: Size.zero,
        maxLabels: 1,
        stickyIds: const {'limb-sticky'},
      );
      expect(released.map((p) => p.id), ['fresher']);
    });
  });

  group('globeLabelCapacity', () {
    const card = Size(136, 46);

    test('scales with viewport size and stays within bounds', () {
      final tiny = globeLabelCapacity(size: const Size(120, 120), cardSize: card);
      final phone = globeLabelCapacity(
        size: const Size(390, 800),
        cardSize: card,
        unplacedHeight: 110,
      );
      final desktop = globeLabelCapacity(
        size: const Size(1400, 900),
        cardSize: card,
      );

      expect(tiny, greaterThanOrEqualTo(kMinAutoGlobeLabels));
      expect(phone, greaterThan(tiny));
      expect(desktop, greaterThan(phone));
      expect(desktop, lessThanOrEqualTo(kMaxAutoGlobeLabels));
    });

    test('shrinks when unplacedHeight reduces free vertical room', () {
      final full = globeLabelCapacity(
        size: const Size(390, 760),
        cardSize: card,
      );
      final reduced = globeLabelCapacity(
        size: const Size(390, 760),
        cardSize: card,
        unplacedHeight: 180,
      );
      expect(reduced, lessThan(full));
    });

    test('handles zero, negative, non-finite, and oversized strip inputs safely', () {
      expect(
        globeLabelCapacity(size: Size.zero, cardSize: card),
        kMinAutoGlobeLabels,
      );
      expect(
        globeLabelCapacity(size: const Size(1000, 0), cardSize: card),
        kMinAutoGlobeLabels,
      );
      expect(
        globeLabelCapacity(size: const Size(1000, -50), cardSize: card),
        kMinAutoGlobeLabels,
      );
      expect(
        globeLabelCapacity(size: Size.infinite, cardSize: card),
        kMinAutoGlobeLabels,
      );
      expect(
        globeLabelCapacity(
          size: const Size(double.nan, 600),
          cardSize: card,
        ),
        kMinAutoGlobeLabels,
      );
      expect(
        globeLabelCapacity(
          size: const Size(400, 600),
          cardSize: card,
          unplacedHeight: 600,
        ),
        kMinAutoGlobeLabels,
      );
      expect(
        globeLabelCapacity(
          size: const Size(400, 600),
          cardSize: card,
          unplacedHeight: 900,
        ),
        kMinAutoGlobeLabels,
      );
      expect(
        globeLabelCapacity(
          size: const Size(400, 600),
          cardSize: card,
          unplacedHeight: -200,
        ),
        globeLabelCapacity(size: const Size(400, 600), cardSize: card),
      );
      expect(
        globeLabelCapacity(
          size: const Size(400, 600),
          cardSize: const Size(-10, -10),
        ),
        kMaxAutoGlobeLabels,
      );
      expect(
        globeLabelCapacity(
          size: const Size(400, 600),
          cardSize: card,
          gap: -10,
        ),
        globeLabelCapacity(size: const Size(400, 600), cardSize: card, gap: 0),
      );
    });
  });

  group('GlobeUnplacedStrip', () {
    testWidgets('renders label, action, and horizontally scrollable items', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GlobeUnplacedStrip(
              label: 'Unplaced',
              action: const Icon(Icons.info_outline),
              unplaced: const [
                Chip(label: Text('srv-1')),
                Chip(label: Text('srv-2')),
              ],
            ),
          ),
        ),
      );

      expect(find.text('Unplaced'), findsOneWidget);
      expect(find.byIcon(Icons.info_outline), findsOneWidget);
      expect(find.text('srv-1'), findsOneWidget);
      expect(find.text('srv-2'), findsOneWidget);

      final scroll = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView),
      );
      expect(scroll.scrollDirection, Axis.horizontal);
    });

    testWidgets('omits label and action cleanly when null', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: GlobeUnplacedStrip(
              unplaced: [Text('only-item')],
            ),
          ),
        ),
      );

      expect(find.text('only-item'), findsOneWidget);
      expect(find.byType(Flexible), findsNothing);
    });
  });
}
