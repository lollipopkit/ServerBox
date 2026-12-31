import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show LlmStores;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:icloud_storage_plus/icloud_storage.dart';
import 'package:icloud_storage_plus/icloud_storage_platform_interface.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/sync/backup_restore.dart';
import 'package:server_box/core/sync/category.dart';
import 'package:server_box/core/sync/failure.dart';
import 'package:server_box/core/sync/remotes.dart';
import 'package:server_box/core/sync/sync.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/model/bmc/bmc_credential.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_ids.dart';
import 'package:server_box/data/model/server/monitor/monitor_http_credential.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/remote_desktop.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/model/server/ssh_credential.dart';
import 'package:server_box/data/model/server/ssh_proxy.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/model/server/wol_cfg.dart';
import 'package:server_box/data/res/default.dart';
import 'package:server_box/data/res/misc.dart';
import 'package:server_box/data/store/schema.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/sync_records.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/sync_key.dart';
import '../../helpers/test_db.dart';

/// A full `bakSync.sync` cycle against a remote holding [remote], which is
/// where #1562 lived: `fromFile` used to run inside `compute`, so the
/// "Sync app settings" pref read there answered its default and every synced
/// setting was dropped before the merge, with no error anywhere.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late File remote;

  /// The remote's `identity.age`.
  late MemoryKeyFile keyFile;

  /// The backup as the sync writes it, sealed to the remote's key.
  Future<String> write(String name) async => BackupArchive.backup(name, SealToKey(await keyOf(keyFile)));

  /// [remote] opened as a device holding the key does.
  Future<BackupV2> uploaded() async =>
      BackupV2.fromPlainBytes(await (await keyOf(keyFile)).open(sealed: await remote.readAsBytes()));

  setUpAll(() async {
    l10n = AppLocalizationsEn();
    tempDir = await Directory.systemTemp.createTemp('sbm-backup-sync-');
    Paths.doc = tempDir.path;
    Paths.bakName = Miscs.bakFileName;
    Paths.bak = tempDir.path.joinPath(Miscs.bakFileName);
    remote = File(tempDir.path.joinPath('remote.json'));
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({
      SecureStoreProps.bakPwd.key: 'remote-password',
    });
    SecureProp.resetRateLimits();
    // The mock keeps one map whatever the store's options: one store here.
    SecureProp.legacyApart = false;
    keyFile = MemoryKeyFile();
    BakSyncer.keyForTest = (_) => keyOf(keyFile);
    await openTestDb(initStores: true);
    for (final c in SyncCategory.values) {
      await c.pref.set(true);
    }
  });

  tearDown(() async {
    BakSyncer.keyForTest = null;
    SecureProp.legacyApart = null;
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'ServerBox sync key');
    await PrefProps.syncAppSettings.set(false);
    await closeTestDb();
  });

  /// Replaces this device's data with an empty one, as a second device that
  /// has never been edited.
  Future<void> becomeAnotherDevice() async {
    await closeTestDb();
    await openTestDb(initStores: true);
  }

  test('a synced setting from another device is applied', () async {
    Stores.setting.timeout.put(17);
    final written = await write('remote.json');
    expect(written, remote.path);
    await becomeAnotherDevice();
    expect(Stores.setting.timeout.fetch(), kConnectTimeout.inSeconds);

    final rs = _FileRemote(remote);
    await bakSync.sync(throttleMilli: 0, rs: rs);

    expect(Stores.setting.timeout.fetch(), 17);
    expect(rs.uploads, 1);
    expect(
      (await uploaded()).settings['timeOut'],
      17,
      reason: 'the upload must carry the settings it merged',
    );
  });

  test("a password that does not open the remote's key syncs nothing, said in words", () async {
    Stores.setting.timeout.put(17);
    await write('remote.json');
    await becomeAnotherDevice();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'ServerBox sync key');
    await SecureStoreProps.bakPwd.write('another-password');
    final rs = _FileRemote(remote);

    await bakSync.sync(throttleMilli: 0, rs: rs);

    expect(bakSync.lastFailure.value, isA<SyncPasswordMismatch>());
    expect(syncFailureText(bakSync.lastFailure.value!), AppLocalizationsEn().syncPasswordMismatch);
    expect(rs.downloads, 0);
    expect(rs.uploads, 0);

    await SecureStoreProps.bakPwd.write('remote-password');
    await SyncKeyring.recheck();
    await bakSync.sync(throttleMilli: 0, rs: rs);
    expect(bakSync.lastFailure.value, isNull);
    expect(Stores.setting.timeout.fetch(), 17);
  });

  test('a password changed here seals the key again; the backup stays sealed to it', () async {
    Stores.setting.timeout.put(17);
    await write('remote.json');
    final rs = _FileRemote(remote);
    await bakSync.sync(throttleMilli: 0, rs: rs);

    // As the backup page does.
    await SyncKeyring.passwordChanged('remote-password');
    await SecureStoreProps.bakPwd.write('changed-here');
    await SyncKeyring.recheck();
    Stores.setting.timeout.put(18);

    await bakSync.sync(throttleMilli: 0, rs: rs);
    expect(bakSync.lastFailure.value, isNull);
    expect((await uploaded()).settings['timeOut'], 18);
    expect(SyncKeyring.sealedToKey(await remote.readAsBytes()), isTrue);
    await expectLater(AgeCryptor.decrypt(keyFile.body!, 'remote-password'), throwsA(isA<WrongPasswordException>()));
    expect(await AgeCryptor.decrypt(keyFile.body!, 'changed-here'), isNotEmpty);

    // Another device still on the one before syncs nothing.
    await becomeAnotherDevice();
    SyncKeyring.resetForTest();
    SyncKeyring.init(label: 'ServerBox sync key');
    await SecureStoreProps.bakPwd.write('remote-password');
    await bakSync.sync(throttleMilli: 0, rs: rs);
    expect(bakSync.lastFailure.value, isA<SyncPasswordMismatch>());
  });

  test('a synced setting is not applied with the switch off', () async {
    Stores.setting.timeout.put(17);
    await write('remote.json');
    await becomeAnotherDevice();
    await PrefProps.syncAppSettings.set(false);

    await bakSync.sync(throttleMilli: 0, rs: _FileRemote(remote));

    expect(Stores.setting.timeout.fetch(), kConnectTimeout.inSeconds);
  });

  test('a device that leaves the settings out carries them on', () async {
    Stores.setting.timeout.put(17);
    await write('remote.json');
    await becomeAnotherDevice();
    await PrefProps.syncAppSettings.set(false);
    // Something of its own to send.
    Stores.snippet.put(const Snippet(id: 'sn1', name: 'df', script: 'df -h'));

    final rs = _FileRemote(remote);
    await bakSync.sync(throttleMilli: 0, rs: rs);

    expect(rs.uploads, 1);
    final carried = await uploaded();
    expect(carried.settings['timeOut'], 17);
    expect(carried.snippets, contains('sn1'));
    expect(Stores.setting.timeout.fetch(), kConnectTimeout.inSeconds);
  });

  test("the Agent's settings sync, by their own switch", () async {
    LlmStores.tool.enabled.put(false);
    LlmStores.memory.write('MEMORY.md', 'note');
    await write('remote.json');

    await becomeAnotherDevice();
    await SyncCategory.ai.pref.set(false);
    Stores.snippet.put(const Snippet(id: 'sn1', name: 'df', script: 'df -h'));
    await bakSync.sync(throttleMilli: 0, rs: _FileRemote(remote));
    expect(LlmStores.tool.enabled.fetch(), isTrue, reason: 'switched off here');
    expect(((await uploaded()).stores['tool'] as Map?)?['enabled'], isFalse, reason: 'carried on');

    await SyncCategory.ai.pref.set(true);
    await bakSync.sync(throttleMilli: 0, rs: _FileRemote(remote));
    expect(LlmStores.tool.enabled.fetch(), isFalse);
    expect(LlmStores.memory.read('MEMORY.md'), 'note');
  });

  test('every backup is sealed; a legacy plain export keeps the local authKey', () async {
    Stores.sudoPassword.set('s1', 'pw');
    final liftedProxy = LegacySpi.liftProxy(
      const SshProxy(
        id: 'p-bak-auth',
        name: 'bak-auth',
        type: SshProxyType.socks5,
        host: 'proxy.example.com',
        port: 1080,
        user: 'alice',
        pwd: 'proxy-secret',
      ),
    );
    if (liftedProxy.credential case final cred?) Stores.credential.put(cred);
    Stores.node.put(liftedProxy.node);
    Stores.tailscaleAccount.put(
      const TailscaleAccount(
        id: 'ts-bak-auth',
        name: 'corp-tailnet',
        controlUrl: 'https://headscale.example.com',
        authMode: TailscaleAuthMode.authKey,
        authKey: 'tskey-auth-secret-123',
      ),
    );
    final tsNode = LegacySpi.liftTailscaleAccount(
      accountId: 'ts-bak-auth',
      name: 'corp-tailnet',
    );
    Stores.node.put(tsNode);
    seedDualServer(
      id: 's-bak-proxy',
      name: 'bak-proxy-srv',
      host: '10.0.0.2',
      sshVia: 'p-bak-auth',
      monitorUrl: 'https://100.64.0.9:3770',
      monitorVia: tsNode.id,
    );
    expect(() => SealWithPassword(''), throwsArgumentError);

    final sealed = await BackupArchive.backup('sealed.age', SealWithPassword('remote-password'));
    expect(await File(sealed).readAsString(), isNot(contains('proxy-secret')));
    final opened = await BackupV2.open(await File(sealed).readAsBytes(), 'remote-password');
    final synced = await write('synced.age');
    final key = await keyOf(keyFile);
    final fromSync = BackupV2.fromPlainBytes(await key.open(sealed: await File(synced).readAsBytes()));
    expect((fromSync.stores[Stores.sudoPassword.name] as Map?)?['s1'], 'pw');
    expect((opened.stores[Stores.sudoPassword.name] as Map?)?['s1'], 'pw');
    final proxyCredId = RouteIds.proxyCredential('p-bak-auth');
    final sealedProxyNode = opened.nodes['p-bak-auth'] as Map<String, dynamic>;
    final sealedProxyCred =
        opened.credentials[proxyCredId] as Map<String, dynamic>;
    expect(sealedProxyNode['host'], 'proxy.example.com');
    expect(sealedProxyCred['user'], 'alice');
    expect(sealedProxyCred['pwd'], 'proxy-secret');
    final sealedTs =
        opened.tailscaleAccounts['ts-bak-auth'] as Map<String, dynamic>;
    expect(sealedTs['authKey'], 'tskey-auth-secret-123');
    final syncedProxyCred =
        fromSync.credentials[proxyCredId] as Map<String, dynamic>;
    expect(syncedProxyCred['user'], 'alice');
    expect(syncedProxyCred['pwd'], 'proxy-secret');
    final syncedTs =
        fromSync.tailscaleAccounts['ts-bak-auth'] as Map<String, dynamic>;
    expect(syncedTs['authKey'], 'tskey-auth-secret-123');

    // What builds before this one exported without a password: no secrets.
    // TODO: remove with the legacy plain export restore.
    final unencrypted = opened.copyWith(
      stores: {...opened.stores}..remove(Stores.sudoPassword.name),
      credentials: {
        for (final entry in opened.credentials.entries)
          if (entry.key == proxyCredId)
            entry.key: {...sealedProxyCred}
              ..remove('user')
              ..remove('pwd')
          else
            entry.key: entry.value,
      },
      tailscaleAccounts: {'ts-bak-auth': {...sealedTs}..remove('authKey')},
    );
    final plainTs = unencrypted.tailscaleAccounts['ts-bak-auth'] as Map<String, dynamic>;

    // Restoring a legacy plain backup over an existing local
    // account must preserve the saved local authKey for the same control server
    // even when `force: true` or the backup has a newer timestamp.
    await unencrypted.merge(force: true);
    final afterForcedPlain = Stores.tailscaleAccount.fetchOne('ts-bak-auth')!;
    expect(afterForcedPlain.authKey, 'tskey-auth-secret-123');

    // A non-forced newer plain backup also preserves the saved local authKey.
    final newerPlain = unencrypted.copyWith(
      tailscaleAccounts: {
        ...unencrypted.tailscaleAccounts,
        StoreDefaults.defaultLastUpdateTsKey: {
          'ts-bak-auth': DateTime.now().millisecondsSinceEpoch + 60000,
        },
      },
    );
    await newerPlain.merge(force: false);
    expect(
      Stores.tailscaleAccount.fetchOne('ts-bak-auth')!.authKey,
      'tskey-auth-secret-123',
    );

    // Switching to a different control server in a plain backup does NOT carry
    // over the old control server's authKey.
    final switchedControl = unencrypted.copyWith(
      tailscaleAccounts: {
        ...unencrypted.tailscaleAccounts,
        'ts-bak-auth': {
          ...plainTs,
          'controlUrl': 'https://other.headscale.example',
        },
      },
    );
    await switchedControl.merge(force: true);
    expect(Stores.tailscaleAccount.fetchOne('ts-bak-auth')!.authKey, isNull);
  });

  test('Tailscale accounts and linked server routes sync across devices', () async {
    Stores.tailscaleAccount.put(
      const TailscaleAccount(
        id: 'ts-sync-1',
        name: 'work-tailnet',
        controlUrl: 'https://hs.work.example',
        hostname: 'serverbox-work',
        authMode: TailscaleAuthMode.authKey,
        authKey: 'tskey-auth-work',
        ephemeral: true,
      ),
    );
    final tsNode = LegacySpi.liftTailscaleAccount(
      accountId: 'ts-sync-1',
      name: 'work-tailnet',
    );
    Stores.node.put(tsNode);
    seedDualServer(
      id: 'srv-ts-1',
      name: 'work-box',
      host: '100.64.0.10',
      sshPwd: 'pw',
      sshVia: tsNode.id,
      monitorUrl: 'https://100.64.0.10:3770',
      monitorVia: tsNode.id,
    );
    await write('remote.json');
    await becomeAnotherDevice();

    await bakSync.sync(throttleMilli: 0, rs: _FileRemote(remote));

    final restoredAccount = Stores.tailscaleAccount.fetchOne('ts-sync-1');
    expect(restoredAccount, isNotNull);
    expect(restoredAccount!.name, 'work-tailnet');
    expect(restoredAccount.controlUrl, 'https://hs.work.example');
    expect(restoredAccount.hostname, 'serverbox-work');
    expect(restoredAccount.authKey, 'tskey-auth-work');
    expect(restoredAccount.ephemeral, isTrue);

    final restoredServer = Stores.server.fetchOneRaw('srv-ts-1');
    expect(restoredServer, isNotNull);
    final restoredSshNode = SpiRouteQuery.primarySshNodeOf(restoredServer!);
    expect(
      (Stores.node.fetchOne(restoredSshNode!.via!) as TailscaleNode?)?.accountId,
      'ts-sync-1',
    );
    final restoredMonNode =
        SpiRouteQuery.enabledMonitorNodesOf(restoredServer).single;
    expect(
      (Stores.node.fetchOne(restoredMonNode.via!) as TailscaleNode?)?.accountId,
      'ts-sync-1',
    );
  });

  test('BackupV2 restore resolves Tailscale name collisions and unencrypted stripped authKeys', () async {
    Stores.tailscaleAccount.put(
      const TailscaleAccount(id: 'ts-local-1', name: 'shared-net'),
    );
    final futureTs = DateTime.now().millisecondsSinceEpoch + 10000;
    const collidingAuthKeyWithoutSecret = TailscaleAccount(
      id: 'ts-bak-new',
      name: 'shared-net',
      authMode: TailscaleAuthMode.authKey,
    );
    const linkedSrv = LegacySpiData(
      base: Spi(id: 'srv-bak-ts', name: 'bak-ts-box'),
      ssh: LegacySshCredential(ip: '100.64.0.20', tailscaleAccountId: 'ts-bak-new'),
      monitorHttp: MonitorHttpCredential(
        addr: 'https://100.64.0.20:3770',
        tailscaleAccountId: 'ts-bak-new',
      ),
    );

    await BackupV2(
      version: BackupV2.formatVer,
      date: futureTs,
      spis: {
        'srv-bak-ts': jsonDecode(jsonEncode(linkedSrv.toJson())),
        StoreDefaults.defaultLastUpdateTsKey: {'srv-bak-ts': futureTs},
      },
      snippets: const {},
      keys: const {},
      container: const {},
      history: const {},
      settings: const {},
      tailscaleAccounts: {
        'ts-bak-new': jsonDecode(jsonEncode(collidingAuthKeyWithoutSecret.toJson())),
        StoreDefaults.defaultLastUpdateTsKey: {'ts-bak-new': futureTs},
      },
    ).merge(force: false);

    final local = Stores.tailscaleAccount.fetchOne('ts-local-1');
    final restored = Stores.tailscaleAccount.fetchOne('ts-bak-new');
    expect(local?.name, 'shared-net');
    expect(restored, isNotNull);
    expect(restored!.name, isNot(equals('shared-net')));
    expect(restored.authMode, TailscaleAuthMode.authKey);
    expect(restored.authKey, isNull);

    final server = Stores.server.fetchOneRaw('srv-bak-ts');
    expect(server, isNotNull);
    final sshNode = SpiRouteQuery.primarySshNodeOf(server!);
    expect(
      (Stores.node.fetchOne(sshNode!.via!) as TailscaleNode?)?.accountId,
      'ts-bak-new',
    );
    final monNode = SpiRouteQuery.enabledMonitorNodesOf(server).single;
    expect(
      (Stores.node.fetchOne(monNode.via!) as TailscaleNode?)?.accountId,
      'ts-bak-new',
    );
  });

  test('EntityRecords retains Tailscale links across alias delete and resolves pending/aliased ops', () {
    Map<String, Object?> legacyServerDoc(LegacySpiData data) => {
      'spi': jsonDecode(jsonEncode(data.toJson())),
      'container': const <String, Object?>{},
      'pve': null,
    };

    String? sshTailscaleAccountOf(String serverId) {
      final spi = Stores.server.fetchOneRaw(serverId);
      final via = spi == null ? null : SpiRouteQuery.primarySshNodeOf(spi)?.via;
      if (via == null) return null;
      final node = Stores.node.fetchOne(via);
      if (node is! TailscaleNode) return null;
      return Stores.tailscaleAccount.fetchOne(node.accountId)?.id;
    }

    String? monitorTailscaleAccountOf(String serverId) {
      final spi = Stores.server.fetchOneRaw(serverId);
      final via = spi == null
          ? null
          : SpiRouteQuery.enabledMonitorNodesOf(spi).firstOrNull?.via;
      if (via == null) return null;
      final node = Stores.node.fetchOne(via);
      if (node is! TailscaleNode) return null;
      return Stores.tailscaleAccount.fetchOne(node.accountId)?.id;
    }

    const canon = TailscaleAccount(
      id: 'ts-canon-keep',
      name: 'canon-ts',
      hostname: 'phone-a',
    );
    Stores.tailscaleAccount.put(canon);
    SqliteDb.instance.execute(
      'INSERT INTO sync_state (k, v) VALUES (?, ?);',
      ['alias:tailscale_account:ts-alias-del', 'ts-canon-keep'],
    );
    Stores.server.saveLegacy(
      const LegacySpiData(
        base: Spi(id: 's-ts-keep', name: 'ts-keep'),
        ssh: LegacySshCredential(ip: '100.64.0.11', tailscaleAccountId: 'ts-canon-keep'),
        monitorHttp: MonitorHttpCredential(
          addr: 'https://100.64.0.11:3770',
          tailscaleAccountId: 'ts-canon-keep',
        ),
      ),
    );

    final opBaseMs = SyncClock.now() + 10000;
    String opH(int offset) =>
        syncStampOf(ms: BigInt.from(opBaseMs + offset), device: BigInt.one);

    const sAliasedRef = LegacySpiData(
      base: Spi(id: 's-ts-aliased', name: 'ts-aliased'),
      ssh: LegacySshCredential(ip: '100.64.0.12', tailscaleAccountId: 'ts-alias-del'),
      monitorHttp: MonitorHttpCredential(
        addr: 'https://100.64.0.12:3770',
        tailscaleAccountId: 'ts-pending-future',
      ),
    );
    final updatedCanon = canon.copyWith(hostname: () => 'phone-b');
    final touched = EntityRecords.instance.write([
      (c: 'tailscale_account', id: 'ts-alias-del', h: opH(1), d: null),
      (c: 'tailscale_account', id: updatedCanon.id, h: opH(2), d: updatedCanon.toJson()),
      (c: 'server', id: sAliasedRef.base.id, h: opH(3), d: legacyServerDoc(sAliasedRef)),
    ]);

    expect(touched, contains('server'));
    expect(sshTailscaleAccountOf('s-ts-keep'), 'ts-canon-keep');
    expect(monitorTailscaleAccountOf('s-ts-keep'), 'ts-canon-keep');
    expect(sshTailscaleAccountOf('s-ts-aliased'), 'ts-canon-keep');
    expect(monitorTailscaleAccountOf('s-ts-aliased'), isNull);
    expect(
      Stores.server.pendingMonitorTailscaleIdOf('s-ts-aliased'),
      'ts-pending-future',
    );

    const futureAcc = TailscaleAccount(id: 'ts-pending-future', name: 'later-ts');
    EntityRecords.instance.write([
      (c: 'tailscale_account', id: futureAcc.id, h: opH(4), d: futureAcc.toJson()),
    ]);
    expect(monitorTailscaleAccountOf('s-ts-aliased'), 'ts-pending-future');
    expect(Stores.server.pendingMonitorTailscaleIdOf('s-ts-aliased'), isNull);

    EntityRecords.instance.write([
      (c: 'tailscale_account', id: 'ts-canon-keep', h: opH(5), d: null),
    ]);
    expect(sshTailscaleAccountOf('s-ts-keep'), isNull);
    expect(monitorTailscaleAccountOf('s-ts-keep'), isNull);
  });

  test('BackupV2 export seals every password and secret', () async {
    const sshPwd = 'ssh-super-secret';
    const monitorPwd = 'monitor-super-secret';
    const wolPwd = 'AA:BB:CC:DD:EE:FF';
    const pvePwd = 'pve-pass-secret';
    const pveTokenSecret = 'pve-token-secret-xyz';
    const bmcPwd = 'bmc-super-secret';
    const rdpPwd = 'rdp-super-secret';

    seedDualServer(
      id: 'srv-secrets',
      name: 'secrets-box',
      host: '10.0.0.10',
      user: 'root',
      sshPwd: sshPwd,
      monitorUrl: 'https://10.0.0.10:3770',
      monitorPwd: monitorPwd,
      wolCfg: const WakeOnLanCfg(
        mac: '00:11:22:33:44:55',
        ip: '10.0.0.255',
        pwd: wolPwd,
      ),
    );
    Stores.pve.put(
      'srv-secrets',
      const PveConfig(
        addr: 'https://127.0.0.1:8006',
        auth: PveAuth.token,
        pwd: pvePwd,
        tokenId: 'root@pam!sb',
        tokenSecret: pveTokenSecret,
      ),
    );
    Stores.bmcCredential.put(
      const BmcCredential(
        id: 'bmc-cred-1',
        name: 'rack-bmc',
        user: 'admin',
        pwd: bmcPwd,
      ),
    );
    Stores.remoteDesktop.put(
      const RemoteDesktopProfile(
        id: 'rdp-1',
        name: 'win-box',
        protocol: RemoteDesktopProtocol.rdp,
        host: '10.0.0.20',
        port: 3389,
        username: 'admin',
        password: rdpPwd,
      ),
    );

    final sealedPath = await BackupArchive.backup('sealed-all-secrets.age', SealWithPassword('export-pass'));
    final sealedRaw = await File(sealedPath).readAsString();
    final opened = await BackupV2.open(
      await File(sealedPath).readAsBytes(),
      'export-pass',
    );
    final openedJson = opened.toJsonString();
    for (final secret in [sshPwd, monitorPwd, wolPwd, pvePwd, pveTokenSecret, bmcPwd, rdpPwd]) {
      expect(sealedRaw, isNot(contains(secret)));
    }
    for (final secret in [
      sshPwd,
      monitorPwd,
      wolPwd,
      pvePwd,
      pveTokenSecret,
      bmcPwd,
      rdpPwd,
    ]) {
      expect(openedJson, contains(secret));
    }
  });

  test('BackupV2 restore does not treat a direct server literally named host "tailcat" as Tailcat', () async {
    const addr =
        'tco2FwWCDivNzXCmXJFJTNWGEyzFvTBxEhLpcNwyAppjTOLyI0S2FrWCCBYiRc1wicESP20oKnaespZ2GJ96KMYsycpXMZVEUuRGFpAQ';
    Stores.server.saveLegacy(
      const LegacySpiData(
        base: Spi(id: 'srv-literal-host', name: 'literal-host'),
        ssh: LegacySshCredential(ip: '', tailcatAddress: addr),
      ),
    );

    // Incoming backup explicitly changes the server to a direct host literally
    // named "tailcat": restore must keep ip="tailcat" and must NOT inject the
    // old local Tailcat address.
    final rawIncoming = BackupV2(
      version: BackupV2.formatVer,
      date: DateTime.now().millisecondsSinceEpoch,
      spis: {
        'srv-literal-host': const LegacySpiData(
          base: Spi(id: 'srv-literal-host', name: 'literal-host'),
          ssh: LegacySshCredential(ip: 'tailcat', port: 22, user: 'root'),
        ).toJson(),
      },
      snippets: const {},
      keys: const {},
      container: const {},
      history: const {},
      settings: const {},
    );
    final incoming = BackupV2.fromJsonString(rawIncoming.toJsonString());
    await incoming.restoreStores(force: true);

    final restored = Stores.server.fetchOneRaw('srv-literal-host')!;
    final sshNode = SpiRouteQuery.primarySshNodeOf(restored)!;
    expect(sshNode.host, 'tailcat');
    expect(sshNode.via, isNull);
    expect(Stores.node.fetch().whereType<TailcatNode>(), isEmpty);
  });

  test('a sync nobody waits for handles its own network failure', () async {
    // What every edit starts. The remote not answering used to reach the
    // zone as an uncaught error (SERVERBOX-8B).
    Stores.setting.timeout.put(17);
    if (remote.existsSync()) remote.deleteSync();
    final uncaught = <Object>[];
    final rs = _FileRemote(
      remote,
      uploadError: const SocketException('Connection refused'),
    );
    // The assertions stay outside: a failure inside the guarded zone goes to
    // its handler, and the zone's future then never completes.
    await runZonedGuarded(() async {
      // No delay or throttle: what is asked is where the failure goes, not
      // when it comes.
      bakSync.syncSoon(rs: rs, milliDelay: 0, throttleMilli: 0);
      // However long a slow runner takes to write the backup — polled rather
      // than one fixed wait, which a CI runner overran.
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (rs.uploads == 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      // And a moment for the failure to reach whatever handles it.
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }, (e, _) => uncaught.add(e));

    expect(rs.uploads, 1, reason: 'the upload was attempted and failed');
    expect(uncaught, isEmpty);
  });

  test('without a backup password nothing is attempted', () async {
    // Syncs start on every edit and nobody awaits them, so a missing
    // password used to surface as an unhandled error per edit.
    FlutterSecureStorage.setMockInitialValues({});
    Stores.setting.timeout.put(17);
    await remote.writeAsString('not read');
    final rs = _FileRemote(remote);

    await bakSync.sync(throttleMilli: 0, rs: rs);

    expect(rs.downloads, 0);
    expect(rs.uploads, 0);
  });

  test('a sync asked for while paused opens no key', () async {
    // A reset wipes the remote's key under `runPaused`; an edit's sync
    // making it again meanwhile raced the wipe.
    var keyAsked = 0;
    BakSyncer.keyForTest = (_) {
      keyAsked++;
      return keyOf(keyFile);
    };
    final rs = _FileRemote(remote);
    await bakSync.runPaused(() => bakSync.sync(throttleMilli: 0, rs: rs));

    expect(keyAsked, 0);
    expect(rs.downloads, 0);
    expect(rs.uploads, 0);
  });

  test("a sync with another remote than the configured one opens that remote's key", () async {
    // Switching destinations syncs with the new one before it is configured.
    Stores.setting.timeout.put(17);
    await write('remote.json');
    await becomeAnotherDevice();
    SyncRemotes.setWebdav(url: 'https://dav.example.com/', user: 'u', pwd: 'p');
    await PrefProps.webdavSync.set(true);
    addTearDown(() => PrefProps.webdavSync.set(false));
    expect(bakSync.remoteStorage, isNotNull);
    final rs = _FileRemote(remote);
    final asked = <RemoteStorage<Object?>>[];
    BakSyncer.keyForTest = (r) {
      asked.add(r);
      return keyOf(keyFile);
    };

    await bakSync.sync(throttleMilli: 0, rs: rs);

    expect(Stores.setting.timeout.fetch(), 17);
    expect(asked, isNotEmpty);
    expect(asked, everyElement(same(rs)));
  });

  test('a remote from a newer build is recorded and not uploaded over', () async {
    await remote.writeAsString(
      '{"version": ${BackupV2.formatVer + 1}, "date": 0}',
    );
    final rs = _FileRemote(remote);

    await bakSync.sync(throttleMilli: 0, rs: rs);

    expect(BakSyncer.remoteTooNew.value, isNotNull);
    expect(rs.uploads, 0);
  });

  test('V1 restore suppresses local edit notifications on automatic sync pull', () async {
    var serverChanges = 0;
    var editNotifications = 0;
    final changeSub = Stores.server.watch().listen((_) => serverChanges++);
    final editSubs = BakSyncer.watchEdits(() => editNotifications++);
    addTearDown(() async {
      await changeSub.cancel();
      for (final sub in editSubs) {
        await sub.cancel();
      }
    });

    final backup = BackupV1(
      version: 1,
      date: '2026-12-05',
      spis: const [
        LegacySpiData(
          base: Spi(id: 'v1-srv', name: 'v1-srv'),
          ssh: LegacySshCredential(ip: '10.0.0.9'),
        ),
      ],
      snippets: const [],
      keys: const [],
      container: const {'v1-srv': 'unix:///var/run/docker.sock'},
      history: const {},
      settings: null,
      lastModTime: DateTime.now().millisecondsSinceEpoch + 60000,
    );

    await backup.merge(force: false);
    await Future<void>.delayed(Duration.zero);
    expect(Stores.server.fetch().map((s) => s.id), contains('v1-srv'));
    expect(serverChanges, greaterThan(0));
    expect(editNotifications, 0, reason: 'automatic V1 pull is not a local edit');

    serverChanges = 0;
    await backup.merge(force: true);
    await Future<void>.delayed(Duration.zero);
    expect(serverChanges, greaterThan(0));
    expect(editNotifications, greaterThan(0), reason: 'forced V1 restore emits local edits');
  });

  test('inheritLegacyRemote waits until SyncRemotes.adopt exposes the remote and inherits legacy history once', () async {
    // 1. Before `SyncRemotes.adopt()`, legacy WebDAV prefs are not yet visible
    //    in `Stores.syncRemote`, so `SyncRemotes.fileRemote` is null and an
    //    early `inheritLegacyRemote()` call is a non-memoized no-op.
    await PrefProps.webdavUrl.set('https://legacy-dav.example.com/');
    await PrefProps.webdavUser.set('alice');
    await SecureStoreProps.webdavPwd.write('secret');
    await PrefProps.webdavSync.set(true);
    addTearDown(() async {
      await PrefProps.webdavSync.set(false);
      await PrefProps.webdavUrl.remove();
      await PrefProps.webdavUser.remove();
      await SecureStoreProps.webdavPwd.write(null);
      await const PrefPropDefault('sync_remote_adopted', false).remove();
      await SyncRemotes.reset();
      bakSync.forgetInheritForTest();
    });

    expect(SyncRemotes.fileRemote, isNull);
    await bakSync.inheritLegacyRemote();

    // 2. Once `SyncRemotes.adopt()` completes, the file remote becomes active.
    await SyncRemotes.adopt();
    expect(SyncRemotes.fileRemote, isNotNull);

    // 3. Running `inheritLegacyRemote(rs)` against a remote with only a legacy
    //    backup file inherits its data once and memoizes for that remote.
    Stores.setting.timeout.put(29);
    seedSshServer(id: 'srv-legacy', name: 'Legacy', host: '10.0.0.77');
    final legacyFile = File(tempDir.path.joinPath('legacy-v4.age'));
    await File(
      await BackupArchive.backup(null, SealWithPassword('remote-password')),
    ).copy(legacyFile.path);
    await becomeAnotherDevice();
    expect(Stores.server.fetchOneRaw('srv-legacy'), isNull);

    final legacyRemote = _MultiFileRemote({
      Miscs.legacyBakFileNames.first: legacyFile,
    });
    bakSync.forgetInheritForTest();
    await bakSync.inheritLegacyRemote(legacyRemote);

    expect(Stores.server.fetchOneRaw('srv-legacy'), isNotNull);
    expect(Stores.setting.timeout.fetch(), 29);
    expect(legacyRemote.downloads, 1);

    // Memoized: second call on the same remote does not re-download.
    await bakSync.inheritLegacyRemote(legacyRemote);
    expect(legacyRemote.downloads, 1);

    // 4. When the current versioned file already exists remotely, legacy files
    //    are not downloaded.
    bakSync.forgetInheritForTest();
    final currentRemote = _MultiFileRemote({
      Paths.bakName: legacyFile,
      Miscs.legacyBakFileNames.first: legacyFile,
    });
    await bakSync.inheritLegacyRemote(currentRemote);
    expect(currentRemote.downloads, 0);
  });

  test('forgetting checkpoint after key rotation forces re-upload sealed to the new key', () async {
    final target = File(tempDir.path.joinPath('rotated-remote.age'));
    if (await target.exists()) await target.delete();
    Stores.setting.timeout.put(31);
    final oldKey = await keyOf(keyFile);
    final rs = _TaggedFileRemote(target);
    await BakSyncer.forgetCheckpoint();
    await bakSync.sync(throttleMilli: 0, rs: rs);
    expect(rs.uploads, 1);
    final beforeBytes = await target.readAsBytes();

    // Without forgetting checkpoint, a follow-up sync skips because neither
    // localVersionTag nor the remote ETag changed.
    await bakSync.sync(throttleMilli: 0, rs: rs);
    expect(rs.uploads, 1);

    // Swap to a new active sealing key while `oldKey` stays registered in the
    // keyring (mirroring `SyncKey::rotate`, which retains prior identities for
    // `SyncKeyring.openAny` so the existing remote backup can be decrypted and
    // merged before uploading sealed to the new key).
    final rotatedKeyFile = MemoryKeyFile('rotated-key');
    final rotatedKey = await keyOf(rotatedKeyFile);
    BakSyncer.keyForTest = (_) async => rotatedKey;
    await bakSync.runPaused(BakSyncer.forgetCheckpoint);
    await bakSync.sync(throttleMilli: 0, rs: rs);

    expect(rs.uploads, 2);
    final afterBytes = await target.readAsBytes();
    expect(afterBytes, isNot(beforeBytes));
    await expectLater(oldKey.open(sealed: afterBytes), throwsA(anything));
    final opened = BackupV2.fromPlainBytes(
      await rotatedKey.open(sealed: afterBytes),
    );
    expect(opened.settings['timeOut'], 31);
  });

  test('failing checkpoint removal still suppresses stale checkpoint and reseals', () async {
    final target = File(tempDir.path.joinPath('rotated-failed-forget.age'));
    if (await target.exists()) await target.delete();
    Stores.setting.timeout.put(42);
    final oldKey = await keyOf(keyFile);
    final rs = _TaggedFileRemote(target);
    await BakSyncer.forgetCheckpoint();
    await bakSync.sync(throttleMilli: 0, rs: rs);
    expect(rs.uploads, 1);
    expect(bakSync.syncCheckpoint, isNotNull);

    final rotatedKeyFile = MemoryKeyFile('rotated-key-failed-forget');
    final rotatedKey = await keyOf(rotatedKeyFile);
    BakSyncer.keyForTest = (_) async => rotatedKey;

    addTearDown(() => BakSyncer.beforeForgetCheckpointForTest = null);
    BakSyncer.beforeForgetCheckpointForTest = () async {
      throw StateError('pref remove failed');
    };
    await expectLater(
      bakSync.runPaused(BakSyncer.forgetCheckpoint),
      throwsA(isA<StateError>()),
    );
    BakSyncer.beforeForgetCheckpointForTest = null;

    // Even though the underlying pref could not be deleted, the stale
    // checkpoint is suppressed in memory so the next sync still uploads
    // sealed under the rotated key and replaces the checkpoint.
    expect(bakSync.syncCheckpoint, isNull);
    await bakSync.sync(throttleMilli: 0, rs: rs);

    expect(rs.uploads, 2);
    expect(bakSync.syncCheckpoint, isNotNull);
    final afterBytes = await target.readAsBytes();
    await expectLater(oldKey.open(sealed: afterBytes), throwsA(anything));
    final opened = BackupV2.fromPlainBytes(
      await rotatedKey.open(sealed: afterBytes),
    );
    expect(opened.settings['timeOut'], 42);
  });

  test('BakSyncer merges iCloud BackupV2 conflicts, preserves live carried sections, and resolves without deadlock', () async {
    final originalPlatform = ICloudStoragePlatform.instance;
    final fakeICloud = _ConflictICloudPlatform();
    ICloudStoragePlatform.instance = fakeICloud;
    addTearDown(() => ICloudStoragePlatform.instance = originalPlatform);

    // Prepare losing conflict backup (snippet A + carried setting 11).
    Stores.snippet.put(const Snippet(id: 'conflict-snip', name: 'c', script: 'echo c'));
    Stores.setting.timeout.put(11);
    final conflictBytes = await File(await write('icloud-conflict.age')).readAsBytes();

    // Prepare live backup (snippet B + carried setting 55).
    await becomeAnotherDevice();
    Stores.snippet.put(const Snippet(id: 'live-snip', name: 'l', script: 'echo l'));
    Stores.setting.timeout.put(55);
    final liveBytes = await File(await write('icloud-live.age')).readAsBytes();

    // Start on a clean third device with Settings sync disabled so remote
    // `settings` are carried via `BakSyncer._remote`.
    await becomeAnotherDevice();
    await SyncCategory.settings.pref.set(false);
    await BakSyncer.forgetCheckpoint();

    final ic = ICloud(containerId: 'iCloud.test.baksync.conflict');
    fakeICloud.seed(
      Paths.bakName,
      liveBytes,
      conflicts: [('v-losing', DateTime.utc(2026, 12, 31, 3, 40), conflictBytes)],
    );

    await bakSync.sync(throttleMilli: 0, rs: ic);

    // Both conflict and live snippets were merged locally and re-uploaded.
    final snippets = {for (final s in Stores.snippet.fetch()) s.id: s.script};
    expect(snippets['conflict-snip'], 'echo c');
    expect(snippets['live-snip'], 'echo l');
    expect(fakeICloud.markedResolved, [(Paths.bakName, true)]);
    expect(await ic.hasUnresolvedConflicts(Paths.bakName), isFalse);

    final uploadedBytes = fakeICloud.bytesOf(Paths.bakName)!;
    final uploadedBak = BackupV2.fromPlainBytes(
      await (await keyOf(keyFile)).open(sealed: uploadedBytes),
    );
    expect(uploadedBak.snippets.keys, containsAll(['conflict-snip', 'live-snip']));
    // Carried settings must come from the live version (55), not the older conflict (11).
    expect(uploadedBak.settings['timeOut'], 55);
  });

  test('BakSyncer preserves iCloud conflicts when a conflict version has a newer schema', () async {
    final originalPlatform = ICloudStoragePlatform.instance;
    final fakeICloud = _ConflictICloudPlatform();
    ICloudStoragePlatform.instance = fakeICloud;
    addTearDown(() async {
      ICloudStoragePlatform.instance = originalPlatform;
      await BakSyncer.forgetCheckpoint();
      bakSync.lastFailure.value = null;
    });

    Stores.setting.timeout.put(22);
    final liveBytes = await File(await write('icloud-live-ok.age')).readAsBytes();
    final tooNewBytes = await (await keyOf(keyFile)).seal(
      plain: utf8.encode(
        jsonEncode({'version': BackupV2.formatVer + 1, 'date': 1700000000000}),
      ),
    );

    await becomeAnotherDevice();
    await BakSyncer.forgetCheckpoint();

    final ic = ICloud(containerId: 'iCloud.test.baksync.toonew');
    fakeICloud.seed(
      Paths.bakName,
      liveBytes,
      conflicts: [('v-newer-schema', DateTime.utc(2026, 12, 31, 3, 45), tooNewBytes)],
    );

    await bakSync.sync(throttleMilli: 0, rs: ic);

    expect(BakSyncer.remoteTooNew.value, isA<SchemaTooNewException>());
    expect(bakSync.lastFailure.value, isA<SchemaTooNewException>());
    expect(fakeICloud.markedResolved, isEmpty);
    expect(fakeICloud.bytesOf(Paths.bakName), liveBytes);
    expect(await ic.hasUnresolvedConflicts(Paths.bakName), isTrue);
  });
}

