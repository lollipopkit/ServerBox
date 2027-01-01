import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/bmc/bmc_credential.dart';
import 'package:server_box/data/model/bmc/bmc_target.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/dist.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/bmc/bmc_credential.dart';
import 'package:server_box/data/provider/bmc/targets.dart';
import 'package:server_box/data/provider/private_key.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/data/provider/store_reload.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/store_hooks.dart';
import 'package:server_box/data/store/store_invalidation.dart';
import 'package:server_box/data/store/store_reload.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/sync_records.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

void main() {
  late ProviderContainer container;
  late void Function() unbind;
  late SyncTableRecords? savedTables;
  late Map<String, SyncKind> savedKinds;
  late FutureOr<void> Function(bool Function(String c) carries)? savedAfterRead;
  late FutureOr<void> Function(List<SyncOp> won, Set<String> written)?
  savedAnnounce;

  setUp(() async {
    savedTables = SyncRecords.tables;
    savedKinds = Map<String, SyncKind>.from(SyncRecords.kinds);
    savedAfterRead = SyncRecords.afterRead;
    savedAnnounce = SyncRecords.announce;
    await openTestDb();
    AppContainer.reset();
    StoreReload.reload = null;
    container = ProviderContainer();
    unbind = AppContainer.bind(container);
    installStoreReload();
  });

  tearDown(() async {
    SyncRecords.tables = savedTables;
    SyncRecords.kinds
      ..clear()
      ..addAll(savedKinds);
    SyncRecords.afterRead = savedAfterRead;
    SyncRecords.announce = savedAnnounce;
    unbind();
    StoreReload.reload = null;
    container.dispose();
    await closeTestDb();
  });

  test('installStoreReload wires StoreReload.reload and ignores calls when container is unbound', () {
    expect(StoreReload.reload, isNotNull);
    unbind();
    // Should be a safe no-op when AppContainer.maybeContainer is null.
    expect(() => StoreReload.after({ReloadedStore.keys}), returnsNormally);
  });

  test('reloads keys, nodes, credentials, bmcCredentials, and bmcTargets providers from stores', () {
    // Prime providers so they hold initial empty state.
    expect(container.read(privateKeyProvider).keys, isEmpty);
    expect(container.read(routeNodesProvider), isEmpty);
    expect(container.read(routeCredentialsProvider), isEmpty);
    expect(container.read(bmcCredentialProvider).creds, isEmpty);
    expect(container.read(bmcTargetsProvider).targets, isEmpty);

    // Write directly to stores as a restore/sync would.
    Stores.key.put(
      const PrivateKeyInfo(id: 'k1', name: 'Key 1', key: '-----BEGIN KEY-----'),
    );
    Stores.credential.put(
      const route.ProxyCredential(id: 'pc1', name: 'Proxy Auth', user: 'u'),
    );
    Stores.node.put(
      const ProxyNode(
        id: 'p1',
        name: 'Bastion',
        type: ProxyType.socks5,
        host: '127.0.0.1',
        port: 1080,
        credentialId: 'pc1',
      ),
    );
    Stores.bmcCredential.put(
      const BmcCredential(id: 'c1', name: 'Admin', user: 'root'),
    );
    Stores.bmcTarget.put(
      const BmcTarget(id: 't1', name: 'Rack 1', addr: 'https://10.0.0.9', credId: 'c1'),
    );

    StoreReload.after({
      ReloadedStore.keys,
      ReloadedStore.nodes,
      ReloadedStore.credentials,
      ReloadedStore.bmcCredentials,
      ReloadedStore.bmcTargets,
      ReloadedStore.containers,
    });

    expect(container.read(privateKeyProvider).keys.map((e) => e.id), ['k1']);
    expect(container.read(routeNodesProvider).map((e) => e.id), ['p1']);
    expect(container.read(routeCredentialsProvider).map((e) => e.id), ['pc1']);
    expect(container.read(bmcCredentialProvider).creds.map((e) => e.id), ['c1']);
    expect(container.read(bmcTargetsProvider).targets.keys, ['t1']);
  });

  test('StoreInvalidation.after(keys: true) also invalidates credentials for key-deletion cascades', () {
    // Seed a key and an SSH credential referencing it.
    Stores.key.put(
      const PrivateKeyInfo(id: 'k-del', name: 'Del Key', key: '-----BEGIN KEY-----'),
    );
    Stores.credential.put(
      const route.SshCredential(
        id: 'sc-1',
        name: 'SSH Key Cred',
        user: 'root',
        keyIds: ['k-del'],
      ),
    );
    expect(container.read(routeCredentialsProvider).single.id, 'sc-1');

    // Simulate a sync-applied private_key delete that cascades credential_key
    // without touching the credential table directly.
    Stores.key.db.execute("DELETE FROM private_key WHERE id = 'k-del';");
    StoreInvalidation.after(const {InvalidatedStore.keys}, fromSync: true);

    final refreshed = container
        .read(routeCredentialsProvider)
        .single as route.SshCredential;
    expect(refreshed.keyIds, isEmpty);
  });

  test('reloads serversProvider serverOrder when only serverOrder changes via restore or log sync', () async {
    seedSshServer(id: 'srv-a', name: 'Alpha', host: '10.0.0.1');
    seedSshServer(id: 'srv-b', name: 'Beta', host: '10.0.0.2');
    Stores.setting.serverOrder.put(['srv-a', 'srv-b']);
    expect(container.read(serversProvider).serverOrder, ['srv-a', 'srv-b']);
    final revBefore = container.read(serversProvider).routeRevision;

    // Direct store update + StoreInvalidation(serverOrder) updates live state
    // without incrementing routeRevision.
    Stores.setting.serverOrder.put(['srv-b', 'srv-a']);
    StoreInvalidation.after(
      const {InvalidatedStore.serverOrder},
      fromSync: true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(container.read(serversProvider).serverOrder, ['srv-b', 'srv-a']);
    expect(container.read(serversProvider).routeRevision, revBefore);

    // Log-sync announce for kv:setting serverOrder also triggers reload.
    ServerSyncRecords.install();
    Stores.setting.serverOrder.put(['srv-a', 'srv-b']);
    await SyncRecords.announce?.call(
      const [
        (
          h: '0000000000001-0000-peer',
          c: 'kv:setting',
          id: 'serverOrder',
          d: ['srv-a', 'srv-b'],
        ),
      ],
      const {'kv:setting'},
    );
    await Future<void>.delayed(Duration.zero);
    expect(container.read(serversProvider).serverOrder, ['srv-a', 'srv-b']);
    expect(container.read(serversProvider).routeRevision, revBefore);
  });

  test('out-of-order log sync of serverOrder before server does not strip or restamp serverOrder', () async {
    seedSshServer(id: 'srv-a', name: 'Alpha', host: '10.0.0.1');
    Stores.setting.serverOrder.put(['srv-a']);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(serversProvider).serverOrder, ['srv-a']);

    // Remote device added `srv-new` and moved it to the front, and the
    // `kv:setting/serverOrder` op arrived before the `server/srv-new` op.
    Stores.setting.set(
      Stores.setting.serverOrder.key,
      const ['srv-new', 'srv-a'],
      updateLastUpdateTsOnSet: false,
    );
    final tsBefore = Stores.setting.lastUpdateTs?['serverOrder'];

    StoreInvalidation.after(
      const {InvalidatedStore.serverOrder},
      fromSync: true,
    );
    await Future<void>.delayed(Duration.zero);

    // In-memory state only exposes servers present locally, while stored
    // `serverOrder` keeps `srv-new` intact and unstamped.
    expect(container.read(serversProvider).serverOrder, ['srv-a']);
    expect(Stores.setting.serverOrder.fetch(), ['srv-new', 'srv-a']);
    expect(Stores.setting.lastUpdateTs?['serverOrder'], tsBefore);

    // Once `srv-new` arrives in a subsequent sync batch, it lands at the front.
    seedSshServer(id: 'srv-new', name: 'New', host: '10.0.0.2');
    StoreInvalidation.after(
      const {InvalidatedStore.servers},
      fromSync: true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(container.read(serversProvider).serverOrder, ['srv-new', 'srv-a']);
    expect(Stores.setting.lastUpdateTs?['serverOrder'], tsBefore);
  });

  test('out-of-order log sync of server before serverOrder does not forge a local serverOrder stamp', () async {
    seedSshServer(id: 'srv-a', name: 'Alpha', host: '10.0.0.1');
    Stores.setting.serverOrder.put(['srv-a']);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(serversProvider).serverOrder, ['srv-a']);
    final tsBefore = Stores.setting.lastUpdateTs?['serverOrder'];

    // `server/srv-new` arrives first before `kv:setting/serverOrder`.
    seedSshServer(id: 'srv-new', name: 'New', host: '10.0.0.2');
    StoreInvalidation.after(
      const {InvalidatedStore.servers},
      fromSync: true,
    );
    await Future<void>.delayed(Duration.zero);

    expect(container.read(serversProvider).serverOrder, ['srv-a', 'srv-new']);
    expect(Stores.setting.serverOrder.fetch(), ['srv-a']);
    expect(Stores.setting.lastUpdateTs?['serverOrder'], tsBefore);
  });

  test('SnippetNotifier._load does not restamp snippetOrder on read', () {
    Stores.snippet.put(const Snippet(id: 's1', name: 'alpha', script: 'ls'));
    Stores.setting.set(
      Stores.setting.snippetOrder.key,
      const ['missing-yet', 'alpha'],
      updateLastUpdateTsOnSet: false,
    );
    final tsBefore = Stores.setting.lastUpdateTs?['snippetOrder'];

    expect(container.read(snippetProvider).snippets.map((s) => s.name), [
      'alpha',
    ]);
    expect(Stores.setting.snippetOrder.fetch(), ['missing-yet', 'alpha']);
    expect(Stores.setting.lastUpdateTs?['snippetOrder'], tsBefore);
  });

  test('InvalidatedStore distinguishes routeCredentials from bmcCredentials and forwards StoreBeforeSnapshot', () {
    // Prime both credential providers while empty.
    expect(container.read(routeCredentialsProvider), isEmpty);
    expect(container.read(bmcCredentialProvider).creds, isEmpty);

    // Seed both tables directly behind caches.
    Stores.credential.put(
      const route.ProxyCredential(id: 'rc-1', name: 'RouteCred', user: 'u'),
    );
    Stores.bmcCredential.put(
      const BmcCredential(id: 'bc-1', name: 'BmcCred', user: 'admin'),
    );

    // Invalidating only routeCredentials must reload routeCredentialsProvider
    // without reloading bmcCredentialProvider.
    StoreInvalidation.after(
      const {InvalidatedStore.routeCredentials},
      fromSync: true,
    );
    expect(container.read(routeCredentialsProvider).map((c) => c.id), ['rc-1']);
    expect(container.read(bmcCredentialProvider).creds, isEmpty);

    // Invalidating bmcCredentials reloads bmcCredentialProvider independently.
    StoreInvalidation.after(
      const {InvalidatedStore.bmcCredentials},
      fromSync: true,
    );
    expect(container.read(bmcCredentialProvider).creds.map((c) => c.id), [
      'bc-1',
    ]);

    // StoreBeforeSnapshot keys flow through to StoreHooks.onKeysInvalidated.
    Iterable<String>? seenBefore;
    Iterable<String>? seenAfter;
    final prevKeysHook = StoreHooks.onKeysInvalidated;
    StoreHooks.onKeysInvalidated = ({keysBefore, keysAfter}) {
      seenBefore = keysBefore;
      seenAfter = keysAfter;
    };
    addTearDown(() => StoreHooks.onKeysInvalidated = prevKeysHook);

    Stores.key.put(
      const PrivateKeyInfo(id: 'k-after', name: 'After', key: 'PEM-AFTER'),
    );
    StoreInvalidation.after(
      const {InvalidatedStore.keys},
      before: const StoreBeforeSnapshot(keys: ['PEM-BEFORE']),
      fromSync: true,
    );
    expect(seenBefore, ['PEM-BEFORE']);
    expect(seenAfter?.toList(), ['PEM-AFTER']);
  });

  test('StoreInvalidation.after(servers) invalidates ServerDistStore cache and notifies listeners', () async {
    seedSshServer(id: 'srv-dist', name: 'DistSrv', host: '10.0.0.5');
    Stores.serverDist.put('srv-dist', Dist.debian);
    expect(Stores.serverDist.get('srv-dist'), Dist.debian);

    var distEvents = 0;
    final sub = Stores.serverDist.watch().listen((_) => distEvents++);
    addTearDown(sub.cancel);

    SqliteDb.instance.execute(
      "UPDATE server_dist SET dist = 'ubuntu' WHERE server_id = 'srv-dist';",
    );
    // Cached until invalidated.
    expect(Stores.serverDist.get('srv-dist'), Dist.debian);

    StoreInvalidation.after(const {InvalidatedStore.servers}, fromSync: true);
    await Future<void>.delayed(Duration.zero);

    expect(distEvents, 1);
    expect(Stores.serverDist.get('srv-dist'), Dist.ubuntu);
  });

  test('routeCredentialsProvider and routeNodesProvider skip listener notifications when reload is unchanged', () {
    Stores.credential.put(
      const route.ProxyCredential(id: 'pc-eq', name: 'Proxy', user: 'u'),
    );
    Stores.node.put(
      const ProxyNode(
        id: 'pn-eq',
        name: 'ProxyNode',
        type: ProxyType.socks5,
        host: '127.0.0.1',
        port: 1080,
        credentialId: 'pc-eq',
      ),
    );

    var credEvents = 0;
    var nodeEvents = 0;
    final credSub = container.listen(
      routeCredentialsProvider,
      (_, _) => credEvents++,
    );
    final nodeSub = container.listen(
      routeNodesProvider,
      (_, _) => nodeEvents++,
    );
    addTearDown(credSub.close);
    addTearDown(nodeSub.close);

    // Unchanged reloads and topology notifications must not emit.
    container.read(routeCredentialsProvider.notifier).reload();
    container.read(routeNodesProvider.notifier).reload();
    container.read(serverLifecycleProvider).notifyTopologyChanged();
    expect(credEvents, 0);
    expect(nodeEvents, 0);

    // Real store updates still emit on reload / topology notification.
    Stores.credential.put(
      const route.ProxyCredential(id: 'pc-eq-2', name: 'Proxy 2', user: 'u2'),
    );
    Stores.node.put(
      const ProxyNode(
        id: 'pn-eq-2',
        name: 'ProxyNode 2',
        type: ProxyType.http,
        host: '127.0.0.2',
        port: 8080,
        credentialId: 'pc-eq-2',
      ),
    );
    container.read(serverLifecycleProvider).notifyTopologyChanged();
    expect(credEvents, 1);
    expect(nodeEvents, 1);
    expect(
      container.read(routeCredentialsProvider).map((c) => c.id),
      containsAll(['pc-eq', 'pc-eq-2']),
    );
    expect(
      container.read(routeNodesProvider).map((n) => n.id),
      containsAll(['pn-eq', 'pn-eq-2']),
    );

    // Changing only pending_via or pending_cred in sync_state (without mutating
    // the node row itself) must still emit on routeNodesProvider.
    PendingRefs.setNodeVia(SqliteDb.instance, 'pn-eq', 'missing-hop');
    container.read(serverLifecycleProvider).notifyTopologyChanged();
    expect(nodeEvents, 2);

    // Subsequent unchanged reload stays silent.
    container.read(routeNodesProvider.notifier).reload();
    expect(nodeEvents, 2);

    PendingRefs.clearNodeVia(SqliteDb.instance, 'pn-eq');
    container.read(routeNodesProvider.notifier).reload();
    expect(nodeEvents, 3);

    PendingRefs.setNodeCred(SqliteDb.instance, 'pn-eq-2', 'missing-cred');
    container.read(routeNodesProvider.notifier).reload();
    expect(nodeEvents, 4);

    PendingRefs.clearNodeCred(SqliteDb.instance, 'pn-eq-2');
    container.read(routeNodesProvider.notifier).reload();
    expect(nodeEvents, 5);
  });
}
