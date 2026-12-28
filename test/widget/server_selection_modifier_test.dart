import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/app.dart';
import 'package:server_box/core/service/diagnostics_upload.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/server/detail/view.dart';
import 'package:server_box/view/page/server/tab/selection_bar.dart';
import 'package:server_box/view/page/server/tab/tab.dart';
import 'package:server_box/view/widget/status/density.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

/// A modifier whose key-up was lost while another window had focus must be
/// cleared at the app lifecycle root so neither the server list nor any other
/// page treats later input as modified.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    await openTestDb();
    FlutterSecureStorage.setMockInitialValues({});
    // 0 is what `normalizeServerStatusRefreshSeconds` reads as off; a periodic
    // timer would otherwise outlive the tree and fail the run.
    Stores.setting.serverStatusUpdateInterval.put(0);
    // Avoid the first-run nav guide overlay (which appears on Linux/Windows
    // where native share/link channels return synchronously) and background
    // update checks during widget tests.
    Stores.setting.navTabMenuGuided.put(true);
    Stores.setting.autoCheckAppUpdate.put(false);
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
    final keyboard = HardwareKeyboard.instance;
    for (final physical in keyboard.physicalKeysPressed.toList()) {
      final logical = keyboard.lookUpLayout(physical);
      if (logical == null) continue;
      keyboard.handleKeyEvent(
        KeyUpEvent(
          physicalKey: physical,
          logicalKey: logical,
          timeStamp: Duration.zero,
        ),
      );
    }
    await closeTestDb();
  });

  Future<void> pumpApp(WidgetTester tester, {required bool skipIntro}) async {
    if (skipIntro) {
      Stores.setting.introVer.put(1);
      Stores.setting.snowIntroShown.put(true);
      Stores.setting.diagnosticsConsentVer.put(kDiagnosticsConsentVer);
    }
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const ProviderScope(child: MyApp()));
    for (var i = 0; i < 24; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      // Drain the debounced + throttled sync timer (`1s + 5s`) scheduled by
      // `HomePage.afterFirstLayout` via `bakSync.syncSoon()`.
      await tester.pump(const Duration(seconds: 7));
    });
  }

  testWidgets(
    'a Ctrl whose key-up was lost during focus loss stops selecting cards',
    (tester) async {
      await pumpApp(tester, skipIntro: true);

      // Ctrl goes down, the window loses focus before it comes up again: the
      // app never hears the key-up, so HardwareKeyboard still reports Ctrl.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);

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

  testWidgets('releases stale modifiers even when ServerPage is not mounted', (
    tester,
  ) async {
    await pumpApp(tester, skipIntro: false);
    expect(find.byType(ServerPage), findsNothing);
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );

    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    expect(HardwareKeyboard.instance.isAltPressed, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();

    expect(HardwareKeyboard.instance.isAltPressed, isFalse);
  });
}
