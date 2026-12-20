import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/route.dart';

void main() {
  testWidgets(
    'context.isOnScreen tracks nested navigators, outer routes, root dialogs, and BackScope without rebuilding inner routes',
    (tester) async {
      final areaNavKey = GlobalKey<NavigatorState>();
      final rootNavKey = GlobalKey<NavigatorState>();
      final backEnabled = ValueNotifier<bool>(true);
      addTearDown(backEnabled.dispose);

      var innerBuilds = 0;
      BuildContext? innerContext;
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: rootNavKey,
          home: NestedNavigator(
            navigatorKey: areaNavKey,
            rootBuilder: (_) => ValueListenableBuilder<bool>(
              valueListenable: backEnabled,
              builder: (_, enabled, child) =>
                  BackScope(enabled: enabled, child: child!),
              child: NestedNavigator(
                rootBuilder: (_) => Builder(
                  builder: (ctx) {
                    innerBuilds += 1;
                    innerContext = ctx;
                    return const SizedBox.expand();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(innerContext!.isOnScreen, isTrue);
      final buildsBeforeOverlay = innerBuilds;

      // Push a route on the outer area navigator (same topology as SettingsPage).
      areaNavKey.currentState!.push(
        AppPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('settings')),
        ),
      );
      await tester.pumpAndSettle();
      expect(innerContext!.isOnScreen, isFalse);
      expect(innerBuilds, buildsBeforeOverlay);

      // Pop back to the tab.
      areaNavKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(innerContext!.isOnScreen, isTrue);
      expect(innerBuilds, buildsBeforeOverlay);

      // Push a dialog on the root navigator above everything.
      showDialog<void>(
        context: rootNavKey.currentContext!,
        builder: (_) => const AlertDialog(title: Text('dialog')),
      );
      await tester.pumpAndSettle();
      expect(innerContext!.isOnScreen, isFalse);
      expect(innerBuilds, buildsBeforeOverlay);

      rootNavKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(innerContext!.isOnScreen, isTrue);
      expect(innerBuilds, buildsBeforeOverlay);

      // Disable BackScope (unselected tab or unfocused workspace pane).
      backEnabled.value = false;
      await tester.pump();
      expect(innerContext!.isOnScreen, isFalse);
    },
  );

  testWidgets('context.isOnScreen returns false outside any Navigator', (
    tester,
  ) async {
    BuildContext? bareContext;
    await tester.pumpWidget(
      Builder(
        builder: (ctx) {
          bareContext = ctx;
          return const SizedBox.shrink();
        },
      ),
    );
    expect(bareContext!.isOnScreen, isFalse);
  });
}
