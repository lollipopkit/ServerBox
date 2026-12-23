import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/widget/proxy_command_sheet.dart';

void main() {
  Widget wrap(Widget child) {
    return MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: app_locale.appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) {
          app_locale.l10n = AppLocalizations.of(context)!;
          context.setLibL10n();
          return Scaffold(body: child);
        },
      ),
    );
  }

  testWidgets(
    'showProxyCommandImportReviewSheet shows full commands and omits ProxyCommand by default',
    (tester) async {
      bool? choice;
      const fullCmd =
          "/bin/sh -c 'open -a Calculator; printf \"SSH-2.0-poc\\n\"; sleep 5'";

      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                choice = await showProxyCommandImportReviewSheet(context, [
                  (name: 'poc-host', command: fullCmd),
                ]);
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );

      // 1. Default OK without checking checkbox -> returns false (omit ProxyCommand).
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('poc-host'), findsOneWidget);
      expect(find.text(fullCmd), findsOneWidget);
      final checkbox = tester.widget<CheckboxListTile>(
        find.byType(CheckboxListTile),
      );
      expect(checkbox.value, isFalse);

      await tester.tap(find.text(libL10n.ok));
      await tester.pumpAndSettle();
      expect(choice, isFalse);

      // 2. Cancel -> returns null.
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(libL10n.cancel));
      await tester.pumpAndSettle();
      expect(choice, isNull);

      // 3. Explicitly check opt-in box then OK -> returns true.
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.text(libL10n.ok));
      await tester.pumpAndSettle();
      expect(choice, isTrue);
    },
  );
}
