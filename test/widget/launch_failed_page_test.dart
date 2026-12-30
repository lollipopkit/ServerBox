import 'dart:ui' show Locale;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';
import 'package:server_box/view/page/rescue/launch_failed.dart';
import 'package:server_box/view/page/rescue/rescue_app.dart';

/// What a launch that threw shows instead of no window at all (#1633).
void main() {
  const err = FormatException('Unexpected character (at character 1)');

  testWidgets('it says it failed, what was thrown, and where the logs are', (tester) async {
    await tester.pumpWidget(
      RescueApp(
        page: LaunchFailedPage(err: err, stack: StackTrace.empty, logDir: r'C:\ServerBox\logs'),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.text(l10n.launchFailedTitle), findsOneWidget);
    expect(find.textContaining('Unexpected character'), findsOneWidget);
    expect(find.text(l10n.launchFailedLogs(r'C:\ServerBox\logs')), findsOneWidget);
  });

  testWidgets('without a log directory, it leaves that line out', (tester) async {
    await tester.pumpWidget(
      RescueApp(page: LaunchFailedPage(err: err, stack: StackTrace.empty)),
    );
    await tester.pump();

    expect(find.text(l10n.launchFailedTitle), findsOneWidget);
    expect(find.textContaining(l10n.launchFailedLogs('')), findsNothing);
  });

  testWidgets('RescueApp syncs global l10n alongside libL10n so shared error formatters match locale', (tester) async {
    l10n = AppLocalizationsEn();
    tester.platformDispatcher.localeTestValue = const Locale('zh');
    tester.platformDispatcher.localesTestValue = const [Locale('zh')];
    addTearDown(() {
      tester.platformDispatcher.clearLocaleTestValue();
      tester.platformDispatcher.clearLocalesTestValue();
      l10n = AppLocalizationsEn();
    });

    await tester.pumpWidget(
      RescueApp(
        page: LaunchFailedPage(
          err: const RemoteBackupPasswordMissing(),
          stack: StackTrace.empty,
        ),
      ),
    );
    await tester.pump();

    final zh = lookupAppLocalizations(const Locale('zh'));
    expect(l10n.localeName, zh.localeName);
    expect(libL10n.localeName, 'zh');
    expect(
      const RemoteBackupPasswordMissing().toString(),
      zh.remoteBackupPasswordRequired,
    );
    expect(find.text(zh.launchFailedTitle), findsOneWidget);
    expect(find.text(zh.remoteBackupPasswordRequired), findsOneWidget);

    // Restore global `libL10n` / `l10n` to English for subsequent tests.
    tester.platformDispatcher.clearLocaleTestValue();
    tester.platformDispatcher.clearLocalesTestValue();
    await tester.pumpWidget(const RescueApp(page: SizedBox.shrink()));
    await tester.pump();
  });
}
