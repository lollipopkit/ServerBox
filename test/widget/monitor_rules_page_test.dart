/// `MonitorRulesPage`: a rule the agent accepts, whichever type is picked.
library;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/server/monitor/monitor_settings.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/monitor/settings/lists.dart';

void main() {
  Future<List<List<MonitorRule>>> open(
    WidgetTester tester,
    List<MonitorRule> rules,
  ) async {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final saved = <List<MonitorRule>>[];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: MonitorRulesPage(
            args: MonitorRulesArgs(
              rules: rules,
              settings: MonitorSettings.fromJson(const {}),
              onChanged: saved.add,
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    return saved;
  }

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> pickType(WidgetTester tester, String from, String to) async {
    await tester.tap(find.text(from).last);
    await frames(tester);
    await tester.tap(find.text(to).last);
    await frames(tester);
  }

  testWidgets('a new rule names no reading, which is the whole of its type', (
    tester,
  ) async {
    final saved = await open(tester, const []);
    await tester.tap(find.byIcon(Icons.add));
    await frames(tester);
    await pickType(tester, 'cpu', 'memory');
    await tester.tap(find.text(libL10n.ok));
    await frames(tester);

    final rule = saved.single.single;
    expect(rule.monitorType, 'memory');
    expect(rule.matcher, isEmpty);
  });

  testWidgets('a new type brings a threshold in its unit, a typed one stays', (
    tester,
  ) async {
    final saved = await open(tester, const []);
    await tester.tap(find.byIcon(Icons.add));
    await frames(tester);
    await pickType(tester, 'cpu', 'network');
    expect(find.text('>=10m/s'), findsOneWidget);
    await pickType(tester, 'network', 'temperature');
    await tester.enterText(find.text('>=70c'), '>=85c');
    await pickType(tester, 'temperature', 'disk');
    await tester.tap(find.text(libL10n.ok));
    await frames(tester);
    expect(saved.single.single.monitorType, 'disk');
    expect(saved.single.single.threshold, '>=85c');
  });

  testWidgets('another type lets go of the reading of the old one', (
    tester,
  ) async {
    final saved = await open(tester, const [
      MonitorRule(
        name: 'core',
        monitorType: 'cpu',
        threshold: '>=80%',
        matcher: 'cpu0',
      ),
    ]);
    await tester.tap(find.text('core'));
    await frames(tester);
    // The type it has already changes nothing.
    await pickType(tester, 'cpu', 'cpu');
    expect(find.text('cpu0'), findsOneWidget);
    await pickType(tester, 'cpu', 'swap');
    await tester.tap(find.text(libL10n.ok));
    await frames(tester);

    expect(saved.single.single.monitorType, 'swap');
    expect(saved.single.single.matcher, isEmpty);
  });
}
