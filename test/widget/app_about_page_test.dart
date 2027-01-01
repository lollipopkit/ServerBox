import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/res/build_data.dart';
import 'package:server_box/data/res/github_id.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';
import 'package:server_box/view/page/setting/about.dart';
import 'package:server_box/view/widget/group_title.dart';

import '../helpers/test_db.dart';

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

  Future<void> pumpAbout(
    WidgetTester tester, {
    Size size = const Size(1120, 900),
    Brightness brightness = Brightness.dark,
    double textScale = 1.0,
    Locale locale = const Locale('en'),
    void Function(String url)? onLaunchUrl,
    VoidCallback? onCheckUpdate,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: locale,
          theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF880E4F),
              brightness: brightness,
            ),
            useMaterial3: true,
          ),
          localizationsDelegates: const [...appLocalizationsDelegates],
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(textScale),
            ),
            child: ResponsivePoints.builder(context, child),
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) {
                app_locale.l10n = AppLocalizations.of(context)!;
                context.setLibL10n();
                return AppAboutPage(
                  onLaunchUrl: onLaunchUrl,
                  onCheckUpdate: onCheckUpdate,
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets(
    'renders layout cleanly across narrow, boundary, desktop, long-locale, and large text scale',
    (tester) async {
      final l = AppLocalizationsEn();
      for (final (size, brightness, textScale, locale) in [
        (const Size(320, 844), Brightness.dark, 2.0, const Locale('en')),
        (const Size(390, 844), Brightness.dark, 1.0, const Locale('en')),
        (const Size(640, 900), Brightness.light, 1.0, const Locale('en')),
        (const Size(780, 900), Brightness.dark, 1.6, const Locale('en')),
        (const Size(1025, 900), Brightness.dark, 1.4, const Locale('uk')),
        (const Size(1120, 900), Brightness.dark, 1.0, const Locale('en')),
      ]) {
        await pumpAbout(
          tester,
          size: size,
          brightness: brightness,
          textScale: textScale,
          locale: locale,
        );
        expect(find.text(BuildData.name), findsOneWidget);
        expect(find.text('v${BuildData.build}'), findsOneWidget);
        expect(find.text(libL10n.checkUpdate), findsOneWidget);
        expect(find.text(app_locale.l10n.sponsor), findsOneWidget);
        expect(find.text(libL10n.feedback), findsOneWidget);
        expect(find.text(libL10n.license), findsOneWidget);
        expect(find.text('X'), findsOneWidget);
        expect(find.text('Discord'), findsOneWidget);
        expect(find.text('Telegram'), findsOneWidget);

        final xRect = tester.getRect(find.text('X'));
        final discordRect = tester.getRect(find.text('Discord'));
        final telegramRect = tester.getRect(find.text('Telegram'));
        if ((size.width - 34) / textScale < 300) {
          // Stacked vertically on extreme narrow/large-text viewports.
          expect(discordRect.top, greaterThan(xRect.bottom));
          expect(telegramRect.top, greaterThan(discordRect.bottom));
        } else {
          expect(discordRect.left, greaterThan(xRect.right));
          expect(telegramRect.left, greaterThan(discordRect.right));
        }

        // Other apps show descriptions only, without raw host links.
        expect(find.text('MosaicIt'), findsOneWidget);
        expect(find.text(app_locale.l10n.aboutMosaicItDesc), findsOneWidget);
        expect(find.text('LLMBox'), findsOneWidget);
        expect(find.text(app_locale.l10n.aboutLlmBoxDesc), findsOneWidget);
        expect(find.text('MFuse'), findsOneWidget);
        expect(find.text(app_locale.l10n.aboutMFuseDesc), findsOneWidget);
        expect(find.textContaining('mosaic.lollipopkit.com'), findsNothing);
        expect(
          find.textContaining('github.com/lollipopkit/llmbox'),
          findsNothing,
        );
        expect(find.textContaining('mfuse.lollipopkit.com'), findsNothing);
        expect(find.textContaining('flutter_server_box'), findsNothing);
        expect(find.textContaining('lollipopkit/ServerBox'), findsNothing);

        // Exactly 3 groups: Other apps, Acknowledgements, Map data.
        expect(find.byType(GroupTitle), findsNWidgets(3));
        expect(
          find.text(app_locale.l10n.aboutOtherApps.toUpperCase()),
          findsOneWidget,
        );
        expect(
          find.text(app_locale.l10n.aboutAcknowledgements.toUpperCase()),
          findsOneWidget,
        );
        expect(
          find.text(app_locale.l10n.aboutMapData.toUpperCase()),
          findsOneWidget,
        );
        expect(find.text(app_locale.l10n.aboutContributors), findsOneWidget);
        expect(find.text(app_locale.l10n.aboutParticipants), findsOneWidget);
        expect(tester.takeException(), isNull);
      }

      // On wide desktop (last iteration: 1120x900 en), the editorial hero lays
      // out horizontally (ServerBox left of Check for updates) above a 3-column
      // action strip (Sponsor | Feedback | License).
      final titleRect = tester.getRect(find.text(BuildData.name));
      final checkRect = tester.getRect(find.text(libL10n.checkUpdate));
      final sponsorRect = tester.getRect(find.text(l.sponsor));
      final feedbackRect = tester.getRect(find.text(libL10n.feedback));
      final licenseRect = tester.getRect(find.text(libL10n.license));
      expect(checkRect.left, greaterThan(titleRect.right));
      expect(feedbackRect.left, greaterThan(sponsorRect.right));
      expect(licenseRect.left, greaterThan(feedbackRect.right));
      expect(sponsorRect.top, greaterThan(checkRect.bottom));

      // Both acknowledgement sections remain bounded without nested scrolling.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('about_contributors_section')),
          matching: find.byType(Scrollable),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('about_participants_section')),
          matching: find.byType(Scrollable),
        ),
        findsNothing,
      );
    },
  );

  testWidgets('tapping version pill copies app name and build to clipboard', (
    tester,
  ) async {
    String? copiedText;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map)['text'] as String?;
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    await pumpAbout(tester);
    await tester.tap(find.text('v${BuildData.build}'));
    await tester.pump();
    expect(copiedText, '${BuildData.name} v${BuildData.build}');
  });

  testWidgets(
    'about page hero CTA hides status caption until interacted and reflects checking/update states',
    (tester) async {
      var checks = 0;
      // Simulate a prior background auto-check having already populated newestBuild.
      AppUpdateIface.newestBuild.value = BuildData.build;
      await pumpAbout(
        tester,
        size: const Size(390, 844),
        onCheckUpdate: () => checks++,
      );

      expect(find.text(libL10n.checkUpdate), findsOneWidget);
      expect(
        find.text(libL10n.versionUpdated(BuildData.build)),
        findsNothing,
      );

      await tester.tap(find.text(libL10n.checkUpdate));
      await tester.pump();
      expect(checks, 1);
      expect(
        find.text(libL10n.versionUpdated(BuildData.build)),
        findsOneWidget,
      );

      AppUpdateIface.setCheckingForTest(true);
      await tester.pump();
      expect(find.text(app_locale.l10n.checkingUpdate), findsOneWidget);
      expect(find.byType(SizedLoading), findsOneWidget);

      // Tapping while checking is disabled.
      await tester.tap(find.text(app_locale.l10n.checkingUpdate));
      await tester.pump();
      expect(checks, 1);

      AppUpdateIface.setCheckingForTest(false);
      AppUpdateIface.newestBuild.value = BuildData.build + 7;
      await tester.pump();
      expect(
        find.text('${libL10n.update} v${BuildData.build + 7}'),
        findsOneWidget,
      );
      expect(
        find.text(libL10n.versionHasUpdate(BuildData.build + 7)),
        findsOneWidget,
      );

      // Tapping CTA while an update is available triggers manual update flow.
      await tester.tap(find.text('${libL10n.update} v${BuildData.build + 7}'));
      await tester.pump();
      expect(checks, 2);

      // On narrow 390w viewport, hero stacks vertically.
      final titleRect = tester.getRect(find.text(BuildData.name));
      final ctaRect = tester.getRect(
        find.text('${libL10n.update} v${BuildData.build + 7}'),
      );
      expect(ctaRect.top, greaterThan(titleRect.bottom));

      AppUpdateIface.newestBuild.value = BuildData.build;
      await tester.pump();
      expect(find.text(libL10n.checkUpdate), findsOneWidget);
      expect(
        find.text(libL10n.versionUpdated(BuildData.build)),
        findsOneWidget,
      );
    },
  );

  testWidgets('about page action rows open sponsor, feedback, and license page', (
    tester,
  ) async {
    final launched = <String>[];
    await pumpAbout(
      tester,
      size: const Size(390, 844),
      onLaunchUrl: launched.add,
    );

    await tester.tap(find.text(app_locale.l10n.sponsor));
    await tester.pump();
    await tester.tap(find.text(libL10n.feedback));
    await tester.pump();
    expect(launched, ['https://lollipopkit.com/donate', Urls.appHelp]);

    await tester.tap(find.text(libL10n.license));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(LicensePage), findsOneWidget);
  });

  testWidgets('community bar buttons open X, Discord, and Telegram URLs', (
    tester,
  ) async {
    final launched = <String>[];
    await pumpAbout(
      tester,
      size: const Size(390, 844),
      onLaunchUrl: launched.add,
    );

    for (final label in const ['X', 'Discord', 'Telegram']) {
      final btn = find.ancestor(
        of: find.text(label),
        matching: find.byType(Btn),
      );
      expect(btn, findsOneWidget);
      await tester.tap(btn);
      await tester.pump();
    }

    expect(launched, [Urls.myX, Urls.discord, Urls.telegram]);
  });

  testWidgets('renders cleanly under RTL locale', (tester) async {
    await pumpAbout(
      tester,
      size: const Size(1120, 900),
      locale: const Locale('fa'),
    );
    expect(tester.takeException(), isNull);
    final titleRect = tester.getRect(find.text(BuildData.name));
    final checkRect = tester.getRect(find.text(libL10n.checkUpdate));
    expect(titleRect.left, greaterThan(checkRect.right));
    final sponsorRect = tester.getRect(find.text(app_locale.l10n.sponsor));
    final feedbackRect = tester.getRect(find.text(libL10n.feedback));
    final licenseRect = tester.getRect(find.text(libL10n.license));
    expect(sponsorRect.left, greaterThan(feedbackRect.right));
    expect(feedbackRect.left, greaterThan(licenseRect.right));
    final xRect = tester.getRect(find.text('X'));
    final discordRect = tester.getRect(find.text('Discord'));
    final telegramRect = tester.getRect(find.text('Telegram'));
    expect(xRect.left, greaterThan(discordRect.right));
    expect(discordRect.left, greaterThan(telegramRect.right));
  });

  testWidgets('X badge shows until tapped and persists locally', (tester) async {
    final launched = <String>[];
    await pumpAbout(
      tester,
      size: const Size(390, 844),
      onLaunchUrl: launched.add,
    );

    expect(find.byKey(const ValueKey('about_x_badge')), findsOneWidget);
    expect(Stores.history.aboutXClicked.fetch(), isFalse);

    final xBtn = find.ancestor(of: find.text('X'), matching: find.byType(Btn));
    await tester.tap(xBtn);
    await tester.pump();

    expect(find.byKey(const ValueKey('about_x_badge')), findsNothing);
    expect(Stores.history.aboutXClicked.fetch(), isTrue);
    expect(launched, [Urls.myX]);

    // Remounting keeps the badge dismissed.
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpAbout(tester, size: const Size(390, 844));
    expect(find.byKey(const ValueKey('about_x_badge')), findsNothing);
  });

  testWidgets(
    'acknowledgement sections show fixed random samples and open full sheets',
    (tester) async {
      final launched = <String>[];
      await pumpAbout(
        tester,
        size: const Size(1120, 900),
        onLaunchUrl: launched.add,
      );

      final contribSection = find.byKey(
        const ValueKey('about_contributors_section'),
      );
      final partSection = find.byKey(
        const ValueKey('about_participants_section'),
      );
      final contribChips = find.descendant(
        of: contribSection,
        matching: find.textContaining('@'),
      );
      final partChips = find.descendant(
        of: partSection,
        matching: find.textContaining('@'),
      );
      expect(contribChips, findsNWidgets(12));
      expect(partChips, findsNWidgets(12));

      final l = AppLocalizationsEn();
      final showAllContrib = find.descendant(
        of: contribSection,
        matching: find.text(l.showAllFmt(GithubIds.contributors.length)),
      );
      expect(showAllContrib, findsOneWidget);
      await tester.ensureVisible(showAllContrib);
      await tester.tap(showAllContrib);
      await tester.pumpAndSettle();

      final firstContributor = GithubIds.contributors.first;
      expect(
        find.text(
          '${l.aboutContributors} (${GithubIds.contributors.length})',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('@$firstContributor').last);
      await tester.pump();
      expect(launched, contains(firstContributor.prsUrl));
      expect(tester.takeException(), isNull);
    },
  );
}
