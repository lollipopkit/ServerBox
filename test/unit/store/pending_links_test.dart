/// Records arriving before what they name (a segment sync applies one device's
/// segments, then the next's): what they said is kept, passed on, and linked
/// once the rest is here.
library;

import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart' show Level, LogRecord;
import 'package:server_box/data/model/bmc/bmc_credential.dart';
import 'package:server_box/data/model/bmc/bmc_target.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/port_forward.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/remote_desktop.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/sync_records.dart';

import '../../helpers/test_db.dart';

void main() {
  String h(int offset) => syncStampOf(ms: BigInt.from(1700000000000 + offset), device: BigInt.one);

  /// Applies one op, as a segment of its own.
  Set<String> arrive(String c, String id, int at, Object? d) =>
      EntityRecords.instance.write([(c: c, id: id, h: h(at), d: d)]);

  void key(String id, int at) => arrive('private_key', id, at, PrivateKeyInfo(id: id, name: id, key: 'k').toJson());

  void server(String id, int at) => arrive('server', id, at, {
    'spi': Spi(id: id, name: id).toJson(),
    'container': const <String, Object?>{},
    'pve': null,
  });

  Map<String, dynamic> sent(String c, String id) => (EntityRecords.read(c, id)! as Map).cast<String, dynamic>();

  late Directory dir;
  setUpAll(() async => Paths.doc = (dir = await Directory.systemTemp.createTemp('sb-pending-links-')).path);
  tearDownAll(() => dir.delete(recursive: true));

  setUp(() async {
    await openTestDb();
    await Stores.setting.init();
    await Stores.history.init();
    ServerSyncRecords.install();
  });
  tearDown(closeTestDb);

  group('the keys of a credential', () {
    const cred = SshCredential(id: 'c1', name: 'admin', user: 'root', keyIds: ['k1', 'k2', 'k3']);
    List<String> linked() => (Stores.credential.fetchOne('c1')! as SshCredential).keyIds;

    test('are linked in order as they arrive, and passed on until then', () {
      key('k2', 100);
      arrive('credential', 'c1', 200, cred.toJson());
      expect(linked(), ['k2']);
      expect(sent('credential', 'c1')['keyIds'], ['k1', 'k2', 'k3']);

      expect(EntityRecords.instance.write([
        (c: 'private_key', id: 'k1', h: h(50), d: const PrivateKeyInfo(id: 'k1', name: 'k1', key: 'k').toJson()),
      ]), contains('credential'));
      expect(linked(), ['k1', 'k2']);
      expect(sent('credential', 'c1')['keyIds'], ['k1', 'k2', 'k3']);

      key('k3', 60);
      expect(linked(), ['k1', 'k2', 'k3']);
      expect(PendingRefs.allLinks(SqliteDb.instance, 'credential'), isEmpty);
    });

    test('stay with an edit made here, whose form did not show them', () {
      key('k2', 100);
      arrive('credential', 'c1', 200, cred.toJson());

      final shown = Stores.credential.fetchOne('c1')! as SshCredential;
      Stores.credential.put(shown.copyWith(user: 'admin'));
      expect(sent('credential', 'c1'), containsPair('user', 'admin'));
      expect(sent('credential', 'c1')['keyIds'], ['k1', 'k2', 'k3']);

      // The one shown taken off: the others are still the credential's.
      Stores.credential.put(shown.copyWith(keyIds: const []));
      expect(sent('credential', 'c1')['keyIds'], ['k1', 'k3']);
      key('k1', 50);
      expect(linked(), ['k1']);
    });

    test('are not waited for once deleted', () {
      arrive('private_key', 'k1', 100, null);
      arrive('credential', 'c1', 200, cred.toJson());
      expect(sent('credential', 'c1')['keyIds'], ['k2', 'k3']);
      arrive('private_key', 'k2', 300, null);
      arrive('private_key', 'k3', 301, null);
      expect(sent('credential', 'c1'), isNot(contains('keyIds')));
      expect(PendingRefs.allLinks(SqliteDb.instance, 'credential'), isEmpty);
    });

    test('are what the last op says', () {
      arrive('credential', 'c1', 200, cred.toJson());
      arrive('credential', 'c1', 201, cred.copyWith(keyIds: const []).toJson());
      expect(sent('credential', 'c1'), isNot(contains('keyIds')));
      key('k1', 100);
      expect(linked(), isEmpty);
      arrive('credential', 'c1', 202, null);
      expect(EntityRecords.read('credential', 'c1'), isNull);
    });
  });

  test('a snippet runs on a server that arrives later', () {
    arrive('snippet', 'sn1', 200, const Snippet(id: 'sn1', name: 'up', script: 'uptime', autoRunOn: ['s1', 's2']).toJson());
    server('s2', 100);
    expect(Stores.snippet.fetchOne('sn1')!.autoRunOn, ['s2']);
    expect(sent('snippet', 'sn1')['autoRunOn'], ['s1', 's2']);
    server('s1', 101);
    expect(Stores.snippet.fetchOne('sn1')!.autoRunOn, unorderedEquals(['s1', 's2']));
    expect(PendingRefs.allLinks(SqliteDb.instance, 'snippet'), isEmpty);
  });

  test('a BMC is linked to its account and server when they arrive', () {
    const target = BmcTarget(id: 'b1', name: 'rack', addr: 'https://10.0.0.9', credId: 'bc1', serverId: 's1');
    arrive('bmc_target', 'b1', 200, target.toJson());
    expect(Stores.bmcTarget.fetchOne('b1')!.credId, isNull);
    expect(sent('bmc_target', 'b1'), allOf(containsPair('credId', 'bc1'), containsPair('serverId', 's1')));

    arrive('bmc_credential', 'bc1', 100, const BmcCredential(id: 'bc1', name: 'ops', user: 'u', pwd: 'p').toJson());
    server('s1', 101);
    final linked = Stores.bmcTarget.fetchOne('b1')!;
    expect((linked.credId, linked.serverId), ('bc1', 's1'));
    expect(PendingRefs.allLinks(SqliteDb.instance, 'bmc_target'), isEmpty);

    // Another account picked here is the one it has.
    arrive('bmc_target', 'b1', 300, target.copyWith(credId: 'bc2').toJson());
    Stores.bmcTarget.put(Stores.bmcTarget.fetchOne('b1')!.copyWith(credId: 'bc1'));
    expect(sent('bmc_target', 'b1')['credId'], 'bc1');
  });

  test('a server\'s forwards and desktops wait for it', () {
    final forward = PortForwardConfig(id: 'pf1', serverId: 's1', name: 'web', type: PortForwardType.local, localPort: 8080, remoteHost: 'localhost', remotePort: 80);
    final desktop = RemoteDesktopProfile(id: 'rd1', serverId: 's1', name: 'desk', protocol: RemoteDesktopProtocol.vnc, port: 5900);
    arrive('port_forward', 'pf1', 200, forward.toJson());
    arrive('remote_desktop_profile', 'rd1', 201, desktop.toJson());
    expect(Stores.portForward.fetch(), isEmpty);
    expect(sent('port_forward', 'pf1')['serverId'], 's1');
    expect(sent('remote_desktop_profile', 'rd1')['serverId'], 's1');

    server('s1', 100);
    expect(Stores.portForward.fetch().map((f) => f.id), ['pf1']);
    expect(Stores.remoteDesktop.fetch().map((d) => d.id), ['rd1']);
    // As sent: nothing here has changed them.
    expect(SyncRecorder.stampsOf([('port_forward', 'pf1')]).values, [h(200)]);

    // Of a server deleted here, they are gone with it.
    arrive('server', 's1', 300, null);
    arrive('port_forward', 'pf2', 250, forward.copyWith(id: 'pf2').toJson());
    expect(PendingRefs.allPending(SqliteDb.instance, 'port_forward'), isEmpty);
    expect(Stores.portForward.fetch(), isEmpty);
  });

  test('a record waiting for its parent is not passed on as deleted, nor as it was', () {
    const node = SshNode(id: 'n1', name: 'jump', host: '10.0.0.1', credentialId: 'c1');
    arrive('node', 'n1', 200, node.toJson());
    expect(Stores.node.fetchOneRaw('n1'), isNull);
    expect(sent('node', 'n1'), containsPair('host', '10.0.0.1'));

    arrive('credential', 'c1', 100, const SshCredential(id: 'c1', name: 'a', user: 'root').toJson());
    expect(Stores.node.fetchOneRaw('n1'), isNotNull);

    // A newer one naming a credential not here yet: the row is the older.
    arrive('node', 'n1', 300, node.copyWith(host: '10.0.0.2', credentialId: 'c2').toJson());
    expect((Stores.node.fetchOneRaw('n1')! as SshNode).host, '10.0.0.1');
    expect(sent('node', 'n1'), containsPair('host', '10.0.0.2'));

    // Edited here since: the edit is what stands, also when `c2` arrives.
    Stores.node.put((Stores.node.fetchOneRaw('n1')! as SshNode).copyWith(host: '10.0.0.3'));
    expect(sent('node', 'n1'), containsPair('host', '10.0.0.3'));
    arrive('credential', 'c2', 101, const SshCredential(id: 'c2', name: 'b', user: 'root').toJson());
    expect((Stores.node.fetchOneRaw('n1')! as SshNode).host, '10.0.0.3');
    expect(PendingRefs.allPendingNodes(SqliteDb.instance), isEmpty);
  });

  test('an older pending BMC target does not steal a server or corrupt a newer BMC stamp', () {
    const older = BmcTarget(id: 'b1', name: 'old-rack', addr: 'https://10.0.0.1', serverId: 's1');
    const newer = BmcTarget(id: 'b2', name: 'new-rack', addr: 'https://10.0.0.2', serverId: 's1');
    arrive('bmc_target', 'b1', 200, older.toJson());
    arrive('bmc_target', 'b2', 500, newer.toJson());

    // When s1 arrives, b2 (hlc 500) must hold s1 and keep its own stamp, even if b1 resolves too.
    server('s1', 100);
    expect(Stores.bmcTarget.fetchOne('b2')!.serverId, 's1');
    expect(Stores.bmcTarget.fetchOne('b1')!.serverId, isNull);
    expect(SyncRecorder.stampsOf([('bmc_target', 'b2')]).values, [h(500)]);
  });

  test('a held-deleted server neither accepts orphan forwards nor loops pending links', () {
    server('s1', 100);
    // Mark s1 as held and tombstoned to simulate a server deleted while still referenced.
    SqliteDb.instance.execute('UPDATE server SET held = 1 WHERE id = ?;', ['s1']);
    Stores.server.synced.tombstone('s1');

    final forward = PortForwardConfig(
      id: 'pf-held',
      serverId: 's1',
      name: 'web',
      type: PortForwardType.local,
      localPort: 8080,
      remoteHost: 'localhost',
      remotePort: 80,
    );
    arrive('port_forward', 'pf-held', 200, forward.toJson());
    expect(Stores.portForward.fetch(), isEmpty);
    expect(PendingRefs.allPending(SqliteDb.instance, 'port_forward'), isEmpty);

    // A BMC target with pending serverId pointing at a held server must not loop.
    const target = BmcTarget(id: 'b-held', name: 'rack', addr: 'https://10.0.0.9', serverId: 's1');
    arrive('bmc_target', 'b-held', 210, target.toJson());
    expect(Stores.bmcTarget.fetchOne('b-held')!.serverId, isNull);
    expect(EntityRecords.resolvePendingRefs(), isEmpty);
  });

  test('local deletion drops deleted targets from exported pending links and clears record state', () {
    key('k1', 100);
    const cred = SshCredential(id: 'c1', name: 'admin', user: 'root', keyIds: ['k1', 'k2']);
    arrive('credential', 'c1', 200, cred.toJson());
    expect(sent('credential', 'c1')['keyIds'], ['k1', 'k2']);

    // Delete k1 locally: exported c1 must no longer include k1.
    Stores.key.deleteById('k1');
    expect(sent('credential', 'c1')['keyIds'], ['k2']);

    // Delete c1 locally: its pending links are cleared too.
    Stores.credential.deleteById('c1');
    expect(PendingRefs.allLinks(SqliteDb.instance, 'credential'), isEmpty);
  });

  test('aliased server id resolves deferred port forwards', () {
    // Remote port forward arrives naming remote server id "s-remote".
    final forward = PortForwardConfig(
      id: 'pf-alias',
      serverId: 's-remote',
      name: 'web',
      type: PortForwardType.local,
      localPort: 9090,
      remoteHost: 'localhost',
      remotePort: 80,
    );
    arrive('port_forward', 'pf-alias', 200, forward.toJson());
    expect(Stores.portForward.fetch(), isEmpty);

    // Record an alias mapping "s-remote" -> "s-local" and land "s-local".
    SqliteDb.instance.execute(
      'INSERT INTO sync_state (k, v) VALUES (?, ?);',
      ['alias:server:s-remote', 's-local'],
    );
    server('s-local', 150);
    expect(Stores.portForward.fetch().map((f) => (f.id, f.serverId)), [
      ('pf-alias', 's-local'),
    ]);
    expect(PendingRefs.allPending(SqliteDb.instance, 'port_forward'), isEmpty);
  });

  test('standalone remote desktop profile without serverId syncs directly', () {
    const standalone = RemoteDesktopProfile(
      id: 'rd-direct',
      name: 'direct-rdp',
      protocol: RemoteDesktopProtocol.rdp,
      host: '192.0.2.50',
      port: 3389,
    );
    arrive('remote_desktop_profile', 'rd-direct', 200, standalone.toJson());
    expect(Stores.remoteDesktop.fetch().map((d) => (d.id, d.serverId)), [
      ('rd-direct', null),
    ]);
    expect(
      PendingRefs.allPending(SqliteDb.instance, 'remote_desktop_profile'),
      isEmpty,
    );
  });

  group('PendingRefs corrupt JSON and store helper resilience', () {
    test(
      'survives corrupt JSON and wrong types across all PendingRefs readers while preserving valid siblings',
      () {
        final warnings = <LogRecord>[];
        final sub = Loggers.app.onRecord.listen((r) {
          if (r.level >= Level.WARNING) warnings.add(r);
        });
        addTearDown(sub.cancel);

        final db = SqliteDb.instance;
        void putRaw(String key, String raw) => db.execute(
          'INSERT INTO sync_state (k, v) VALUES (?, ?) '
          'ON CONFLICT (k) DO UPDATE SET v = excluded.v;',
          [key, raw],
        );

        // Legacy jump servers previously used unguarded jsonDecode.
        PendingRefs.setLegacyJumpServer(db, 's-ok', {'h': 'h1', 'spi': {}});
        putRaw('${PendingRefs.legacyJumpServerPrefix}s-bad', '{not-json');
        putRaw('${PendingRefs.legacyJumpServerPrefix}s-list', '[1, 2]');
        expect(PendingRefs.allLegacyJumpServers(db).keys, ['s-ok']);

        // Node via & cred pending refs (including wrong field type).
        PendingRefs.setNodeVia(db, 'n-ok', 'hop-1');
        putRaw('${PendingRefs.nodeViaPrefix}n-bad', '{broken');
        putRaw('${PendingRefs.nodeViaPrefix}n-type', '{"targetId": 42}');
        expect(Stores.node.pendingViaOf('n-ok'), 'hop-1');
        expect(Stores.node.pendingViaOf('n-bad'), isNull);
        expect(Stores.node.pendingViaOf('n-type'), isNull);
        expect(Stores.node.allPendingVias(), {'n-ok': 'hop-1'});

        PendingRefs.setNodeCred(db, 'n-ok', 'cred-1');
        putRaw('${PendingRefs.nodeCredPrefix}n-bad', '{broken');
        putRaw('${PendingRefs.nodeCredPrefix}n-type', '{"targetId": 99}');
        expect(Stores.node.pendingCredOf('n-ok'), 'cred-1');
        expect(Stores.node.pendingCredOf('n-bad'), isNull);
        expect(Stores.node.pendingCredOf('n-type'), isNull);
        expect(Stores.node.allPendingCreds(), {'n-ok': 'cred-1'});

        // Server routes pending refs.
        PendingRefs.setServerRoutes(db, 's-ok', const [
          PendingServerRoute(ord: 0, nodeId: 'n1', enabled: true),
        ]);
        putRaw('${PendingRefs.serverRoutePrefix}s-bad', '{broken');
        putRaw(
          '${PendingRefs.serverRoutePrefix}s-type',
          '[{"ord": "not-a-num", "nodeId": 123}]',
        );
        expect(PendingRefs.serverRoutesOf(db, 's-bad'), isEmpty);
        expect(PendingRefs.serverRoutesOf(db, 's-type'), isEmpty);
        expect(PendingRefs.allServerRoutes(db).keys, ['s-ok']);

        // Pending links and pending records.
        PendingRefs.setLinks(db, 'snippet', 'sn-ok', const {
          'autoRunOn': ['s1'],
        });
        putRaw('pending_ref:links:snippet:sn-bad', '{broken');
        putRaw('pending_ref:links:snippet:sn-type', '["wrong"]');
        expect(PendingRefs.linksOf(db, 'snippet', 'sn-bad'), isEmpty);
        expect(PendingRefs.allLinks(db, 'snippet').keys, ['sn-ok']);

        PendingRefs.setPendingNode(db, 'pn-ok', const {'id': 'pn-ok', 'kind': 'ssh'});
        putRaw('${PendingRefs.pendingNodePrefix}pn-bad', '{broken');
        putRaw('${PendingRefs.pendingNodePrefix}pn-type', '{"data": "not-a-map"}');
        expect(PendingRefs.allPendingNodes(db).keys, ['pn-ok']);

        expect(warnings.length, greaterThanOrEqualTo(10));
      },
    );

    test('EntityStore raw ID, held, and owned collision helpers avoid raw SQL at callers', () {
      server('s1', 100);
      expect(Stores.server.hasRawId('s1'), isTrue);
      expect(Stores.server.isHeld('s1'), isFalse);

      HeldRows.markHeld(SqliteDb.instance, 'server', 's1');
      Stores.server.dropCache();
      expect(Stores.server.fetchOneRaw('s1'), isNull);
      expect(Stores.server.hasRawId('s1'), isTrue);
      expect(Stores.server.isHeld('s1'), isTrue);

      final fresh = Stores.server.generateFreshId(exclude: {'s1'});
      expect(fresh, isNot('s1'));
      expect(Stores.server.hasRawId(fresh), isFalse);

      PendingRefs.setPendingNode(SqliteDb.instance, 'n-pending', const {'id': 'n-pending'});
      expect(
        Stores.node.collidesForOwned(
          'n-pending',
          ownerServerId: 's2',
          kind: NodeKind.ssh,
        ),
        isTrue,
      );
      expect(
        Stores.node.collidesForOwned(
          'n-free',
          ownerServerId: 's2',
          kind: NodeKind.ssh,
        ),
        isFalse,
      );
    });
  });
}
