import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/data/res/default.dart';
import 'package:server_box/data/terminal/snippet_runner.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';
import 'package:server_box/view/page/ssh/snippet_run.dart';
import 'package:server_box/view/widget/snippet_picker.dart';
import 'package:server_box/view/widget/tag_manager_sheet.dart';

import '../helpers/route_fixture.dart';
import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

final _en = AppLocalizationsEn();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(initRustLibForTest);
  setUp(openTestDb);
  tearDown(closeTestDb);

  Future<void> pumpHost(
    WidgetTester tester, {
    required void Function(BuildContext ctx, WidgetRef ref) onOpen,
    Size? size,
    double textScale = 1.0,
    Locale locale = const Locale('en'),
  }) async {
    if (size != null) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: locale,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) {
            app_locale.l10n = AppLocalizations.of(context)!;
            context.setLibL10n();
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(textScale),
              ),
              child: ToastHost(child: child!),
            );
          },
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: Btn.text(
                  text: 'open',
                  onTap: () => onOpen(context, ref),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('unified sheet searches, filters tags, previews vars, and returns to pick', (
    tester,
  ) async {
    final spi = seedSshServer(
      id: 'sn-1',
      name: 'kiri',
      host: '10.0.0.8',
      user: 'ops',
      pwd: 'secret-password',
    );
    final snippets = [
      const Snippet(
        id: 's1',
        name: 'Check ports',
        script: 'ss -tulpn | grep \${host} # \${pwd}',
        tags: ['net'],
      ),
      const Snippet(
        id: 's2',
        name: 'Docker df',
        script: 'docker system df',
        tags: ['docker'],
      ),
    ];

    await pumpHost(
      tester,
      onOpen: (ctx, _) => showSnippetFlowSheet(
        ctx,
        spi: spi,
        snippets: snippets,
        tags: {'net', 'docker'},
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Check ports'), findsOneWidget);
    expect(find.text('Docker df'), findsOneWidget);

    await tester.tap(find.widgetWithText(TagOptionChip, 'net'));
    await tester.pumpAndSettle();
    expect(find.text('Check ports'), findsOneWidget);
    expect(find.text('Docker df'), findsNothing);

    await tester.tap(find.text('Check ports'));
    await tester.pumpAndSettle();

    // Password is masked in both command preview and substitution pill.
    expect(find.textContaining('secret-password'), findsNothing);
    expect(find.textContaining('••••'), findsWidgets);
    expect(find.textContaining(r'${host}'), findsOneWidget);
    expect(find.text(_en.snippetUntrustedWarn), findsNothing);
    expect(find.byType(CountDownBtn), findsNothing);

    await tester.tap(find.text(libL10n.cancel));
    await tester.pumpAndSettle();
    expect(find.text('Check ports'), findsOneWidget);
  });

  testWidgets('untrusted link flow displays warning banner and countdown button', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'sn-2', name: 'kiri', host: '10.0.0.8');
    const snippet = Snippet(
      id: 's3',
      name: 'Restart nginx',
      script: 'systemctl restart nginx',
    );

    await pumpHost(
      tester,
      onOpen: (ctx, _) => showSnippetFlowSheet(
        ctx,
        spi: spi,
        snippets: [snippet],
        tags: const {},
        initialSnippet: snippet,
        untrusted: true,
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text(_en.snippetUntrustedWarn), findsOneWidget);
    expect(find.byType(CountDownBtn), findsOneWidget);
  });

  testWidgets('search pill filters, clears, and shows empty state', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'sn-3', name: 'kiri', host: '10.0.0.8');
    final snippets = [
      const Snippet(id: 's1', name: 'Check ports', script: 'ss -tulpn'),
      const Snippet(id: 's2', name: 'Docker df', script: 'docker system df'),
    ];

    await pumpHost(
      tester,
      onOpen: (ctx, _) => showSnippetFlowSheet(
        ctx,
        spi: spi,
        snippets: snippets,
        tags: const {},
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'no-such-snippet');
    await tester.pumpAndSettle();
    expect(find.text(libL10n.empty), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'docker');
    await tester.pumpAndSettle();
    expect(find.text('Docker df'), findsOneWidget);
    expect(find.text('Check ports'), findsNothing);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.text('Check ports'), findsOneWidget);
    expect(find.text('Docker df'), findsOneWidget);
  });

  testWidgets('missing variable error renders inline and disables run', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'sn-4', name: 'kiri', host: '10.0.0.8');
    const snippet = Snippet(
      id: 's4',
      name: 'Needs pwd',
      script: 'echo \${pwd}',
    );

    await pumpHost(
      tester,
      onOpen: (ctx, _) => showSnippetFlowSheet(
        ctx,
        spi: spi,
        snippets: [snippet],
        tags: const {},
        initialSnippet: snippet,
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.textContaining(r'${pwd}'), findsOneWidget);
    final runBtn = tester.widget<Btn>(
      find.ancestor(
        of: find.text(libL10n.run),
        matching: find.byType(Btn),
      ),
    );
    expect(runBtn.onTap, isNull);
    expect(find.byType(CountDownBtn), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('untrusted countdown stays blocked then enables run', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'sn-5', name: 'kiri', host: '10.0.0.8');
    const snippet = Snippet(
      id: 's5',
      name: 'Check disk',
      script: 'df -h',
    );

    await pumpHost(
      tester,
      onOpen: (ctx, _) => showSnippetFlowSheet(
        ctx,
        spi: spi,
        snippets: [snippet],
        tags: const {},
        initialSnippet: snippet,
        untrusted: true,
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.byType(CountDownBtn), findsOneWidget);
    expect(find.text('3 s'), findsOneWidget);
    await tester.tap(find.byType(CountDownBtn));
    await tester.pump();
    // Still on confirm step while countdown is active.
    expect(find.text(_en.snippetUntrustedWarn), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text(libL10n.run), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('confirm footer wraps cleanly at 390px with large text and de/ru/fr locales', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'sn-6', name: 'kiri', host: '10.0.0.8');
    const snippet = Snippet(
      id: 's6',
      name: 'Long snippet preview',
      script: 'echo \${host} \${port} \${user} \${id} \${name}',
    );
    for (final locale in const [Locale('de'), Locale('ru'), Locale('fr')]) {
      for (final untrusted in const [false, true]) {
        await pumpHost(
          tester,
          size: const Size(390, 844),
          textScale: 1.6,
          locale: locale,
          onOpen: (ctx, _) => showSnippetFlowSheet(
            ctx,
            spi: spi,
            snippets: [snippet],
            tags: const {},
            initialSnippet: snippet,
            untrusted: untrusted,
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.takeException(), isNull);
        await tester.tap(find.text(libL10n.cancel));
        await tester.pumpAndSettle();
      }
    }
  });

  testWidgets('run step footer fits at 390px with large text and fr/ru/de locales', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'sn-8', name: 'kiri', host: '10.0.0.8');
    const snippet = Snippet(
      id: 's8',
      name: 'Long runner footer',
      script: 'echo hi',
    );
    for (final locale in const [Locale('fr'), Locale('ru'), Locale('de')]) {
      await pumpHost(
        tester,
        size: const Size(390, 844),
        textScale: 1.8,
        locale: locale,
        onOpen: (ctx, _) => showSnippetFlowSheet(
          ctx,
          spi: spi,
          snippets: [snippet],
          tags: const {},
          initialSnippet: snippet,
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(libL10n.run));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip(libL10n.close));
      await tester.pumpAndSettle();
      // Drain the 5s socket connect timeout started by the run view.
      await tester.pump(kConnectTimeout + const Duration(seconds: 1));
    }
  });

  test('previewWithSpi follows script appearance order and masks pwd', () {
    final spi = seedSshServer(
      id: 'sn-7',
      name: 'kiri',
      host: '10.0.0.8',
      user: 'ops',
      pwd: 'secret',
    );
    const snippet = Snippet(
      id: 's7',
      name: 'Order',
      script: 'echo \${user} \${host} \${pwd}',
    );
    final res = snippet.previewWithSpi(spi);
    expect(res.preview, 'echo ops 10.0.0.8 ••••');
    expect(
      res.substitutions.map((e) => e.key).toList(),
      [r'${user}', r'${host}', r'${pwd}'],
    );
    expect(res.substitutions.last.value, '••••');
  });

  testWidgets('long first tag truncates cleanly without overflowing picker row', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'sn-9', name: 'kiri', host: '10.0.0.8');
    final longTag = 'very-long-tag-name-${'segment-' * 6}end';
    final snippets = [
      Snippet(
        id: 's9',
        name: 'Check service status',
        script: 'systemctl status nginx',
        tags: [longTag],
      ),
    ];

    await pumpHost(
      tester,
      size: const Size(390, 844),
      onOpen: (ctx, _) => showSnippetFlowSheet(
        ctx,
        spi: spi,
        snippets: snippets,
        tags: {longTag},
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Check service status'), findsOneWidget);
    final tagText = tester.widget<Text>(find.text(longTag).last);
    expect(tagText.maxLines, 1);
    expect(tagText.overflow, TextOverflow.ellipsis);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'global pickSnippet searches, filters tags, gates server macros, and returns on single tap',
    (tester) async {
      Snippet? picked;
      var allowServerMacros = false;
      await pumpHost(
        tester,
        onOpen: (ctx, ref) async {
          ref.read(snippetProvider.notifier)
            ..add(
              const Snippet(
                id: 'gp-1',
                name: 'Disk Usage',
                script: 'df -h',
                tags: ['ops'],
              ),
            )
            ..add(
              const Snippet(
                id: 'gp-2',
                name: 'Host Ping',
                script: 'ping -c 1 \${host}',
                tags: ['net'],
              ),
            )
            ..add(
              const Snippet(
                id: 'gp-3',
                name: 'Docker PS',
                script: 'docker ps',
                tags: ['docker'],
              ),
            );
          picked = await pickSnippet(
            ctx,
            allowServerMacros: allowServerMacros,
          );
        },
      );

      // Local shell mode (`allowServerMacros: false`) hides `${host}` snippets.
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('snippet-picker-sheet')), findsOneWidget);
      expect(find.text('Disk Usage'), findsOneWidget);
      expect(find.text('Docker PS'), findsOneWidget);
      expect(find.text('Host Ping'), findsNothing);

      // Tag filter narrows to `docker`, and tapping a row immediately returns it.
      await tester.tap(find.widgetWithText(TagOptionChip, 'docker'));
      await tester.pumpAndSettle();
      expect(find.text('Docker PS'), findsOneWidget);
      expect(find.text('Disk Usage'), findsNothing);

      await tester.tap(find.text('Docker PS'));
      await tester.pumpAndSettle();
      expect(picked?.id, 'gp-3');

      // Server mode (`allowServerMacros: true`) exposes `${host}` snippets.
      allowServerMacros = true;
      picked = null;
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('Host Ping'), findsOneWidget);
      expect(find.text(r'${…}'), findsOneWidget);

      await tester.tap(find.text('Host Ping'));
      await tester.pumpAndSettle();
      expect(picked?.id, 'gp-2');
    },
  );
}