final class _MultiFileRemote extends RemoteStorage<String> {
  _MultiFileRemote(this.files);

  final Map<String, File> files;
  int downloads = 0;

  @override
  Future<void> download({
    required String relativePath,
    String? localPath,
  }) async {
    downloads++;
    final src = files[relativePath];
    if (src == null) throw FileSystemException('Not found', relativePath);
    await src.copy(localPath ?? Paths.bak);
  }

  @override
  Future<void> upload({
    required String relativePath,
    String? localPath,
  }) async {}

  @override
  Future<bool> exists(String relativePath) async =>
      files.containsKey(relativePath);

  @override
  Future<void> delete(String relativePath) async {
    files.remove(relativePath);
  }

  @override
  Future<List<String>> list() async => files.keys.toList();
}

/// Serves [file] as the remote backup: a download copies it out, an upload
/// copies over it.
final class _FileRemote extends RemoteStorage<String> {
  _FileRemote(this.file, {this.uploadError});

  final File file;
  final Object? uploadError;
  int downloads = 0;
  int uploads = 0;

  @override
  Future<void> download({
    required String relativePath,
    String? localPath,
  }) async {
    downloads++;
    await file.copy(localPath ?? Paths.bak);
  }

  @override
  Future<void> upload({
    required String relativePath,
    String? localPath,
  }) async {
    uploads++;
    if (uploadError case final e?) throw e;
    await File(localPath ?? Paths.bak).copy(file.path);
  }

