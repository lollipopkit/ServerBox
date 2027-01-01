import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/res/season.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';
import 'package:server_box/view/page/setting/tiles.dart';

final _en = AppLocalizationsEn();

Widget _wrap(
  Widget child, {
  Brightness brightness = Brightness.light,
  TargetPlatform? platform,
}) {
  return MaterialApp(
    theme: ThemeData(brightness: brightness, platform: platform),
    locale: const Locale('en'),
    localizationsDelegates: const [
      ...appLocalizationsDelegates,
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
  test('AppIconStyle parses known ids and returns null for unknown ids', () {
    expect(AppIconStyle.tryFromId('clean'), AppIconStyle.clean);
    expect(AppIconStyle.tryFromId('pride'), AppIconStyle.pride);
    expect(AppIconStyle.tryFromId('berry'), AppIconStyle.berry);
    expect(AppIconStyle.tryFromId('bordered'), isNull);
    expect(AppIconStyle.tryFromId('lollipop'), isNull);
    expect(AppIconStyle.tryFromId('legacy'), isNull);
    expect(AppIconStyle.tryFromId(null), isNull);
  });

  test('MethodChans.getAppIconOn handles valid, unknown, null, and error responses', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('test/app_icon_chan');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    messenger.setMockMethodCallHandler(channel, (_) async => 'pride');
    expect(await MethodChans.getAppIconOn(channel), AppIconStyle.pride);

    messenger.setMockMethodCallHandler(channel, (_) async => 'AppIconLollipop');
    expect(await MethodChans.getAppIconOn(channel), isNull);

    messenger.setMockMethodCallHandler(channel, (_) async => null);
    expect(await MethodChans.getAppIconOn(channel), isNull);

    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw PlatformException(code: 'APP_ICON', message: 'boom'),
    );
    expect(await MethodChans.getAppIconOn(channel), isNull);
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

    await tester.tap(find.text('Pride'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);

    await tester.tap(find.text('Berry'));
    await tester.pumpAndSettle();
    expect(calls, [AppIconStyle.berry]);
    expect(saved, AppIconStyle.berry);

    await tester.tap(find.text(_en.appIconClean));
    await tester.pumpAndSettle();
    expect(calls, [AppIconStyle.berry, AppIconStyle.clean]);
    expect(saved, AppIconStyle.clean);
  });

  setUp(AppIconTile.resetForTest);

  testWidgets('Snow is offered in winter, and to whoever has it on', (tester) async {
    Future<void> pump(AppIconStyle current, {bool winterOnly = false}) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        _wrap(AppIconTile(winterOnly: winterOnly, loadIcon: () async => current)),
      );
      await tester.pumpAndSettle();
    }

    await pump(AppIconStyle.clean);
    expect(find.text('Snow'), findsNothing);
    await pump(AppIconStyle.snow);
    expect(find.text('Snow'), findsOneWidget);

    Season.clock = () => DateTime(2026, 12, 23);
    await pump(AppIconStyle.clean);
    expect(find.text('Snow'), findsOneWidget);

    await pump(AppIconStyle.berry, winterOnly: true);
    expect(find.text('Berry'), findsOneWidget);
    expect(find.text('Snow'), findsOneWidget);
    expect(find.text('Pride'), findsNothing);
    // Snow chosen, and the page left and come back to.
    await pump(AppIconStyle.snow, winterOnly: true);
    expect(find.text('Berry'), findsOneWidget);
    expect(find.text(_en.appIconClean), findsNothing);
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

    await tester.tap(find.text('Berry'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(attempts, [AppIconStyle.berry]);
    expect(find.text(libL10n.fail), findsOneWidget);

    final cleanText = tester.widget<Text>(find.text(_en.appIconClean));
    final berryText = tester.widget<Text>(find.text('Berry'));
    expect(cleanText.style?.fontWeight, FontWeight.w600);
    expect(berryText.style?.fontWeight, isNot(FontWeight.w600));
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

    await tester.tap(find.text('Berry'));
    await tester.pump();
    await tester.tap(find.text(_en.appIconClean));
    await tester.pump();
    expect(calls, [AppIconStyle.berry]);

    completer.complete(AppIconSetResult.applied);
    await tester.pumpAndSettle();
  });

  testWidgets('AppIconTile renders clean and dark thumbnails per mode and platform', (tester) async {
    Future<BoxDecoration> pumpAndReadCleanDecoration({
      required Brightness brightness,
      required TargetPlatform platform,
    }) async {
      await tester.pumpWidget(
        _wrap(
          AppIconTile(
            loadIcon: () async => AppIconStyle.pride,
            saveIcon: (_) async => AppIconSetResult.applied,
          ),
          brightness: brightness,
          platform: platform,
        ),
      );
      await tester.pumpAndSettle();
      final cleanImage = find.byWidgetPredicate(
        (w) =>
            w is Image &&
            w.image is AssetImage &&
            (w.image as AssetImage).assetName == 'assets/app_icon.png',
      );
      final decoration = tester
          .widget<DecoratedBox>(
            find
                .ancestor(of: cleanImage, matching: find.byType(DecoratedBox))
                .first,
          )
          .decoration;
      expect(decoration, isA<BoxDecoration>());
      return decoration as BoxDecoration;
    }

    final androidDark = await pumpAndReadCleanDecoration(
      brightness: Brightness.dark,
      platform: TargetPlatform.android,
    );
    final images = tester.widgetList<Image>(find.byType(Image)).map((w) {
      final provider = w.image;
      return provider is AssetImage ? provider.assetName : '';
    }).toList();
    expect(images, contains('assets/app_icon_pride_dark.png'));
    expect(images, contains('assets/app_icon_berry_dark.png'));
    expect(androidDark.color, const Color(0xFF000000));
    expect(androidDark.gradient, isNull);

    final iosDark = await pumpAndReadCleanDecoration(
      brightness: Brightness.dark,
      platform: TargetPlatform.iOS,
    );
    expect(iosDark.color, isNull);
    expect(
      iosDark.gradient,
      const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFF202020), Color(0xFF101010)],
      ),
    );

    final iosLight = await pumpAndReadCleanDecoration(
      brightness: Brightness.light,
      platform: TargetPlatform.iOS,
    );
    expect(iosLight.color, const Color(0xFFF8F8FC));
    expect(iosLight.gradient, isNull);

    final androidLight = await pumpAndReadCleanDecoration(
      brightness: Brightness.light,
      platform: TargetPlatform.android,
    );
    expect(androidLight.color, const Color(0xFFF8F8FC));
    expect(androidLight.gradient, isNull);
  });

  testWidgets('AppIconTile lays out 3 options cleanly on narrow screens', (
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
    final prideText = tester.widget<Text>(find.text('Pride'));
    expect(prideText.style?.fontWeight, FontWeight.w600);
  });

  testWidgets('AppIconTile leaves selection empty for unknown legacy icon and allows retry/reset to Clean', (
    tester,
  ) async {
    final calls = <AppIconStyle>[];
    var shouldFail = true;
    await tester.pumpWidget(
      _wrap(
        AppIconTile(
          loadIcon: () async => null,
          saveIcon: (style) async {
            calls.add(style);
            if (shouldFail) {
              shouldFail = false;
              return AppIconSetResult.failed;
            }
            return AppIconSetResult.applied;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    for (final label in ['Pride', 'Berry', _en.appIconClean]) {
      expect(
        tester.widget<Text>(find.text(label)).style?.fontWeight,
        isNot(FontWeight.w600),
      );
      final semantics = tester.widget<Semantics>(
        find
            .ancestor(
              of: find.text(label),
              matching: find.byWidgetPredicate(
                (w) => w is Semantics && w.properties.selected != null,
              ),
            )
            .first,
      );
      expect(semantics.properties.selected, isFalse);
    }

    await tester.tap(find.text(_en.appIconClean));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(calls, [AppIconStyle.clean]);
    expect(find.text(libL10n.fail), findsOneWidget);
    expect(
      tester.widget<Text>(find.text(_en.appIconClean)).style?.fontWeight,
      isNot(FontWeight.w600),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(_en.appIconClean));
    await tester.pumpAndSettle();
    expect(calls, [AppIconStyle.clean, AppIconStyle.clean]);
    expect(
      tester.widget<Text>(find.text(_en.appIconClean)).style?.fontWeight,
      FontWeight.w600,
    );
  });
}
