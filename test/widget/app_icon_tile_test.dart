import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';
import 'package:server_box/view/page/setting/tiles.dart';

final _en = AppLocalizationsEn();

Widget _wrap(Widget child, {Brightness brightness = Brightness.light}) {
  return MaterialApp(
    theme: ThemeData(brightness: brightness),
    locale: const Locale('en'),
    localizationsDelegates: const [
      ...app_locale.appLocalizationsDelegates,
    ],
    supportedLocales: AppLocalizations.supportedLocales,
    builder: (context, child) {
      app_locale.l10n = AppLocalizations.of(context)!;
      context.setLibL10n();
      return ToastHost(child: child!);
    },
    home: Scaffold(body: CardX(child: child)),
  );
}

void main() {
  test('AppIconStyle parses known ids and falls back cleanly', () {
    expect(
      AppIconStyle.fromId('clean', fallback: AppIconStyle.pride),
      AppIconStyle.clean,
    );
    expect(
      AppIconStyle.fromId('pride', fallback: AppIconStyle.clean),
      AppIconStyle.pride,
    );
    expect(
      AppIconStyle.fromId('lollipop', fallback: AppIconStyle.clean),
      AppIconStyle.lollipop,
    );
    expect(
      AppIconStyle.fromId('bordered', fallback: AppIconStyle.clean),
      AppIconStyle.clean,
    );
    expect(
      AppIconStyle.fromId('berry', fallback: AppIconStyle.clean),
      AppIconStyle.berry,
    );
    expect(
      AppIconStyle.fromId('legacy', fallback: AppIconStyle.pride),
      AppIconStyle.pride,
    );
    expect(
      AppIconStyle.fromId(null, fallback: AppIconStyle.clean),
      AppIconStyle.clean,
    );
  });

  testWidgets('AppIconTile loads active icon, ignores duplicate tap, and switches', (
    tester,
  ) async {
    AppIconStyle saved = AppIconStyle.pride;
    final calls = <AppIconStyle>[];
    await tester.pumpWidget(
      _wrap(
        AppIconTile(
          loadIcon: () async => saved,
          saveIcon: (style) async {
            calls.add(style);
            saved = style;
            return AppIconSetResult.applied;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(_en.appIcon), findsOneWidget);
    expect(find.text('Pride'), findsOneWidget);
    expect(find.text('Berry'), findsOneWidget);
    expect(find.text(_en.appIconClean), findsOneWidget);
    expect(find.text('Lollipop'), findsOneWidget);

    await tester.tap(find.text('Pride'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);

    await tester.tap(find.text('Berry'));
    await tester.pumpAndSettle();
    expect(calls, [AppIconStyle.berry]);
    expect(saved, AppIconStyle.berry);

    await tester.tap(find.text('Lollipop'));
    await tester.pumpAndSettle();
    expect(calls, [AppIconStyle.berry, AppIconStyle.lollipop]);
    expect(saved, AppIconStyle.lollipop);
  });

  testWidgets('AppIconTile shows pending toast only when switch is queued', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrap(
        AppIconTile(
          loadIcon: () async => AppIconStyle.clean,
          saveIcon: (style) async => style == AppIconStyle.pride
              ? AppIconSetResult.pending
              : AppIconSetResult.applied,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Pride'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text(_en.appIconPending), findsOneWidget);
    await tester.pumpAndSettle();

    await tester.tap(find.text(_en.appIconClean));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text(_en.appIconPending), findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets('AppIconTile retains previous icon and shows error toast on failure', (
    tester,
  ) async {
    final attempts = <AppIconStyle>[];
    await tester.pumpWidget(
      _wrap(
        AppIconTile(
          loadIcon: () async => AppIconStyle.clean,
          saveIcon: (style) async {
            attempts.add(style);
            return AppIconSetResult.failed;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Lollipop'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(attempts, [AppIconStyle.lollipop]);
    expect(find.text(libL10n.fail), findsOneWidget);

    final cleanText = tester.widget<Text>(find.text(_en.appIconClean));
    final lollipopText = tester.widget<Text>(find.text('Lollipop'));
    expect(cleanText.style?.fontWeight, FontWeight.w600);
    expect(lollipopText.style?.fontWeight, isNot(FontWeight.w600));
    await tester.pumpAndSettle();
  });

  testWidgets('AppIconTile blocks re-entrant taps while applying', (tester) async {
    final completer = Completer<AppIconSetResult>();
    final calls = <AppIconStyle>[];
    await tester.pumpWidget(
      _wrap(
        AppIconTile(
          loadIcon: () async => AppIconStyle.pride,
          saveIcon: (style) {
            calls.add(style);
            return completer.future;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Lollipop'));
    await tester.pump();
    await tester.tap(find.text(_en.appIconClean));
    await tester.pump();
    expect(calls, [AppIconStyle.lollipop]);

    completer.complete(AppIconSetResult.applied);
    await tester.pumpAndSettle();
  });

  testWidgets('AppIconTile renders dark thumbnails in dark mode', (tester) async {
    await tester.pumpWidget(
      _wrap(
        AppIconTile(
          loadIcon: () async => AppIconStyle.pride,
          saveIcon: (_) async => AppIconSetResult.applied,
        ),
        brightness: Brightness.dark,
      ),
    );
    await tester.pumpAndSettle();

    final images = tester.widgetList<Image>(find.byType(Image)).map((w) {
      final provider = w.image;
      return provider is AssetImage ? provider.assetName : '';
    }).toList();
    expect(images, contains('assets/app_icon_pride_dark.png'));
    expect(images, contains('assets/app_icon_berry_dark.png'));
    expect(images, contains('assets/app_icon_lollipop_dark.png'));
  });

  testWidgets('AppIconTile lays out 4 options cleanly on narrow screens', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _wrap(
        AppIconTile(
          loadIcon: () async => AppIconStyle.pride,
          saveIcon: (_) async => AppIconSetResult.applied,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Pride'), findsOneWidget);
    expect(find.text('Berry'), findsOneWidget);
    expect(find.text(_en.appIconClean), findsOneWidget);
    expect(find.text('Lollipop'), findsOneWidget);
    final prideTop = tester.getTopLeft(find.text('Pride')).dy;
    final berryTop = tester.getTopLeft(find.text('Berry')).dy;
    final cleanTop = tester.getTopLeft(find.text(_en.appIconClean)).dy;
    final lollipopTop = tester.getTopLeft(find.text('Lollipop')).dy;
    expect(prideTop, closeTo(berryTop, 1.0));
    expect(cleanTop, closeTo(lollipopTop, 1.0));
    expect(cleanTop, greaterThan(prideTop));
    final prideText = tester.widget<Text>(find.text('Pride'));
    expect(prideText.style?.fontWeight, FontWeight.w600);
  });
}
