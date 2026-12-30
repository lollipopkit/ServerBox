import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/feature.dart';
import 'package:server_box/data/model/app/server_detail_card.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';

void main() {
  setUpAll(() {
    l10n = AppLocalizationsEn();
  });

  group('ServerDetailCards', () {
    test('contains only the six configurable detail cards with localized labels', () {
      expect(ServerDetailCards.values, const [
        ServerDetailCards.about,
        ServerDetailCards.sensor,
        ServerDetailCards.pve,
        ServerDetailCards.bmc,
        ServerDetailCards.webApps,
        ServerDetailCards.custom,
      ]);
      expect(ServerDetailCards.about.toStr, libL10n.about);
      expect(ServerDetailCards.sensor.toStr, libL10n.sensors);
      expect(ServerDetailCards.pve.toStr, 'PVE');
      expect(ServerDetailCards.bmc.toStr, 'BMC');
      expect(ServerDetailCards.webApps.toStr, l10n.webApps);
      expect(ServerDetailCards.custom.toStr, libL10n.cmd);
    });

    test('mark reflects feature beta state', () {
      expect(ServerDetailCards.bmc.mark, Feature.bmc.beta ? isA<BetaTag>() : isNull);
      expect(
        ServerDetailCards.webApps.mark,
        Feature.monitor.beta ? isA<BetaTag>() : isNull,
      );
      for (final card in ServerDetailCards.values) {
        if (card == ServerDetailCards.bmc || card == ServerDetailCards.webApps) {
          continue;
        }
        expect(card.mark, isNull, reason: card.name);
      }
    });

    test('listTitle returns plain Text when card has no mark', () {
      final title = ServerDetailCards.about.listTitle;
      expect(title, isA<Text>());
      expect((title as Text).data, libL10n.about);
    });

    test('listTitle returns Row with Text and BetaTag when card has a mark', () {
      final title = ServerDetailCards.bmc.listTitle;
      if (Feature.bmc.beta) {
        expect(title, isA<Row>());
        final row = title as Row;
        expect(row.mainAxisSize, MainAxisSize.min);
        expect(row.children.length, 3);
        expect(row.children[0], isA<Flexible>());
        expect(row.children[1], isA<SizedBox>());
        expect(row.children[2], isA<BetaTag>());
      } else {
        expect(title, isA<Text>());
      }
    });

    testWidgets('listTitle renders cleanly for both marked and unmarked cards', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                ServerDetailCards.about.listTitle,
                ServerDetailCards.bmc.listTitle,
              ],
            ),
          ),
        ),
      );

      expect(find.text(libL10n.about), findsOneWidget);
      expect(find.text('BMC'), findsOneWidget);
    });
  });
}