  @override
  Future<bool> exists(String relativePath) => file.exists();

  @override
  Future<void> delete(String relativePath) async {}

  @override
  Future<List<String>> list() async => const [];
}

final class _TaggedFileRemote extends _FileRemote {
  _TaggedFileRemote(super.file);

  @override
  Future<String?> versionTag(String relativePath) async =>
      uploads == 0 ? null : 'etag-$uploads';
}

final class _ConflictICloudPlatform extends ICloudStoragePlatform {
  final _files = <String, List<int>>{};
  final _conflicts = <String, List<(String, DateTime?, List<int>)>>{};
  final _blockedUploads = <String, List<StreamController<ICloudTransferProgress>>>{};
  final markedResolved = <(String, bool)>[];
  var _modified = DateTime.utc(2026, 12, 31, 3, 48);

  void seed(
    String relativePath,
    List<int> bytes, {
    List<(String, DateTime?, List<int>)> conflicts = const [],
  }) {
    _files[relativePath] = bytes;
    _conflicts[relativePath] = [...conflicts];
  }

  List<int>? bytesOf(String relativePath) => _files[relativePath];

  @override
  Future<GatherResult> gather({
    required String containerId,
    StreamHandler<GatherResult>? onUpdate,
  }) async => GatherResult(
    files: [
      for (final e in _files.entries)
        ICloudFile.fromMap({
          'relativePath': e.key,
          'isDirectory': false,
          'sizeInBytes': e.value.length,
          'creationDate': _modified.millisecondsSinceEpoch / 1000,
          'contentChangeDate': _modified.millisecondsSinceEpoch / 1000,
          'hasUnresolvedConflicts': (_conflicts[e.key] ?? const []).isNotEmpty,
          'downloadStatus': 'current',
          'isDownloading': false,
          'isUploaded': true,
          'isUploading': false,
        }),
    ],
  );

