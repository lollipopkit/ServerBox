import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/app/motion.dart';
import 'package:server_box/data/res/build_data.dart';
import 'package:server_box/data/res/setting_range.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/setting/tiles.dart';

import '../../helpers/test_db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await openTestDb();
    AppUpdateIface.resetForTest();
  });

  tearDown(() async {
    AppUpdateIface.resetForTest();
    await closeTestDb();
  });

  Future<void> pumpTile(WidgetTester tester, Widget child) async {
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
              return Scaffold(body: SingleChildScrollView(child: child));
            },
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('LocaleTile renders language and updates locale prop on pick', (
    tester,
  ) async {
    await pumpTile(tester, const LocaleTile());

    expect(find.text(libL10n.language), findsOneWidget);

    await tester.tap(find.byType(ListTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Pick a supported locale other than empty
    final target = AppLocalizations.supportedLocales.firstWhere(
      (l) => l.code == 'ja',
      orElse: () => AppLocalizations.supportedLocales.last,
    );
    await tester.scrollUntilVisible(
      find.text(target.nativeName),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text(target.nativeName));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(Stores.setting.locale.fetch(), target.code);
  });

  testWidgets(
    'CheckUpdateTile displays version/checking states and triggers manual check',
    (tester) async {
      var checks = 0;
      await pumpTile(
        tester,
        CheckUpdateTile(onCheck: () => checks++),
      );

      expect(find.text(libL10n.checkUpdate), findsOneWidget);
      expect(
        find.text(libL10n.versionUnknownUpdate(BuildData.build)),
        findsOneWidget,
      );
      expect(find.text(app_locale.l10n.checkNow), findsOneWidget);
      expect(find.byType(Switch), findsNothing);

      await tester.tap(find.text(app_locale.l10n.checkNow));
      await tester.pump();
      expect(checks, 1);

      // Tapping the ListTile body also triggers manual check.
      await tester.tap(find.text(libL10n.checkUpdate));
      await tester.pump();
      expect(checks, 2);

      AppUpdateIface.setCheckingForTest(true);
      await tester.pump();
      expect(find.text(app_locale.l10n.checkingUpdate), findsOneWidget);
      expect(find.byType(SizedLoading), findsOneWidget);

      // Tapping while checking is a no-op.
      await tester.tap(find.byType(ListTile));
      await tester.pump();
      expect(checks, 2);

      AppUpdateIface.setCheckingForTest(false);
      AppUpdateIface.newestBuild.value = BuildData.build + 5;
      await tester.pump();
      expect(
        find.text(libL10n.versionHasUpdate(BuildData.build + 5)),
        findsOneWidget,
      );
      expect(find.text(libL10n.update), findsOneWidget);

      await tester.tap(find.text(libL10n.update));
      await tester.pump();
      expect(checks, 3);

      AppUpdateIface.newestBuild.value = BuildData.build;
      await tester.pump();
      expect(
        find.text(libL10n.versionUpdated(BuildData.build)),
        findsOneWidget,
      );
      expect(find.text(app_locale.l10n.checkNow), findsOneWidget);
    },
  );

  testWidgets(
    'CheckUpdateTile stacks status pill below subtitle on narrow large-text viewport',
    (tester) async {
      tester.view.physicalSize = const Size(320, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      AppUpdateIface.newestBuild.value = BuildData.build + 5;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            locale: const Locale('de'),
            localizationsDelegates: appLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2.0),
              ),
              child: child!,
            ),
            home: Builder(
              builder: (context) {
                app_locale.l10n = AppLocalizations.of(context)!;
                context.setLibL10n();
                return const Scaffold(
                  body: SingleChildScrollView(child: CheckUpdateTile()),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      final subtitleRect = tester.getRect(
        find.text(libL10n.versionHasUpdate(BuildData.build + 5)),
      );
      final pillRect = tester.getRect(find.text(libL10n.update));
      expect(pillRect.top, greaterThanOrEqualTo(subtitleRect.bottom));
      expect(subtitleRect.width, greaterThan(150));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('AutoCheckUpdateTile toggles autoCheckAppUpdate', (tester) async {
    await pumpTile(tester, const AutoCheckUpdateTile());

    expect(find.text(app_locale.l10n.autoCheckUpdate), findsOneWidget);
    final before = Stores.setting.autoCheckAppUpdate.fetch();
    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(Stores.setting.autoCheckAppUpdate.fetch(), !before);
  });

  testWidgets('UpdateIntervalTile displays manual/seconds and applies preset', (
    tester,
  ) async {
    Stores.setting.serverStatusUpdateInterval.put(0);
    await pumpTile(tester, const UpdateIntervalTile());

    expect(
      find.text(app_locale.l10n.updateServerStatusInterval),
      findsOneWidget,
    );
    expect(find.text(libL10n.manual), findsAtLeastNWidgets(1));

    await tester.tap(find.text('5 ${app_locale.l10n.second}'));
    await tester.pump();

    expect(Stores.setting.serverStatusUpdateInterval.fetch(), 5);
  });

  testWidgets('MotionPrefTile displays current preference and updates on pick', (
    tester,
  ) async {
    Stores.setting.motionPref.put(MotionPref.system);
    await pumpTile(tester, const MotionPrefTile());

    expect(find.text(app_locale.l10n.reduceMotion), findsOneWidget);
    expect(find.text(libL10n.followSystem), findsOneWidget);

    await tester.tap(find.byType(ListTile));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    await tester.tap(find.text(libL10n.enabled));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();

    expect(Stores.setting.motionPref.fetch(), MotionPref.reduce);
    expect(find.text(libL10n.enabled), findsOneWidget);
  });

  testWidgets('SettingsSliderTile supports presets, exact input validation, and commit', (
    tester,
  ) async {
    final prop = Stores.setting.termFontSize;
    prop.put(12.0);
    final committed = <double>[];

    await pumpTile(
      tester,
      SettingsSliderTile(
        icon: Icons.format_size,
        label: 'Font size',
        tip: 'Tip text',
        prop: prop,
        min: 8,
        max: 24,
        step: 1,
        presets: const [10, 14, 18],
        format: (v) => '${v.toStringAsFixed(0)} pt',
        onCommitted: committed.add,
      ),
    );

    expect(find.text('Font size'), findsOneWidget);
    expect(find.text('12 pt'), findsOneWidget);

    // Tap preset
    await tester.tap(find.text('14 pt'));
    await tester.pump();
    expect(prop.fetch(), 14.0);
    expect(committed, [14.0]);

    // Tap value text to open exact input sheet
    await tester.tap(find.text('14 pt').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Invalid out-of-range value does not commit
    await tester.enterText(find.byType(TextField), '99');
    await tester.tap(find.text(libL10n.ok));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(prop.fetch(), 14.0);

    // Valid value commits and closes sheet
    await tester.enterText(find.byType(TextField), '16');
    await tester.tap(find.text(libL10n.ok));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(prop.fetch(), 16.0);
    expect(committed, [14.0, 16.0]);
  });

  testWidgets('SettingsIntSliderTile maps nearest value, applies preset, and opens picker', (
    tester,
  ) async {
    final prop = Stores.setting.maxRetryCount;
    prop.put(4); // Not in [0, 3, 5, 10] -> nearest is 3
    final committed = <int>[];

    await pumpTile(
      tester,
      SettingsIntSliderTile(
        icon: Icons.repeat,
        label: 'Retries',
        prop: prop,
        values: const [0, 3, 5, 10],
        presets: const [0, 5],
        format: (v) => '$v times',
        onCommitted: committed.add,
      ),
    );

    expect(find.text('Retries'), findsOneWidget);
    expect(find.text('4 times'), findsOneWidget);

    // Tap preset
    await tester.tap(find.text('5 times'));
    await tester.pump();
    expect(prop.fetch(), 5);
    expect(committed, [5]);

    // Tap value text to open picker sheet
    await tester.tap(find.text('5 times').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.tap(find.text('10 times'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(prop.fetch(), 10);
    expect(committed, [5, 10]);
  });

  testWidgets('SettingsIntSliderTile with exactRange opens integer input and validates bounds', (
    tester,
  ) async {
    final prop = Stores.setting.timeout;
    // Out-of-range stored values map cleanly to the slider endpoints without asserting.
    prop.put(0);
    final committed = <int>[];

    await pumpTile(
      tester,
      SettingsIntSliderTile(
        icon: Icons.hourglass_bottom_outlined,
        label: 'Connection timeout',
        prop: prop,
        values: const [1, 5, 10, 15, 30, 60, 120],
        presets: const [5, 15, 30],
        exactRange: SettingRange.timeout,
        format: (v) => '$v s',
        onCommitted: committed.add,
      ),
    );
    expect(find.text('0 s'), findsOneWidget);

    prop.put(300);
    await tester.pump();
    expect(find.text('300 s'), findsOneWidget);

    // Tap preset
    await tester.tap(find.text('15 s'));
    await tester.pump();
    expect(prop.fetch(), 15);
    expect(committed, [15]);

    // Tap value text to open exact integer input sheet
    await tester.tap(find.text('15 s').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Reject out-of-range, negative, blank, and non-integer values
    for (final bad in const ['0', '-5', '   ', '121', '12.5']) {
      await tester.enterText(find.byType(TextField), bad);
      await tester.tap(find.text(libL10n.ok));
      await tester.pump();
      expect(prop.fetch(), 15);
    }

    // Valid custom integer saves via keyboard submit and closes sheet
    await tester.enterText(find.byType(TextField), '25');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(prop.fetch(), 25);
    expect(committed, [15, 25]);
  });
}
