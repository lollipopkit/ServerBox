import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/app/menu/server_func.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/server/tab/func_bar.dart';
import 'package:server_box/view/page/server/widget/server_func_btns.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

class _FakeServerNotifier extends ServerNotifier {
  _FakeServerNotifier(this._state);

  final ServerState _state;

  @override
  ServerState build(String id) => _state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(openTestDb);
  tearDown(closeTestDb);

  Future<void> pumpBar(
    WidgetTester tester, {
    required ServerState state,
    double openValue = 1.0,
    bool visible = true,
    bool topStrip = false,
  }) async {
    final openAnim = AlwaysStoppedAnimation<double>(openValue);
    final visNotifier = ValueNotifier<bool>(visible);
    addTearDown(visNotifier.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          serverProvider(state.spi.id).overrideWith(
            () => _FakeServerNotifier(state),
          ),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return Scaffold(
                body: ServerOpenFuncBar(
                  id: state.spi.id,
                  open: openAnim,
                  visible: visNotifier,
                  topStrip: topStrip,
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('floatingDock slides without wrapping BackdropFilter in Opacity', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'fb-1', name: 'Web1', host: '198.51.100.10');
    final state = ServerState(
      spi: spi,
      conn: ServerConn.finished,
      status: InitStatus.status,
    );

    await pumpBar(tester, state: state, openValue: 0.5);

    expect(find.byType(ServerFuncBar), findsOneWidget);
    expect(
      find.ancestor(
        of: find.byType(ServerFuncBar),
        matching: find.byType(Opacity),
      ),
      findsNothing,
    );
    final translate = tester.widget<Transform>(
      find.ancestor(
        of: find.byType(ServerFuncBar),
        matching: find.byType(Transform),
      ).first,
    );
    expect(translate.transform.getTranslation().y, greaterThan(0));
  });

  testWidgets('topStrip renders with open animation opacity', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'fb-1-top', name: 'Web1', host: '198.51.100.11');
    final state = ServerState(
      spi: spi,
      conn: ServerConn.finished,
      status: InitStatus.status,
    );

    await pumpBar(tester, state: state, openValue: 0.5, topStrip: true);

    expect(find.byType(ServerFuncBar), findsOneWidget);
    final opacity = tester.widget<Opacity>(
      find.ancestor(
        of: find.byType(ServerFuncBar),
        matching: find.byType(Opacity),
      ).first,
    );
    expect(opacity.opacity, 0.5);
  });

  testWidgets('topStrip renders masked public IP pill and toggles visibility on tap', (
    tester,
  ) async {
    final spi = seedSshServer(id: 'fb-2', name: 'Edge', host: '10.0.0.5');
    final status = InitStatus.status
      ..ips = ['127.0.0.1', '169.254.1.2', '203.0.113.42/24'];
    final state = ServerState(
      spi: spi,
      conn: ServerConn.finished,
      status: status,
    );

    await pumpBar(tester, state: state, topStrip: true);

    // Masked initially (203.0.113.42 -> •••.•.•••.••)
    expect(find.text('•••.•.•••.••'), findsOneWidget);
    expect(find.text('203.0.113.42'), findsNothing);
    expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);

    // Tap reveals the IP
    await tester.tap(find.text('•••.•.•••.••'));
    await tester.pump();
    expect(find.text('203.0.113.42'), findsOneWidget);
    expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);

    // Long press copies IP to clipboard
    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.longPress(find.text('203.0.113.42'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(copied, '203.0.113.42');
  });

  testWidgets('topStrip falls back to SSH IP when status ips has only loopback/unspecified', (
    tester,
  ) async {
    final spi = seedSshServer(
      id: 'fb-3',
      name: 'LanBox',
      host: '192.168.1.9',
      user: 'root',
    );
    final status = InitStatus.status
      ..ips = ['127.0.0.1', '0.0.0.0', '255.255.255.0', '::'];
    final state = ServerState(
      spi: spi,
      conn: ServerConn.finished,
      status: status,
    );

    await pumpBar(tester, state: state, topStrip: true);

    // Tap masked pill to reveal fallback SSH IP
    await tester.tap(find.byIcon(Icons.visibility_outlined));
    await tester.pump();
    expect(find.text('192.168.1.9'), findsOneWidget);
  });

  for (final topStrip in [true, false]) {
    testWidgets(
      '${topStrip ? "topStrip" : "floatingDock"} does not emphasize the first available button',
      (tester) async {
        final spi = seedSshServer(
          id: 'fb-4-$topStrip',
          name: 'Node',
          host: '10.0.0.9',
        );
        final state = ServerState(
          spi: spi,
          conn: ServerConn.finished,
          status: InitStatus.status,
        );

        await pumpBar(tester, state: state, topStrip: topStrip);

        final termTextFinder = find.descendant(
          of: find.byType(ServerFuncBar),
          matching: find.text(ServerFuncBtn.terminal.toStr),
        );
        expect(termTextFinder, findsOneWidget);
        final termText = tester.widget<Text>(termTextFinder);
        final scheme = Theme.of(tester.element(termTextFinder)).colorScheme;
        expect(termText.style?.fontWeight, FontWeight.w500);
        expect(termText.style?.color, scheme.onSurface);
        if (!topStrip) {
          final termRowFinder = find.ancestor(
            of: termTextFinder,
            matching: find.byType(Row),
          ).first;
          final tileMaterial = tester.widget<Material>(
            find.ancestor(
              of: termTextFinder,
              matching: find.byType(Material),
            ).first,
          );
          expect(tileMaterial.color, Colors.transparent);
          expect(tileMaterial.shape, const StadiumBorder());
          final tilePadding = tester.widget<Padding>(
            find.ancestor(
              of: termRowFinder,
              matching: find.byType(Padding),
            ).first,
          );
          expect(tilePadding.padding, const EdgeInsets.symmetric(horizontal: 10));
          final termIcon = tester.widget<Icon>(
            find.descendant(
              of: termRowFinder,
              matching: find.byIcon(ServerFuncBtn.terminal.icon),
            ),
          );
          expect(termIcon.color, scheme.onSurface.withValues(alpha: 0.84));
        }
      },
    );
  }
}