  @override
  Future<List<ContainerItem>> listContents({
    required String containerId,
    String? relativePath,
  }) async {
    final prefix = relativePath == null || relativePath.isEmpty ? '' : '$relativePath/';
    return [
      for (final e in _files.entries)
        if (e.key.startsWith(prefix) && !e.key.substring(prefix.length).contains('/'))
          ContainerItem.fromMap({
            'relativePath': e.key,
            'isDirectory': false,
            'downloadStatus': 'current',
            'isDownloading': false,
            'isUploaded': true,
            'isUploading': false,
            'hasUnresolvedConflicts': (_conflicts[e.key] ?? const []).isNotEmpty,
          }),
    ];
  }

  @override
  Future<void> downloadFile({
    required String containerId,
    required String relativePath,
    required String localPath,
    StreamHandler<ICloudTransferProgress>? onProgress,
  }) async {
    final bytes = _files[relativePath];
    if (bytes == null) {
      throw ICloudItemNotFoundException(
        operation: 'downloadFile',
        retryable: false,
        message: 'The file does not exist',
        relativePath: relativePath,
      );
    }
    await File(localPath).writeAsBytes(bytes, flush: true);
    onProgress?.call(const Stream.empty());
  }

  @override
  Future<void> uploadFile({
    required String containerId,
    required String localPath,
    required String relativePath,
    StreamHandler<ICloudTransferProgress>? onProgress,
  }) async {
    _files[relativePath] = await File(localPath).readAsBytes();
    _modified = _modified.add(const Duration(seconds: 1));
    if (onProgress == null) return;
    if ((_conflicts[relativePath] ?? const []).isNotEmpty) {
      final ctrl = StreamController<ICloudTransferProgress>();
      _blockedUploads.putIfAbsent(relativePath, () => []).add(ctrl);
      onProgress(ctrl.stream);
      return;
    }
    onProgress(const Stream.empty());
  }

