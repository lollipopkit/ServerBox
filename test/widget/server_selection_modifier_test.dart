import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/server/detail/view.dart';
import 'package:server_box/view/page/server/tab/selection_bar.dart';
import 'package:server_box/view/page/server/tab/tab.dart';
import 'package:server_box/view/widget/status/density.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

/// A modifier whose key-up was lost while another window had focus must not
/// turn every later card click into a selection toggle.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('server-box-select-');
    await openTestDb();
    // 0 is what `normalizeServerStatusRefreshSeconds` reads as off; a periodic
    // timer would otherwise outlive the tree and fail the run.
    Stores.setting.serverStatusUpdateInterval.put(0);
    // The globe would take the page instead of the grid.
    Stores.setting.globeEnabled.put(false);
    ServerDensityPref.put(TagSwitcher.kDefaultTag, ServerListDensity.cards);
    for (final (i, name) in ['web', 'db'].indexed) {
      seedSshServer(
        id: 'srv-$i',
        name: name,
        host: 'h$i',
        user: 'u',
        autoConnect: false,
      );
    }
  });

  tearDown(() async {
    await closeTestDb();
    await tempDir.delete(recursive: true);
  });

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: const [...appLocalizationsDelegates],
          supportedLocales: AppLocalizations.supportedLocales,
          builder: ResponsivePoints.builder,
          home: const ServerPage(),
        ),
      ),
    );
    for (var i = 0; i < 24; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  testWidgets(
    'a Ctrl whose key-up was lost during focus loss stops selecting cards',
    (tester) async {
      await pump(tester);

      // Ctrl goes down, the window loses focus before it comes up again: the
      // app never hears the key-up, so HardwareKeyboard still reports Ctrl.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      addTearDown(() async {
        if (HardwareKeyboard.instance.logicalKeysPressed.contains(
          LogicalKeyboardKey.controlLeft,
        )) {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        }
      });

      await tester.tap(find.text('web').first);
      await tester.pump();
      expect(find.byType(ServerSelectionBar), findsOneWidget);

      // Close the selection bar with its X.
      await tester.tap(
        find.descendant(
          of: find.byType(ServerSelectionBar),
          matching: find.byIcon(Icons.close),
        ),
      );
      await tester.pump();
      expect(find.byType(ServerSelectionBar), findsNothing);

      // Another window takes focus and comes back, without any key-up.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(
        HardwareKeyboard.instance.logicalKeysPressed,
        isNot(contains(LogicalKeyboardKey.controlLeft)),
      );

      // The next plain click opens the server again instead of selecting it.
      await tester.tap(find.text('web').first);
      for (var i = 0; i < 24; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(ServerSelectionBar), findsNothing);
      expect(find.byType(ServerDetailPage), findsOneWidget);
    },
  );
}
