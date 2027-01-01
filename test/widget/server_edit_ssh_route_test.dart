import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/route/route_draft.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/route/route_ids.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/route/credentials_page.dart';
import 'package:server_box/view/page/route/nodes_page.dart';
import 'package:server_box/view/page/server/edit/edit.dart';
import 'package:server_box/view/page/server/edit/route_editor.dart';
import 'package:server_box/view/widget/route_delete_confirm.dart';

import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

void main() {
  setUpAll(() async {
    await initRustLibForTest();
  });

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await openTestDb();
  });

  tearDown(() async {
    await closeTestDb();
  });

  Future<void> pumpApp(WidgetTester tester, Widget home) async {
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
              return home;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder textFieldFor(String label) => find.descendant(
    of: find.byWidgetPredicate((w) => w is Input && w.label == label),
    matching: find.byType(TextField),
  );

  testWidgets(
    'ServerEditPage opens multi-route/hop servers in Advanced mode and preserves dialMode',
    (tester) async {
      Stores.tailscaleAccount.put(
        const TailscaleAccount(id: 'ts-1', name: 'Work'),
      );
      final tsNode = Stores.node.ensureTailscaleNode(
        'ts-1',
        accountName: 'Work',
      );
      Stores.server.saveWithOwned(
        const Spi(
          id: 'srv-adv',
          name: 'AdvBox',
          dialMode: DialMode.race,
          routes: [ServerRoute(nodeId: 'n-ssh')],
        ),
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(id: 'c-ssh', ownerServerId: 'srv-adv', user: 'ops'),
          ],
          nodes: [
            SshNode(
              id: 'n-ssh',
              ownerServerId: 'srv-adv',
              host: '100.64.0.9',
              port: 22,
              credentialId: 'c-ssh',
              via: tsNode.id,
            ),
          ],
        ),
      );
      final stored = Stores.server.fetchOne('srv-adv')!;

      await pumpApp(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              key: const ValueKey('open'),
              onPressed: () =>
                  ServerEditPage.route.go(context, args: ServerEditArgs(stored)),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open')));
      await tester.pumpAndSettle();

      // Opens directly in Advanced mode showing the route & hop summary.
      expect(find.textContaining('100.64.0.9'), findsWidgets);
      expect(find.textContaining('Work'), findsWidgets);
      expect(find.text(app_locale.l10n.routeAddRoute), findsOneWidget);
      expect(find.text(app_locale.l10n.routeDialModeRace), findsOneWidget);

      // Save without modifying preserves route, owned objects, and dialMode.
      final revBefore =
          Stores.server.db
                  .select("SELECT rev FROM server WHERE id = 'srv-adv';")
                  .single['rev']
              as int;
      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('open')), findsOneWidget);
      final revAfter =
          Stores.server.db
                  .select("SELECT rev FROM server WHERE id = 'srv-adv';")
                  .single['rev']
              as int;
      expect(revAfter, greaterThan(revBefore));
      final after = Stores.server.fetchOne('srv-adv')!;
      expect(after.dialMode, DialMode.race);
      expect(after.routes.map((r) => r.nodeId), ['n-ssh']);
      expect((Stores.node.fetchOneRaw('n-ssh') as SshNode).via, tsNode.id);
      expect(Stores.credential.fetchOneRaw('c-ssh'), isNotNull);
    },
  );

  testWidgets(
    'ServerEditPage shows save-time warning for direct tailnet address without Tailscale or hop',
    (tester) async {
      await pumpApp(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              key: const ValueKey('open-new'),
              onPressed: () => ServerEditPage.route.go(context),
              child: const Text('New'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open-new')));
      await tester.pumpAndSettle();

      await tester.enterText(textFieldFor(libL10n.name), 'TailnetDirect');
      await tester.enterText(textFieldFor(libL10n.host), '100.64.1.20');
      await tester.enterText(textFieldFor(libL10n.pwd), 'secret');
      await tester.pump();

      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();

      // Save-time warning sheet appears with "Check routes before saving".
      expect(find.text(app_locale.l10n.routeWarnTitle), findsOneWidget);
      expect(
        find.textContaining('100.64.1.20'),
        findsWidgets,
      );

      // Confirming "Save anyway" persists the route-backed server.
      await tester.tap(find.text(app_locale.l10n.routeWarnSaveAnyway));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('open-new')), findsOneWidget);
      final saved = Stores.server
          .fetch()
          .where((s) => s.name == 'TailnetDirect')
          .single;
      expect(saved.routes, hasLength(1));
      final node = Stores.node.fetchOneRaw(saved.routes.single.nodeId);
      expect(node, isA<SshNode>());
      expect((node! as SshNode).host, '100.64.1.20');
    },
  );

  testWidgets(
    'ServerEditPage delete confirmation lists affected servers and servers left without enabled route',
    (tester) async {
      Stores.server.saveWithOwned(
        const Spi(id: 'bastion', name: 'Bastion', routes: [ServerRoute(nodeId: 'n-b')]),
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(id: 'c-b', ownerServerId: 'bastion', user: 'root'),
          ],
          nodes: const [
            SshNode(
              id: 'n-b',
              ownerServerId: 'bastion',
              host: '1.2.3.4',
              port: 22,
              credentialId: 'c-b',
            ),
          ],
        ),
      );
      Stores.server.saveWithOwned(
        const Spi(id: 'target', name: 'PrivateDB', routes: [ServerRoute(nodeId: 'n-t')]),
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(id: 'c-t', ownerServerId: 'target', user: 'root'),
          ],
          nodes: const [
            SshNode(
              id: 'n-t',
              ownerServerId: 'target',
              host: '10.0.0.9',
              port: 22,
              credentialId: 'c-t',
              via: 'n-b',
            ),
          ],
        ),
      );
      final bastion = Stores.server.fetchOne('bastion')!;

      await pumpApp(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              key: const ValueKey('open-bastion'),
              onPressed: () =>
                  ServerEditPage.route.go(context, args: ServerEditArgs(bastion)),
              child: const Text('Open Bastion'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open-bastion')));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.delete));
      await tester.pumpAndSettle();

      // Must list PrivateDB both as affected and as left without an enabled route.
      expect(find.text('PrivateDB'), findsNWidgets(2));
      expect(
        find.text(app_locale.l10n.routeDeleteServerAffected(1)),
        findsOneWidget,
      );
      expect(
        find.text(app_locale.l10n.routeDeleteServerLeftEmpty(1)),
        findsOneWidget,
      );

      // Confirm deletion: bastion deleted, PrivateDB's route through bastion removed.
      await tester.tap(find.text(libL10n.ok));
      await tester.pumpAndSettle();

      expect(Stores.server.fetchOneRaw('bastion'), isNull);
      expect(Stores.server.fetchOneRaw('target')!.routes, isEmpty);
    },
  );

  testWidgets(
    'SharedCredentialsPage and SharedNodesPage create items and refuse deleting referenced shared objects',
    (tester) async {
      Stores.credential.put(
        const rc.SshCredential(id: 'c-sh', name: 'TeamOps', user: 'ops'),
      );
      Stores.node.put(
        const SshNode(
          id: 'n-sh',
          name: 'OfficeJump',
          host: '1.2.3.4',
          port: 22,
          credentialId: 'c-sh',
        ),
      );
      Stores.server.saveWithOwned(
        const Spi(id: 's1', name: 'ProdWeb', routes: [ServerRoute(nodeId: 'n-sh')]),
      );

      // 1. Editing SharedCredential shows affected server count and refuses delete.
      await pumpApp(
        tester,
        SharedCredentialEditPage(
          args: SharedCredentialEditArgs(
            credential: Stores.credential.fetchOneRaw('c-sh')!,
          ),
        ),
      );
      expect(find.text(app_locale.l10n.routeAffectedServers(1)), findsOneWidget);
      expect(find.text('ProdWeb'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.delete_outline));
      await tester.pumpAndSettle();
      expect(
        find.text(app_locale.l10n.routeDeleteSharedInUseTitle),
        findsOneWidget,
      );
      expect(Stores.credential.fetchOneRaw('c-sh'), isNotNull);
      await tester.tap(find.text(libL10n.ok));
      await tester.pumpAndSettle();

      // 2. Editing SharedNode shows affected server count and refuses delete.
      await pumpApp(
        tester,
        SharedNodeEditPage(
          key: UniqueKey(),
          args: SharedNodeEditArgs(node: Stores.node.fetchOneRaw('n-sh')!),
        ),
      );
      expect(find.text(app_locale.l10n.routeAffectedServers(1)), findsOneWidget);
      expect(find.text('ProdWeb'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.delete_outline));
      await tester.pumpAndSettle();
      expect(
        find.text(app_locale.l10n.routeDeleteSharedInUseTitle),
        findsOneWidget,
      );
      expect(Stores.node.fetchOneRaw('n-sh'), isNotNull);
    },
  );

  testWidgets(
    'confirmRouteSaveWarnings returns switch action only when node is switchable',
    (tester) async {
      RouteSaveWarningAction? result;
      const tsAcc = TailscaleAccount(id: 'ts1', name: 'Personal');
      const node = SshNode(
        id: 'n1',
        ownerServerId: 's1',
        host: '10.99.0.5',
        port: 22,
        credentialId: 'c1',
        via: 'n-ts',
      );
      await pumpApp(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: Column(
              children: [
                TextButton(
                  onPressed: () async {
                    result = await confirmRouteSaveWarnings(
                      context,
                      const [
                        RouteValidationWarning(
                          kind: RouteValidationWarningKind
                              .tailscaleTargetNotInPeers,
                          nodeId: 'n1',
                          relatedId: 'ts1',
                        ),
                      ],
                      nodesById: const {'n1': node},
                      tailscaleAccountsById: const {'ts1': tsAcc},
                      canSwitchThroughServer: (id) => id == 'n1',
                    );
                  },
                  child: const Text('TriggerSwitchable'),
                ),
                TextButton(
                  onPressed: () async {
                    result = await confirmRouteSaveWarnings(
                      context,
                      const [
                        RouteValidationWarning(
                          kind: RouteValidationWarningKind
                              .tailscaleTargetNotInPeers,
                          nodeId: 'n1',
                          relatedId: 'ts1',
                        ),
                      ],
                      nodesById: const {'n1': node},
                      tailscaleAccountsById: const {'ts1': tsAcc},
                      canSwitchThroughServer: (_) => false,
                    );
                  },
                  child: const Text('TriggerNonSwitchable'),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.text('TriggerSwitchable'));
      await tester.pumpAndSettle();

      expect(find.text(app_locale.l10n.routeWarnTitle), findsOneWidget);
      expect(find.text(app_locale.l10n.routeHopThroughServer), findsOneWidget);
      await tester.tap(find.text(app_locale.l10n.routeHopThroughServer));
      await tester.pumpAndSettle();
      expect(
        result,
        isA<RouteSaveWarningSwitchThroughServer>().having(
          (a) => a.nodeId,
          'nodeId',
          'n1',
        ),
      );

      // Non-switchable (e.g. shared node) must hide the button.
      await tester.tap(find.text('TriggerNonSwitchable'));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeHopThroughServer), findsNothing);
      await tester.tap(find.text(libL10n.cancel));
      await tester.pumpAndSettle();
      expect(result, isA<RouteSaveWarningCancel>());
    },
  );

  testWidgets(
    'ServerEditPage Simple <-> Advanced preserves parked disabled SSH route and owned IDs',
    (tester) async {
      Stores.server.saveWithOwned(
        const Spi(
          id: 'srv-parked',
          name: 'Parked',
          routes: [
            ServerRoute(nodeId: 'n-ssh', enabled: false),
            ServerRoute(nodeId: 'n-mon', enabled: true),
          ],
        ),
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(
              id: 'c-ssh',
              ownerServerId: 'srv-parked',
              user: 'root',
              pwd: 'ssh-secret',
            ),
            rc.MonitorCredential(
              id: 'c-mon',
              ownerServerId: 'srv-parked',
              pwd: 'mon-secret',
            ),
          ],
          nodes: [
            const SshNode(
              id: 'n-ssh',
              ownerServerId: 'srv-parked',
              host: '10.0.0.5',
              port: 22,
              credentialId: 'c-ssh',
            ),
            MonitorNode(
              id: 'n-mon',
              ownerServerId: 'srv-parked',
              url: Uri.parse('https://monitor.example.com:3770'),
              credentialId: 'c-mon',
            ),
          ],
        ),
      );
      final spi = Stores.server.fetchOne('srv-parked')!;

      await pumpApp(tester, ServerEditPage(args: ServerEditArgs(spi)));

      // Opens in Simple mode; switch to Advanced -> disabled SSH route must remain.
      await tester.tap(find.text(app_locale.l10n.routeEditorAdvanced));
      await tester.pumpAndSettle();
      expect(find.textContaining('root@10.0.0.5'), findsWidgets);
      expect(find.textContaining('monitor.example.com'), findsWidgets);

      // Tap SSH route row -> password Input must have onReveal auth guard.
      await tester.tap(
        find.descendant(
          of: find.byType(ListTile),
          matching: find.textContaining('root@10.0.0.5'),
        ),
      );
      await tester.pumpAndSettle();
      final pwdInput = tester.widget<Input>(
        find.byWidgetPredicate((w) => w is Input && w.label == libL10n.pwd),
      );
      expect(pwdInput.onReveal, isNotNull);

      // Dismiss route editor sheet, switch back to Simple mode, and save ->
      // existing owned node/credential IDs and disabled SSH route must persist.
      await tester.tap(find.text(libL10n.cancel));
      await tester.pumpAndSettle();
      await tester.tap(find.text(app_locale.l10n.routeEditorSimple));
      await tester.pumpAndSettle();
      final revBefore =
          Stores.server.db
              .select('SELECT rev FROM server WHERE id = ?;', ['srv-parked'])
              .single['rev'] as int;
      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();

      final revAfter =
          Stores.server.db
              .select('SELECT rev FROM server WHERE id = ?;', ['srv-parked'])
              .single['rev'] as int;
      expect(revAfter, greaterThan(revBefore));
      final saved = Stores.server.fetchOne('srv-parked')!;
      expect(
        saved.routes,
        const [
          ServerRoute(nodeId: 'n-ssh', enabled: false),
          ServerRoute(nodeId: 'n-mon', enabled: true),
        ],
      );
      expect(
        (Stores.node.fetchOneRaw('n-ssh') as SshNode?)?.credentialId,
        'c-ssh',
      );
      expect(
        (Stores.node.fetchOneRaw('n-mon') as MonitorNode?)?.credentialId,
        'c-mon',
      );
    },
  );

  testWidgets(
    'ServerEditPage Tailscale draft does not write TailscaleNode to DB before save',
    (tester) async {
      Stores.tailscaleAccount.put(
        const TailscaleAccount(id: 'ts-lazy', name: 'LazyNet'),
      );
      expect(Stores.node.fetchShared(kind: NodeKind.tailscale), isEmpty);

      await pumpApp(
        tester,
        const ServerEditPage(
          args: ServerEditArgs.draft(
            (name: 'TsBox', host: '100.64.0.9', port: 22, user: 'ops'),
            tailscaleAccountId: 'ts-lazy',
          ),
        ),
      );

      // Opening the page with a Tailscale draft must not mutate Stores.node yet.
      expect(Stores.node.fetchShared(kind: NodeKind.tailscale), isEmpty);
      expect(find.textContaining('ops@100.64.0.9'), findsWidgets);
    },
  );

  testWidgets(
    'ServerEditPage draft with missing Tailscale account stays in Advanced mode instead of direct Simple fallback',
    (tester) async {
      await pumpApp(
        tester,
        const ServerEditPage(
          args: ServerEditArgs.draft(
            (name: 'MissingTsBox', host: '100.64.0.12', port: 22, user: 'ops'),
            tailscaleAccountId: 'ts-deleted',
          ),
        ),
      );

      // Must open in Advanced mode with the missing hop visible, not direct Simple form.
      expect(find.text(app_locale.l10n.routeAddRoute), findsOneWidget);
      expect(find.textContaining('ops@100.64.0.12'), findsWidgets);
      expect(
        find.text('→ ?${RouteIds.tailscaleNode('ts-deleted')}'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'confirmDeletePrivateKey lists affected servers and shared credentials',
    (tester) async {
      const pki = PrivateKeyInfo(id: 'k1', name: 'ProdKey', key: 'pem');
      Stores.key.put(pki);
      Stores.credential.put(
        const rc.SshCredential(
          id: 'c-sh',
          name: 'TeamKeyCred',
          user: 'ops',
          keyIds: ['k1'],
        ),
      );
      Stores.server.saveWithOwned(
        const Spi(id: 's1', name: 'ApiBox', routes: [ServerRoute(nodeId: 'n1')]),
        commit: OwnedRouteCommit(
          nodes: const [
            SshNode(
              id: 'n1',
              ownerServerId: 's1',
              host: '10.0.0.8',
              port: 22,
              credentialId: 'c-sh',
            ),
          ],
        ),
      );

      bool? confirmed;
      await pumpApp(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                confirmed = await confirmDeletePrivateKey(context, pki);
              },
              child: const Text('DelKey'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('DelKey'));
      await tester.pumpAndSettle();

      expect(find.text('ApiBox'), findsOneWidget);
      expect(find.text('TeamKeyCred'), findsOneWidget);
      await tester.tap(find.text(libL10n.cancel));
      await tester.pumpAndSettle();
      expect(confirmed, isFalse);
    },
  );

  testWidgets(
    'SharedNodeEditPage and RouteItemEditor build without throwing for credential-less node kinds',
    (tester) async {
      await pumpApp(
        tester,
        const SharedNodeEditPage(
          key: ValueKey('tc-node-edit'),
          args: SharedNodeEditArgs(initialKind: NodeKind.tailcat),
        ),
      );
      expect(find.text(app_locale.l10n.tailcatAddress), findsOneWidget);

      await pumpApp(
        tester,
        const SharedNodeEditPage(
          key: ValueKey('cmd-node-edit'),
          args: SharedNodeEditArgs(initialKind: NodeKind.command),
        ),
      );
      expect(find.text('ProxyCommand'), findsOneWidget);

      await pumpApp(
        tester,
        Consumer(
          builder: (context, ref, _) => Scaffold(
            body: TextButton(
              onPressed: () => showRouteItemEditorSheet(
                context,
                ref: ref,
                serverId: 'srv-local',
                draft: const RouteDraftState(),
                routeIndex: null,
                allowLocal: true,
                tailcatAvailable: false,
              ),
              child: const Text('OpenEditor'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('OpenEditor'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(app_locale.l10n.thisDevice));
      await tester.pumpAndSettle();
      expect(find.text(libL10n.ok), findsOneWidget);
    },
  );

  test(
    'RouteDraftState.fromStored loads multi-route Tailscale SSH and Monitor routes',
    () {
      const tsAcc = TailscaleAccount(id: 'ts-1', name: 'CorpNet');
      const tsNode = TailscaleNode(
        id: 'n-ts',
        name: 'CorpNet',
        accountId: 'ts-1',
      );
      const sshCred = rc.SshCredential(
        id: 'c-ssh',
        ownerServerId: 'srv-multi',
        user: 'root',
      );
      const sshAltCred = rc.SshCredential(
        id: 'c-ssh-alt',
        ownerServerId: 'srv-multi',
        user: 'ops',
      );
      const monCred = rc.MonitorCredential(
        id: 'c-mon',
        ownerServerId: 'srv-multi',
      );
      final nodes = <String, Node>{
        'n-ts': tsNode,
        'n-ssh-1': const SshNode(
          id: 'n-ssh-1',
          ownerServerId: 'srv-multi',
          host: '100.64.0.10',
          port: 22,
          credentialId: 'c-ssh',
          via: 'n-ts',
        ),
        'n-ssh-2': const SshNode(
          id: 'n-ssh-2',
          ownerServerId: 'srv-multi',
          host: '198.51.100.10',
          port: 2222,
          credentialId: 'c-ssh-alt',
          via: 'n-ts',
        ),
        'n-mon-1': MonitorNode(
          id: 'n-mon-1',
          ownerServerId: 'srv-multi',
          url: Uri.parse('https://100.64.0.10:3770'),
          credentialId: 'c-mon',
          via: 'n-ts',
        ),
        'n-mon-2': MonitorNode(
          id: 'n-mon-2',
          ownerServerId: 'srv-multi',
          url: Uri.parse('https://198.51.100.10:3770'),
          credentialId: 'c-mon',
          via: 'n-ts',
        ),
      };
      const spi = Spi(
        id: 'srv-multi',
        name: 'MultiBox',
        routes: [
          ServerRoute(nodeId: 'n-ssh-1'),
          ServerRoute(nodeId: 'n-ssh-2'),
          ServerRoute(nodeId: 'n-mon-1'),
          ServerRoute(nodeId: 'n-mon-2'),
        ],
      );

      final draft = RouteDraftState.fromStored(
        spi,
        allNodes: nodes,
        allCreds: const {
          'c-ssh': sshCred,
          'c-ssh-alt': sshAltCred,
          'c-mon': monCred,
        },
        tailscaleAccounts: const {'ts-1': tsAcc},
      );

      expect(draft.routes, hasLength(4));
      final sshNodes = draft.ownedNodes.values.whereType<SshNode>().toList();
      expect(sshNodes, hasLength(2));
      expect(sshNodes.map((n) => n.host), ['100.64.0.10', '198.51.100.10']);
      expect(sshNodes.every((n) => n.via == 'n-ts'), isTrue);
      final monNodes = draft.ownedNodes.values.whereType<MonitorNode>().toList();
      expect(monNodes, hasLength(2));
      expect(
        monNodes.map((n) => n.url.toString()),
        ['https://100.64.0.10:3770', 'https://198.51.100.10:3770'],
      );
      expect(monNodes.every((n) => n.via == 'n-ts'), isTrue);
    },
  );

  test(
    'RouteDraftState.rekeyCollidingPendingTailscale keeps pending hop intact across pruned and mergedMaps',
    () {
      const foreignCollision = SshNode(
        id: '__pending_ts_ts-1',
        name: 'ForeignBastion',
        host: '198.51.100.5',
        port: 22,
        credentialId: 'c-foreign',
      );
      const pendingTs = TailscaleNode(
        id: '__pending_ts_ts-1',
        name: 'CorpNet',
        accountId: 'ts-1',
      );
      const ownedSsh = SshNode(
        id: 'n-owned',
        ownerServerId: 'srv-1',
        host: '100.64.0.20',
        port: 22,
        credentialId: 'c-owned',
        via: '__pending_ts_ts-1',
      );
      const draft = RouteDraftState(
        routes: [ServerRoute(nodeId: 'n-owned')],
        ownedNodes: {'n-owned': ownedSsh},
        ownedCredentials: {
          'c-owned': rc.SshCredential(
            id: 'c-owned',
            ownerServerId: 'srv-1',
            user: 'root',
          ),
        },
        pendingTailscaleNodes: {'__pending_ts_ts-1': pendingTs},
      );
      final storeNodes = {'__pending_ts_ts-1': foreignCollision};

      final rekeyed = draft.rekeyCollidingPendingTailscale(storeNodes);
      final newKey = rekeyed.keyRemap['__pending_ts_ts-1'];
      expect(newKey, isNotNull);
      expect(newKey, isNot('__pending_ts_ts-1'));
      expect(rekeyed.draft.ownedNodes['n-owned']?.via, newKey);
      expect(rekeyed.draft.pendingTailscaleNodes[newKey]?.accountId, 'ts-1');

      final pruned = rekeyed.draft.pruned(storeNodes);
      expect(pruned.pendingTailscaleNodes.keys, [newKey]);
      expect(pruned.ownedNodes['n-owned']?.via, newKey);

      final merged = pruned.mergedMaps(
        serverId: 'srv-1',
        storeNodes: storeNodes,
        storeCreds: const {},
      );
      expect(merged.nodesById['__pending_ts_ts-1'], foreignCollision);
      expect(merged.nodesById[newKey], isA<TailscaleNode>());
      expect(merged.nodesById['n-owned']?.via, newKey);
    },
  );

  testWidgets(
    'switching a single hop route back to Simple works directly and supports Undo',
    (tester) async {
      Stores.tailscaleAccount.put(
        const TailscaleAccount(id: 'ts-u', name: 'HomeNet'),
      );
      final tsNode = Stores.node.ensureTailscaleNode(
        'ts-u',
        accountName: 'HomeNet',
      );
      Stores.server.saveWithOwned(
        const Spi(
          id: 'srv-single-via',
          name: 'SingleVia',
          dialMode: DialMode.race,
          routes: [ServerRoute(nodeId: 'n-ssh')],
        ),
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(
              id: 'c-ssh',
              ownerServerId: 'srv-single-via',
              user: 'ops',
              pwd: 'pw',
            ),
          ],
          nodes: [
            SshNode(
              id: 'n-ssh',
              ownerServerId: 'srv-single-via',
              host: '100.64.2.10',
              port: 2222,
              credentialId: 'c-ssh',
              via: tsNode.id,
              legacyAlgorithms: true,
            ),
          ],
        ),
      );
      final spi = Stores.server.fetchOne('srv-single-via')!;

      await pumpApp(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              key: const ValueKey('open-single'),
              onPressed: () =>
                  ServerEditPage.route.go(context, args: ServerEditArgs(spi)),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open-single')));
      await tester.pumpAndSettle();

      // Switch directly to Simple -> Undo restores Advanced state.
      await tester.tap(find.text(app_locale.l10n.routeEditorSimple));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeAddRoute), findsNothing);
      expect(find.text(app_locale.l10n.routeSwitchSimpleUndo), findsOneWidget);

      await tester.tap(find.text(app_locale.l10n.routeSwitchSimpleUndo));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeAddRoute), findsOneWidget);
      expect(find.text(app_locale.l10n.routeDialModeRace), findsOneWidget);

      // Switch again and save -> Tailnet direct warning appears, then flattened
      // owned route persists without via/legacyAlgorithms/dialMode.
      await tester.tap(find.text(app_locale.l10n.routeEditorSimple));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeWarnTitle), findsOneWidget);
      await tester.tap(find.text(app_locale.l10n.routeWarnSaveAnyway));
      await tester.pumpAndSettle();

      final saved = Stores.server.fetchOne('srv-single-via')!;
      expect(saved.dialMode, isNull);
      expect(saved.routes, const [ServerRoute(nodeId: 'n-ssh')]);
      final savedNode = Stores.node.fetchOneRaw('n-ssh')! as SshNode;
      expect(savedNode.via, isNull);
      expect(savedNode.legacyAlgorithms, isFalse);
      expect(savedNode.host, '100.64.2.10');
      expect(savedNode.port, 2222);
    },
  );

  testWidgets(
    'switching a single Tailcat route back to Simple clears placeholder host and warns',
    (tester) async {
      Stores.server.saveWithOwned(
        const Spi(
          id: 'srv-tc-back',
          name: 'TcBox',
          routes: [ServerRoute(nodeId: 'n-ssh')],
        ),
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(
              id: 'c-ssh',
              ownerServerId: 'srv-tc-back',
              user: 'root',
              pwd: 'pw',
            ),
          ],
          nodes: const [
            TailcatNode(
              id: 'n-tc',
              ownerServerId: 'srv-tc-back',
              address: 'tc123456',
            ),
            SshNode(
              id: 'n-ssh',
              ownerServerId: 'srv-tc-back',
              host: TailcatNode.displayHost,
              port: 22,
              credentialId: 'c-ssh',
              via: 'n-tc',
            ),
          ],
        ),
      );
      final spi = Stores.server.fetchOne('srv-tc-back')!;

      await pumpApp(tester, ServerEditPage(args: ServerEditArgs(spi)));

      await tester.tap(find.text(app_locale.l10n.routeEditorSimple));
      await tester.pumpAndSettle();

      // Inline Tailcat warning and Undo banner stay visible; failed save and
      // switching back to Advanced with an empty host preserve Undo.
      expect(
        find.text(app_locale.l10n.routeFlattenTailcatHint),
        findsOneWidget,
      );
      expect(find.text(app_locale.l10n.routeSwitchSimpleUndo), findsOneWidget);
      final hostField = tester.widget<TextField>(textFieldFor(libL10n.host));
      expect(hostField.controller!.text, isEmpty);

      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeSwitchSimpleUndo), findsOneWidget);

      await tester.tap(find.text(app_locale.l10n.routeEditorAdvanced));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeAddRoute), findsNothing);
      expect(find.text(app_locale.l10n.routeSwitchSimpleUndo), findsOneWidget);

      await tester.enterText(textFieldFor(libL10n.host), '198.51.100.7');
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeFlattenTailcatHint), findsNothing);

      // Clearing the host again restores the requirement and Advanced guard.
      await tester.enterText(textFieldFor(libL10n.host), '');
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeFlattenTailcatHint), findsOneWidget);
      await tester.tap(find.text(app_locale.l10n.routeEditorAdvanced));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeAddRoute), findsNothing);
      expect(find.text(app_locale.l10n.routeSwitchSimpleUndo), findsOneWidget);

      // Entering a non-empty host allows switching to Advanced.
      await tester.enterText(textFieldFor(libL10n.host), '198.51.100.7');
      await tester.pumpAndSettle();
      await tester.tap(find.text(app_locale.l10n.routeEditorAdvanced));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeAddRoute), findsOneWidget);
    },
  );

  testWidgets(
    'switching multi-route server back to Simple lets user keep one shared route as a private copy',
    (tester) async {
      Stores.tailscaleAccount.put(
        const TailscaleAccount(id: 'ts-m', name: 'WorkNet'),
      );
      final tsNode = Stores.node.ensureTailscaleNode(
        'ts-m',
        accountName: 'WorkNet',
      );
      Stores.credential.put(
        const rc.MonitorCredential(
          id: 'c-mon-sh',
          name: 'SharedMonCred',
          pwd: 'mon-secret',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'n-mon-sh',
          name: 'SharedMon',
          url: Uri.parse('https://mon.example.com:3770'),
          credentialId: 'c-mon-sh',
        ),
      );
      Stores.server.saveWithOwned(
        const Spi(
          id: 'srv-multi',
          name: 'MultiBox',
          dialMode: DialMode.race,
          routes: [
            ServerRoute(nodeId: 'n-ssh-1'),
            ServerRoute(nodeId: 'n-mon-sh'),
          ],
        ),
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(
              id: 'c-ssh-1',
              ownerServerId: 'srv-multi',
              user: 'root',
              pwd: 'pw',
            ),
          ],
          nodes: [
            SshNode(
              id: 'n-ssh-1',
              ownerServerId: 'srv-multi',
              host: '10.0.0.10',
              port: 22,
              credentialId: 'c-ssh-1',
              via: tsNode.id,
            ),
          ],
        ),
      );
      final spi = Stores.server.fetchOne('srv-multi')!;

      await pumpApp(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              key: const ValueKey('open-multi'),
              onPressed: () =>
                  ServerEditPage.route.go(context, args: ServerEditArgs(spi)),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open-multi')));
      await tester.pumpAndSettle();

      await tester.tap(find.text(app_locale.l10n.routeEditorSimple));
      await tester.pumpAndSettle();

      expect(find.text(app_locale.l10n.routeSwitchSimpleTitle), findsOneWidget);
      // Last match is inside the sheet (behind it: topology canvas and route list).
      final sharedMonInSheet = find.text('SharedMon').last;
      final sharedMonSemantics = find.ancestor(
        of: sharedMonInSheet,
        matching: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.inMutuallyExclusiveGroup == true,
        ),
      );
      expect(tester.widget<Semantics>(sharedMonSemantics).properties.checked, isFalse);
      await tester.tap(sharedMonInSheet);
      await tester.pumpAndSettle();
      expect(tester.widget<Semantics>(sharedMonSemantics).properties.checked, isTrue);
      await tester.pumpAndSettle();
      await tester.tap(find.text(app_locale.l10n.routeSwitchSimpleConfirm));
      await tester.pumpAndSettle();

      expect(find.text(app_locale.l10n.routeAddRoute), findsNothing);
      expect(find.text(app_locale.l10n.routeSwitchSimpleUndo), findsOneWidget);

      // Undo restores both original routes and dialMode before picking again.
      await tester.tap(find.text(app_locale.l10n.routeSwitchSimpleUndo));
      await tester.pumpAndSettle();
      expect(find.text(app_locale.l10n.routeAddRoute), findsOneWidget);
      expect(find.text(app_locale.l10n.routeDialModeRace), findsOneWidget);

      await tester.tap(find.text(app_locale.l10n.routeEditorSimple));
      await tester.pumpAndSettle();
      await tester.tap(find.text('SharedMon').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text(app_locale.l10n.routeSwitchSimpleConfirm));
      await tester.pumpAndSettle();

      final monPwdInput = tester.widget<Input>(
        find.byWidgetPredicate(
          (w) => w is Input && w.label == 'Monitor ${libL10n.pwd}',
        ),
      );
      final prevBioAuth = Stores.setting.useBioAuth.fetch();
      var authCalls = 0;
      LocalAuth.isAvailForTest = () async => true;
      LocalAuth.goWithResultForTest = ({bool onlyBio = false}) async {
        authCalls++;
        return AuthResult.cancel;
      };
      addTearDown(() {
        Stores.setting.useBioAuth.put(prevBioAuth);
        LocalAuth.isAvailForTest = null;
        LocalAuth.goWithResultForTest = null;
      });
      Stores.setting.useBioAuth.put(true);
      // Cloned shared password must still be guarded by AppAuth.confirm().
      expect(await monPwdInput.onReveal!(), isFalse);
      expect(authCalls, 1);

      // Protection must survive a Simple -> Advanced -> Simple round trip.
      await tester.tap(find.text(app_locale.l10n.routeEditorAdvanced));
      await tester.pumpAndSettle();
      await tester.tap(find.text(app_locale.l10n.routeEditorSimple));
      await tester.pumpAndSettle();
      final monPwdInputAfterRoundTrip = tester.widget<Input>(
        find.byWidgetPredicate(
          (w) => w is Input && w.label == 'Monitor ${libL10n.pwd}',
        ),
      );
      expect(await monPwdInputAfterRoundTrip.onReveal!(), isFalse);
      expect(authCalls, 2);

      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();
      // Drain WatchSync revoke retry timers (max 2 retries at 3s each) triggered
      // by replacing the enabled shared Monitor node ID.
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 4));
      }

      final saved = Stores.server.fetchOne('srv-multi')!;
      expect(saved.dialMode, isNull);
      expect(saved.routes, hasLength(1));
      final keptNodeId = saved.routes.single.nodeId;
      expect(keptNodeId, isNot('n-mon-sh'));
      final keptNode = Stores.node.fetchOneRaw(keptNodeId)! as MonitorNode;
      expect(keptNode.ownerServerId, 'srv-multi');
      expect(keptNode.credentialId, isNot('c-mon-sh'));
      final keptCred =
          Stores.credential.fetchOneRaw(keptNode.credentialId)!
              as rc.MonitorCredential;
      expect(keptCred.ownerServerId, 'srv-multi');
      expect(keptCred.pwd, 'mon-secret');

      // Original shared objects remain untouched.
      expect(Stores.node.fetchOneRaw('n-mon-sh')?.isShared, isTrue);
      expect(Stores.credential.fetchOneRaw('c-mon-sh')?.isShared, isTrue);
    },
  );

  testWidgets(
    'removing Monitor in Advanced and switching back to Simple clears stale Monitor fields',
    (tester) async {
      Stores.server.saveWithOwned(
        const Spi(
          id: 'srv-clear-mon',
          name: 'ClearMon',
          routes: [
            ServerRoute(nodeId: 'n-ssh'),
            ServerRoute(nodeId: 'n-mon'),
          ],
        ),
        commit: OwnedRouteCommit(
          credentials: const [
            rc.SshCredential(
              id: 'c-ssh',
              ownerServerId: 'srv-clear-mon',
              user: 'root',
              pwd: 'pw',
            ),
            rc.MonitorCredential(
              id: 'c-mon',
              ownerServerId: 'srv-clear-mon',
              pwd: 'old-mon-password',
            ),
          ],
          nodes: [
            const SshNode(
              id: 'n-ssh',
              ownerServerId: 'srv-clear-mon',
              host: '10.0.0.12',
              port: 22,
              credentialId: 'c-ssh',
            ),
            MonitorNode(
              id: 'n-mon',
              ownerServerId: 'srv-clear-mon',
              url: Uri.parse('https://old-mon.example.com:3770'),
              credentialId: 'c-mon',
              certSha256: 'deadbeef',
            ),
          ],
        ),
      );
      final spi = Stores.server.fetchOne('srv-clear-mon')!;
      await pumpApp(
        tester,
        Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              key: const ValueKey('open-clear-mon'),
              onPressed: () =>
                  ServerEditPage.route.go(context, args: ServerEditArgs(spi)),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('open-clear-mon')));
      await tester.pumpAndSettle();

      // Switch to Advanced, delete the Monitor route, and switch back to Simple.
      await tester.tap(find.text(app_locale.l10n.routeEditorAdvanced));
      await tester.pumpAndSettle();
      final monRow = find.ancestor(
        of: find.textContaining('old-mon.example.com'),
        matching: find.byType(ListTile),
      );
      final monMenu = find.descendant(
        of: monRow.first,
        matching: find.byType(ContextMenuButton),
      );
      await tester.ensureVisible(monMenu);
      await tester.pumpAndSettle();
      await tester.tap(monMenu);
      await tester.pumpAndSettle();
      await tester.tap(find.text(libL10n.delete));
      await tester.pumpAndSettle();
      final simpleBtn = find.text(app_locale.l10n.routeEditorSimple);
      await tester.ensureVisible(simpleBtn);
      await tester.pumpAndSettle();
      await tester.tap(simpleBtn);
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 4));
      }

      final saved = Stores.server.fetchOne('srv-clear-mon')!;
      expect(saved.routes, const [ServerRoute(nodeId: 'n-ssh')]);
      expect(Stores.node.fetchOneRaw('n-mon'), isNull);
    },
  );
}