  @override
  Future<List<ICloudVersion>> enumerateUnresolvedConflictVersions({
    required String containerId,
    required String relativePath,
  }) async => [
    for (final c in _conflicts[relativePath] ?? const <(String, DateTime?, List<int>)>[])
      ICloudVersion(identifier: c.$1, modificationDate: c.$2),
  ];

  @override
  Future<void> copyConflictVersion({
    required String containerId,
    required String relativePath,
    required String versionIdentifier,
    required String destinationPath,
  }) async {
    final match = (_conflicts[relativePath] ?? const <(String, DateTime?, List<int>)>[])
        .where((c) => c.$1 == versionIdentifier)
        .firstOrNull;
    if (match == null) {
      throw const ICloudConflictException(
        operation: 'copyConflictVersion',
        retryable: false,
        message: 'No matching conflict version',
      );
    }
    await File(destinationPath).writeAsBytes(match.$3, flush: true);
  }

  @override
  Future<void> markConflictResolved({
    required String containerId,
    required String relativePath,
    bool removeOtherVersions = false,
  }) async {
    markedResolved.add((relativePath, removeOtherVersions));
    if (removeOtherVersions) _conflicts[relativePath]?.clear();
    final waiting = _blockedUploads.remove(relativePath);
    if (waiting != null) {
      for (final ctrl in waiting) {
        if (!ctrl.isClosed) await ctrl.close();
      }
    }
  }
}
