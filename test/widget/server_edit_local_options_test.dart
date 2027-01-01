import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/local/server.dart';
import 'package:server_box/data/model/bmc/bmc_cfg.dart';
import 'package:server_box/data/model/bmc/bmc_credential.dart';
import 'package:server_box/data/model/bmc/bmc_target.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/custom.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/data/model/server/wol_cfg.dart';
import 'package:server_box/data/provider/private_key.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/server/edit/edit.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

void main() {
  setUp(() async {
    await openTestDb();
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(() async {
    LocalServer.hasPveOverride = null;
    LocalServer.supportsBmcOverride = null;
    await getIt.reset();
    await closeTestDb();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<({Spi spi, PveConfig? pve, BmcCfg? bmc})? Function()> pumpEditor(
    WidgetTester tester,
    Spi server, {
    ServerEditSection? section,
  }) async {
    tester.view.physicalSize = const Size(1100, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    ({Spi spi, PveConfig? pve, BmcCfg? bmc})? saved;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          serversProvider.overrideWith(
            () => _CaptureSaveServersNotifier(server, (v) => saved = v),
          ),
          privateKeyProvider.overrideWithValue(const PrivateKeyState()),
        ],
        child: MaterialApp(
          builder: ResponsivePoints.builder,
          locale: const Locale('en'),
          localizationsDelegates: const [
            ...app_locale.appLocalizationsDelegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return ServerEditPage(
                args: ServerEditArgs(server, section: section),
              );
            },
          ),
        ),
      ),
    );
    await settle(tester);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    return () => saved;
  }

  testWidgets(
    'non-PVE non-BMC local server hides SSH advanced, PVE, BMC, and WoL and moves scriptDir to Status collection',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      final server = seedLocalServer(id: 'local-mac', name: 'macbook');
      await pumpEditor(tester, server);

      expect(find.text(app_locale.l10n.sshAdvanced), findsNothing);
      expect(find.text('PVE'), findsNothing);
      expect(find.text('BMC (Redfish)'), findsNothing);
      expect(find.text('Wake on LAN'), findsNothing);
      expect(find.text(app_locale.l10n.appearanceAndPlace), findsOneWidget);
      expect(find.text(app_locale.l10n.statusCollection), findsOneWidget);

      await tester.tap(find.text(app_locale.l10n.statusCollection));
      await settle(tester);

      expect(
        find.text('${libL10n.path} (Shell ${libL10n.install})'),
        findsOneWidget,
      );
      expect(
        find.text('${app_locale.l10n.remotePath} (Shell ${libL10n.install})'),
        findsNothing,
      );
      expect(find.text(libL10n.system), findsNothing);

      // Switching off This device restores all remote optional sections.
      await tester.tap(find.text(app_locale.l10n.thisDevice));
      await settle(tester);

      expect(find.text(app_locale.l10n.sshAdvanced), findsOneWidget);
      expect(find.text('PVE'), findsOneWidget);
      expect(find.text('BMC (Redfish)'), findsOneWidget);
      expect(find.text('Wake on LAN'), findsOneWidget);
    },
  );

  testWidgets(
    'Linux non-PVE local server shows BMC while hiding PVE, WoL, and SSH advanced',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = true;

      final server = seedLocalServer(id: 'local-linux', name: 'workstation');
      await pumpEditor(tester, server);

      expect(find.text(app_locale.l10n.sshAdvanced), findsNothing);
      expect(find.text('PVE'), findsNothing);
      expect(find.text('Wake on LAN'), findsNothing);
      expect(find.text('BMC (Redfish)'), findsOneWidget);

      await tester.tap(find.text('BMC (Redfish)'));
      await settle(tester);
      expect(find.byKey(const ValueKey('clear_local_bmc')), findsNothing);
    },
  );

  testWidgets(
    'Linux PVE local server shows PVE and BMC without clear-legacy tiles while hiding WoL and SSH advanced',
    (tester) async {
      LocalServer.hasPveOverride = true;
      LocalServer.supportsBmcOverride = true;

      final server = seedLocalServer(id: 'local-pve', name: 'pve-node1');
      await pumpEditor(tester, server);

      expect(find.text(app_locale.l10n.sshAdvanced), findsNothing);
      expect(find.text('Wake on LAN'), findsNothing);
      expect(find.text('PVE'), findsOneWidget);
      expect(find.text('BMC (Redfish)'), findsOneWidget);

      await tester.tap(find.text('PVE'));
      await settle(tester);
      expect(find.byKey(const ValueKey('clear_local_pve')), findsNothing);
    },
  );

  testWidgets(
    'existing PVE, BMC, WoL, and custom system type stay visible on non-PVE local server until cleared',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      final base = seedLocalServer(
        id: 'local-legacy',
        name: 'synced-host',
        customSystemType: SystemType.linux,
      );
      final server = base.copyWith(
        custom: const ServerCustom(scriptDir: '/opt/sbm'),
        wolCfg: const WakeOnLanCfg(
          mac: 'AA:BB:CC:11:22:33',
          ip: '192.168.1.255',
        ),
      );
      Stores.server.put(server);
      const pveCfg = PveConfig(
        addr: PveConfig.localAddr,
        auth: PveAuth.token,
        tokenId: 'root@pam!sb',
        tokenSecret: 'secret',
      );
      Stores.pve.put(server.id, pveCfg);
      const cred = BmcCredential(
        id: 'bmc-cred-1',
        name: 'rack',
        user: 'admin',
        pwd: 'pw',
      );
      Stores.bmcCredential.put(cred);
      Stores.bmcTarget.put(
        BmcTarget(
          id: 'bmc-target-1',
          name: 'synced-host',
          addr: 'https://10.0.0.9',
          credId: cred.id,
          serverId: server.id,
        ),
      );

      final saved = await pumpEditor(tester, server);

      expect(find.text(app_locale.l10n.sshAdvanced), findsNothing);
      expect(find.text('PVE'), findsOneWidget);
      expect(find.text('BMC (Redfish)'), findsOneWidget);
      expect(find.text('Wake on LAN'), findsOneWidget);

      // Status collection exposes scriptDir and the non-auto system override.
      await tester.tap(find.text(app_locale.l10n.statusCollection));
      await settle(tester);
      expect(find.text('/opt/sbm'), findsOneWidget);
      expect(find.text(libL10n.system), findsOneWidget);

      // Saving untouched preserves all legacy/synced optional configs.
      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await settle(tester);
      expect(saved()?.pve, pveCfg);
      expect(saved()?.bmc?.addr, 'https://10.0.0.9');
      expect(saved()?.spi.wolCfg?.mac, 'AA:BB:CC:11:22:33');
      expect(saved()?.spi.customSystemType, SystemType.linux);
      expect(saved()?.spi.custom?.scriptDir, '/opt/sbm');
    },
  );

  testWidgets(
    'resetting custom system type back to Auto on local server hides System tile and saves null',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      final server = seedLocalServer(
        id: 'local-sys-reset',
        name: 'host',
        customSystemType: SystemType.linux,
      );
      final saved = await pumpEditor(tester, server);

      await tester.tap(find.text(app_locale.l10n.statusCollection));
      await settle(tester);
      expect(find.text(libL10n.system), findsOneWidget);

      await tester.tap(find.text('linux'));
      await settle(tester);
      await tester.tap(find.text(libL10n.auto));
      await settle(tester);

      expect(find.text(libL10n.system), findsNothing);

      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await settle(tester);
      expect(saved(), isNotNull);
      expect(saved()!.spi.customSystemType, isNull);
    },
  );

  testWidgets(
    'Advanced mode with an enabled LocalNode hides non-local optional sections',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      final loc = localServerFixture(id: 'adv-local', name: 'adv-local');
      final ssh = sshServerFixture(
        id: 'adv-local',
        name: 'adv-local',
        host: '10.0.0.8',
        pwd: 'pw',
        enabled: false,
      );
      final server = (
        spi: Spi(
          id: 'adv-local',
          name: 'adv-local',
          dialMode: DialMode.race,
          routes: [...loc.spi.routes, ...ssh.spi.routes],
        ),
        nodes: [...loc.nodes, ...ssh.nodes],
        credentials: ssh.credentials,
      ).save();

      await pumpEditor(tester, server);

      // DialMode.race keeps the editor in Advanced mode, and the enabled
      // LocalNode still hides non-local optional sections.
      expect(find.text(app_locale.l10n.sshAdvanced), findsNothing);
      expect(find.text('PVE'), findsNothing);
      expect(find.text('BMC (Redfish)'), findsNothing);
      expect(find.text('Wake on LAN'), findsNothing);
    },
  );

  testWidgets(
    'whitespace-only WoL input stays visible when switching to This device so it can be cleared and saved',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      final server = seedSshServer(
        id: 'wol-space',
        name: 'desktop',
        host: '192.168.1.50',
        pwd: 'pw',
      );
      final saved = await pumpEditor(tester, server);

      await tester.tap(find.text('Wake on LAN'));
      await settle(tester);
      final macField = find.widgetWithText(
        TextField,
        'MAC ${libL10n.addr}',
      );
      await tester.enterText(macField, ' ');
      await settle(tester);

      await tester.tap(find.text(app_locale.l10n.thisDevice));
      await settle(tester);

      // Still visible because build() treats untrimmed whitespace as non-empty.
      expect(find.text('Wake on LAN'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('clear_local_wol')));
      await settle(tester);
      expect(find.text('Wake on LAN'), findsNothing);

      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await settle(tester);
      expect(saved(), isNotNull);
      expect(saved()!.spi.wolCfg, isNull);
    },
    skip: !LocalServer.isSupported,
  );

  testWidgets(
    'clearing a retained pinned PVE forgets the pin even when returning to the same remote host and URL',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      const pin =
          '9c1185a5c5e9fc54612808977ee8f548b2258d31ddadef8e3b1e1b06a1a1e2b7';
      final server = seedSshServer(
        id: 'local-pve-pin',
        name: 'host',
        host: '10.0.0.10',
        pwd: 'ssh-pw',
      );
      Stores.pve.put(
        server.id,
        const PveConfig(
          addr: PveConfig.localAddr,
          auth: PveAuth.token,
          tokenId: 'root@pam!sb',
          tokenSecret: 'secret',
          certSha256: pin,
        ),
      );

      final saved = await pumpEditor(tester, server);

      // Switch to local, clear the retained PVE, then switch back to the exact
      // same SSH host so `keepPinFor` sees an unchanged far-end and only
      // `_certForgot` can drop the old pin.
      await tester.tap(find.text(app_locale.l10n.thisDevice));
      await settle(tester);
      await tester.tap(find.text('PVE'));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('clear_local_pve')));
      await settle(tester);
      expect(find.text('PVE'), findsNothing);

      await tester.tap(find.text(app_locale.l10n.thisDevice));
      await settle(tester);
      await tester.tap(find.text('PVE'));
      await settle(tester);
      await tester.enterText(
        find.widgetWithText(TextField, 'URL'),
        PveConfig.localAddr,
      );
      await tester.enterText(
        find.widgetWithText(TextField, app_locale.l10n.pveTokenId),
        'root@pam!sb',
      );
      await tester.enterText(
        find.widgetWithText(TextField, app_locale.l10n.pveTokenSecret),
        'new-secret',
      );

      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await settle(tester);

      expect(saved(), isNotNull);
      expect(saved()!.pve?.addr, PveConfig.localAddr);
      expect(saved()!.pve?.certSha256, isNull);
    },
    skip: !LocalServer.isSupported,
  );

  testWidgets(
    'clearing retained PVE, BMC, and WoL sections hides them and clears saved values',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      final base = seedLocalServer(id: 'local-clear', name: 'synced-host');
      final server = base.copyWith(
        wolCfg: const WakeOnLanCfg(
          mac: 'AA:BB:CC:11:22:33',
          ip: '192.168.1.255',
        ),
      );
      Stores.server.put(server);
      Stores.pve.put(
        server.id,
        const PveConfig(
          addr: PveConfig.localAddr,
          auth: PveAuth.token,
          tokenId: 'root@pam!sb',
          tokenSecret: 'secret',
        ),
      );
      const cred = BmcCredential(
        id: 'bmc-cred-clear',
        name: 'rack',
        user: 'admin',
        pwd: 'pw',
      );
      Stores.bmcCredential.put(cred);
      Stores.bmcTarget.put(
        BmcTarget(
          id: 'bmc-target-clear',
          name: 'synced-host',
          addr: 'https://10.0.0.9',
          credId: cred.id,
          serverId: server.id,
        ),
      );

      final saved = await pumpEditor(tester, server);

      await tester.tap(find.text('PVE'));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('clear_local_pve')));
      await settle(tester);
      expect(find.text('PVE'), findsNothing);

      await tester.tap(find.text('BMC (Redfish)'));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('clear_local_bmc')));
      await settle(tester);
      expect(find.text('BMC (Redfish)'), findsNothing);

      await tester.tap(find.text('Wake on LAN'));
      await settle(tester);
      await tester.tap(find.byKey(const ValueKey('clear_local_wol')));
      await settle(tester);
      expect(find.text('Wake on LAN'), findsNothing);

      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await settle(tester);
      expect(saved(), isNotNull);
      expect(saved()!.pve, isNull);
      expect(saved()!.bmc, isNull);
      expect(saved()!.spi.wolCfg, isNull);
    },
  );

  testWidgets(
    'opening a non-PVE local server directly on ServerEditSection.pve keeps PVE visible and prefilled',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      final server = seedLocalServer(id: 'local-open-pve', name: 'host');
      await pumpEditor(tester, server, section: ServerEditSection.pve);

      expect(find.text('PVE'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) => w is TextField && w.controller?.text == PveConfig.localAddr,
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'switching a remote server with WoL configured to This device keeps WoL and hides empty PVE/BMC',
    (tester) async {
      LocalServer.hasPveOverride = false;
      LocalServer.supportsBmcOverride = false;

      final base = seedSshServer(
        id: 'remote-to-local',
        name: 'desktop',
        host: '192.168.1.50',
        pwd: 'pw',
      );
      final server = base.copyWith(
        wolCfg: const WakeOnLanCfg(
          mac: 'AA:BB:CC:11:22:33',
          ip: '192.168.1.255',
        ),
      );
      Stores.server.put(server);

      await pumpEditor(tester, server);
      expect(find.text('PVE'), findsOneWidget);
      expect(find.text('BMC (Redfish)'), findsOneWidget);
      expect(find.text('Wake on LAN'), findsOneWidget);

      await tester.tap(find.text(app_locale.l10n.thisDevice));
      await settle(tester);

      expect(find.text('PVE'), findsNothing);
      expect(find.text('BMC (Redfish)'), findsNothing);
      expect(find.text('Wake on LAN'), findsOneWidget);
    },
    skip: !LocalServer.isSupported,
  );
}

final class _CaptureSaveServersNotifier extends ServersNotifier {
  _CaptureSaveServersNotifier(this._initial, this._onSave);

  final Spi _initial;
  final void Function(({Spi spi, PveConfig? pve, BmcCfg? bmc})) _onSave;

  @override
  ServersState build() => ServersState(
    servers: {_initial.id: _initial},
    serverOrder: [_initial.id],
  );

  @override
  Future<void> save(
    Spi? old,
    Spi spi, {
    Map<String, rc.Credential>? expectedOwnedCredentials,
    Map<String, Node>? expectedOwnedNodes,
    List<rc.Credential>? ownedCredentials,
    List<Node>? ownedNodes,
    Map<String, TailscaleNode> pendingTailscaleNodes = const {},
    Set<String> clearedPendingViaNodeIds = const {},
    PveConfig? pve,
    BmcCfg? bmc,
    String? sudoPassword,
    bool updateSudoPassword = false,
    bool autoRefresh = true,
  }) async {
    _onSave((spi: spi, pve: pve, bmc: bmc));
  }
}
