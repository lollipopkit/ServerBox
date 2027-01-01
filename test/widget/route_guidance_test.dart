import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/route/route_draft.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/model/route/legacy_spi.dart' show PendingViaRef;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/server/edit/edit.dart';
import 'package:server_box/view/page/server/edit/route_guidance.dart';
import 'package:server_box/view/page/server/edit/route_item_sheets.dart'
    show showRouteItemEditorSheet;
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

void main() {
  setUpAll(() async {
    await initRustLibForTest();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    FlutterSecureStorage.setMockInitialValues({});
    await openTestDb();
    ServerEditPage.tailcatAvailableOverride = true;
    ServerEditPage.tailcatQrScannerOverride = null;
    ServerEditPage.cloudflareDiscoverOverride = null;
  });

  tearDown(() async {
    ServerEditPage.tailcatAvailableOverride = null;
    ServerEditPage.tailcatQrScannerOverride = null;
    ServerEditPage.cloudflareDiscoverOverride = null;
    await closeTestDb();
  });

  Future<void> pumpEditor(
    WidgetTester tester, {
    ServerEditArgs? args,
    Size viewport = const Size(900, 1200),
  }) async {
    tester.view.physicalSize = viewport;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) =>
              ResponsivePoints.builder(context, ToastHost(child: child!)),
          locale: const Locale('en'),
          localizationsDelegates: const [
            ...appLocalizationsDelegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return Scaffold(
                body: TextButton(
                  key: const ValueKey('open-edit'),
                  onPressed: () =>
                      ServerEditPage.route.go(context, args: args),
                  child: const Text('Open Edit'),
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('open-edit')));
    await tester.pumpAndSettle();
  }

  Finder textFieldFor(String label) => find.descendant(
    of: find.byWidgetPredicate((w) => w is Input && w.label == label),
    matching: find.byType(TextField),
  );

  Future<void> tapVisible(WidgetTester tester, Finder finder) async {
    await tester.pumpAndSettle();
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Simple mode Route via shows private IP hint, attaches shared proxy, and supports Undo',
    (tester) async {
      Stores.node.put(
        const ProxyNode(
          id: 'shared-proxy-1',
          name: 'Local Clash',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 7890,
        ),
      );

      await pumpEditor(tester);

      final hostField = textFieldFor(libL10n.host);
      await tester.ensureVisible(hostField);
      await tester.enterText(hostField, '192.168.1.50');
      await tester.pumpAndSettle();

      // Private LAN hint appears on the Simple mode Route via card.
      expect(find.text(app_locale.l10n.routeViaPrivateTip), findsOneWidget);

      // Tap the quick Proxy chip and pick the existing shared proxy.
      await tapVisible(tester, find.byKey(const ValueKey('quick_via_proxy_false')));
      await tapVisible(tester, find.text('Local Clash'));

      // Auto-switched to Advanced mode with the proxy hop attached and Undo banner visible.
      expect(find.text(app_locale.l10n.routeSwitchAdvancedTitle), findsOneWidget);
      expect(find.textContaining('Local Clash'), findsWidgets);

      // Tap Undo to return to Simple mode.
      await tapVisible(tester, find.text(app_locale.l10n.routeSwitchSimpleUndo));
      expect(find.byKey(const ValueKey('quick_via_proxy_false')), findsOneWidget);
      expect(find.text(app_locale.l10n.routeSwitchAdvancedTitle), findsNothing);
    },
  );

  testWidgets(
    'Simple mode Multi-route chip switches to Advanced mode and opens Add route sheet',
    (tester) async {
      await pumpEditor(tester);

      final hostField = textFieldFor(libL10n.host);
      await tester.ensureVisible(hostField);
      await tester.enterText(hostField, '192.168.1.50');
      await tester.pumpAndSettle();

      await tapVisible(tester, find.byKey(const ValueKey('quick_via_multi_false')));

      // Add route sheet is now open above Advanced mode.
      expect(find.text(app_locale.l10n.routeAddRoute), findsWidgets);
      expect(find.text(libL10n.cancel), findsOneWidget);

      // Dismiss Add route sheet; editor remains in Advanced mode with direct route kept.
      await tapVisible(tester, find.text(libL10n.cancel));
      expect(find.text(app_locale.l10n.routeSwitchAdvancedTitle), findsOneWidget);
      expect(find.textContaining('192.168.1.50'), findsWidgets);
    },
  );

  testWidgets(
    'Routing guide sheet switches across all 4 tabs and triggers Multi-route CTA',
    (tester) async {
      await pumpEditor(tester);

      await tapVisible(tester, find.byKey(const ValueKey('route_guide_btn')));
      expect(find.text(app_locale.l10n.routeGuideTitle), findsOneWidget);

      // Switch to Multi-route tab and verify copy + CTA.
      await tapVisible(
        tester,
        find.descendant(
          of: find.byType(SegmentedTabs<RouteGuideTab>),
          matching: find.byIcon(Icons.call_split),
        ),
      );
      expect(find.text(app_locale.l10n.routeGuideMultiWhen), findsOneWidget);
      expect(find.text(app_locale.l10n.routeGuideEnableMulti), findsOneWidget);

      await tapVisible(tester, find.text(app_locale.l10n.routeGuideEnableMulti));
      expect(find.text(app_locale.l10n.routeAddRoute), findsWidgets);
    },
  );

  testWidgets(
    'Advanced mode exposes inline topology + hop button and route row quick hop chip',
    (tester) async {
      Stores.node.put(
        const ProxyNode(
          id: 'shared-proxy-2',
          name: 'Corp Proxy',
          type: ProxyType.http,
          host: '10.10.0.1',
          port: 8080,
        ),
      );

      await pumpEditor(tester);

      final hostField = textFieldFor(libL10n.host);
      await tester.ensureVisible(hostField);
      await tester.enterText(hostField, '10.0.1.8');
      await tester.pumpAndSettle();

      // Manually switch to Advanced mode.
      await tapVisible(tester, find.text(app_locale.l10n.routeEditorAdvanced));

      // Topology direct edge displays a + insert-hop button and route row displays quick hop chip.
      final edgePlus = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith(
              'canvas_edge_insert_hop_',
            ),
      );
      expect(edgePlus, findsOneWidget);

      final rowChip = find.text(app_locale.l10n.routeQuickAddHop);
      expect(rowChip, findsOneWidget);

      // Attach shared proxy directly via the route row quick chip.
      await tapVisible(tester, rowChip);
      await tapVisible(tester, find.text('Corp Proxy'));

      // Direct edge + disappears (no longer direct from This device) and row chip reflects hop.
      expect(edgePlus, findsNothing);
      expect(find.textContaining('→ Corp Proxy'), findsOneWidget);
    },
  );

  testWidgets(
    'Topology inline + hop button attaches shared proxy directly on canvas',
    (tester) async {
      Stores.node.put(
        const ProxyNode(
          id: 'shared-proxy-3',
          name: 'Edge SOCKS5',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 1080,
        ),
      );

      await pumpEditor(tester);

      final hostField = textFieldFor(libL10n.host);
      await tester.ensureVisible(hostField);
      await tester.enterText(hostField, '10.0.2.9');
      await tester.pumpAndSettle();

      await tapVisible(tester, find.text(app_locale.l10n.routeEditorAdvanced));

      final edgePlus = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith(
              'canvas_edge_insert_hop_',
            ),
      );
      await tapVisible(tester, edgePlus);
      await tapVisible(tester, find.text('Edge SOCKS5'));

      expect(edgePlus, findsNothing);
      expect(find.textContaining('→ Edge SOCKS5'), findsOneWidget);
    },
  );

  testWidgets(
    'Existing Simple server keeps unsaved host/port edits when attaching quick proxy',
    (tester) async {
      const credId = 'cred-existing';
      const nodeId = 'node-existing';
      final spi = Spi(
        id: 'srv-existing',
        name: 'existing',
        routes: const [ServerRoute(nodeId: nodeId)],
      );
      Stores.server.put(Spi(id: spi.id, name: spi.name));
      Stores.credential.put(
        const rc.SshCredential(
          id: credId,
          ownerServerId: 'srv-existing',
          user: 'root',
        ),
      );
      Stores.node.put(
        const SshNode(
          id: nodeId,
          ownerServerId: 'srv-existing',
          host: '10.0.0.1',
          port: 22,
          credentialId: credId,
        ),
      );
      Stores.node.put(
        const ProxyNode(
          id: 'shared-proxy-keep',
          name: 'Keep Proxy',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 7890,
        ),
      );
      Stores.server.put(spi);

      await pumpEditor(tester, args: ServerEditArgs(spi));

      // Edit host and port before clicking quick Proxy chip.
      final hostField = textFieldFor(libL10n.host);
      await tester.ensureVisible(hostField);
      await tester.enterText(hostField, '10.0.0.99');
      final portField = textFieldFor(libL10n.port);
      await tester.ensureVisible(portField);
      await tester.enterText(portField, '2222');
      await tester.pumpAndSettle();

      await tapVisible(tester, find.byKey(const ValueKey('quick_via_proxy_false')));
      await tapVisible(tester, find.text('Keep Proxy'));

      // Committed Advanced route retains the unsaved 10.0.0.99:2222 edits.
      expect(find.textContaining('10.0.0.99:2222'), findsWidgets);
      expect(find.textContaining('10.0.0.1:22'), findsNothing);
      expect(find.textContaining('Keep Proxy'), findsWidgets);
    },
  );

  testWidgets(
    'Monitor-only server with initialRouteAction opens proxy picker for Monitor route',
    (tester) async {
      const credId = 'cred-mon';
      const nodeId = 'node-mon';
      final spi = Spi(
        id: 'srv-mon',
        name: 'mon-only',
        routes: const [ServerRoute(nodeId: nodeId)],
      );
      Stores.server.put(Spi(id: spi.id, name: spi.name));
      Stores.credential.put(
        const rc.MonitorCredential(
          id: credId,
          ownerServerId: 'srv-mon',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: nodeId,
          ownerServerId: 'srv-mon',
          url: Uri.parse('https://192.168.1.80:3770'),
          credentialId: credId,
          certSha256: 'deadbeef',
        ),
      );
      Stores.node.put(
        const ProxyNode(
          id: 'shared-proxy-mon',
          name: 'Mon Proxy',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 7890,
        ),
      );
      Stores.server.put(spi);

      await pumpEditor(
        tester,
        args: ServerEditArgs(
          spi,
          initialRouteAction: RouteQuickAction.proxy,
        ),
      );

      // Proxy picker opened automatically for the Monitor-only server.
      expect(find.text('Mon Proxy'), findsOneWidget);
      await tapVisible(tester, find.text('Mon Proxy'));

      // Switched to Advanced mode with Mon Proxy attached to the Monitor route.
      expect(find.textContaining('→ Mon Proxy'), findsOneWidget);
      expect(find.textContaining('192.168.1.80'), findsWidgets);
    },
  );

  testWidgets(
    'Switching Tailcat SSH route back to Direct via row chip prompts for real host',
    (tester) async {
      const tcId = 'tc-hop-1';
      const credId = 'cred-tc';
      const sshId = 'ssh-tc';
      final spi = Spi(
        id: 'srv-tc',
        name: 'tc-box',
        routes: const [ServerRoute(nodeId: sshId)],
      );
      Stores.server.put(Spi(id: spi.id, name: spi.name));
      Stores.credential.put(
        const rc.SshCredential(
          id: credId,
          ownerServerId: 'srv-tc',
          user: 'root',
        ),
      );
      Stores.node.put(
        const TailcatNode(
          id: tcId,
          ownerServerId: 'srv-tc',
          address:
              'tco2FwWCDivNzXCmXJFJTNWGEyzFvTBxEhLpcNwyAppjTOLyI0S2FrWCCBYiRc1wicESP20oKnaespZ2GJ96KMYsycpXMZVEUuRGFpAQ',
        ),
      );
      Stores.node.put(
        const SshNode(
          id: sshId,
          ownerServerId: 'srv-tc',
          host: TailcatNode.displayHost,
          port: 22,
          credentialId: credId,
          via: tcId,
        ),
      );
      Stores.server.put(spi);

      await pumpEditor(tester, args: ServerEditArgs(spi));

      // Tap the row hop chip and select Direct.
      await tapVisible(tester, find.byKey(const ValueKey('route_row_hop_chip_$sshId')));
      await tapVisible(tester, find.text(app_locale.l10n.sshRouteDirect));

      // Host prompt appears because leaving Tailcat requires a real hostname.
      expect(find.text(libL10n.host), findsWidgets);
      final dialogHost = textFieldFor(libL10n.host).last;
      await tester.enterText(dialogHost, '10.0.5.5');
      await tapVisible(tester, find.text(libL10n.ok));

      expect(find.textContaining('10.0.5.5:22'), findsWidgets);
      expect(find.text(app_locale.l10n.routeQuickAddHop), findsOneWidget);
    },
  );

  testWidgets(
    'Narrow 360px screen renders Connection header, Routing guide, and Advanced canvas without overflow',
    (tester) async {
      await pumpEditor(tester, viewport: const Size(360, 800));

      // Open guide sheet and cycle all 4 tabs on 360px screen.
      await tapVisible(tester, find.byKey(const ValueKey('route_guide_btn')));
      for (final tab in RouteGuideTab.values) {
        final seg = find.descendant(
          of: find.byType(SegmentedTabs<RouteGuideTab>),
          matching: find.byIcon(switch (tab) {
            RouteGuideTab.jump => Icons.dns_outlined,
            RouteGuideTab.proxy => Icons.alt_route,
            RouteGuideTab.tailscale => Icons.hub_outlined,
            RouteGuideTab.multiRoute => Icons.call_split,
          }),
        );
        await tapVisible(tester, seg);
      }
      await tapVisible(tester, find.byIcon(Icons.close));

      // Switch to Advanced mode on 360px screen.
      await tapVisible(tester, find.text(app_locale.l10n.routeEditorAdvanced));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Promoting a saved route after switching to Advanced clears the Undo banner',
    (tester) async {
      const credId = 'cred-promote';
      const nodeId = 'node-promote';
      final spi = Spi(
        id: 'srv-promote',
        name: 'promote-me',
        routes: const [ServerRoute(nodeId: nodeId)],
      );
      Stores.server.put(Spi(id: spi.id, name: spi.name));
      Stores.credential.put(
        const rc.SshCredential(
          id: credId,
          ownerServerId: 'srv-promote',
          user: 'root',
        ),
      );
      Stores.node.put(
        const SshNode(
          id: nodeId,
          ownerServerId: 'srv-promote',
          host: '10.0.9.9',
          port: 22,
          credentialId: credId,
        ),
      );
      Stores.server.put(spi);

      await pumpEditor(tester, args: ServerEditArgs(spi));

      // Switch to Advanced via Multi-route and dismiss Add route sheet so the Undo banner stays.
      await tapVisible(
        tester,
        find.byKey(const ValueKey('quick_via_multi_false')),
      );
      await tapVisible(tester, find.text(libL10n.cancel));
      expect(
        find.text(app_locale.l10n.routeSwitchAdvancedTitle),
        findsOneWidget,
      );

      // Promote the saved route to shared via its row menu.
      final routeTile = find.ancestor(
        of: find.textContaining('10.0.9.9'),
        matching: find.byType(ListTile),
      );
      final menuBtn = find.descendant(
        of: routeTile.first,
        matching: find.byType(ContextMenuButton),
      );
      await tapVisible(tester, menuBtn);
      await tapVisible(tester, find.text(app_locale.l10n.routePromoteToShared));
      await tapVisible(tester, find.text(libL10n.ok));

      // Undo banner is cleared so Undo cannot revert and overwrite the shared node on save.
      expect(find.text(app_locale.l10n.routeSwitchAdvancedTitle), findsNothing);
      expect(Stores.node.fetchOne(nodeId)?.isShared, isTrue);
    },
  );

  testWidgets(
    'Shared showTailcatHopSheet exposes tailcat_scan_qr in both route guidance and route item sheets',
    (tester) async {
      const scannedAddr =
          'tco2FwWCDivNzXCmXJFJTNWGEyzFvTBxEhLpcNwyAppjTOLyI0S2FrWCCBYiRc1wicESP20oKnaespZ2GJ96KMYsycpXMZVEUuRGFpAQ';
      ServerEditPage.tailcatQrScannerOverride = (_) async => scannedAddr;

      await pumpEditor(tester);

      final hostField = textFieldFor(libL10n.host);
      await tester.ensureVisible(hostField);
      await tester.enterText(hostField, '10.0.1.5');
      await tester.pumpAndSettle();

      // 1. Via route_guidance (Advanced row hop chip -> Tailcat).
      await tapVisible(tester, find.text(app_locale.l10n.routeEditorAdvanced));
      await tapVisible(tester, find.text(app_locale.l10n.routeQuickAddHop));
      await tapVisible(tester, find.text(app_locale.l10n.sshRouteTailcat));

      final scanBtnFromGuidance = find.byKey(const ValueKey('tailcat_scan_qr'));
      expect(scanBtnFromGuidance, findsOneWidget);
      await tapVisible(tester, scanBtnFromGuidance);
      expect(find.text(scannedAddr), findsOneWidget);
      await tapVisible(tester, find.text(libL10n.cancel));

      // 2. Via route_item_sheets (Add route sheet -> Route hop -> Tailcat).
      await tapVisible(tester, find.text(app_locale.l10n.routeAddRoute));
      await tapVisible(tester, find.text(app_locale.l10n.routeHop));
      await tapVisible(tester, find.text(app_locale.l10n.sshRouteTailcat));

      final scanBtnFromItemSheet = find.byKey(const ValueKey('tailcat_scan_qr'));
      expect(scanBtnFromItemSheet, findsOneWidget);
      await tapVisible(tester, scanBtnFromItemSheet);
      expect(find.text(scannedAddr), findsOneWidget);
      await tapVisible(tester, find.text(libL10n.ok));
      await tapVisible(tester, find.text(libL10n.cancel));
    },
  );

  testWidgets(
    'Hop picker edits sole-owner CommandNode in place',
    (tester) async {
      // Single-route owned CommandNode edits in place (node ID preserved).
      const soloCmdId = 'cmd-solo';
      const soloSshId = 'ssh-solo';
      const soloCredId = 'cred-solo';
      const soloSpi = Spi(
        id: 'srv-solo-cmd',
        name: 'solo-cmd',
        routes: [ServerRoute(nodeId: soloSshId)],
      );
      Stores.server.saveWithOwned(
        soloSpi,
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(
              id: soloCredId,
              ownerServerId: 'srv-solo-cmd',
              user: 'root',
            ),
          ],
          nodes: const [
            CommandNode(
              id: soloCmdId,
              ownerServerId: 'srv-solo-cmd',
              command: 'nc -X connect -x old:8080 %h %p',
            ),
            SshNode(
              id: soloSshId,
              ownerServerId: 'srv-solo-cmd',
              host: '10.0.10.1',
              port: 22,
              credentialId: soloCredId,
              via: soloCmdId,
            ),
          ],
        ),
      );

      await pumpEditor(tester, args: const ServerEditArgs(soloSpi));
      await tapVisible(
        tester,
        find.byKey(const ValueKey('route_row_hop_chip_$soloSshId')),
      );
      await tapVisible(
        tester,
        find.widgetWithText(SheetChoiceTile, app_locale.l10n.sshRouteCommand),
      );
      await tester.enterText(
        textFieldFor('ProxyCommand').last,
        'nc -X connect -x updated:8080 %h %p',
      );
      await tapVisible(tester, find.text(libL10n.ok));
      await tapVisible(tester, find.widgetWithText(FilledButton, libL10n.save));

      final savedSoloNode = Stores.node.fetchOne(soloSshId)! as SshNode;
      expect(savedSoloNode.via, soloCmdId);
      expect(
        (Stores.node.fetchOne(soloCmdId)! as CommandNode).command,
        'nc -X connect -x updated:8080 %h %p',
      );
    },
  );

  testWidgets(
    'Hop picker clones owned CommandNode when shared by another route on the same server',
    (tester) async {
      // Two routes sharing one owned CommandNode: editing route 1 clones a new
      // CommandNode ID so route 2 keeps the original command untouched.
      const sharedCmdId = 'cmd-two-routes';
      const ssh1Id = 'ssh-r1';
      const ssh2Id = 'ssh-r2';
      const twoCredId = 'cred-two';
      const twoSpi = Spi(
        id: 'srv-two-cmd',
        name: 'two-cmd',
        routes: [
          ServerRoute(nodeId: ssh1Id),
          ServerRoute(nodeId: ssh2Id),
        ],
      );
      Stores.server.saveWithOwned(
        twoSpi,
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(
              id: twoCredId,
              ownerServerId: 'srv-two-cmd',
              user: 'root',
            ),
          ],
          nodes: const [
            CommandNode(
              id: sharedCmdId,
              ownerServerId: 'srv-two-cmd',
              command: 'nc -X connect -x shared:8080 %h %p',
            ),
            SshNode(
              id: ssh1Id,
              ownerServerId: 'srv-two-cmd',
              host: '10.0.20.1',
              port: 22,
              credentialId: twoCredId,
              via: sharedCmdId,
            ),
            SshNode(
              id: ssh2Id,
              ownerServerId: 'srv-two-cmd',
              host: '10.0.20.2',
              port: 22,
              credentialId: twoCredId,
              via: sharedCmdId,
            ),
          ],
        ),
      );

      await pumpEditor(tester, args: const ServerEditArgs(twoSpi));
      await tapVisible(
        tester,
        find.byKey(const ValueKey('route_row_hop_chip_$ssh1Id')),
      );
      await tapVisible(
        tester,
        find.widgetWithText(SheetChoiceTile, app_locale.l10n.sshRouteCommand),
      );
      await tester.enterText(
        textFieldFor('ProxyCommand').last,
        'nc -X connect -x route1-only:8080 %h %p',
      );
      await tapVisible(tester, find.text(libL10n.ok));
      await tapVisible(tester, find.widgetWithText(FilledButton, libL10n.save));
      expect(find.byKey(const ValueKey('open-edit')), findsOneWidget);

      final savedR1 = Stores.node.fetchOne(ssh1Id)! as SshNode;
      final savedR2 = Stores.node.fetchOne(ssh2Id)! as SshNode;
      expect(savedR2.via, sharedCmdId);
      expect(
        (Stores.node.fetchOne(sharedCmdId)! as CommandNode).command,
        'nc -X connect -x shared:8080 %h %p',
      );
      expect(savedR1.via, isNot(sharedCmdId));
      expect(
        (Stores.node.fetchOne(savedR1.via!)! as CommandNode).command,
        'nc -X connect -x route1-only:8080 %h %p',
      );
    },
  );

  testWidgets(
    'Hop picker cycle guard rejects picking a hop that loops back to the target node',
    (tester) async {
      const credId = 'cred-cyc';
      const targetNodeId = 'ssh-cyc-target';
      const proxyAId = 'px-cyc-a';
      const spi = Spi(
        id: 'srv-cyc',
        name: 'cyc-srv',
        routes: [ServerRoute(nodeId: targetNodeId)],
      );
      Stores.server.saveWithOwned(
        spi,
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(
              id: credId,
              ownerServerId: 'srv-cyc',
              user: 'root',
            ),
          ],
          nodes: const [
            SshNode(
              id: targetNodeId,
              ownerServerId: 'srv-cyc',
              host: '10.0.30.1',
              port: 22,
              credentialId: credId,
            ),
          ],
        ),
      );
      // Shared proxy that routes through `targetNodeId` — picking it as `via`
      // on `targetNodeId` would create `targetNodeId -> px-cyc-a -> targetNodeId`.
      Stores.node.put(
        const ProxyNode(
          id: proxyAId,
          name: 'Looping Proxy',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 1080,
          via: targetNodeId,
        ),
      );
      // Also seed a non-cyclic proxy so the picker opens cleanly.
      Stores.node.put(
        const ProxyNode(
          id: 'px-safe',
          name: 'Safe Proxy',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 1081,
        ),
      );

      await pumpEditor(tester, args: const ServerEditArgs(spi));
      await tapVisible(tester, find.text(app_locale.l10n.routeEditorAdvanced));

      // Open hop picker on targetNodeId: the cyclic proxy is filtered out,
      // while Safe Proxy is offered.
      await tapVisible(
        tester,
        find.byKey(const ValueKey('route_row_hop_chip_$targetNodeId')),
      );
      expect(find.text('Looping Proxy'), findsNothing);
      expect(find.text('Safe Proxy'), findsOneWidget);

      // Even if a proxy mutates concurrently in SQLite to route through
      // targetNodeId after the sheet opened, `_rejectIfCycle` rejects it on pick.
      Stores.node.put(
        const ProxyNode(
          id: 'px-safe',
          name: 'Safe Proxy',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 1081,
          via: targetNodeId,
        ),
      );
      await tapVisible(tester, find.text('Safe Proxy'));

      // Target remains direct (hop was rejected).
      expect(find.textContaining('→ Safe Proxy'), findsNothing);
      expect(find.text(app_locale.l10n.routeQuickAddHop), findsOneWidget);
    },
  );

  testWidgets(
    'RouteItemEditorSheet clearing a pendingVia to Direct does not resurrect it when reopening hop picker',
    (tester) async {
      const sshId = 'ssh-pending-clear';
      const credId = 'cred-pending-clear';
      const cred = rc.SshCredential(
        id: credId,
        ownerServerId: 'srv-pending-clear',
        user: 'root',
      );
      const sshNode = SshNode(
        id: sshId,
        ownerServerId: 'srv-pending-clear',
        host: '10.0.40.1',
        port: 22,
        credentialId: credId,
      );
      const spi = Spi(
        id: 'srv-pending-clear',
        name: 'pending-clear',
        routes: [ServerRoute(nodeId: sshId)],
      );
      Stores.server.saveWithOwned(
        spi,
        commit: const OwnedRouteCommit(
          credentials: [cred],
          nodes: [sshNode],
        ),
        pendingViaRefs: const [
          PendingViaRef(nodeId: sshId, targetNodeId: 'missing-hop-id'),
        ],
      );

      final draft = RouteDraftState(
        routes: spi.routes,
        ownedNodes: const {sshId: sshNode},
        ownedCredentials: const {credId: cred},
      );
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            builder: (context, child) =>
                ResponsivePoints.builder(context, ToastHost(child: child!)),
            locale: const Locale('en'),
            localizationsDelegates: const [
              ...appLocalizationsDelegates,
            ],
            supportedLocales: AppLocalizations.supportedLocales,
            home: Consumer(
              builder: (context, ref, _) {
                app_locale.l10n = AppLocalizations.of(context)!;
                context.setLibL10n();
                return Scaffold(
                  body: TextButton(
                    key: const ValueKey('open-item-sheet'),
                    onPressed: () => showRouteItemEditorSheet(
                      context,
                      ref: ref,
                      serverId: spi.id,
                      draft: draft,
                      routeIndex: 0,
                      allowLocal: false,
                      tailcatAvailable: true,
                    ),
                    child: const Text('Open Item'),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('open-item-sheet')));
      await tester.pumpAndSettle();

      expect(find.text('?missing-hop-id'), findsOneWidget);

      // Clear pendingVia to Direct via the delegated hop picker.
      await tapVisible(tester, find.text(app_locale.l10n.routeHop));
      await tapVisible(
        tester,
        find.widgetWithText(SheetChoiceTile, app_locale.l10n.sshRouteDirect),
      );
      expect(find.text('?missing-hop-id'), findsNothing);
      expect(find.text(app_locale.l10n.sshRouteDirect), findsOneWidget);

      // Reopen the hop picker inside the same editor sheet: Direct must stay
      // selected (clearedPendingViaNodeIds prevents Stores.node.pendingViaOf
      // from resurrecting the pending via).
      await tapVisible(tester, find.text(app_locale.l10n.routeHop));
      final directTile = tester.widget<SheetChoiceTile>(
        find.widgetWithText(SheetChoiceTile, app_locale.l10n.sshRouteDirect),
      );
      expect(directTile.selected, isTrue);
    },
  );
}
