import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/app/server_detail_card.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/setting/seq/srv_detail_cards.dart';

import '../../helpers/test_db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(openTestDb);
  tearDown(closeTestDb);

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return const Scaffold(body: ServerDetailCardsPage());
            },
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('lists all live ServerDetailCards and ignores legacy disabled names', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(600, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Stores.setting.detailCardDisabled.put(['cpu', 'gpu', 'smart', 'battery']);
    await pumpPage(tester);

    for (final card in ServerDetailCards.values) {
      expect(find.text(card.toStr), findsOneWidget);
    }
    expect(find.byType(ListTile), findsNWidgets(ServerDetailCards.values.length));
  });

  testWidgets('reflects initially disabled cards and persists toggles', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(600, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Stores.setting.detailCardDisabled.put([ServerDetailCards.sensor.name]);
    await pumpPage(tester);

    final sensorTileFinder = find.ancestor(
      of: find.text(ServerDetailCards.sensor.toStr),
      matching: find.byType(ListTile),
    );
    bool on(Finder tile) => tester
        .widget<SwitchX>(find.descendant(of: tile, matching: find.byType(SwitchX)))
        .value;
    expect(on(sensorTileFinder), isFalse);

    // Re-enable Sensor
    await tester.tap(sensorTileFinder);
    await tester.pump();
    expect(on(sensorTileFinder), isTrue);
    expect(
      Stores.setting.detailCardDisabled.fetch(),
      isNot(contains(ServerDetailCards.sensor.name)),
    );

    // Disable About
    final aboutTileFinder = find.ancestor(
      of: find.text(ServerDetailCards.about.toStr),
      matching: find.byType(ListTile),
    );
    expect(on(aboutTileFinder), isTrue);
    await tester.tap(aboutTileFinder);
    await tester.pump();
    expect(on(aboutTileFinder), isFalse);
    expect(
      Stores.setting.detailCardDisabled.fetch(),
      contains(ServerDetailCards.about.name),
    );
  });
}
