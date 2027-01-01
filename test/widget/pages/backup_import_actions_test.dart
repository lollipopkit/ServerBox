import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/sync/server_import_service.dart';
import 'package:server_box/data/model/app/bak/backup_reader.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/route/route_ids.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/model/server/ssh_credential.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/data/provider/store_reload.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/backup/import_actions.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/test_db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String? clipboardText;

  setUp(() async {
    clipboardText = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          switch (call.method) {
            case 'Clipboard.setData':
              clipboardText =
                  (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
              return null;
            case 'Clipboard.getData':
              return clipboardText == null ? null : {'text': clipboardText};
            default:
              return null;
          }
        });
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    await openTestDb();
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    await closeTestDb();
  });

  Future<(BuildContext, WidgetRef)> pumpHost(WidgetTester tester) async {
    final container = ProviderContainer(
      overrides: [
        // Avoid live TCP dials to imported fixture hosts when StoreReload
        // refreshes servers inside a fake-async widget test.
        serverLifecycleProvider.overrideWithValue(ServerLifecycle()),
      ],
    );
    AppContainer.reset();
    final unbind = AppContainer.bind(container);
    installStoreReload();
    addTearDown(() {
      unbind();
      installStoreReload();
      container.dispose();
    });
    late BuildContext ctx;
    late WidgetRef ref;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Consumer(
            builder: (context, widgetRef, _) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              ctx = context;
              ref = widgetRef;
              return const Scaffold(body: SizedBox.expand());
            },
          ),
        ),
      ),
    );
    await tester.pump();
    return (ctx, ref);
  }

  Future<void> pumpSheet(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> drainComputeSheets(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await pumpSheet(tester);
    }
  }

  testWidgets('importSnippet imports valid snippets from clipboard after confirmation', (
    tester,
  ) async {
    final (ctx, ref) = await pumpHost(tester);
    clipboardText = jsonEncode([
      const Snippet(id: 's1', name: 'uptime', script: 'uptime -p').toJson(),
      const Snippet(id: 's2', name: 'disk', script: 'df -h').toJson(),
    ]);

    final future = BackupImportActions.importSnippet(ctx, ref);
    await pumpSheet(tester);

    expect(find.text('${libL10n.snippet} - ${libL10n.import}'), findsOneWidget);
    await tester.tap(find.text(libL10n.clipboard));
    await drainComputeSheets(tester);

    expect(find.text(libL10n.attention), findsOneWidget);
    expect(find.textContaining('uptime, disk'), findsOneWidget);

    await tester.tap(find.text(libL10n.ok));
    await pumpSheet(tester);
    await future;

    final saved = ref.read(snippetProvider).snippets;
    expect(saved.map((e) => e.name), containsAll(['uptime', 'disk']));
  });

  testWidgets('importSnippet adds every snippet and replaces none', (
    tester,
  ) async {
    const mine = Snippet(id: 'example', name: 'uptime', script: 'uptime -p');
    const same = Snippet(
      id: 'same',
      name: 'disk',
      script: 'df -h',
      tags: ['web', 'admin'],
    );
    Stores.snippet.put(mine);
    Stores.snippet.put(same);
    final (ctx, ref) = await pumpHost(tester);
    clipboardText = jsonEncode([
      const Snippet(id: 'a', name: 'uptime', script: 'uptime').toJson(),
      // As the example was offered before: all of them with its id.
      const Snippet(id: 'example', name: 'one', script: 'echo 1').toJson(),
      const Snippet(id: 'example', name: 'two', script: 'echo 2').toJson(),
      same.copyWith(autoRunOn: ['gone']).toJson(),
      const Snippet(id: 'b', name: 'uptime', script: 'uptime -p', tags: []).toJson(),
    ]);

    final future = BackupImportActions.importSnippet(ctx, ref);
    await pumpSheet(tester);
    await tester.tap(find.text(libL10n.clipboard));
    await drainComputeSheets(tester);
    await tester.tap(find.text(libL10n.ok));
    await pumpSheet(tester);
    await future;

    final saved = ref.read(snippetProvider).snippets;
    expect(
      {for (final s in saved) s.name: s.script},
      {
        'uptime': 'uptime -p',
        'uptime (1)': 'uptime',
        'disk': 'df -h',
        'one': 'echo 1',
        'two': 'echo 2',
      },
    );
    expect(saved.map((s) => s.id).toSet(), hasLength(5));
    expect(Stores.snippet.fetch(), hasLength(5));
  });

  testWidgets('importSnippet shows error sheet when snippet JSON item is malformed', (
    tester,
  ) async {
    final (ctx, ref) = await pumpHost(tester);
    clipboardText = jsonEncode([
      {'invalid': 123},
    ]);

    final future = BackupImportActions.importSnippet(ctx, ref);
    await pumpSheet(tester);

    await tester.tap(find.text(libL10n.clipboard));
    await drainComputeSheets(tester);

    expect(find.text(libL10n.error), findsOneWidget);
    ctx.popSheet();
    await pumpSheet(tester);
    await future;

    expect(ref.read(snippetProvider).snippets, isEmpty);
  });

  testWidgets('bulkImportServers imports servers with PVE config and resolves duplicate ids', (
    tester,
  ) async {
    final (ctx, ref) = await pumpHost(tester);
    // Warm routeNodesProvider before import to verify bulkImportServers reloads it.
    expect(ref.read(routeNodesProvider), isEmpty);
    const base = LegacySpiData(
      base: Spi(id: 'dup-id', name: 'srv-a'),
      ssh: LegacySshCredential(ip: '10.0.0.1'),
    );
    const dup = LegacySpiData(
      base: Spi(id: 'dup-id', name: 'srv-b'),
      ssh: LegacySshCredential(ip: '10.0.0.2'),
    );
    clipboardText = jsonEncode([
      {...base.toJson(), 'pve': PveConfig.example.toJson()},
      dup.toJson(),
    ]);

    final future = BackupImportActions.bulkImportServers(ctx);
    await pumpSheet(tester);

    expect(find.text('${libL10n.server} - ${libL10n.import}'), findsOneWidget);
    await tester.tap(find.text(libL10n.clipboard));
    await drainComputeSheets(tester);

    expect(
      find.text(libL10n.askContinue('2 ${libL10n.server}')),
      findsOneWidget,
    );

    await tester.tap(find.text(libL10n.ok));
    await drainComputeSheets(tester);
    await future;

    final stored = Stores.server.fetch();
    expect(stored.length, 2);
    expect(stored.map((e) => e.id).toSet().length, 2);
    expect(stored.map((e) => e.id), contains('dup-id'));
    expect(stored.map((e) => e.name), containsAll(['srv-a', 'srv-b']));
    expect(Stores.pve.fetch('dup-id'), isNotNull);
    expect(ref.read(routeNodesProvider).length, 2);
    expect(ref.read(routeCredentialsProvider).length, 2);
  });

  test(
    'persistImportedServers preserves missing proxy and Tailscale hops as pending refs',
    () {
      const missingProxyId = 'missing-proxy-1';
      const missingTsAccId = 'missing-ts-acc';
      const existingTsAccId = 'existing-ts-acc';
      Stores.tailscaleAccount.put(
        const TailscaleAccount(
          id: existingTsAccId,
          name: 'Work Tailnet',
        ),
      );

      ServerImportService.persistImportedServers([
        (
          data: LegacySpiData(
            base: const Spi(id: 'srv-px', name: 'via-proxy'),
            ssh: const LegacySshCredential(
              ip: '10.0.0.10',
              port: 22,
              user: 'root',
              proxyId: missingProxyId,
            ),
          ),
          pve: null,
        ),
        (
          data: LegacySpiData(
            base: const Spi(id: 'srv-ts-miss', name: 'via-missing-ts'),
            ssh: const LegacySshCredential(
              ip: '100.64.0.10',
              port: 22,
              user: 'root',
              tailscaleAccountId: missingTsAccId,
            ),
          ),
          pve: null,
        ),
        (
          data: LegacySpiData(
            base: const Spi(id: 'srv-ts-ok', name: 'via-existing-ts'),
            ssh: const LegacySshCredential(
              ip: '100.64.0.20',
              port: 22,
              user: 'root',
              tailscaleAccountId: existingTsAccId,
            ),
          ),
          pve: null,
        ),
      ]);

      final proxyServer = Stores.server.fetchOneRaw('srv-px')!;
      final proxySshNodeId = proxyServer.routes.single.nodeId;
      final proxySshNode = Stores.node.fetchOne(proxySshNodeId) as SshNode;
      expect(proxySshNode.via, isNull);
      expect(
        PendingRefs.nodeViaOf(Stores.node.db, proxySshNodeId),
        RouteIds.proxyNode(missingProxyId),
      );

      final missingTsServer = Stores.server.fetchOneRaw('srv-ts-miss')!;
      final missingTsSshNodeId = missingTsServer.routes.single.nodeId;
      final missingTsSshNode =
          Stores.node.fetchOne(missingTsSshNodeId) as SshNode;
      final expectedPendingTsId = RouteIds.tailscaleNode(missingTsAccId);
      expect(missingTsSshNode.via, isNull);
      expect(
        PendingRefs.nodeViaOf(Stores.node.db, missingTsSshNodeId),
        expectedPendingTsId,
      );
      final pendingNodes = PendingRefs.allPendingNodes(Stores.node.db);
      expect(pendingNodes.containsKey(expectedPendingTsId), isTrue);
      expect(pendingNodes[expectedPendingTsId]!.data['accountId'], missingTsAccId);

      final existingTsServer = Stores.server.fetchOneRaw('srv-ts-ok')!;
      final existingTsSshNode =
          Stores.node.fetchOne(existingTsServer.routes.single.nodeId) as SshNode;
      expect(existingTsSshNode.via, isNotNull);
      final tsNode = Stores.node.fetchOne(existingTsSshNode.via!);
      expect(tsNode, isA<TailscaleNode>());
      expect((tsNode! as TailscaleNode).accountId, existingTsAccId);
    },
  );

  test(
    'persistImportedServers remaps derived owned IDs that collide with shared, held, or pending sync rows',
    () {
      // 1. Shared credential & shared node collision (e.g. promoted from a prior lift).
      const serverId = 'srv-promoted';
      final sharedCredId = RouteIds.sshCredential(serverId);
      final sharedNodeId = RouteIds.sshNode(serverId);
      Stores.credential.put(
        route.SshCredential(
          id: sharedCredId,
          name: 'Shared Root',
          user: 'shared-admin',
          pwd: 'shared-password',
        ),
      );
      Stores.node.put(
        SshNode(
          id: sharedNodeId,
          name: 'Shared Bastion',
          host: '10.99.0.1',
          port: 2222,
          credentialId: sharedCredId,
        ),
      );

      // 2. Owned `held = 1` node & credential collision with a pending proxy via ref.
      const heldServerId = 'srv-held-node';
      const missingProxyId = 'missing-px-held';
      final heldNodeId = RouteIds.sshNode(
        heldServerId,
        via: RouteIds.proxyNode(missingProxyId),
      );
      final heldCredId = RouteIds.sshCredential(heldServerId);
      Stores.server.saveWithOwned(
        Spi(
          id: heldServerId,
          name: 'srv-held-node',
          routes: [ServerRoute(nodeId: heldNodeId)],
        ),
        commit: OwnedRouteCommit(
          credentials: [
            route.SshCredential(
              id: heldCredId,
              ownerServerId: heldServerId,
              user: 'held-user',
              pwd: 'held-password',
            ),
          ],
          nodes: [
            SshNode(
              id: heldNodeId,
              ownerServerId: heldServerId,
              host: '10.88.0.1',
              port: 2200,
              credentialId: heldCredId,
            ),
          ],
        ),
      );
      HeldRows.markHeld(Stores.node.db, 'node', heldNodeId);
      HeldRows.markHeld(Stores.credential.db, 'credential', heldCredId);

      // 3. `held = 1` server row collision + downstream jump in the same batch.
      const heldBastionId = 'srv-held-bastion';
      final heldBastionCredId = RouteIds.sshCredential(heldBastionId);
      final heldBastionNodeId = RouteIds.sshNode(heldBastionId);
      Stores.server.saveWithOwned(
        Spi(
          id: heldBastionId,
          name: 'old-bastion',
          routes: [ServerRoute(nodeId: heldBastionNodeId)],
        ),
        commit: OwnedRouteCommit(
          credentials: [
            route.SshCredential(
              id: heldBastionCredId,
              ownerServerId: heldBastionId,
              user: 'old-bastion-user',
            ),
          ],
          nodes: [
            SshNode(
              id: heldBastionNodeId,
              ownerServerId: heldBastionId,
              host: '10.77.0.1',
              port: 22,
              credentialId: heldBastionCredId,
            ),
          ],
        ),
      );
      HeldRows.markHeld(Stores.server.db, 'server', heldBastionId);

      // 4. Buffered `pending_record:` collision in `sync_state` + owned CommandNode `via` collision.
      const pendingServerId = 'srv-pending-rec';
      final pendingCredId = RouteIds.sshCredential(pendingServerId);
      final pendingCmdId = RouteIds.commandNode(pendingServerId);
      PendingRefs.setPendingCredential(
        Stores.credential.db,
        pendingCredId,
        {'id': pendingCredId, 'kind': 'ssh', 'name': 'Pending Shared', 'user': 'sync'},
      );
      PendingRefs.setPendingNode(
        Stores.node.db,
        pendingCmdId,
        {'id': pendingCmdId, 'kind': 'command', 'name': 'Pending Cmd', 'command': 'nc %h %p'},
      );

      // 5. Existing live owned server re-imported in place should keep its IDs.
      const liveServerId = 'srv-live-keep';
      final liveCredId = RouteIds.sshCredential(liveServerId);
      final liveNodeId = RouteIds.sshNode(liveServerId);
      Stores.server.saveWithOwned(
        Spi(
          id: liveServerId,
          name: 'live-srv',
          routes: [ServerRoute(nodeId: liveNodeId)],
        ),
        commit: OwnedRouteCommit(
          credentials: [
            route.SshCredential(
              id: liveCredId,
              ownerServerId: liveServerId,
              user: 'old-user',
            ),
          ],
          nodes: [
            SshNode(
              id: liveNodeId,
              ownerServerId: liveServerId,
              host: '10.1.0.1',
              port: 22,
              credentialId: liveCredId,
            ),
          ],
        ),
      );

      Stores.server.dropCache();
      Stores.node.dropCache();
      Stores.credential.dropCache();

      ServerImportService.persistImportedServers([
        (
          data: LegacySpiData(
            base: const Spi(id: serverId, name: 'imported-srv'),
            ssh: const LegacySshCredential(
              ip: '10.0.0.5',
              port: 22,
              user: 'import-user',
              pwd: 'import-password',
            ),
          ),
          pve: null,
        ),
        (
          data: LegacySpiData(
            base: const Spi(id: heldServerId, name: 'imported-via-missing-px'),
            ssh: const LegacySshCredential(
              ip: '10.0.0.6',
              port: 22,
              user: 'px-user',
              pwd: 'px-password',
              proxyId: missingProxyId,
            ),
          ),
          pve: null,
        ),
        (
          data: LegacySpiData(
            base: const Spi(id: heldBastionId, name: 'new-bastion'),
            ssh: const LegacySshCredential(
              ip: '10.0.0.7',
              port: 22,
              user: 'bastion-user',
            ),
          ),
          pve: null,
        ),
        (
          data: LegacySpiData(
            base: const Spi(id: 'srv-behind-bastion', name: 'behind-bastion'),
            ssh: const LegacySshCredential(
              ip: '10.0.0.8',
              port: 22,
              user: 'target-user',
              jumpIds: [heldBastionId],
            ),
          ),
          pve: null,
        ),
        (
          data: LegacySpiData(
            base: const Spi(id: pendingServerId, name: 'via-cmd'),
            ssh: const LegacySshCredential(
              ip: '10.0.0.9',
              port: 22,
              user: 'cmd-user',
              proxyCommand: 'ssh -W %h:%p gw',
            ),
          ),
          pve: null,
        ),
        (
          data: LegacySpiData(
            base: const Spi(id: liveServerId, name: 'live-srv'),
            ssh: const LegacySshCredential(
              ip: '10.1.0.2',
              port: 22,
              user: 'updated-user',
            ),
          ),
          pve: null,
        ),
      ], allowProxyCommand: true);

      // 1. Shared rows remain intact and shared.
      final sharedCred =
          Stores.credential.fetchOne(sharedCredId) as route.SshCredential;
      expect(sharedCred.isShared, isTrue);
      expect(sharedCred.name, 'Shared Root');
      expect(sharedCred.user, 'shared-admin');
      expect(sharedCred.pwd, 'shared-password');

      final sharedNode = Stores.node.fetchOne(sharedNodeId) as SshNode;
      expect(sharedNode.isShared, isTrue);
      expect(sharedNode.name, 'Shared Bastion');
      expect(sharedNode.host, '10.99.0.1');
      expect(sharedNode.port, 2222);

      final imported = Stores.server.fetchOneRaw(serverId)!;
      final importedNodeId = imported.routes.single.nodeId;
      expect(importedNodeId, isNot(sharedNodeId));
      final importedNode = Stores.node.fetchOne(importedNodeId) as SshNode;
      expect(importedNode.ownerServerId, serverId);
      expect(importedNode.host, '10.0.0.5');
      expect(importedNode.credentialId, isNot(sharedCredId));
      final importedCred =
          Stores.credential.fetchOne(importedNode.credentialId)
              as route.SshCredential;
      expect(importedCred.ownerServerId, serverId);
      expect(importedCred.user, 'import-user');
      expect(importedCred.pwd, 'import-password');

      // 2. Owned held rows remain held & untouched; pending via ref moved to remapped node.
      final heldNodeRow = Stores.node.db
          .select('SELECT host, held FROM node WHERE id = ?;', [heldNodeId])
          .single;
      expect(heldNodeRow['host'], '10.88.0.1');
      expect(heldNodeRow['held'], 1);
      final heldCredRow = Stores.credential.db
          .select('SELECT user, pwd, held FROM credential WHERE id = ?;', [
            heldCredId,
          ])
          .single;
      expect(heldCredRow['user'], 'held-user');
      expect(heldCredRow['pwd'], 'held-password');
      expect(heldCredRow['held'], 1);

      final heldImported = Stores.server.fetchOneRaw(heldServerId)!;
      final remappedNodeId = heldImported.routes.single.nodeId;
      expect(remappedNodeId, isNot(heldNodeId));
      final remappedNode = Stores.node.fetchOne(remappedNodeId) as SshNode;
      expect(remappedNode.credentialId, isNot(heldCredId));
      expect(
        PendingRefs.nodeViaOf(Stores.node.db, remappedNodeId),
        RouteIds.proxyNode(missingProxyId),
      );
      expect(PendingRefs.nodeViaOf(Stores.node.db, heldNodeId), isNull);

      // 3. Held server was not revived; new bastion got a fresh ID and downstream jump resolved to it.
      final heldSrvRow = Stores.server.db
          .select('SELECT name, held FROM server WHERE id = ?;', [heldBastionId])
          .single;
      expect(heldSrvRow['name'], 'old-bastion');
      expect(heldSrvRow['held'], 1);
      final newBastion = Stores.server
          .fetch()
          .singleWhere((s) => s.name == 'new-bastion');
      expect(newBastion.id, isNot(heldBastionId));
      final behind = Stores.server.fetchOneRaw('srv-behind-bastion')!;
      final behindNode = Stores.node.fetchOne(behind.routes.single.nodeId) as SshNode;
      expect(behindNode.via, newBastion.routes.single.nodeId);

      // 4. Buffered pending sync records avoided; owned CommandNode `via` remapped cleanly.
      final pendingImported = Stores.server.fetchOneRaw(pendingServerId)!;
      final cmdTargetNode =
          Stores.node.fetchOne(pendingImported.routes.single.nodeId) as SshNode;
      expect(cmdTargetNode.credentialId, isNot(pendingCredId));
      expect(cmdTargetNode.via, isNotNull);
      expect(cmdTargetNode.via, isNot(pendingCmdId));
      final remappedCmdNode = Stores.node.fetchOne(cmdTargetNode.via!);
      expect(remappedCmdNode, isA<CommandNode>());
      expect((remappedCmdNode! as CommandNode).command, 'ssh -W %h:%p gw');

      // 5. Existing live owned server kept its derived IDs in place.
      final liveUpdated = Stores.server.fetchOneRaw(liveServerId)!;
      expect(liveUpdated.routes.single.nodeId, liveNodeId);
      final liveNode = Stores.node.fetchOne(liveNodeId) as SshNode;
      expect(liveNode.host, '10.1.0.2');
      expect(liveNode.credentialId, liveCredId);
      final liveCred =
          Stores.credential.fetchOne(liveCredId) as route.SshCredential;
      expect(liveCred.user, 'updated-user');
    },
  );

  group('v53 route-native bulk import', () {
    test('serverImportModelDef is distinct from BackupReader.isBackup and parses cleanly', () {
      final modelDef = ServerImportService.serverImportModelDef;
      final objectJson = jsonEncode(modelDef);
      final arrayJson = jsonEncode([modelDef]);

      expect(BackupReader.isBackup(objectJson), isFalse);
      expect(BackupReader.isBackup(arrayJson), isFalse);

      final parsedObj = ServerImportService.parseServerImportJson(objectJson);
      expect(parsedObj, isA<ParsedRouteNativeImport>());
      final objBundle = (parsedObj as ParsedRouteNativeImport).bundles.single;
      expect(objBundle.servers, hasLength(1));
      expect(objBundle.servers.single.pve, PveConfig.example);
      expect(objBundle.nodes, hasLength(1));
      expect(objBundle.credentials, hasLength(1));

      final parsedArr = ServerImportService.parseServerImportJson(arrayJson);
      expect(parsedArr, isA<ParsedRouteNativeImport>());
      expect(
        (parsedArr as ParsedRouteNativeImport).bundles.single.servers,
        hasLength(1),
      );
    });

    test(
      'multi-bundle v53 array keeps per-bundle ID namespaces isolated without cross-wiring',
      () {
        final first = Map<String, dynamic>.from(
          jsonDecode(jsonEncode(ServerImportService.serverImportModelDef))
              as Map,
        );
        final second = Map<String, dynamic>.from(
          jsonDecode(jsonEncode(ServerImportService.serverImportModelDef))
              as Map,
        );
        ((first['servers'] as List).single as Map)['name'] = 'Srv-A';
        ((first['nodes'] as List).single as Map)['host'] = '10.0.0.1';
        ((first['credentials'] as List).single as Map)['user'] = 'alice';
        ((second['servers'] as List).single as Map)['name'] = 'Srv-B';
        ((second['nodes'] as List).single as Map)['host'] = '10.0.0.2';
        ((second['credentials'] as List).single as Map)['user'] = 'bob';

        final parsed =
            ServerImportService.parseServerImportJson(
                  jsonEncode([first, second]),
                )
                as ParsedRouteNativeImport;
        expect(parsed.bundles, hasLength(2));
        expect(parsed.serverCount, 2);

        ServerImportService.persistImportedRouteBundles(parsed.bundles);

        final servers = Stores.server.fetch();
        expect(servers, hasLength(2));
        final srvA = servers.singleWhere((s) => s.name == 'Srv-A');
        final srvB = servers.singleWhere((s) => s.name == 'Srv-B');
        expect(srvA.id, isNot(srvB.id));

        final nodeA =
            Stores.node.fetchOne(srvA.routes.single.nodeId)! as SshNode;
        final nodeB =
            Stores.node.fetchOne(srvB.routes.single.nodeId)! as SshNode;
        expect(nodeA.id, isNot(nodeB.id));
        expect(nodeA.host, '10.0.0.1');
        expect(nodeB.host, '10.0.0.2');
        expect(nodeA.ownerServerId, srvA.id);
        expect(nodeB.ownerServerId, srvB.id);

        final credA =
            Stores.credential.fetchOne(nodeA.credentialId)!
                as route.SshCredential;
        final credB =
            Stores.credential.fetchOne(nodeB.credentialId)!
                as route.SshCredential;
        expect(credA.id, isNot(credB.id));
        expect(credA.user, 'alice');
        expect(credB.user, 'bob');
        expect(credA.ownerServerId, srvA.id);
        expect(credB.ownerServerId, srvB.id);
      },
    );

    test(
      'persistImportedRouteBundles rejects duplicate intra-bundle IDs and foreign ownerServerId',
      () {
        const existingSrv = Spi(id: 'existing-srv', name: 'Existing');
        Stores.server.write(existingSrv);

        // Foreign ownerServerId matching an existing unrelated server must fail closed.
        expect(
          () => ServerImportService.persistImportedRouteBundle(
            const RouteNativeImportBundle(
              servers: [
                (
                  spi: Spi(id: 'new-srv', name: 'New'),
                  pve: null,
                ),
              ],
              credentials: [
                route.SshCredential(
                  id: 'evil-cred',
                  ownerServerId: 'existing-srv',
                  user: 'mallory',
                ),
              ],
            ),
          ),
          throwsA(isA<FormatException>()),
        );
        expect(Stores.credential.fetch(), isEmpty);
        expect(Stores.server.fetchOne('new-srv'), isNull);

        // Duplicate server ID inside a single bundle must also fail closed.
        expect(
          () => ServerImportService.persistImportedRouteBundle(
            const RouteNativeImportBundle(
              servers: [
                (spi: Spi(id: 'dup', name: 'One'), pve: null),
                (spi: Spi(id: 'dup', name: 'Two'), pve: null),
              ],
            ),
          ),
          throwsA(isA<FormatException>()),
        );
        expect(Stores.server.fetch(), hasLength(1));
      },
    );

    testWidgets(
      'bulkImportServers imports v53 route-native object with PVE, shared proxy, and reloads providers',
      (tester) async {
        final (ctx, ref) = await pumpHost(tester);
        expect(ref.read(routeNodesProvider), isEmpty);

        clipboardText = jsonEncode({
          'servers': [
            {
              ...const Spi(
                id: 'v53-srv',
                name: 'v53-web',
                routes: [ServerRoute(nodeId: 'v53-ssh')],
              ).toJson(),
              'pve': PveConfig.example.toJson(),
            },
          ],
          'nodes': [
            const ProxyNode(
              id: 'v53-px',
              name: 'Import Proxy',
              type: ProxyType.socks5,
              host: '127.0.0.1',
              port: 1080,
            ).toJson(),
            const SshNode(
              id: 'v53-ssh',
              ownerServerId: 'v53-srv',
              host: '10.10.0.5',
              port: 2222,
              credentialId: 'v53-cred',
              via: 'v53-px',
            ).toJson(),
          ],
          'credentials': [
            const route.SshCredential(
              id: 'v53-cred',
              ownerServerId: 'v53-srv',
              user: 'deploy',
              pwd: 'secret',
            ).toJson(),
          ],
        });

        final future = BackupImportActions.bulkImportServers(ctx);
        await pumpSheet(tester);
        await tester.tap(find.text(libL10n.clipboard));
        await drainComputeSheets(tester);

        expect(
          find.text(libL10n.askContinue('1 ${libL10n.server}')),
          findsOneWidget,
        );
        await tester.tap(find.text(libL10n.ok));
        await drainComputeSheets(tester);
        await future;

        final srv = Stores.server.fetchOneRaw('v53-srv')!;
        expect(srv.name, 'v53-web');
        expect(Stores.pve.fetch('v53-srv'), PveConfig.example);
        final sshNode = Stores.node.fetchOne('v53-ssh')! as SshNode;
        expect(sshNode.host, '10.10.0.5');
        expect(sshNode.port, 2222);
        expect(sshNode.via, 'v53-px');
        final pxNode = Stores.node.fetchOne('v53-px')! as ProxyNode;
        expect(pxNode.isShared, isTrue);
        expect(pxNode.name, 'Import Proxy');
        expect(ref.read(routeNodesProvider), hasLength(2));
        expect(ref.read(routeCredentialsProvider), hasLength(1));
      },
    );

    testWidgets(
      'bulkImportServers routes v53 CommandNode through review sheet and strips by default',
      (tester) async {
        final (ctx, _) = await pumpHost(tester);
        final payloadWithCmd = jsonEncode({
          'servers': [
            const Spi(
              id: 'srv-cmd',
              name: 'cmd-server',
              routes: [ServerRoute(nodeId: 'n-ssh-cmd')],
            ).toJson(),
          ],
          'nodes': [
            const CommandNode(
              id: 'n-cmd',
              ownerServerId: 'srv-cmd',
              command: 'ssh -W %h:%p bastion',
            ).toJson(),
            const SshNode(
              id: 'n-ssh-cmd',
              ownerServerId: 'srv-cmd',
              host: '10.0.0.10',
              port: 22,
              credentialId: 'c-cmd',
              via: 'n-cmd',
            ).toJson(),
          ],
          'credentials': [
            const route.SshCredential(
              id: 'c-cmd',
              ownerServerId: 'srv-cmd',
              user: 'ops',
            ).toJson(),
          ],
        });

        // 1. Default (checkbox unchecked): strips CommandNode and clears `via`.
        clipboardText = payloadWithCmd;
        final futureStrip = BackupImportActions.bulkImportServers(ctx);
        await pumpSheet(tester);
        await tester.tap(find.text(libL10n.clipboard));
        await drainComputeSheets(tester);

        expect(find.text(app_locale.l10n.proxyCommandImportTitle), findsOneWidget);
        expect(find.textContaining('ssh -W %h:%p bastion'), findsOneWidget);
        await tester.tap(find.text(libL10n.ok));
        await drainComputeSheets(tester);
        await futureStrip;

        final strippedSrv = Stores.server.fetchOneRaw('srv-cmd')!;
        final strippedSsh =
            Stores.node.fetchOne(strippedSrv.routes.single.nodeId)! as SshNode;
        expect(strippedSsh.via, isNull);
        expect(Stores.node.fetch().whereType<CommandNode>(), isEmpty);

        // 2. Explicit opt-in: keeps CommandNode (with remapped IDs since srv-cmd exists).
        clipboardText = payloadWithCmd;
        final futureKeep = BackupImportActions.bulkImportServers(ctx);
        await pumpSheet(tester);
        await tester.tap(find.text(libL10n.clipboard));
        await drainComputeSheets(tester);

        await tester.tap(find.text(app_locale.l10n.proxyCommandImportInclude));
        await tester.pump();
        await tester.tap(find.text(libL10n.ok));
        await drainComputeSheets(tester);
        await futureKeep;

        final cmdNodes = Stores.node.fetch().whereType<CommandNode>().toList();
        expect(cmdNodes, hasLength(1));
        expect(cmdNodes.single.command, 'ssh -W %h:%p bastion');
        final optedInSrv = Stores.server
            .fetch()
            .singleWhere((s) => s.id != 'srv-cmd');
        final optedInSsh =
            Stores.node.fetchOne(optedInSrv.routes.single.nodeId)! as SshNode;
        expect(optedInSsh.via, cmdNodes.single.id);
        expect(cmdNodes.single.ownerServerId, optedInSrv.id);
      },
    );

    test(
      'persistImportedRouteBundle remaps colliding server, node, credential IDs and shared names without overwriting existing rows',
      () {
        // Seed existing live server, shared proxy, shared cred, held server, and pending record.
        Stores.credential.put(
          const route.SshCredential(
            id: 'shared-cred-1',
            name: 'Team Key',
            user: 'existing-team',
          ),
        );
        Stores.node.put(
          const ProxyNode(
            id: 'shared-px-1',
            name: 'Office Proxy',
            type: ProxyType.socks5,
            host: '192.0.2.1',
            port: 1080,
          ),
        );
        Stores.server.saveWithOwned(
          const Spi(
            id: 'srv-existing',
            name: 'existing',
            routes: [ServerRoute(nodeId: 'n-existing')],
          ),
          commit: OwnedRouteCommit(
            credentials: const [
              route.SshCredential(
                id: 'c-existing',
                ownerServerId: 'srv-existing',
                user: 'old-user',
              ),
            ],
            nodes: const [
              SshNode(
                id: 'n-existing',
                ownerServerId: 'srv-existing',
                host: '10.0.0.1',
                port: 22,
                credentialId: 'c-existing',
              ),
            ],
          ),
        );
        Stores.pve.put('srv-existing', const PveConfig(addr: 'https://old-pve:8006'));
        PendingRefs.setPendingNode(
          Stores.node.db,
          'pending-node-id',
          {'id': 'pending-node-id', 'kind': 'proxy', 'name': 'Pend'},
        );

        const importedPve = PveConfig(addr: 'https://new-pve:8006');
        ServerImportService.persistImportedRouteBundle(
          const RouteNativeImportBundle(
            servers: [
              (
                spi: Spi(
                  id: 'srv-existing',
                  name: 'imported-copy',
                  routes: [ServerRoute(nodeId: 'pending-node-id')],
                ),
                pve: importedPve,
              ),
            ],
            credentials: [
              route.SshCredential(
                id: 'shared-cred-1',
                name: 'Team Key',
                user: 'imported-team',
              ),
            ],
            nodes: [
              ProxyNode(
                id: 'shared-px-1',
                name: 'Office Proxy',
                type: ProxyType.http,
                host: '198.51.100.2',
                port: 8080,
              ),
              SshNode(
                id: 'pending-node-id',
                ownerServerId: 'srv-existing',
                host: '10.9.9.9',
                port: 22,
                credentialId: 'shared-cred-1',
                via: 'shared-px-1',
              ),
            ],
          ),
        );

        // Existing rows are completely untouched.
        expect(Stores.server.fetchOneRaw('srv-existing')!.name, 'existing');
        expect(Stores.pve.fetch('srv-existing')!.addr, 'https://old-pve:8006');
        expect(
          (Stores.credential.fetchOne('shared-cred-1')! as route.SshCredential)
              .user,
          'existing-team',
        );
        expect(
          (Stores.node.fetchOne('shared-px-1')! as ProxyNode).host,
          '192.0.2.1',
        );

        // Imported server, PVE, shared proxy, shared cred, and owned SSH node
        // all received collision-free IDs & shared names with consistent wiring.
        final importedSrv = Stores.server
            .fetch()
            .singleWhere((s) => s.name == 'imported-copy');
        expect(importedSrv.id, isNot('srv-existing'));
        expect(Stores.pve.fetch(importedSrv.id), importedPve);

        final importedSshId = importedSrv.routes.single.nodeId;
        expect(importedSshId, isNot('pending-node-id'));
        final importedSsh = Stores.node.fetchOne(importedSshId)! as SshNode;
        expect(importedSsh.ownerServerId, importedSrv.id);
        expect(importedSsh.via, isNot('shared-px-1'));
        expect(importedSsh.credentialId, isNot('shared-cred-1'));

        final importedPx = Stores.node.fetchOne(importedSsh.via!)! as ProxyNode;
        expect(importedPx.name, 'Office Proxy (1)');
        expect(importedPx.host, '198.51.100.2');

        final importedCred =
            Stores.credential.fetchOne(importedSsh.credentialId)!
                as route.SshCredential;
        expect(importedCred.name, 'Team Key (1)');
        expect(importedCred.user, 'imported-team');
      },
    );

    test(
      'persistImportedRouteBundle rolls back atomically on FK failure leaving stores unchanged',
      () {
        expect(Stores.server.fetch(), isEmpty);
        expect(Stores.node.fetch(), isEmpty);
        expect(Stores.credential.fetch(), isEmpty);

        expect(
          () => ServerImportService.persistImportedRouteBundle(
            const RouteNativeImportBundle(
              servers: [
                (
                  spi: Spi(
                    id: 'srv-rollback',
                    name: 'rollback-srv',
                    routes: [ServerRoute(nodeId: 'n-bad-fk')],
                  ),
                  pve: PveConfig.example,
                ),
              ],
              nodes: [
                SshNode(
                  id: 'n-bad-fk',
                  ownerServerId: 'srv-rollback',
                  host: '10.0.0.99',
                  port: 22,
                  credentialId: 'missing-cred-id',
                ),
              ],
            ),
          ),
          throwsA(anything),
        );

        expect(Stores.server.fetch(), isEmpty);
        expect(Stores.node.fetch(), isEmpty);
        expect(Stores.credential.fetch(), isEmpty);
        expect(Stores.pve.fetch('srv-rollback'), isNull);
      },
    );

    testWidgets(
      'bulkImportServers keeps legacy JSON array fallback with ProxyCommand stripping',
      (tester) async {
        final (ctx, _) = await pumpHost(tester);
        clipboardText = jsonEncode([
          const LegacySpiData(
            base: Spi(id: 'leg-cmd', name: 'legacy-with-cmd'),
            ssh: LegacySshCredential(
              ip: '10.0.0.42',
              port: 22,
              user: 'root',
              proxyCommand: 'nc %h %p',
            ),
          ).toJson(),
        ]);

        final future = BackupImportActions.bulkImportServers(ctx);
        await pumpSheet(tester);
        await tester.tap(find.text(libL10n.clipboard));
        await drainComputeSheets(tester);

        expect(find.text(app_locale.l10n.proxyCommandImportTitle), findsOneWidget);
        await tester.tap(find.text(libL10n.ok));
        await drainComputeSheets(tester);
        await future;

        final srv = Stores.server.fetchOneRaw('leg-cmd')!;
        final sshNode = Stores.node.fetchOne(srv.routes.single.nodeId)! as SshNode;
        expect(sshNode.host, '10.0.0.42');
        expect(sshNode.via, isNull);
        expect(Stores.node.fetch().whereType<CommandNode>(), isEmpty);
      },
    );
  });
}
