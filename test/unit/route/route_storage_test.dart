import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/route/route_ids.dart';
import 'package:server_box/data/model/server/monitor/monitor_http_credential.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/ssh_credential.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/node_cleanup.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/store_hooks.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/sync_records.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

void main() {
  setUp(() async {
    await openTestDb();
  });

  tearDown(() async {
    await closeTestDb();
  });

  test('composite foreign key refuses a node pointing at a wrong credential kind', () {
    final db = SqliteDb.instance;
    db.execute("INSERT INTO server (id, name) VALUES ('s1', 'srv');");
    db.execute(
      'INSERT INTO credential (id, kind, owner_server_id, pwd) '
      "VALUES ('c-mon', 'monitor', 's1', 'pw');",
    );

    // Trying to insert an SshNode referencing a Monitor credential must fail
    // the composite FK (credential_id, credential_kind) -> credential(id, kind).
    expect(
      () => db.execute(
        'INSERT INTO node (id, kind, owner_server_id, host, port, credential_id, credential_kind) '
        "VALUES ('n1', 'ssh', 's1', '10.0.0.1', 22, 'c-mon', 'ssh');",
      ),
      throwsA(isA<SqliteException>()),
    );

    // And trying to set credential_kind = 'monitor' on kind = 'ssh' fails CHECK.
    expect(
      () => db.execute(
        'INSERT INTO node (id, kind, owner_server_id, host, port, credential_id, credential_kind) '
        "VALUES ('n1', 'ssh', 's1', '10.0.0.1', 22, 'c-mon', 'monitor');",
      ),
      throwsA(isA<SqliteException>()),
    );
  });

  test('deferred foreign keys allow unordered cleanup inside one transaction and enforce commit integrity', () {
    final db = SqliteDb.instance;
    db.execute("INSERT INTO server (id, name) VALUES ('s1', 'srv');");
    db.execute(
      'INSERT INTO credential (id, kind, owner_server_id, user) '
      "VALUES ('c1', 'ssh', 's1', 'root');",
    );
    db.execute(
      'INSERT INTO node (id, kind, owner_server_id, host, port, credential_id, credential_kind) '
      "VALUES ('n1', 'ssh', 's1', '10.0.0.1', 22, 'c1', 'ssh');",
    );
    db.execute(
      'INSERT INTO server_route (server_id, ord, node_id, enabled) '
      "VALUES ('s1', 0, 'n1', 1);",
    );

    // Deleting credential -> node -> route in reverse dependency order succeeds
    // within a single transaction because the FKs are DEFERRABLE INITIALLY DEFERRED.
    SqliteStore.transact(() {
      db.execute("DELETE FROM credential WHERE id = 'c1';");
      db.execute("DELETE FROM node WHERE id = 'n1';");
      db.execute("DELETE FROM server_route WHERE server_id = 's1';");
    });
    expect(db.select('SELECT * FROM node;'), isEmpty);

    // Deleting a referenced shared node without clearing its references fails at commit.
    db.execute(
      "INSERT INTO credential (id, kind, name, user) VALUES ('c-sh', 'ssh', 'Shared', 'root');",
    );
    db.execute(
      'INSERT INTO node (id, kind, name, host, port, credential_id, credential_kind) '
      "VALUES ('n-sh', 'ssh', 'Bastion', '10.0.0.2', 22, 'c-sh', 'ssh');",
    );
    db.execute(
      'INSERT INTO server_route (server_id, ord, node_id, enabled) '
      "VALUES ('s1', 0, 'n-sh', 1);",
    );
    expect(
      () => SqliteStore.transact(() {
        db.execute("DELETE FROM node WHERE id = 'n-sh';");
      }),
      throwsA(isA<SqliteException>()),
    );
  });

  test('saveWithOwned deletes unreferenced owned nodes/credentials and writes tombstones', () {
    const c1 = SshCredential(id: 'c1', ownerServerId: 's1', user: 'root');
    const c2 = SshCredential(id: 'c2', ownerServerId: 's1', user: 'ops');
    const n1 = SshNode(
      id: 'n1',
      ownerServerId: 's1',
      host: '10.0.0.1',
      credentialId: 'c1',
    );
    const n2 = SshNode(
      id: 'n2',
      ownerServerId: 's1',
      host: '10.0.0.2',
      credentialId: 'c2',
    );

    Stores.server.saveWithOwned(
      const Spi(
        id: 's1',
        name: 'srv',
        routes: [ServerRoute(nodeId: 'n1'), ServerRoute(nodeId: 'n2')],
      ),
      commit: OwnedRouteCommit(
        credentials: const [c1, c2],
        nodes: const [n1, n2],
      ),
    );
    expect(Stores.node.fetchOwnedBy('s1'), hasLength(2));
    expect(Stores.credential.fetchOwnedBy('s1'), hasLength(2));

    // Drop n2 from routes -> n2 and c2 are purged with individual tombstones.
    Stores.server.saveWithOwned(
      const Spi(
        id: 's1',
        name: 'srv',
        routes: [ServerRoute(nodeId: 'n1')],
      ),
      commit: OwnedRouteCommit(
        credentials: const [c1],
        nodes: const [n1],
      ),
    );
    expect(Stores.node.fetchOneRaw('n2'), isNull);
    expect(Stores.credential.fetchOneRaw('c2'), isNull);
    expect(Stores.node.tombstonedIds, contains('n2'));
    expect(Stores.credential.tombstonedIds, contains('c2'));
  });

  test('deleting a server removes the transitive via closure across dependent servers with individual tombstones', () {
    // Chain: C (N_C via N_B) -> B (N_B via N_A, plus a fallback direct N_B2) -> A (N_A)
    Stores.server.saveWithOwned(
      const Spi(id: 'A', name: 'A', routes: [ServerRoute(nodeId: 'N_A')]),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'C_A', ownerServerId: 'A', user: 'root'),
        ],
        nodes: const [
          SshNode(
            id: 'N_A',
            ownerServerId: 'A',
            host: '10.0.0.1',
            credentialId: 'C_A',
          ),
        ],
      ),
    );
    Stores.server.saveWithOwned(
      const Spi(
        id: 'B',
        name: 'B',
        routes: [ServerRoute(nodeId: 'N_B'), ServerRoute(nodeId: 'N_B_direct')],
      ),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'C_B', ownerServerId: 'B', user: 'root'),
        ],
        nodes: const [
          SshNode(
            id: 'N_B',
            ownerServerId: 'B',
            host: '10.0.0.2',
            credentialId: 'C_B',
            via: 'N_A',
          ),
          SshNode(
            id: 'N_B_direct',
            ownerServerId: 'B',
            host: '10.0.0.20',
            credentialId: 'C_B',
          ),
        ],
      ),
    );
    Stores.server.saveWithOwned(
      const Spi(id: 'C', name: 'C', routes: [ServerRoute(nodeId: 'N_C')]),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'C_C', ownerServerId: 'C', user: 'root'),
        ],
        nodes: const [
          SshNode(
            id: 'N_C',
            ownerServerId: 'C',
            host: '10.0.0.3',
            credentialId: 'C_C',
            via: 'N_B',
          ),
        ],
      ),
    );

    final impact = Stores.server.dependantsOf('A');
    expect(impact.affectedServerIds, unorderedEquals(['B', 'C']));
    expect(impact.serversLeftWithoutEnabledRoute, {'C'});

    Stores.server.deleteById('A');

    // A, N_A, C_A, N_B, N_C, C_C are all deleted and individually tombstoned.
    expect(Stores.server.fetchOneRaw('A'), isNull);
    expect(Stores.node.fetchOneRaw('N_A'), isNull);
    expect(Stores.node.fetchOneRaw('N_B'), isNull);
    expect(Stores.node.fetchOneRaw('N_C'), isNull);
    expect(Stores.credential.fetchOneRaw('C_A'), isNull);
    expect(Stores.credential.fetchOneRaw('C_C'), isNull);

    expect(Stores.server.tombstonedIds, contains('A'));
    expect(
      Stores.node.tombstonedIds,
      containsAll(['N_A', 'N_B', 'N_C']),
    );
    expect(Stores.credential.tombstonedIds, containsAll(['C_A', 'C_C']));

    // B retains its direct route and C_B; C remains with no routes.
    final b = Stores.server.fetchOneRaw('B')!;
    expect(b.routes, [const ServerRoute(nodeId: 'N_B_direct')]);
    expect(Stores.credential.fetchOneRaw('C_B'), isNotNull);

    final c = Stores.server.fetchOneRaw('C')!;
    expect(c.routes, isEmpty);
  });

  test('promoteToShared promotes the node, its credential, and its via closure in one transaction', () {
    Stores.tailscaleAccount.put(const TailscaleAccount(id: 't1', name: 'home'));
    Stores.server.saveWithOwned(
      const Spi(id: 's1', name: 'srv', routes: [ServerRoute(nodeId: 'n-ssh')]),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'c-ssh', ownerServerId: 's1', user: 'alice'),
        ],
        nodes: const [
          TailscaleNode(id: 'n-ts', ownerServerId: 's1', accountId: 't1'),
          SshNode(
            id: 'n-ssh',
            ownerServerId: 's1',
            host: '100.64.0.5',
            port: 2222,
            credentialId: 'c-ssh',
            via: 'n-ts',
          ),
        ],
      ),
    );

    final promoted = Stores.node.promoteToShared('n-ssh');
    expect(promoted.id, 'n-ssh');
    expect(promoted.isShared, isTrue);
    expect(promoted.name, 'alice@100.64.0.5:2222');

    final promotedTs = Stores.node.fetchOneRaw('n-ts')!;
    expect(promotedTs.isShared, isTrue);
    expect(promotedTs.name, 'home');

    final promotedCred = Stores.credential.fetchOneRaw('c-ssh')!;
    expect(promotedCred.isShared, isTrue);
    expect(promotedCred.name, 'alice');

    // Deleting s1 afterwards must NOT delete the promoted objects.
    Stores.server.deleteById('s1');
    expect(Stores.node.fetchOneRaw('n-ssh'), isNotNull);
    expect(Stores.node.fetchOneRaw('n-ts'), isNotNull);
    expect(Stores.credential.fetchOneRaw('c-ssh'), isNotNull);
  });

  test('partial unique index allows creating a new shared object with the same name as a held row', () {
    final db = SqliteDb.instance;
    const orig = ProxyNode(
      id: 'p-old',
      name: 'Office',
      type: ProxyType.socks5,
      host: '10.0.0.1',
      port: 1080,
    );
    Stores.node.put(orig);

    // Mark p-old as held (simulating a tombstoned-while-referenced row).
    HeldRows.markHeld(db, 'node', 'p-old');
    Stores.node.dropCache();
    expect(Stores.node.fetchOneRaw('p-old'), isNull);

    // Creating a new shared node named "Office" succeeds without UNIQUE violation.
    const replacement = ProxyNode(
      id: 'p-new',
      name: 'Office',
      type: ProxyType.socks5,
      host: '10.0.0.2',
      port: 1080,
    );
    Stores.node.put(replacement);
    expect(Stores.node.fetchByName('Office')?.id, 'p-new');

    // Purging unreferenced held rows cleans up p-old while keeping p-new.
    final purged = HeldRows.purgeUnreferenced(db);
    expect(purged, contains('node'));
    expect(db.select("SELECT id FROM node WHERE id = 'p-old';"), isEmpty);
    expect(Stores.node.fetchOneRaw('p-new')?.name, 'Office');
  });

  test('pure route reorder and SshUsage Mosh disable persist cleanly on stored Spi', () {
    Stores.server.saveLegacy(
      const LegacySpiData(
        base: Spi(id: 's-dual', name: 'Dual'),
        ssh: LegacySshCredential(
          ip: '10.0.0.1',
          alterUrl: 'root@10.0.0.2:22',
          moshEnabled: true,
        ),
      ),
    );
    final stored = Stores.server.fetchOneRaw('s-dual')!;
    expect(stored.routes, hasLength(2));
    expect(stored.sshUsage?.moshEnabled, isTrue);

    final reversed = [stored.routes[1], stored.routes[0]];
    Stores.server.put(stored.copyWith(routes: reversed));
    final afterReorder = Stores.server.fetchOneRaw('s-dual')!;
    expect(afterReorder.routes, reversed);

    Stores.server.put(
      afterReorder.copyWith(
        sshUsage: afterReorder.sshUsage?.copyWith(moshEnabled: false),
      ),
    );
    final afterDisable = Stores.server.fetchOneRaw('s-dual')!;
    expect(afterDisable.sshUsage?.moshEnabled ?? false, isFalse);
  });

  group('host keys across a lift (#2107)', () {
    const fp = 'SHA256:ZGlyZWN0';
    Map<String, String> known() => Stores.setting.sshKnownHostFingerprints.get();

    /// Waits for every host key write queued so far.
    Future<void> settled() => forgetHostKey('');

    test('a key accepted for an id no server has stays under it', () async {
      await persistHostKeyFingerprint('adhoc::ssh-ed25519', fp);
      expect(known(), {'adhoc::ssh-ed25519': fp});
    });

    test('a legacy save that changes the way in keeps the host keys', () async {
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 'j', name: 'j'),
          ssh: LegacySshCredential(ip: '10.0.0.9'),
        ),
      );
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's', name: 's'),
          ssh: LegacySshCredential(ip: '10.0.0.1'),
        ),
      );
      final direct = RouteIds.sshNode('s');
      Stores.setting.sshKnownHostFingerprints.put({'$direct::ssh-ed25519': fp});

      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's', name: 's'),
          ssh: LegacySshCredential(ip: '10.0.0.1', jumpIds: ['j']),
        ),
      );
      await settled();

      final viaJump = RouteIds.sshNode('s', via: RouteIds.sshNode('j'));
      expect(Stores.server.sshNodeAddressesOf('s').keys.toList(), [viaJump]);
      expect(known(), {'$viaJump::ssh-ed25519': fp});
    });

    test('forgetting a server\'s key takes it from each of its nodes', () async {
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's', name: 's'),
          ssh: LegacySshCredential(ip: '10.0.0.1', alterUrl: 'root@a.example.com:22'),
        ),
      );
      await persistHostKeyFingerprint('${RouteIds.sshNode('s')}::ssh-ed25519', fp);
      await persistHostKeyFingerprint('${RouteIds.sshNodeAlt('s')}::ssh-ed25519', fp);
      await forgetHostKeysOf(Stores.server.sshNodeAddressesOf('s').keys.toSet(), keyType: 'ssh-ed25519');
      expect(known(), isEmpty);
    });

    test('dropping the alterUrl forgets its keys and pins nothing on the ip', () async {
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's', name: 's'),
          ssh: LegacySshCredential(ip: '10.0.0.1', alterUrl: 'root@a.example.com:22'),
        ),
      );
      final primary = RouteIds.sshNode('s');
      Stores.setting.sshKnownHostFingerprints.put({
        '$primary::ssh-ed25519': fp,
        '${RouteIds.sshNodeAlt('s')}::ecdsa-sha2-nistp256': 'SHA256:YWx0',
      });
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's', name: 's'),
          ssh: LegacySshCredential(ip: '10.0.0.1'),
        ),
      );
      await settled();
      expect(known(), {'$primary::ssh-ed25519': fp});
    });

    test('a save rolled back moves no host key', () async {
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's', name: 's'),
          ssh: LegacySshCredential(ip: '10.0.0.1'),
        ),
      );
      final direct = RouteIds.sshNode('s');
      Stores.setting.sshKnownHostFingerprints.put({'$direct::ssh-ed25519': fp});
      expect(
        () => Stores.server.saveLegacy(
          const LegacySpiData(
            base: Spi(id: 's', name: 's'),
            ssh: LegacySshCredential(ip: '10.0.0.1', proxyId: 'p-missing'),
          ),
        ),
        throwsA(anything),
      );
      await settled();
      expect(known(), {'$direct::ssh-ed25519': fp});
    });

    test('a legacy save that removes SSH forgets its host keys', () async {
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's', name: 's'),
          ssh: LegacySshCredential(ip: '10.0.0.1'),
          monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.1:3770'),
        ),
      );
      Stores.setting.sshKnownHostFingerprints.put({
        '${RouteIds.sshNode('s')}::ssh-ed25519': fp,
      });
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's', name: 's'),
          monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.1:3770'),
        ),
      );
      await settled();
      expect(known(), isEmpty);
    });

    test('a legacy save never deletes host keys of a surviving shared or hop SSH node', () async {
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's1', name: 's1'),
          ssh: LegacySshCredential(ip: '10.0.0.1'),
        ),
      );
      final sharedNodeId = RouteIds.sshNode('s1');
      Stores.node.promoteToShared(sharedNodeId, names: {sharedNodeId: 'SharedEdge'});
      Stores.setting.sshKnownHostFingerprints.put({
        '$sharedNodeId::ssh-ed25519': fp,
      });

      // s1 switches away from the promoted shared node (to a different IP via jump).
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 'j', name: 'j'),
          ssh: LegacySshCredential(ip: '10.0.0.9'),
        ),
      );
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 's1', name: 's1'),
          ssh: LegacySshCredential(ip: '10.0.0.2', jumpIds: ['j']),
        ),
      );
      await settled();
      // Shared node still exists and must retain its host key.
      expect(known()['$sharedNodeId::ssh-ed25519'], fp);

      // Owned node still referenced by another server's via must also keep its host key.
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 'b', name: 'b'),
          ssh: LegacySshCredential(ip: '10.0.0.50'),
        ),
      );
      final bastionNode = RouteIds.sshNode('b');
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 'target', name: 'target'),
          ssh: LegacySshCredential(ip: '10.0.0.60', jumpIds: ['b']),
        ),
      );
      Stores.setting.sshKnownHostFingerprints.put({
        ...known(),
        '$bastionNode::ssh-ed25519': fp,
      });
      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 'b', name: 'b'),
          ssh: LegacySshCredential(ip: '10.0.0.51', jumpIds: ['j']),
        ),
      );
      await settled();
      expect(Stores.node.fetchOneRaw(bastionNode), isNotNull);
      expect(known()['$bastionNode::ssh-ed25519'], fp);
    });
  });

  test('a legacy save clears stale pending node via even when node fields match', () {
    Stores.server.saveLegacy(
      const LegacySpiData(
        base: Spi(id: 's', name: 's'),
        ssh: LegacySshCredential(ip: '10.0.0.1'),
      ),
    );
    final nodeId = RouteIds.sshNode('s');
    PendingRefs.setNodeVia(SqliteDb.instance, nodeId, 'missing-proxy');
    expect(PendingRefs.nodeViaOf(SqliteDb.instance, nodeId), 'missing-proxy');

    // Saving the server as direct (same node fields, no proxy) must clear the pending via.
    Stores.server.saveLegacy(
      const LegacySpiData(
        base: Spi(id: 's', name: 's'),
        ssh: LegacySshCredential(ip: '10.0.0.1'),
      ),
    );
    expect(PendingRefs.nodeViaOf(SqliteDb.instance, nodeId), isNull);
  });

  test('a re-lift stamps only the rows it changed', () {
    Stores.server.saveLegacy(
      const LegacySpiData(
        base: Spi(id: 's', name: 's'),
        ssh: LegacySshCredential(ip: '10.0.0.1'),
        monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.1:3770', pwd: 'a'),
      ),
    );
    Map<String, int> revs(String table) => {
      for (final r in Stores.server.db.select('SELECT id, rev FROM $table;'))
        r['id'] as String: r['rev'] as int,
    };
    final nodesBefore = revs('node');
    final credsBefore = revs('credential');

    Stores.server.saveLegacy(
      const LegacySpiData(
        base: Spi(id: 's', name: 's'),
        ssh: LegacySshCredential(ip: '10.0.0.1'),
        monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.1:3770', pwd: 'b'),
      ),
    );

    expect(revs('node'), nodesBefore);
    final credsAfter = revs('credential');
    expect(credsAfter[RouteIds.sshCredential('s')], credsBefore[RouteIds.sshCredential('s')]);
    expect(
      credsAfter[RouteIds.monitorCredential('s')],
      greaterThan(credsBefore[RouteIds.monitorCredential('s')]!),
    );
  });

  test('promoteToShared promotes a shared owned credential once along a via chain and preview matches', () {
    Stores.server.saveWithOwned(
      const Spi(id: 's1', name: 'srv', routes: [ServerRoute(nodeId: 'n-dst')]),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'c-shared-chain', ownerServerId: 's1', user: 'ops'),
        ],
        nodes: const [
          SshNode(
            id: 'n-hop',
            ownerServerId: 's1',
            host: '10.0.0.1',
            port: 22,
            credentialId: 'c-shared-chain',
          ),
          SshNode(
            id: 'n-dst',
            ownerServerId: 's1',
            host: '10.0.0.2',
            port: 22,
            credentialId: 'c-shared-chain',
            via: 'n-hop',
          ),
        ],
      ),
    );

    final preview = Stores.node.promotePreview('n-dst');
    expect(preview.where((p) => p.isCredential).map((p) => p.id), ['c-shared-chain']);
    expect(preview.where((p) => !p.isCredential).map((p) => p.id), ['n-hop', 'n-dst']);

    Stores.node.promoteToShared('n-dst');
    // The single credential must keep name 'ops' rather than being re-promoted as 'ops (2)'.
    final cred = Stores.credential.fetchOneRaw('c-shared-chain')!;
    expect(cred.isShared, isTrue);
    expect(cred.name, 'ops');
    expect(Stores.node.fetchOneRaw('n-hop')!.isShared, isTrue);
    expect(Stores.node.fetchOneRaw('n-dst')!.isShared, isTrue);
  });

  test('shared credential and shared node refuse deletion while referenced and succeed once detached', () {
    Stores.credential.put(const SshCredential(id: 'c-sh', name: 'Ops', user: 'ops'));
    Stores.node.put(
      const SshNode(
        id: 'n-sh',
        name: 'Bastion',
        host: '1.2.3.4',
        port: 22,
        credentialId: 'c-sh',
      ),
    );
    Stores.server.saveWithOwned(
      const Spi(id: 's1', name: 'App', routes: [ServerRoute(nodeId: 'n-app')]),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'c-app', ownerServerId: 's1', user: 'root'),
        ],
        nodes: const [
          SshNode(
            id: 'n-app',
            ownerServerId: 's1',
            host: '10.0.0.5',
            port: 22,
            credentialId: 'c-app',
            via: 'n-sh',
          ),
        ],
      ),
    );

    expect(
      () => Stores.credential.deleteById('c-sh'),
      throwsA(
        isA<SharedObjectInUseException>()
            .having((e) => e.referencingNodeIds, 'nodes', contains('n-sh'))
            .having((e) => e.affectedServerIds, 'servers', contains('s1')),
      ),
    );
    expect(
      () => Stores.node.deleteById('n-sh'),
      throwsA(
        isA<SharedObjectInUseException>()
            .having((e) => e.affectedServerIds, 'servers', contains('s1')),
      ),
    );

    Stores.server.deleteById('s1');
    // n-sh still references c-sh, so deleting c-sh is still refused.
    expect(
      () => Stores.credential.deleteById('c-sh'),
      throwsA(
        isA<SharedObjectInUseException>()
            .having((e) => e.referencingNodeIds, 'nodes', contains('n-sh')),
      ),
    );
    Stores.node.deleteById('n-sh');
    Stores.credential.deleteById('c-sh');
    expect(Stores.node.fetchOneRaw('n-sh'), isNull);
    expect(Stores.credential.fetchOneRaw('c-sh'), isNull);
  });

  test('PrivateKeyStore.dependantsOf reports references and deleteById stamps affected credentials', () {
    Stores.key.put(const PrivateKeyInfo(id: 'k1', name: 'Deploy', key: 'PEM'));
    Stores.credential.put(
      const SshCredential(id: 'c-sh', name: 'SharedSSH', user: 'ops', keyIds: ['k1']),
    );
    Stores.server.saveWithOwned(
      const Spi(id: 's1', name: 'App', routes: [ServerRoute(nodeId: 'n1')]),
      commit: OwnedRouteCommit(
        nodes: const [
          SshNode(
            id: 'n1',
            ownerServerId: 's1',
            host: '10.0.0.5',
            port: 22,
            credentialId: 'c-sh',
          ),
        ],
      ),
    );

    final impact = Stores.key.dependantsOf('k1');
    expect(impact.credentialIds, {'c-sh'});
    expect(impact.sharedCredentialIds, {'c-sh'});
    expect(impact.affectedServerIds, {'s1'});

    final revBefore = Stores.credential.db
        .select("SELECT rev FROM credential WHERE id = 'c-sh';")
        .single['rev'] as int;

    Stores.key.deleteById('k1');

    final revAfter = Stores.credential.db
        .select("SELECT rev FROM credential WHERE id = 'c-sh';")
        .single['rev'] as int;
    expect(revAfter, greaterThan(revBefore));
    expect((Stores.credential.fetchOneRaw('c-sh') as SshCredential).keyIds, isEmpty);
  });

  test('ServerStore.dependantsOfMany computes batch transitive dependants excluding deleted servers', () {
    Stores.server.saveWithOwned(
      const Spi(id: 'A', name: 'A', routes: [ServerRoute(nodeId: 'nA')]),
      commit: OwnedRouteCommit(
        credentials: const [SshCredential(id: 'cA', ownerServerId: 'A', user: 'root')],
        nodes: const [
          SshNode(id: 'nA', ownerServerId: 'A', host: '1.1.1.1', port: 22, credentialId: 'cA'),
        ],
      ),
    );
    Stores.server.saveWithOwned(
      const Spi(id: 'B', name: 'B', routes: [ServerRoute(nodeId: 'nB')]),
      commit: OwnedRouteCommit(
        credentials: const [SshCredential(id: 'cB', ownerServerId: 'B', user: 'root')],
        nodes: const [
          SshNode(id: 'nB', ownerServerId: 'B', host: '10.0.0.2', port: 22, credentialId: 'cB', via: 'nA'),
        ],
      ),
    );
    Stores.server.saveWithOwned(
      const Spi(id: 'C', name: 'C', routes: [ServerRoute(nodeId: 'nC')]),
      commit: OwnedRouteCommit(
        credentials: const [SshCredential(id: 'cC', ownerServerId: 'C', user: 'root')],
        nodes: const [
          SshNode(id: 'nC', ownerServerId: 'C', host: '10.0.0.3', port: 22, credentialId: 'cC', via: 'nB'),
        ],
      ),
    );

    final impactA = Stores.server.dependantsOfMany(['A']);
    expect(impactA.affectedServerIds, {'B', 'C'});
    expect(impactA.serversLeftWithoutEnabledRoute, {'B', 'C'});

    final impactAB = Stores.server.dependantsOfMany(['A', 'B']);
    expect(impactAB.affectedServerIds, {'C'});
    expect(impactAB.serversLeftWithoutEnabledRoute, {'C'});
  });

  test('deleting shared credential/node/Tailscale account referenced only by held server marks held instead of FK error', () {
    Stores.tailscaleAccount.put(
      const TailscaleAccount(id: 'ts-h', name: 'HeldNet'),
    );
    final tsNode = Stores.node.ensureTailscaleNode('ts-h', accountName: 'HeldNet');
    Stores.credential.put(
      const SshCredential(id: 'c-h', name: 'HeldCred', user: 'root'),
    );
    Stores.node.put(
      SshNode(
        id: 'n-h',
        name: 'HeldJump',
        host: '10.0.0.9',
        port: 22,
        credentialId: 'c-h',
        via: tsNode.id,
      ),
    );
    Stores.server.saveWithOwned(
      const Spi(id: 's-held', name: 'HeldSrv', routes: [ServerRoute(nodeId: 'n-own')]),
      commit: OwnedRouteCommit(
        nodes: const [
          SshNode(
            id: 'n-own',
            ownerServerId: 's-held',
            host: '10.0.0.10',
            port: 22,
            credentialId: 'c-h',
            via: 'n-h',
          ),
        ],
      ),
    );
    // Mark the server row held so its owned node is inactive yet physically present.
    HeldRows.markHeld(Stores.server.db, 'server', 's-held');
    Stores.server.invalidate();
    Stores.node.invalidate();

    // Active impact must ignore the held server's owned node.
    expect(Stores.node.deleteImpact('n-h').referencingNodeIds, isEmpty);
    expect(Stores.node.deleteImpact('n-h').affectedServerIds, isEmpty);

    // Deleting n-h must mark it held (not crash with FK error).
    Stores.node.deleteById('n-h');
    expect(Stores.node.fetchOneRaw('n-h'), isNull);
    expect(HeldRows.heldIds(Stores.node.db, 'node'), contains('n-h'));

    // Deleting c-h must mark it held because held n-h / held-server n-own still point at it.
    expect(Stores.credential.deleteImpact('c-h').referencingNodeIds, isEmpty);
    Stores.credential.deleteById('c-h');
    expect(Stores.credential.fetchOneRaw('c-h'), isNull);
    expect(HeldRows.heldIds(Stores.credential.db, 'credential'), contains('c-h'));

    // Deleting ts-h must mark tsNode + ts-h held instead of crashing.
    expect(Stores.tailscaleAccount.deleteImpact('ts-h').referencingNodeIds, isEmpty);
    Stores.tailscaleAccount.deleteById('ts-h');
    expect(Stores.tailscaleAccount.fetchOne('ts-h'), isNull);
    expect(HeldRows.heldIds(Stores.node.db, 'node'), contains(tsNode.id));
    expect(
      HeldRows.heldIds(Stores.tailscaleAccount.db, 'tailscale_account'),
      contains('ts-h'),
    );
  });

  test('ServerStore.saveWithOwned rejects foreign-owned credentials and nodes', () {
    expect(
      () => Stores.server.saveWithOwned(
        const Spi(id: 's1', name: 'S1', routes: []),
        commit: OwnedRouteCommit(
          credentials: const [
            SshCredential(id: 'c-foreign', ownerServerId: 's2', user: 'root'),
          ],
        ),
      ),
      throwsArgumentError,
    );
    expect(
      () => Stores.server.saveWithOwned(
        const Spi(id: 's1', name: 'S1', routes: []),
        commit: OwnedRouteCommit(
          nodes: const [
            LocalNode(id: 'n-foreign', ownerServerId: 's2'),
          ],
        ),
      ),
      throwsArgumentError,
    );
  });

  test('ServerStore.saveWithOwned detects concurrent owned credential edits via expectedOwnedCredentials', () {
    const initialCred = SshCredential(
      id: 'c1',
      ownerServerId: 's-conc',
      user: 'root',
      pwd: 'p1',
    );
    const initialNode = SshNode(
      id: 'n1',
      ownerServerId: 's-conc',
      host: '10.0.0.1',
      port: 22,
      credentialId: 'c1',
    );
    const initialSpi = Spi(
      id: 's-conc',
      name: 'Conc',
      routes: [ServerRoute(nodeId: 'n1')],
    );
    Stores.server.saveWithOwned(
      initialSpi,
      commit: OwnedRouteCommit(
        credentials: const [initialCred],
        nodes: const [initialNode],
      ),
    );
    final loadedByB = Stores.server.fetchOne('s-conc')!;

    // Draft A updates only the password on c1 (server row is unchanged).
    const updatedCred = SshCredential(
      id: 'c1',
      ownerServerId: 's-conc',
      user: 'root',
      pwd: 'p2',
    );
    Stores.server.saveWithOwned(
      loadedByB,
      old: loadedByB,
      commit: OwnedRouteCommit(
        expectedCredentials: const {'c1': initialCred},
        expectedNodes: const {'n1': initialNode},
        credentials: const [updatedCred],
        nodes: const [initialNode],
      ),
    );

    // Stale Draft B tries to rename the server while carrying old c1 (p1).
    expect(
      () => Stores.server.saveWithOwned(
        loadedByB.copyWith(name: 'Renamed'),
        old: loadedByB,
        commit: OwnedRouteCommit(
          expectedCredentials: const {'c1': initialCred},
          expectedNodes: const {'n1': initialNode},
          credentials: const [initialCred],
          nodes: const [initialNode],
        ),
      ),
      throwsA(isA<ServerChangedConcurrently>()),
    );
    expect((Stores.credential.fetchOneRaw('c1') as SshCredential).pwd, 'p2');
  });

  test('ServerStore.saveWithOwned reconciles pending via links when clearedPendingViaNodeIds marks the node', () {
    const cred = SshCredential(id: 'c-p', ownerServerId: 's-p', user: 'root');
    const node = SshNode(
      id: 'n-p',
      ownerServerId: 's-p',
      host: '10.0.0.50',
      port: 22,
      credentialId: 'c-p',
    );
    const spi = Spi(
      id: 's-p',
      name: 'PendingHost',
      routes: [ServerRoute(nodeId: 'n-p')],
    );
    Stores.server.saveWithOwned(
      spi,
      commit: OwnedRouteCommit(
        credentials: const [cred],
        nodes: const [node],
      ),
    );
    PendingRefs.setNodeVia(Stores.server.db, 'n-p', 'missing-hop');
    expect(PendingRefs.hasNodeLinkRef(Stores.server.db, 'n-p'), isTrue);

    // Saving without clearing keeps the untouched pending hop intact.
    Stores.server.saveWithOwned(
      spi,
      commit: OwnedRouteCommit(
        credentials: const [cred],
        nodes: const [node],
      ),
    );
    expect(PendingRefs.hasNodeLinkRef(Stores.server.db, 'n-p'), isTrue);

    // Explicitly clearing reconciles writeLinks even though node row is equal.
    Stores.server.saveWithOwned(
      spi,
      commit: OwnedRouteCommit(
        credentials: const [cred],
        nodes: const [node],
        clearedPendingViaNodeIds: const {'n-p'},
      ),
    );
    expect(PendingRefs.hasNodeLinkRef(Stores.server.db, 'n-p'), isFalse);
  });

  test('ServerStore.deleteByIdReturningAffected throws DeleteImpactChangedException when new dependants appear', () {
    Stores.server.saveWithOwned(
      const Spi(
        id: 'bastion',
        name: 'Bastion',
        routes: [ServerRoute(nodeId: 'n-b')],
      ),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'c-b', ownerServerId: 'bastion', user: 'root'),
        ],
        nodes: const [
          SshNode(
            id: 'n-b',
            ownerServerId: 'bastion',
            host: '10.0.0.1',
            port: 22,
            credentialId: 'c-b',
          ),
        ],
      ),
    );
    Stores.server.saveWithOwned(
      const Spi(
        id: 'app',
        name: 'App',
        routes: [ServerRoute(nodeId: 'n-a')],
      ),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'c-a', ownerServerId: 'app', user: 'root'),
        ],
        nodes: const [
          SshNode(
            id: 'n-a',
            ownerServerId: 'app',
            host: '10.0.0.2',
            port: 22,
            credentialId: 'c-a',
            via: 'n-b',
          ),
        ],
      ),
    );

    // Caller only confirmed an empty impact set -> delete must abort.
    expect(
      () => Stores.server.deleteByIdReturningAffected(
        'bastion',
        confirmedAffectedServerIds: const {},
      ),
      throwsA(
        isA<DeleteImpactChangedException>().having(
          (e) => e.affectedServerIds,
          'affectedServerIds',
          equals(const {'app'}),
        ),
      ),
    );
    expect(Stores.server.fetchOne('bastion'), isNotNull);
    expect(Stores.server.fetchOne('app')!.routes, hasLength(1));

    // Confirming {'app'} for affected but empty for left-empty must still abort
    // because deleting bastion leaves app with zero enabled routes.
    expect(
      () => Stores.server.deleteByIdReturningAffected(
        'bastion',
        confirmedAffectedServerIds: const {'app'},
        confirmedServersLeftWithoutEnabledRoute: const {},
      ),
      throwsA(
        isA<DeleteImpactChangedException>().having(
          (e) => e.serversLeftWithoutEnabledRoute,
          'serversLeftWithoutEnabledRoute',
          equals(const {'app'}),
        ),
      ),
    );
    expect(Stores.server.fetchOne('bastion'), isNotNull);

    // Confirming {'app'} for both sets lets the delete proceed cleanly.
    final affected = Stores.server.deleteByIdReturningAffected(
      'bastion',
      confirmedAffectedServerIds: const {'app'},
      confirmedServersLeftWithoutEnabledRoute: const {'app'},
    );
    expect(affected, equals(const {'app'}));
    expect(Stores.server.fetchOne('bastion'), isNull);
    expect(Stores.server.fetchOne('app')!.routes, isEmpty);
  });

  test('NodeStore.ensureTailscaleNode does not return or overwrite a derived-ID slot occupied by another account', () {
    Stores.tailscaleAccount.put(const TailscaleAccount(id: 'acc-a', name: 'A'));
    Stores.tailscaleAccount.put(const TailscaleAccount(id: 'acc-b', name: 'B'));

    final slotForA = RouteIds.tailscaleNode('acc-a');
    // Simulate a remapped/restored row occupying acc-a's derived ID with acc-b.
    Stores.node.put(
      TailscaleNode(id: slotForA, name: 'RemappedB', accountId: 'acc-b'),
    );

    final ensuredA = Stores.node.ensureTailscaleNode('acc-a', accountName: 'A');
    expect(ensuredA.accountId, 'acc-a');
    expect(ensuredA.id, isNot(slotForA));

    // Existing row for acc-b remains intact and untouched.
    final rowAtSlotA = Stores.node.fetchOneRaw(slotForA) as TailscaleNode?;
    expect(rowAtSlotA?.accountId, 'acc-b');
    expect(rowAtSlotA?.name, 'RemappedB');

    // Subsequent ensure calls reuse the allocated node for acc-a.
    expect(Stores.node.ensureTailscaleNode('acc-a').id, ensuredA.id);
  });

  test('NodeStore.promotePreview reports missing or held upstream hops', () {
    Stores.server.saveWithOwned(
      const Spi(
        id: 'srv-held-hop',
        name: 'HeldHopSrv',
        routes: [ServerRoute(nodeId: 'n-dst-h')],
      ),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(id: 'c-dst-h', ownerServerId: 'srv-held-hop', user: 'root'),
        ],
        nodes: const [
          SshNode(
            id: 'n-hop-h',
            ownerServerId: 'srv-held-hop',
            host: '10.0.0.1',
            port: 22,
            credentialId: 'c-dst-h',
          ),
          SshNode(
            id: 'n-dst-h',
            ownerServerId: 'srv-held-hop',
            host: '10.0.0.2',
            port: 22,
            credentialId: 'c-dst-h',
            via: 'n-hop-h',
          ),
        ],
      ),
    );
    // Mark upstream hop held while destination remains active.
    HeldRows.markHeld(Stores.node.db, 'node', 'n-hop-h');
    Stores.node.invalidate();

    final preview = Stores.node.promotePreview('n-dst-h');
    expect(
      preview.any((item) => item.id == 'n-hop-h' && item.isMissingOrHeld),
      isTrue,
    );
  });

  test('a Cloudflare node synced before its service token links once the token arrives', () {
    const node = CloudflareNode(
      id: 'cf-pend',
      name: 'CorpCF',
      credentialId: 'cf-tok',
    );
    Stores.node.db.execute('BEGIN;');
    Stores.node.write(node);
    Stores.node.writeLinks(node);
    Stores.node.db.execute('COMMIT;');
    Stores.node.invalidate();
    expect(PendingRefs.allNodeCreds(Stores.node.db)['cf-pend'], 'cf-tok');
    expect((Stores.node.fetchOneRaw('cf-pend')! as CloudflareNode).credentialId, isNull);
    expect(Stores.node.toJson(Stores.node.fetchOneRaw('cf-pend')!)['credentialId'], 'cf-tok');

    Stores.credential.put(
      const CloudflareCredential(
        id: 'cf-tok',
        name: 'CorpToken',
        clientId: 'id.access',
        clientSecret: 'secret',
      ),
    );
    EntityRecords.resolvePendingRefs();
    Stores.node.invalidate();
    expect(PendingRefs.allNodeCreds(Stores.node.db), isNot(contains('cf-pend')));
    expect(Stores.node.fetchOneRaw('cf-pend'), node);
  });

  test('saveWithOwned keeps a pending Cloudflare service token across an edit', () {
    const cred = SshCredential(id: 'c1', ownerServerId: 's1', user: 'root');
    const cf = CloudflareNode(id: 'cf1', ownerServerId: 's1');
    const ssh = SshNode(
      id: 'n1',
      ownerServerId: 's1',
      host: 'ssh.example.com',
      credentialId: 'c1',
      via: 'cf1',
    );
    const spi = Spi(id: 's1', name: 'srv', routes: [ServerRoute(nodeId: 'n1')]);
    Stores.server.saveWithOwned(spi, commit: OwnedRouteCommit(credentials: const [cred], nodes: const [cf, ssh]));
    PendingRefs.setNodeCred(Stores.node.db, 'cf1', 'cf-tok');

    Stores.server.saveWithOwned(
      spi,
      commit: OwnedRouteCommit(
        credentials: const [cred],
        nodes: [cf.copyWith(hostname: () => 'tunnel.example.com'), ssh],
      ),
    );
    Stores.node.invalidate();
    expect(
      (Stores.node.fetchOneRaw('cf1')! as CloudflareNode).hostname,
      'tunnel.example.com',
    );
    expect(PendingRefs.allNodeCreds(Stores.node.db)['cf1'], 'cf-tok');
  });

  test('NodeStore.updatePreservingPendingLinks retains proxy pending credential on rename', () {
    const proxy = ProxyNode(
      id: 'p-pend',
      name: 'CorpProxy',
      type: ProxyType.http,
      host: 'proxy.example.com',
      port: 8080,
    );
    Stores.node.put(proxy);
    PendingRefs.setNodeCred(Stores.node.db, 'p-pend', 'missing-cred');
    expect(PendingRefs.allNodeCreds(Stores.node.db)['p-pend'], 'missing-cred');

    Stores.node.updatePreservingPendingLinks(
      const ProxyNode(
        id: 'p-pend',
        name: 'CorpProxyRenamed',
        type: ProxyType.http,
        host: 'proxy.example.com',
        port: 8080,
      ),
      preservePendingCred: true,
    );
    expect(Stores.node.fetchOneRaw('p-pend')?.name, 'CorpProxyRenamed');
    expect(PendingRefs.allNodeCreds(Stores.node.db)['p-pend'], 'missing-cred');
    // Serialized node op for sync must carry the pending credential target.
    expect(
      Stores.node.toJson(Stores.node.fetchOneRaw('p-pend')!)['credentialId'],
      'missing-cred',
    );
    // Ordinary RoutePlanner must mark a route through that proxy as pending.
    Stores.server.saveWithOwned(
      const Spi(
        id: 'srv-via-pend-proxy',
        name: 'BehindPendProxy',
        routes: [ServerRoute(nodeId: 'n-behind-pp')],
      ),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(
            id: 'c-behind-pp',
            ownerServerId: 'srv-via-pend-proxy',
            user: 'root',
          ),
        ],
        nodes: const [
          SshNode(
            id: 'n-behind-pp',
            ownerServerId: 'srv-via-pend-proxy',
            host: '10.0.0.99',
            port: 22,
            credentialId: 'c-behind-pp',
            via: 'p-pend',
          ),
        ],
      ),
    );
    final srv = Stores.server.fetchOne('srv-via-pend-proxy')!;
    final planner = Stores.server.routePlanner();
    final cands = planner.candidates(srv);
    expect(cands.single.isPending, isTrue);
    expect(cands.single.pendingRefNodeId, 'missing-cred');
    final snap = planner.snapshot(srv);
    expect(snap.pendingNodeCreds, {'p-pend': 'missing-cred'});
    final roundtripped = RouteGraph.fromJson(snap.toJson());
    expect(roundtripped.pendingNodeCreds, {'p-pend': 'missing-cred'});
    // Also verify NodeStore.toJson preserves pending `via` when column is null,
    // while toValueJson omits DB-side pending refs so incoming null comparisons
    // in sync deduplication do not falsely match.
    PendingRefs.setNodeVia(Stores.node.db, 'p-pend', 'missing-hop');
    final storedProxy = Stores.node.fetchOneRaw('p-pend')!;
    expect(Stores.node.toJson(storedProxy)['via'], 'missing-hop');
    expect(Stores.node.toValueJson(storedProxy)['via'], isNull);
    expect(Stores.node.toValueJson(storedProxy)['credentialId'], isNull);
  });

  test('NodeStore.promotePreview and promoteToShared reject held credentials', () {
    Stores.server.saveWithOwned(
      const Spi(
        id: 'srv-held-cred',
        name: 'HeldCredSrv',
        routes: [ServerRoute(nodeId: 'n-hc')],
      ),
      commit: OwnedRouteCommit(
        credentials: const [
          SshCredential(
            id: 'c-hc',
            ownerServerId: 'srv-held-cred',
            user: 'root',
          ),
        ],
        nodes: const [
          SshNode(
            id: 'n-hc',
            ownerServerId: 'srv-held-cred',
            host: '10.0.0.5',
            port: 22,
            credentialId: 'c-hc',
          ),
        ],
      ),
    );
    HeldRows.markHeld(Stores.credential.db, 'credential', 'c-hc');
    Stores.credential.invalidate();

    final preview = Stores.node.promotePreview('n-hc');
    expect(
      preview.any((i) => i.id == 'c-hc' && i.isCredential && i.isMissingOrHeld),
      isTrue,
    );
    expect(() => Stores.node.promoteToShared('n-hc'), throwsStateError);
  });

  test('LegacySpi.liftData does not create an empty TailcatNode for disabled empty-IP SSH records and preserves credentials', () {
    const data = LegacySpiData(
      base: Spi(id: 'srv-mon-only', name: 'MonitorOnly'),
      ssh: LegacySshCredential(
        ip: '',
        port: 22,
        user: 'ops',
        pwd: 'secret',
        keyId: 'k-saved',
      ),
      monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.5:3770', pwd: 'pw'),
      sshEnabled: false,
    );

    final lifted = LegacySpi.liftData(data);
    expect(lifted.nodes.whereType<TailcatNode>(), isEmpty);
    expect(lifted.nodes.whereType<SshNode>(), isEmpty);
    expect(lifted.nodes.whereType<MonitorNode>(), hasLength(1));
    final sshCreds = lifted.credentials.whereType<SshCredential>().toList();
    expect(sshCreds, hasLength(1));
    expect(sshCreds.single.user, 'ops');
    expect(sshCreds.single.pwd, 'secret');
    expect(sshCreds.single.keyIds, ['k-saved']);
  });

  test('EntityStore.put defers invalidate notifications until outer transaction commit', () async {
    var notifications = 0;
    final sub = Stores.node.watch().listen((_) => notifications++);
    addTearDown(sub.cancel);

    // Rolled-back transaction must never notify listeners or leave dirty cache
    // entries even if read inside the transaction before rollback.
    expect(
      () => runStoreTransaction(() {
        Stores.node.put(
          const ProxyNode(
            id: 'p-tx-rollback',
            name: 'RollbackProxy',
            type: ProxyType.socks5,
            host: '127.0.0.1',
            port: 1080,
          ),
        );
        expect(Stores.node.fetch().any((n) => n.id == 'p-tx-rollback'), isTrue);
        expect(notifications, 0);
        throw StateError('abort');
      }),
      throwsStateError,
    );
    await Future<void>.delayed(Duration.zero);
    expect(notifications, 0);
    expect(Stores.node.fetch().any((n) => n.id == 'p-tx-rollback'), isFalse);
    expect(Stores.node.fetchOneRaw('p-tx-rollback'), isNull);

    // Committed transaction notifies only after outer commit.
    runStoreTransaction(() {
      Stores.node.put(
        const ProxyNode(
          id: 'p-tx-commit',
          name: 'CommitProxy',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 1081,
        ),
      );
      expect(notifications, 0);
    });
    await Future<void>.delayed(Duration.zero);
    expect(notifications, 1);
    expect(Stores.node.fetchOneRaw('p-tx-commit'), isNotNull);
  });

  test('EntityStore.put hooks follow a raw outer SqliteStore.transact', () async {
    var notifications = 0;
    final sub = Stores.node.watch().listen((_) => notifications++);
    addTearDown(sub.cancel);

    const rolled = ProxyNode(
      id: 'p-raw-rb',
      name: 'RawRb',
      type: ProxyType.socks5,
      host: '127.0.0.1',
      port: 1082,
    );
    expect(
      () => SqliteStore.transact(() {
        Stores.node.put(rolled);
        expect(Stores.node.fetch().any((n) => n.id == 'p-raw-rb'), isTrue);
        throw StateError('abort');
      }),
      throwsStateError,
    );
    await Future<void>.delayed(Duration.zero);
    expect(notifications, 0);
    expect(Stores.node.fetch().any((n) => n.id == 'p-raw-rb'), isFalse);

    const committed = ProxyNode(
      id: 'p-raw-ok',
      name: 'RawOk',
      type: ProxyType.socks5,
      host: '127.0.0.1',
      port: 1083,
    );
    SqliteStore.transact(() {
      Stores.node.put(committed);
      expect(notifications, 0);
    });
    await Future<void>.delayed(Duration.zero);
    expect(notifications, 1);
    expect(Stores.node.fetchOneRaw('p-raw-ok'), isNotNull);
  });

  test('EntityStore.merge clears cache when an outer transaction rolls back', () {
    const incoming = ProxyNode(
      id: 'p-merge-rb',
      name: 'MergeRollback',
      type: ProxyType.socks5,
      host: '127.0.0.1',
      port: 1084,
    );
    expect(
      () => runStoreTransaction(() {
        Stores.node.merge(
          {
            incoming.id: incoming.toJson(),
            StoreDefaults.defaultLastUpdateTsKey: {incoming.id: 100},
          },
          force: true,
          notify: false,
        );
        expect(Stores.node.fetch().any((n) => n.id == incoming.id), isTrue);
        throw StateError('abort restore');
      }),
      throwsStateError,
    );
    expect(Stores.node.fetch().any((n) => n.id == incoming.id), isFalse);
    expect(Stores.node.fetchOneRaw(incoming.id), isNull);
  });

  test('EntityStore finishWrite drops caches on notify: false, fires single ServerStore.put notify, and defers outer tx mutations', () async {
    // 1. ServerStore.put emits a single notification per commit.
    var serverNotifies = 0;
    final srvSub = Stores.server.watch().listen((_) => serverNotifies++);
    addTearDown(srvSub.cancel);
    final srv = seedSshServer(id: 'srv-single-put', name: 'SinglePut', host: '10.0.0.9');
    await Future<void>.delayed(Duration.zero);
    serverNotifies = 0;
    Stores.server.put(srv.copyWith(name: 'SinglePut2'));
    await Future<void>.delayed(Duration.zero);
    expect(serverNotifies, 1);

    // 2. Outer transaction rollback for ServerStore.deleteById & replaceAllLegacy.
    serverNotifies = 0;
    expect(
      () => runStoreTransaction(() {
        Stores.server.deleteById('srv-single-put');
        expect(Stores.server.fetchOneRaw('srv-single-put'), isNull);
        throw StateError('rollback server delete');
      }),
      throwsStateError,
    );
    await Future<void>.delayed(Duration.zero);
    expect(serverNotifies, 0);
    expect(Stores.server.fetchOneRaw('srv-single-put'), isNotNull);

    expect(
      () => runStoreTransaction(() {
        Stores.server.replaceAllLegacy(const []);
        expect(Stores.server.fetch(), isEmpty);
        throw StateError('rollback replaceAllLegacy');
      }),
      throwsStateError,
    );
    await Future<void>.delayed(Duration.zero);
    expect(serverNotifies, 0);
    expect(Stores.server.fetchOneRaw('srv-single-put'), isNotNull);

    // Clean up server so NodeStore.replaceAll/clear have no FK references.
    Stores.server.deleteById('srv-single-put', notify: false);
    expect(Stores.server.fetchOneRaw('srv-single-put'), isNull);

    // 3. deleteById / replaceAll with notify: false still drop caches immediately.
    const n1 = ProxyNode(
      id: 'p-nf-1',
      name: 'Nf1',
      type: ProxyType.socks5,
      host: '127.0.0.1',
      port: 1090,
    );
    const n2 = ProxyNode(
      id: 'p-nf-2',
      name: 'Nf2',
      type: ProxyType.socks5,
      host: '127.0.0.1',
      port: 1091,
    );
    Stores.node.put(n1);
    expect(Stores.node.fetch().any((n) => n.id == 'p-nf-1'), isTrue);
    var nodeNotifies = 0;
    final nodeSub = Stores.node.watch().listen((_) => nodeNotifies++);
    addTearDown(nodeSub.cancel);
    await Future<void>.delayed(Duration.zero);
    nodeNotifies = 0;

    Stores.node.deleteById('p-nf-1', notify: false);
    await Future<void>.delayed(Duration.zero);
    expect(nodeNotifies, 0);
    expect(Stores.node.fetch().any((n) => n.id == 'p-nf-1'), isFalse);

    Stores.node.replaceAll([n2], notify: false);
    await Future<void>.delayed(Duration.zero);
    expect(nodeNotifies, 0);
    expect(Stores.node.fetch().map((n) => n.id), contains('p-nf-2'));

    // 4. Outer transaction rollback suppresses notifications and drops dirty caches
    // for deleteById, clear, and replaceAll.
    expect(
      () => runStoreTransaction(() {
        Stores.node.deleteById('p-nf-2');
        expect(Stores.node.fetch().any((n) => n.id == 'p-nf-2'), isFalse);
        throw StateError('rollback delete');
      }),
      throwsStateError,
    );
    await Future<void>.delayed(Duration.zero);
    expect(nodeNotifies, 0);
    expect(Stores.node.fetch().any((n) => n.id == 'p-nf-2'), isTrue);

    expect(
      () => runStoreTransaction(() {
        Stores.node.replaceAll(const []);
        expect(Stores.node.fetch(), isEmpty);
        throw StateError('rollback replaceAll');
      }),
      throwsStateError,
    );
    await Future<void>.delayed(Duration.zero);
    expect(nodeNotifies, 0);
    expect(Stores.node.fetch().any((n) => n.id == 'p-nf-2'), isTrue);

    await expectLater(
      () async => runStoreTransaction(() {
        // ignore: discarded_futures
        Stores.node.clear();
        expect(Stores.node.fetch(), isEmpty);
        throw StateError('rollback clear');
      }),
      throwsStateError,
    );
    await Future<void>.delayed(Duration.zero);
    expect(nodeNotifies, 0);
    expect(Stores.node.fetch().any((n) => n.id == 'p-nf-2'), isTrue);

    // 5. TailscaleAccountStore.deleteById(notify: false) drops NodeStore cache
    // without emitting notifications, and rolls back cleanly inside an outer tx.
    const tsAcc = TailscaleAccount(
      id: 'ts-acc-nf',
      name: 'TS NF',
      authMode: TailscaleAuthMode.authKey,
      authKey: 'tskey-auth-nf',
    );
    const tsNode = TailscaleNode(
      id: 'ts-node-nf',
      name: 'TS Node NF',
      accountId: 'ts-acc-nf',
    );
    Stores.tailscaleAccount.put(tsAcc);
    Stores.node.put(tsNode);
    expect(Stores.node.fetchOne('ts-node-nf'), isNotNull);
    await Future<void>.delayed(Duration.zero);
    nodeNotifies = 0;

    expect(
      () => runStoreTransaction(() {
        Stores.tailscaleAccount.deleteById('ts-acc-nf');
        expect(Stores.node.fetchOne('ts-node-nf'), isNull);
        throw StateError('rollback ts account delete');
      }),
      throwsStateError,
    );
    await Future<void>.delayed(Duration.zero);
    expect(nodeNotifies, 0);
    expect(Stores.node.fetchOne('ts-node-nf'), isNotNull);

    Stores.tailscaleAccount.deleteById('ts-acc-nf', notify: false);
    await Future<void>.delayed(Duration.zero);
    expect(nodeNotifies, 0);
    expect(Stores.node.fetchOne('ts-node-nf'), isNull);
  });

  group('polymorphic NodeStore.merge teardown and shared node_cleanup helpers', () {
    test(
      'NodeStore.merge deletion fires SSH and Monitor cleanup hooks and clears pending refs',
      () async {
        final forgottenSsh = <(String nodeId, bool stamp)>[];
        final droppedMonitor = <(String nodeId, String? oldEndpoint)>[];
        final prevForget = StoreHooks.forgetHostKeyFingerprints;
        final prevDrop = StoreHooks.dropMonitorDevicesForNode;
        StoreHooks.forgetHostKeyFingerprints =
            (nodeId, {bool stamp = true, bool Function()? onlyIf}) async {
              if (onlyIf == null || onlyIf()) {
                forgottenSsh.add((nodeId, stamp));
              }
            };
        StoreHooks.dropMonitorDevicesForNode =
            (nodeId, {String? keepEndpoint, String? oldEndpoint}) async {
              droppedMonitor.add((nodeId, oldEndpoint));
            };
        addTearDown(() {
          StoreHooks.forgetHostKeyFingerprints = prevForget;
          StoreHooks.dropMonitorDevicesForNode = prevDrop;
        });

        Stores.credential.put(
          const SshCredential(id: 'c-ssh', name: 'ssh', user: 'root'),
        );
        Stores.credential.put(
          const MonitorCredential(id: 'c-mon', name: 'mon', pwd: 'pw'),
        );
        Stores.node.put(
          const SshNode(
            id: 'n-ssh',
            name: 'ssh-node',
            host: '10.0.0.10',
            credentialId: 'c-ssh',
          ),
        );
        Stores.node.put(
          MonitorNode(
            id: 'n-mon',
            name: 'mon-node',
            url: Uri.parse('https://10.0.0.10:3770'),
            credentialId: 'c-mon',
          ),
        );
        PendingRefs.setNodeVia(SqliteDb.instance, 'n-ssh', 'missing-hop');

        final ts = Stores.node.timestamps.values.reduce((a, b) => a > b ? a : b) + 10;
        Stores.node.merge(
          {
            EntityStore.lastModKey: {'n-ssh': ts, 'n-mon': ts},
          },
          force: false,
        );
        await Future<void>.delayed(Duration.zero);

        expect(Stores.node.fetchOneRaw('n-ssh'), isNull);
        expect(Stores.node.fetchOneRaw('n-mon'), isNull);
        expect(Stores.node.pendingViaOf('n-ssh'), isNull);
        expect(forgottenSsh, [('n-ssh', false)]);
        expect(droppedMonitor, [('n-mon', 'https://10.0.0.10:3770')]);
      },
    );

    test(
      'NodeCleanupTargets and deleteRowWithNodeCleanup handle all NodeKind values and unknown null safely',
      () {
        Stores.credential.put(
          const SshCredential(id: 'c-clean', name: 'clean-ssh', user: 'root'),
        );
        Stores.node.put(
          const SshNode(
            id: 'n-clean-ssh',
            name: 'clean-ssh',
            host: '10.0.0.11',
            credentialId: 'c-clean',
          ),
        );
        Stores.node.put(
          const ProxyNode(
            id: 'n-clean-proxy',
            name: 'clean-proxy',
            type: ProxyType.socks5,
            host: '127.0.0.1',
            port: 1080,
          ),
        );

        final targets = NodeCleanupTargets()
          ..add(id: 'x-unknown', kind: null)
          ..add(id: 'x-proxy', kind: NodeKind.proxy)
          ..add(id: 'x-local', kind: NodeKind.local);
        expect(targets.isEmpty, isTrue);

        final fromSsh = deleteRowWithNodeCleanup(
          SqliteDb.instance,
          table: 'node',
          id: 'n-clean-ssh',
        );
        expect(fromSsh.sshNodeIds, {'n-clean-ssh'});
        expect(fromSsh.monitorNodes, isEmpty);
        expect(Stores.node.hasRawId('n-clean-ssh'), isFalse);

        final fromProxy = deleteRowWithNodeCleanup(
          SqliteDb.instance,
          table: 'node',
          id: 'n-clean-proxy',
        );
        expect(fromProxy.isEmpty, isTrue);
        expect(Stores.node.hasRawId('n-clean-proxy'), isFalse);
      },
    );

    test(
      'log-sync delete and HeldRows.purgeUnreferenced share node_cleanup without synthesizing competing tombstones',
      () async {
        final forgottenSsh = <(String nodeId, bool stamp)>[];
        final droppedMonitor = <(String nodeId, String? oldEndpoint)>[];
        final prevForget = StoreHooks.forgetHostKeyFingerprints;
        final prevDrop = StoreHooks.dropMonitorDevicesForNode;
        StoreHooks.forgetHostKeyFingerprints =
            (nodeId, {bool stamp = true, bool Function()? onlyIf}) async {
              if (onlyIf == null || onlyIf()) {
                forgottenSsh.add((nodeId, stamp));
              }
            };
        StoreHooks.dropMonitorDevicesForNode =
            (nodeId, {String? keepEndpoint, String? oldEndpoint}) async {
              droppedMonitor.add((nodeId, oldEndpoint));
            };
        addTearDown(() {
          StoreHooks.forgetHostKeyFingerprints = prevForget;
          StoreHooks.dropMonitorDevicesForNode = prevDrop;
        });

        Stores.server.saveWithOwned(
          const Spi(
            id: 's-sync-del',
            name: 'SyncDel',
            routes: [
              ServerRoute(nodeId: 'n-sd-ssh'),
              ServerRoute(nodeId: 'n-sd-mon'),
            ],
          ),
          commit: OwnedRouteCommit(
            credentials: const [
              SshCredential(id: 'c-sd-ssh', ownerServerId: 's-sync-del', user: 'root'),
              MonitorCredential(id: 'c-sd-mon', ownerServerId: 's-sync-del', pwd: 'pw'),
            ],
            nodes: [
              const SshNode(
                id: 'n-sd-ssh',
                ownerServerId: 's-sync-del',
                host: '10.0.0.21',
                credentialId: 'c-sd-ssh',
              ),
              MonitorNode(
                id: 'n-sd-mon',
                ownerServerId: 's-sync-del',
                url: Uri.parse('https://10.0.0.21:3770'),
                credentialId: 'c-sd-mon',
              ),
            ],
          ),
        );

        final h = syncStampOf(ms: BigInt.from(1700000001000), device: BigInt.one);
        EntityRecords.instance.write([(c: 'server', id: 's-sync-del', h: h, d: null)]);
        await Future<void>.delayed(Duration.zero);

        expect(Stores.server.hasRawId('s-sync-del'), isFalse);
        expect(forgottenSsh, [('n-sd-ssh', false)]);
        expect(droppedMonitor, [('n-sd-mon', 'https://10.0.0.21:3770')]);
        // Log-sync server delete must not synthesize competing node tombstones
        // (each owned node carries its own peer log-sync op).
        expect(
          SqliteDb.instance.select(
            "SELECT 1 FROM tombstone WHERE tbl = 'node' AND row_id IN ('n-sd-ssh', 'n-sd-mon');",
          ),
          isEmpty,
        );

        // Held shared node purged via HeldRows.purgeUnreferenced also fires cleanup.
        forgottenSsh.clear();
        Stores.credential.put(
          const SshCredential(id: 'c-held', name: 'held-c', user: 'root'),
        );
        Stores.node.put(
          const SshNode(
            id: 'n-held',
            name: 'held-n',
            host: '10.0.0.22',
            credentialId: 'c-held',
          ),
        );
        HeldRows.markHeld(SqliteDb.instance, 'node', 'n-held');
        expect(HeldRows.purgeUnreferenced(SqliteDb.instance), contains('node'));
        await Future<void>.delayed(Duration.zero);
        expect(forgottenSsh, [('n-held', false)]);
      },
    );

    test(
      'PendingRefs.pendingTailscaleAccountsByNodeId parses NodeKind and ignores non-tailscale or unknown kinds',
      () {
        PendingRefs.setPendingNode(SqliteDb.instance, 'ts-valid', {
          'id': 'ts-valid',
          'kind': NodeKind.tailscale.name,
          'accountId': 'acc-1',
        });
        PendingRefs.setPendingNode(SqliteDb.instance, 'ssh-other', {
          'id': 'ssh-other',
          'kind': NodeKind.ssh.name,
          'accountId': 'acc-ignored',
        });
        PendingRefs.setPendingNode(SqliteDb.instance, 'unknown-kind', {
          'id': 'unknown-kind',
          'kind': 'future_kind',
          'accountId': 'acc-ignored-2',
        });
        expect(
          Stores.node.pendingTailscaleAccountsByNodeId(),
          {'ts-valid': 'acc-1'},
        );
      },
    );
  });
}
