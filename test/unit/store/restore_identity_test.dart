import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_store.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/sync/backup_restore.dart';
import 'package:server_box/data/model/app/bak/backup.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/model/app/menu/server_func.dart';
import 'package:server_box/data/model/container/type.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/model/server/ssh_credential.dart';
import 'package:server_box/data/model/workspace/tree.dart';
import 'package:server_box/data/model/workspace/workspace.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/store_reload.dart';
import 'package:server_box/data/store/store_reload.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/route_fixture.dart';

/// Who a restored record *is*, and what a restore is allowed to overwrite.
///
/// Both halves of the same question. A backup names records by id and, for
/// records old enough to predate ids, by name — and a server's name is not
/// unique, unlike a private key's or a snippet's.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('sbm-restore-identity-');
    Paths.doc = tempDir.path;
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(() async {
    SqliteDb.openInMemory();
    await Stores.init();
  });

  tearDown(() async {
    await getIt.reset();
    await SqliteDb.close();
  });

  Map<String, dynamic> encoded(Spi spi) =>
      json.decode(
            json.encode(
              spi.toJson(),
              toEncodable: (value) => (value as dynamic).toJson(),
            ),
          )
          as Map<String, dynamic>;

  int revOf(String id) =>
      SqliteDb.instance
              .select('SELECT rev FROM server WHERE id = ?;', [id])
              .single['rev']
          as int;

  String? primaryHostOf(String serverId) {
    final spi = Stores.server.fetchOneRaw(serverId);
    return spi == null ? null : SpiRouteQuery.primarySshNodeOf(spi)?.host;
  }

  BackupV2 holding(List<RouteServerFixture> servers) => BackupV2(
    version: BackupV2.formatVer,
    date: DateTime.now().millisecondsSinceEpoch,
    spis: {for (final fx in servers) fx.spi.id: encoded(fx.spi)},
    nodes: {
      for (final fx in servers)
        for (final n in fx.nodes) n.id: n.toJson(),
    },
    credentials: {
      for (final fx in servers)
        for (final c in fx.credentials) c.id: c.toJson(),
    },
    snippets: const {},
    keys: const {},
    container: const {},
    history: const {},
    settings: const {},
  );

  group('a name is not an identity', () {
    test('two servers sharing a name keep their own ids', () async {
      final a = sshServerFixture(id: 'srv-a', name: 'web', host: '10.0.0.1');
      final b = sshServerFixture(id: 'srv-b', name: 'web', host: '10.0.0.2');
      a.save();
      b.save();

      // The same two records coming back. Matching them by name sent both at
      // whichever one the lookup answered with — which the graph then reported
      // as a malformed backup, so every restore on such a device failed.
      await holding([a, b]).merge(force: true);
      Stores.server.dropCache();
      Stores.node.dropCache();

      expect(primaryHostOf('srv-a'), '10.0.0.1');
      expect(primaryHostOf('srv-b'), '10.0.0.2');
    });

    test('two of the same name, one of them here: both are restored, as themselves', () async {
      final a = sshServerFixture(id: 'srv-a', name: 'web', host: '10.0.0.1');
      final b = sshServerFixture(id: 'srv-b', name: 'web', host: '10.0.0.2');
      b.save();

      // `a` matched by name onto `b`, which the backup also holds: both
      // restored to one id, refused as a malformed backup.
      await holding([a, b]).merge(force: true);
      Stores.server.dropCache();
      Stores.node.dropCache();
      expect(primaryHostOf('srv-a'), '10.0.0.1');
      expect(primaryHostOf('srv-b'), '10.0.0.2');
    });

    test("in a sync, another device's server of the same name is another server", () async {
      final here = sshServerFixture(id: 'srv-here', name: 'web', host: '10.0.0.1');
      final there = sshServerFixture(id: 'srv-there', name: 'web', host: '10.0.0.2');
      here.save();

      await holding([there]).merge();
      Stores.server.dropCache();
      Stores.node.dropCache();
      expect(primaryHostOf('srv-here'), '10.0.0.1');
      expect(primaryHostOf('srv-there'), '10.0.0.2');
    });

    test('an ambiguous name resolves to nothing rather than to one of them', () {
      seedSshServer(id: 'srv-a', name: 'web', host: '10.0.0.1');
      seedSshServer(id: 'srv-b', name: 'web', host: '10.0.0.2');

      const incoming = Spi(id: 'web', name: 'web');
      expect(Stores.server.reconcile(incoming).id, 'web');
    });

    test('a legacy record does not adopt one of two same-named servers', () async {
      seedSshServer(id: 'srv-a', name: 'web', host: '10.0.0.1');
      seedSshServer(id: 'srv-b', name: 'web', host: '10.0.0.2');

      // Keyed by name, the way a record written before ids was. Resolving it
      // through a name->id map answers with whichever of the two came last,
      // and that one is then overwritten.
      final backup = BackupV2(
        version: BackupV2.formatVer,
        date: DateTime.now().millisecondsSinceEpoch,
        spis: const {
          'web': {
            'id': '',
            'name': 'web',
            'ssh': {'ip': '10.0.0.9', 'port': 22, 'user': 'root'},
          },
        },
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {},
        settings: const {},
      );

      await backup.merge(force: true);
      Stores.server.dropCache();
      Stores.node.dropCache();

      expect(primaryHostOf('srv-a'), '10.0.0.1');
      expect(primaryHostOf('srv-b'), '10.0.0.2');
      expect(Stores.server.fetch().length, 3, reason: 'it arrives as its own');
    });

    test('one local server of that name still adopts a legacy record', () {
      seedSshServer(id: 'srv-a', name: 'web', host: '10.0.0.1');

      const incoming = Spi(id: 'web', name: 'web');
      expect(Stores.server.reconcile(incoming).id, 'srv-a');
    });
  });

  group('a v1 restore', () {
    test('points a server at the key id its key landed under', () async {
      // What every install upgraded from Hive looks like: the key is here
      // under a generated id, while the backup still calls it by its name.
      const local = PrivateKeyInfo(id: 'k-local', name: 'mykey', key: 'PEM');
      Stores.key.put(local);

      const backupKey = PrivateKeyInfo(id: 'mykey', name: 'mykey', key: 'PEM');
      const spi = LegacySpiData(
        base: Spi(id: 'srv-1', name: 'web'),
        ssh: SshCredential(ip: '10.0.0.1', keyId: 'mykey'),
      );

      final backup = BackupV1(
        version: 1,
        date: '',
        spis: const [spi],
        snippets: const [],
        keys: const [backupKey],
        container: const {},
        history: const {},
        settings: const {},
        lastModTime: DateTime.now().millisecondsSinceEpoch,
      );

      // Unresolved, the server names a key row that was never inserted, the
      // foreign key refuses it, and the whole restore rolls back.
      await backup.merge(force: true);
      Stores.server.dropCache();
      Stores.key.dropCache();

      final restored = Stores.server.fetchOneRaw('srv-1');
      expect(restored, isNotNull, reason: 'the restore failed outright');
      final cred = SpiRouteQuery.primarySshCredentialOf(restored!);
      expect(cred?.keyIds, [Stores.key.fetchByName('mykey')?.id]);
      expect(Stores.key.fetchOneRaw(cred!.keyIds.single), isNotNull);
    });

    test('leaves every restored server without PVE', () async {
      final spi = seedSshServer(id: 'srv-1', name: 'pve', host: '10.0.0.1');
      Stores.pve.put(spi.id, const PveConfig(addr: 'https://h:8006'));
      const legacy = LegacySpiData(
        base: Spi(id: 'srv-1', name: 'pve'),
        ssh: SshCredential(ip: '10.0.0.1'),
      );
      final record = json.decode(json.encode(legacy.toJson())) as Map;
      // What that build kept inside `custom`; not read any more.
      record['custom'] = {'pveAddr': 'https://10.0.0.9:8006', 'pvePwd': 'p'};

      final backup = BackupV1.fromJson(
        json.decode(
          json.encode({
            'version': 1,
            'date': '',
            'spis': [record],
            'snippets': [],
            'keys': [],
            'container': {},
            'history': {},
            'settings': null,
            'lastModTime': DateTime.now().millisecondsSinceEpoch,
          }),
        ) as Map<String, dynamic>,
      );
      await backup.merge(force: true);

      expect(Stores.server.fetchOneRaw(spi.id)?.name, 'pve');
      expect(Stores.pve.fetchAll(), isEmpty);
    });
  });

  group('a setting the device does not hold', () {
    test('arrives even when neither side carries a timestamp', () async {
      // Nothing local to protect, so there is nothing for the backup to be
      // older than — but `0 <= 0` read as a tie and dropped the entry, which
      // is every entry of every envelope written without timestamps.
      final backup = BackupV2(
        version: BackupV2.formatVer,
        date: 1,
        spis: const {},
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {},
        settings: const {'timeOut': 11},
      );

      await backup.merge();

      expect(Stores.setting.get<int>('timeOut'), 11);
    });
  });

  group('a restored setting in an older shape', () {
    test('a button row written as indexes reads as the entries it named', () async {
      // A restore does not run the schema migrator, so `EnumNamesMigration`
      // does not see this row — and does not have to. Every read goes through
      // the property's `fromObj`, which takes either shape; the same tolerance
      // a device still on an older build relies on when it syncs one over.
      final backup = BackupV2(
        version: BackupV2.formatVer,
        date: DateTime.now().millisecondsSinceEpoch,
        spis: const {},
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {},
        settings: const {
          'serverBtns': [0, 2],
        },
      );

      await backup.merge(force: true);

      expect(Stores.setting.serverFuncBtns.fetch(), [
        ServerFuncBtn.terminal.name,
        ServerFuncBtn.container.name,
      ]);
    });
  });

  group('a pull that changes nothing', () {
    test('does not stamp every server as edited here', () async {
      final spi = seedSshServer(id: 'srv-1', name: 'web', host: '10.0.0.1');
      Stores.container.put(spi.id, ContainerType.docker, 'tcp://host:2375');
      final before = revOf(spi.id);

      // The same state coming back. It used to delete and reinsert the
      // container rows either way and stamp the server for it, so this device
      // then held the newest copy of everything and its next push overwrote
      // the peer's real edits.
      expect(
        Stores.container.restoreOne(spi.id, const {
          'host_docker': 'tcp://host:2375',
        }),
        isFalse,
      );
      expect(revOf(spi.id), before);
    });

    test('a restore that changes something keeps the timestamp it came with', () async {
      final spi = seedSshServer(id: 'srv-1', name: 'web', host: '10.0.0.1');
      final before = revOf(spi.id);
      await Future<void>.delayed(const Duration(milliseconds: 2));

      // The server merge sets the incoming record's timestamp; the container
      // rows restored under it must not replace that with now.
      expect(
        Stores.container.restoreOne(spi.id, const {
          'host_docker': 'tcp://other:2375',
        }),
        isTrue,
      );
      expect(Stores.container.fetch(spi.id, ContainerType.docker), 'tcp://other:2375');
      expect(revOf(spi.id), before);
    });

    test('leaves a container host this device configured later', () async {
      final fx = sshServerFixture(id: 'srv-1', name: 'web', host: '10.0.0.1');
      final spi = fx.save();
      Stores.container.put(spi.id, ContainerType.docker, 'tcp://local:2375');

      // A backup taken before that, which `merge` correctly declines to apply
      // to the server — and which used to delete the host anyway.
      final backup = BackupV2(
        version: BackupV2.formatVer,
        date: 1,
        spis: {spi.id: encoded(spi)},
        nodes: {for (final n in fx.nodes) n.id: n.toJson()},
        credentials: {for (final c in fx.credentials) c.id: c.toJson()},
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {},
        settings: const {},
      );

      await backup.merge();
      expect(
        Stores.container.fetch(spi.id, ContainerType.docker),
        'tcp://local:2375',
      );
    });
  });

  group('server-ID settings follow reconciled server ids (#2260)', () {
    test(
      'remaps serverOrder and per-server settings across cross-device BackupV2 restores',
      () async {
        // Device B (Android) has older shared servers plus a recently added
        // server under its own generated id (`android-new`).
        final s1 = sshServerFixture(id: 'srv-1', name: 'old-1', host: '10.0.0.1');
        final s2 = sshServerFixture(id: 'srv-2', name: 'old-2', host: '10.0.0.2');
        final localNew = sshServerFixture(
          id: 'android-new',
          name: 'recent-vps',
          host: '10.0.0.9',
        );
        s1.save();
        s2.save();
        localNew.save();
        Stores.setting.serverOrder.put(['srv-1', 'srv-2', 'android-new']);

        final container = ProviderContainer();
        final unbind = AppContainer.bind(container);
        installStoreReload();
        addTearDown(() {
          unbind();
          StoreReload.reload = null;
          container.dispose();
        });
        expect(container.read(serversProvider).serverOrder, [
          'srv-1',
          'srv-2',
          'android-new',
        ]);

        // Device A (macOS) has the same-named recent server under `mac-new`
        // moved to the front of `serverOrder` and exported via WebDAV backup,
        // along with workspace tabs and server-scoped plugin store data.
        final macNew = sshServerFixture(
          id: 'mac-new',
          name: 'recent-vps',
          host: '10.0.0.9',
        );
        final macScopeHash = PluginStore.scopeHashFor('mac-new')!;
        final workspacesJson = jsonEncode([
          const Workspace(
            id: 'ws-1',
            name: 'Default',
            root: WsLeaf('pane-1'),
            panes: {
              'pane-1': WsPane(
                id: 'pane-1',
                activeId: 'tab-1',
                tabs: [
                  WsTab(
                    id: 'tab-1',
                    view: WorkspaceView.term,
                    serverId: 'mac-new',
                  ),
                  WsTab(
                    id: 'tab-2',
                    view: WorkspaceView.status,
                    serverId: 'srv-1',
                  ),
                ],
              ),
            },
            focusId: 'pane-1',
          ).toJson(),
        ]);
        final macBackup = BackupV2(
          version: BackupV2.formatVer,
          date: DateTime.now().millisecondsSinceEpoch,
          spis: {
            for (final fx in [s1, s2, macNew]) fx.spi.id: encoded(fx.spi),
          },
          nodes: {
            for (final fx in [s1, s2, macNew])
              for (final n in fx.nodes) n.id: n.toJson(),
          },
          credentials: {
            for (final fx in [s1, s2, macNew])
              for (final c in fx.credentials) c.id: c.toJson(),
          },
          snippets: const {},
          keys: const {},
          container: const {},
          history: {
            'sftpLastPath': {'mac-new': '/var/log', 'srv-1': '/etc'},
            'workspaces': workspacesJson,
          },
          settings: const {
            'serverOrder': ['mac-new', 'srv-1', 'srv-2'],
            'watchExcludedServerIds': ['mac-new', 'srv-2', 'mac-new'],
            'serverCardMetric': {'mac-new': 'disk', 'srv-1': 'cpu'},
            'serverCardExpandedOverride': {'mac-new': true, 'srv-2': false},
          },
          plugins: {
            'schema': 1,
            'updatedAtMs': 1000,
            'store': {
              'serverbox.demo': {
                'scoped': {
                  macScopeHash: {
                    'prefs': {
                      'pinned': {
                        'v': base64Encode(utf8.encode('yes')),
                        'u': 1000,
                      },
                    },
                  },
                },
              },
            },
          },
        );

        await macBackup.restoreStores(force: true);
        await Future<void>.delayed(Duration.zero);

        expect(Stores.setting.serverOrder.fetch(), [
          'android-new',
          'srv-1',
          'srv-2',
        ]);
        expect(container.read(serversProvider).serverOrder, [
          'android-new',
          'srv-1',
          'srv-2',
        ]);
        expect(Stores.setting.watchExcludedServerIds.fetch(), [
          'android-new',
          'srv-2',
        ]);
        expect(Stores.setting.serverCardMetric.fetch(), {
          'android-new': 'disk',
          'srv-1': 'cpu',
        });
        expect(Stores.setting.serverCardExpandedOverride.fetch(), {
          'android-new': true,
          'srv-2': false,
        });
        expect(Stores.history.sftpLastPath.fetch('android-new'), '/var/log');
        expect(Stores.history.sftpLastPath.fetch('srv-1'), '/etc');
        final restoredWorkspaces =
            jsonDecode(Stores.history.workspaces.fetch()) as List<dynamic>;
        final restoredWs = Workspace.fromJson(
          restoredWorkspaces.single,
          keep: (t) => Stores.server.fetchOne(t.serverId) != null,
        );
        expect(restoredWs, isNotNull);
        expect(
          restoredWs!.panes['pane-1']?.tabs.map((t) => t.serverId),
          ['android-new', 'srv-1'],
        );
        final pluginStore = PluginStore(Directory('${Paths.doc}/plugins'));
        final restoredPluginVal = await pluginStore.get(
          'serverbox.demo',
          'prefs',
          'pinned',
          scope: 'android-new',
        );
        expect(utf8.decode(restoredPluginVal!), 'yes');

        // Restoring a snapshot (`force: false`) where only `serverOrder` has a
        // newer timestamp (`changed.servers == false`) still reloads live state
        // without bumping `routeRevision`.
        final revBefore = container.read(serversProvider).routeRevision;
        final futureTs = DateTime.now().millisecondsSinceEpoch + 60000;
        final reorderOnlyBackup = BackupV2(
          version: BackupV2.formatVer,
          date: futureTs,
          spis: const {},
          nodes: const {},
          credentials: const {},
          snippets: const {},
          keys: const {},
          container: const {},
          history: const {},
          settings: {
            'serverOrder': const ['srv-2', 'android-new', 'srv-1'],
            StoreDefaults.defaultLastUpdateTsKey: {'serverOrder': futureTs},
          },
        );
        await reorderOnlyBackup.restoreStores(force: false);
        await Future<void>.delayed(Duration.zero);

        expect(Stores.setting.serverOrder.fetch(), [
          'srv-2',
          'android-new',
          'srv-1',
        ]);
        expect(container.read(serversProvider).serverOrder, [
          'srv-2',
          'android-new',
          'srv-1',
        ]);
        expect(container.read(serversProvider).routeRevision, revBefore);
      },
    );

    test('canonical server-ID map entries win over colliding remapped aliases', () async {
      final local = sshServerFixture(
        id: 'local-1',
        name: 'recent-vps',
        host: '10.0.0.9',
      );
      local.save();

      final remote = sshServerFixture(
        id: 'remote-1',
        name: 'recent-vps',
        host: '10.0.0.9',
      );
      final backup = BackupV2(
        version: BackupV2.formatVer,
        date: DateTime.now().millisecondsSinceEpoch,
        spis: {remote.spi.id: encoded(remote.spi)},
        nodes: {for (final n in remote.nodes) n.id: n.toJson()},
        credentials: {for (final c in remote.credentials) c.id: c.toJson()},
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {
          'sftpLastPath': {'local-1': '/home/canonical', 'remote-1': '/tmp/old'},
        },
        settings: const {
          'serverOrder': ['remote-1', 'local-1'],
          'serverCardMetric': {'local-1': 'mem', 'remote-1': 'disk'},
        },
      );

      await backup.restoreStores(force: true);

      expect(Stores.setting.serverOrder.fetch(), ['local-1']);
      expect(Stores.setting.serverCardMetric.fetch(), {'local-1': 'mem'});
      expect(Stores.history.sftpLastPath.fetch('local-1'), '/home/canonical');
    });

    test('sudoPassword remap binds lastUpdateTs to the winning source key', () async {
      final local = sshServerFixture(
        id: 'local-1',
        name: 'recent-vps',
        host: '10.0.0.9',
      );
      local.save();
      // Local device holds a sudo password stamped at 4000.
      Stores.sudoPassword.set(
        'local-1',
        'local-pwd',
        updateLastUpdateTsOnSet: false,
      );
      await Stores.sudoPassword.updateLastUpdateTsOf({'local-1': 4000});

      // Backup has live `remote-1` (ts 5000) and a stale tombstone for
      // `local-1` (ts 1000). A `force: false` restore of an id-less server
      // reconciles `remote-1 -> local-1`; the live `remote-1` value must keep
      // its own timestamp (5000 > 4000) rather than inheriting the `local-1`
      // tombstone timestamp (1000).
      final backup = BackupV2(
        version: 2,
        date: 5000,
        spis: {
          'remote-1': {
            ...const LegacySpiData(
              base: Spi(id: 'remote-1', name: 'recent-vps'),
              ssh: SshCredential(ip: '10.0.0.9'),
            ).toJson(),
            'id': null,
          },
        },
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {},
        settings: const {},
        stores: {
          Stores.sudoPassword.name: {
            'remote-1': 'remote-pwd',
            StoreDefaults.defaultLastUpdateTsKey: {
              'remote-1': 5000,
              'local-1': 1000,
            },
          },
        },
      );

      await backup.restoreStores(force: false);

      expect(Stores.sudoPassword.get<String>('local-1'), 'remote-pwd');
      expect(Stores.sudoPassword.lastUpdateTs?['local-1'], 5000);
    });

    test('pre-v53 BackupV2 chains server-ID settings and known-host remapping', () async {
      seedSshServer(id: 'local-1', name: 'recent-vps', host: '10.0.0.9');

      final backup = BackupV2(
        version: 2,
        date: DateTime.now().millisecondsSinceEpoch,
        spis: {
          'remote-1': const LegacySpiData(
            base: Spi(id: 'remote-1', name: 'recent-vps'),
            ssh: SshCredential(ip: '10.0.0.9'),
          ).toJson(),
        },
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {},
        settings: const {
          'serverOrder': ['remote-1'],
          'sshKnownHostFingerprints': {'remote-1::ssh-ed25519': 'SHA256:abc'},
        },
      );

      await backup.restoreStores(force: true);

      expect(Stores.setting.serverOrder.fetch(), ['local-1']);
      final nodeId = SpiRouteQuery.primarySshNodeOf(
        Stores.server.fetchOne('local-1')!,
      )!
          .id;
      expect(
        Stores.setting.sshKnownHostFingerprints.fetch()['$nodeId::ssh-ed25519'],
        'SHA256:abc',
      );
    });

    test('BackupV1 restore remaps serverOrder, snippets, and history onto reconciled local server ids', () async {
      seedSshServer(id: 'local-1', name: 'recent-vps', host: '10.0.0.9');
      seedSshServer(id: 'srv-1', name: 'old-1', host: '10.0.0.1');

      final v1 = BackupV1(
        version: 1,
        date: '',
        spis: const [
          LegacySpiData(
            base: Spi(id: 'remote-1', name: 'recent-vps'),
            ssh: SshCredential(ip: '10.0.0.9'),
          ),
          LegacySpiData(
            base: Spi(id: 'srv-1', name: 'old-1'),
            ssh: SshCredential(ip: '10.0.0.1'),
          ),
        ],
        snippets: const [
          Snippet(
            id: 'snip-1',
            name: 'boot',
            script: 'uptime',
            autoRunOn: ['remote-1', 'srv-1'],
          ),
        ],
        keys: const [],
        container: const {},
        history: {
          'sftpLastPath': const {'remote-1': '/opt/app'},
          'workspaces': jsonEncode([
            const Workspace(
              id: 'ws-1',
              name: 'Main',
              root: WsLeaf('p-1'),
              panes: {
                'p-1': WsPane(
                  id: 'p-1',
                  activeId: 't-1',
                  tabs: [
                    WsTab(
                      id: 't-1',
                      view: WorkspaceView.term,
                      serverId: 'remote-1',
                    ),
                  ],
                ),
              },
              focusId: 'p-1',
            ).toJson(),
          ]),
        },
        settings: const {
          'serverOrder': ['remote-1', 'srv-1'],
        },
        lastModTime: 9999999999999,
      );

      await v1.merge(force: true);

      expect(Stores.setting.serverOrder.fetch(), ['local-1', 'srv-1']);
      expect(
        Stores.snippet.fetchOne('snip-1')?.autoRunOn,
        ['local-1', 'srv-1'],
      );
      expect(Stores.history.sftpLastPath.fetch('local-1'), '/opt/app');
      final wsList =
          jsonDecode(Stores.history.workspaces.fetch()) as List<dynamic>;
      final restoredWs = Workspace.fromJson(
        wsList.single,
        keep: (t) => Stores.server.fetchOne(t.serverId) != null,
      );
      expect(restoredWs, isNotNull);
      expect(
        restoredWs!.panes['p-1']?.tabs.map((t) => t.serverId),
        ['local-1'],
      );
    });
  });
}
