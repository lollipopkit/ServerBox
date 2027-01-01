/// The payload two native implementations decode.
///
/// `AppDelegate.publishWidgetServers` on iOS and `WidgetStore.publish` on
/// Android both parse this, in a process that cannot ask for a correction and
/// ships on its own schedule. So its shape is a contract, and it is the same
/// contract twice — a change asserted here is a change both have to make.
library;

import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/service/scoped_token.dart';
import 'package:server_box/core/service/watch_sync.dart';
import 'package:server_box/core/service/widget_sync.dart';
import 'package:server_box/data/model/route/credential.dart' as route;

import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_ids.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/tables.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

void main() {
  const addr = 'https://10.0.0.1:3770';

  ScopedToken tok(String token, {int expiresAt = 1800000000}) =>
      ScopedToken(token: token, endpoint: addr, expiresAt: expiresAt);

  RouteServerFixture monitorBundle({
    required String id,
    required String name,
    String addr = addr,
    String? fallbackAddr,
    String? certSha256,
    bool allowInsecure = false,
    String? via,
    bool enabled = true,
  }) {
    final credId = '$id:mon-cred';
    final nodeId = RouteIds.monitorNode(id);
    final creds = <route.Credential>[
      route.MonitorCredential(id: credId, ownerServerId: id, pwd: 'secret'),
    ];
    final nodes = <Node>[
      MonitorNode(
        id: nodeId,
        ownerServerId: id,
        url: Uri.parse(addr.trim()),
        credentialId: credId,
        certSha256: certSha256,
        allowInsecure: allowInsecure,
        via: via,
      ),
    ];
    final routes = <ServerRoute>[ServerRoute(nodeId: nodeId, enabled: enabled)];
    if (fallbackAddr != null && fallbackAddr.trim().isNotEmpty) {
      final altId = RouteIds.monitorNodeAlt(id);
      nodes.add(
        MonitorNode(
          id: altId,
          ownerServerId: id,
          url: Uri.parse(fallbackAddr.trim()),
          credentialId: credId,
          certSha256: certSha256,
          allowInsecure: allowInsecure,
          via: via,
        ),
      );
      routes.add(ServerRoute(nodeId: altId, enabled: enabled));
    }
    return (
      spi: Spi(id: id, name: name, routes: routes),
      nodes: nodes,
      credentials: creds,
    );
  }

  Spi monitorSpi({
    required String id,
    required String name,
    String addr = addr,
    String? fallbackAddr,
    String? certSha256,
    bool allowInsecure = false,
    String? via,
    bool enabled = true,
  }) => monitorBundle(
    id: id,
    name: name,
    addr: addr,
    fallbackAddr: fallbackAddr,
    certSha256: certSha256,
    allowInsecure: allowInsecure,
    via: via,
    enabled: enabled,
  ).save();

  DirectMonitorEndpoint endpointOf(RouteServerFixture bundle) =>
      SpiRouteQuery.directMonitorEndpointsOf(
        bundle.spi,
        nodesById: bundle.nodesById,
        credentialsById: bundle.credentialsById,
      ).single;

  Map<String, dynamic> payload({
    required List<Spi> servers,
    Map<String, ScopedToken> tokens = const {},
  }) {
    return WidgetSync.payloadFrom(servers: servers, tokens: tokens);
  }

  List<Map<String, Object?>> entries(Map<String, dynamic> p) =>
      (p['servers'] as List).cast<Map<String, Object?>>();

  test('deletion blocks stale snapshot mints and revokes an in-flight mint',
      () async {
    await openTestDb();
    addTearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });
    final first = monitorSpi(id: 'a', name: 'A');
    final second = monitorSpi(id: 'b', name: 'B');

    final mintStarted = Completer<void>();
    final mint = Completer<ScopedToken>();
    final issued = <String>[];
    final revoked = <(String, String)>[];
    final published = <Map<String, dynamic>>[];
    final sync = WidgetSync.forTest(
      issueEndpointToken: (spi, _, _) {
        issued.add(spi.id);
        if (issued.length == 2) mintStarted.complete();
        return mint.future;
      },
      revokeEndpointToken: (spi, ep, _) async => revoked.add((spi.id, ep.url)),
      writePayload: (json) async =>
          published.add(jsonDecode(json) as Map<String, dynamic>),
    );
    addTearDown(sync.dispose);

    final push = sync.push();
    await mintStarted.future.timeout(const Duration(seconds: 2));
    final finishFirst = sync.beginServerDeletion(first);
    final finishSecond = sync.beginServerDeletion(second);
    // Pre-commit guard blocks publication without revoking live credentials
    // until database deletion actually commits.
    expect(revoked, isEmpty);
    mint.complete(tok('issued-before-delete'));
    await push.timeout(const Duration(seconds: 2));

    expect(issued, ['a', 'b']);
    // The unpublished mints were rolled back, and nothing else before commit.
    expect(revoked, [('a', addr), ('b', addr)]);
    revoked.clear();
    expect(entries(published.single), isEmpty);

    Stores.server.deleteById(first.id);
    Stores.server.deleteById(second.id);
    sync.revokeServer(first);
    sync.revokeServer(second);
    expect(revoked, [('a', addr), ('b', addr)]);
    finishFirst();
    finishSecond();
  });

  test('aborted server deletion leaves live widget credentials intact',
      () async {
    await openTestDb();
    addTearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });
    final spi = monitorSpi(id: 'srv-abort', name: 'Abort');
    final revoked = <String>[];
    final sync = WidgetSync.forTest(
      installationId: 'install-mac',
      issueEndpointToken: (_, ep, _) async => ScopedToken(
        token: 'tok',
        endpoint: ep.endpoint,
        expiresAt: 1900000000,
      ),
      revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
      writePayload: (_) async {},
    );
    addTearDown(sync.dispose);

    // Guard starts before the DB impact check; check rejects without calling
    // `revokeServer`, and the `finally` block releases the guard.
    final finish = sync.beginServerDeletion(spi);
    finish();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(revoked, isEmpty);
  });

  test('an edit\'s revoke at the old address lands before the new mint',
      () async {
    await openTestDb();
    addTearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });
    const moved = 'https://mon.example.com:3770';
    final oldBundle = monitorBundle(id: 'a', name: 'A');
    final oldEp = endpointOf(oldBundle);
    monitorSpi(id: 'a', name: 'A', addr: moved);

    final revoke = Completer<void>();
    final issued = Completer<void>();
    final events = <String>[];
    final sync = WidgetSync.forTest(
      issueEndpointToken: (_, ep, _) async {
        events.add('issue ${ep.endpoint}');
        issued.complete();
        return ScopedToken(
          token: 't',
          endpoint: ep.endpoint,
          expiresAt: 1800000000,
        );
      },
      revokeEndpointToken: (_, ep, _) async {
        events.add('revoke ${ep.url}');
        await revoke.future;
        events.add('revoked');
      },
      writePayload: (_) async {},
    );
    addTearDown(sync.dispose);

    sync.revokeEndpoint(oldBundle.spi, oldEp);
    // Another server's publish does not wait on this revoke.
    await sync.push().timeout(const Duration(seconds: 2));
    expect(events, ['revoke $addr']);

    revoke.complete();
    await issued.future.timeout(const Duration(seconds: 2));
    expect(events, ['revoke $addr', 'revoked', 'issue $moved']);
  });

  test('a moved monitor\'s old address is not sent its password', () async {
    await openTestDb();
    addTearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });
    const moved = 'https://mon.example.com:3770';
    // Moved by sync, or by an edit whose revoke did not run.
    final bundle = monitorBundle(id: 'a', name: 'A', addr: moved)..save();
    final events = <String>[];
    final sync = WidgetSync.forTest(
      installationId: 'install',
      readTokenState: () async => jsonEncode([
        {
          'id': 'a',
          'nodeId': endpointOf(bundle).nodeId,
          'endpoint': addr,
          'expiresAt': 1900000000,
          'clientId': WidgetSync.widgetClientId('a', endpointOf(bundle).nodeId, 'install'),
        },
      ]),
      issueEndpointToken: (_, ep, _) async {
        events.add('issue ${ep.endpoint}');
        return ScopedToken(token: 't', endpoint: ep.endpoint, expiresAt: 1900000000);
      },
      revokeEndpointToken: (_, ep, _) async => events.add('revoke ${ep.url}'),
      writePayload: (_) async {},
    );
    addTearDown(sync.dispose);

    await sync.push().timeout(const Duration(seconds: 2));
    expect(events, ['issue $moved']);
  });

  test('a token minted before an edit to its server is not published',
      () async {
    await openTestDb();
    addTearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });
    final a = monitorSpi(id: 'a', name: 'A');
    monitorSpi(id: 'b', name: 'B', addr: 'https://10.0.0.2:3770');

    final bStarted = Completer<void>();
    final releaseB = Completer<void>();
    final published = <Map<String, dynamic>>[];
    final sync = WidgetSync.forTest(
      issueEndpointToken: (spi, ep, _) async {
        if (spi.id == 'b') {
          bStarted.complete();
          await releaseB.future;
        }
        return ScopedToken(
          token: 'tok-${spi.id}',
          endpoint: ep.endpoint,
          expiresAt: 1800000000,
        );
      },
      revokeEndpointToken: (_, _, _) async {},
      writePayload: (json) async =>
          published.add(jsonDecode(json) as Map<String, dynamic>),
    );
    addTearDown(sync.dispose);

    final push = sync.push();
    await bStarted.future.timeout(const Duration(seconds: 2));
    // A's token is minted; the edit and its revoke land before the publish.
    sync.revokeEditedServer(a);
    await Future<void>.delayed(Duration.zero);
    releaseB.complete();
    await push.timeout(const Duration(seconds: 2));

    final first = {for (final e in entries(published.first)) e['id']: e};
    expect(first['a']!.containsKey('token'), isFalse);
    expect(first['b']!['token'], 'tok-b');
  });

  test('a rename hands back the tokens scoped to the old id', () async {
    await openTestDb();
    addTearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });
    final queued = <String>[];
    final old = monitorSpi(id: 's1', name: 'S');
    revokeScopedTokensLeftBehind(
      old,
      monitorSpi(id: 's2', name: 'S'),
      queueWatchRevoke: (spi) => queued.add('watch ${spi.id}'),
      queueWidgetRevoke: (spi) => queued.add('widget ${spi.id}'),
    );
    expect(queued, ['watch s1', 'widget s1']);

    queued.clear();
    revokeScopedTokensLeftBehind(
      old,
      monitorSpi(id: 's1', name: 'Renamed'),
      queueWatchRevoke: (spi) => queued.add('watch ${spi.id}'),
      queueWidgetRevoke: (spi) => queued.add('widget ${spi.id}'),
    );
    expect(queued, isEmpty);

    // Turning off Monitor (while preserving its saved config) revokes tokens
    // and excludes the server from token reuse.
    final oldEndpoints = SpiRouteQuery.directMonitorEndpointsOf(old);
    final disabled = monitorSpi(id: 's1', name: 'S', enabled: false);
    revokeScopedTokensLeftBehind(
      old,
      disabled,
      oldEndpoints: oldEndpoints,
      queueWatchRevoke: (spi) => queued.add('watch ${spi.id}'),
      queueWidgetRevoke: (spi) => queued.add('widget ${spi.id}'),
    );
    expect(queued, ['watch s1', 'widget s1']);

    final reusable = reusableEndpointTokens(
      serverIds: const ['s1'],
      lookup: (_) => disabled,
      existing: {('s1', oldEndpoints.single.nodeId): tok('live-token')},
      now: DateTime.utc(2026, 1, 1),
    );
    expect(reusable, isEmpty);
  });

  group('what a widget is told about a server', () {
    setUp(() async {
      await openTestDb();
    });

    tearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });

    test('is everything it needs and no login', () {
      final result = payload(
        servers: [monitorSpi(id: 'a', name: 'Home', certSha256: 'abababababababababababababababababababababababababababababababab')],
        tokens: {'a': tok('widget-token')},
      );

      expect(result['v'], WidgetSync.payloadVersion);
      expect(entries(result), [
        {
          'id': 'a',
          'name': 'Home',
          'addr': addr,
          'token': 'widget-token',
          'expiresAt': 1800000000,
          'certSha256': 'abababababababababababababababababababababababababababababababab',
          'allowInsecure': false,
          'endpoints': [
            {
              'nodeId': RouteIds.monitorNode('a'),
              'addr': addr,
              'token': 'widget-token',
              'expiresAt': 1800000000,
              'certSha256': 'abababababababababababababababababababababababababababababababab',
              'allowInsecure': false,
            },
          ],
        },
      ]);
      // The agent password never leaves this app. A widget gets the scoped
      // read-only credential or it gets nothing.
      final entry = entries(result).single;
      expect(entry.containsKey('user'), isFalse);
      expect(entry.containsKey('pwd'), isFalse);
    });

    test('carries the plaintext opt-in, which is per server', () {
      // Android's `usesCleartextTraffic` lets the process speak plaintext at
      // all; it is not an answer about any one server. Without this flag the
      // widget would put a bearer token on an unencrypted wire for a server
      // whose owner never agreed to that.
      final result = payload(
        servers: [
          monitorSpi(
            id: 'a',
            name: 'Plain',
            addr: 'http://10.0.0.5:3770',
            allowInsecure: true,
          ),
        ],
        tokens: {'a': tok('t')},
      );

      expect(entries(result).single['allowInsecure'], isTrue);
    });

    test('normalises the address so a path can be appended to it', () {
      final result = payload(
        servers: [monitorSpi(id: 'a', name: 'A', addr: '  $addr/  ')],
        tokens: {'a': tok('t')},
      );

      expect(entries(result).single['addr'], addr);
    });

    test('carries the fallback normalised, and no key without one', () {
      final result = payload(
        servers: [
          monitorSpi(id: 'a', name: 'A', fallbackAddr: ' https://100.64.0.1:3770/ '),
          monitorSpi(id: 'b', name: 'B'),
        ],
        tokens: {'a': tok('t'), 'b': tok('u')},
      );

      expect(entries(result).first['fallbackAddr'], 'https://100.64.0.1:3770');
      expect(entries(result).last.containsKey('fallbackAddr'), isFalse);
    });

    test('is listed by name, which is how a picker is read', () {
      final result = payload(
        servers: [
          monitorSpi(id: 'c', name: 'zulu'),
          monitorSpi(id: 'a', name: 'Alpha'),
          monitorSpi(id: 'b', name: 'mike'),
        ],
        tokens: {'a': tok('a'), 'b': tok('b'), 'c': tok('c')},
      );

      expect(
        entries(result).map((e) => e['name']),
        ['Alpha', 'mike', 'zulu'],
      );
    });
  });

  group('a credential the platform is already holding', () {
    setUp(() async {
      await openTestDb();
    });

    tearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });

    test('is not published back over itself', () {
      // The renewal decision needs to know a token exists, its endpoint and
      // its deadline — never the bytes, which stay in the platform credential
      // store. So a reused one comes back as a placeholder, and publishing
      // that would write the placeholder *over* the real credential. Every
      // request after it answers 401, and nothing re-issues, because from
      // this side the server still looks like it has a token.
      //
      // Found on a device: the first push worked and the next one wedged it.
      final result = payload(
        servers: [monitorSpi(id: 'a', name: 'A')],
        tokens: {
          'a': const ScopedToken.held(endpoint: addr, expiresAt: 1800000000),
        },
      );

      final entry = entries(result).single;
      expect(entry.containsKey('token'), isFalse);
      // The deadline still travels: the native side keeps the credential it
      // has and needs to agree about when it lapses.
      expect(entry['expiresAt'], 1800000000);
    });

    test('but a freshly issued one is', () {
      final result = payload(
        servers: [monitorSpi(id: 'a', name: 'A')],
        tokens: {'a': tok('brand-new')},
      );

      expect(entries(result).single['token'], 'brand-new');
    });

    test('and it still counts as reusable', () {
      // The other half of the same decision: a held token has to satisfy
      // `servesEndpoint`, or every push would mint a replacement for a
      // credential that was working.
      final held = const ScopedToken.held(
        endpoint: addr,
        expiresAt: 1800000000,
      );

      expect(held.isEmpty, isFalse);
      expect(
        held.servesEndpoint(addr, DateTime.utc(2026, 8, 26)),
        isTrue,
      );
    });
  });

  group('a server the app could not get a token for', () {
    setUp(() async {
      await openTestDb();
    });

    tearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });

    test('is still published, without one', () {
      // Dropping it would empty a configuration screen because an agent was
      // briefly unreachable. The widget can still show a name and say it
      // cannot reach the agent, and the next push repairs it.
      final result = payload(servers: [monitorSpi(id: 'a', name: 'A')]);

      final entry = entries(result).single;
      expect(entry['id'], 'a');
      expect(entry.containsKey('token'), isFalse);
      // Zero is what the native side reads as "there is no credential here",
      // as distinct from one that has not been renewed yet.
      expect(entry['expiresAt'], 0);
    });

    test('and an empty token counts as none', () {
      final result = payload(
        servers: [monitorSpi(id: 'a', name: 'A')],
        tokens: {'a': tok('')},
      );

      expect(entries(result).single.containsKey('token'), isFalse);
    });
  });

  test('a server with no monitor agent is not published at all', () async {
    await openTestDb();
    addTearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });
    // A widget speaks HTTP to an agent and has no SSH client, so an SSH-only
    // server would be an entry it could never load.
    final result = payload(
      servers: [
        seedSshServer(name: 'SSH only', id: 'ssh', host: '10.0.0.9'),
        monitorSpi(id: 'a', name: 'A'),
      ],
      tokens: {'a': tok('t')},
    );

    expect(entries(result).single['id'], 'a');
  });

  test('a monitor behind the app\'s own tailnet is not published', () async {
    // The widget and the watch dial the address themselves, outside the
    // process that runs the userspace tailnet.
    await openTestDb();
    addTearDown(() async {
      await getIt.reset();
      await closeTestDb();
    });
    Stores.tailscaleAccount.put(const TailscaleAccount(id: 'acc', name: 'Tailnet'));
    Stores.node.put(
      const TailscaleNode(id: 'ts-acc', name: 'Tailnet', accountId: 'acc'),
    );
    final direct = monitorSpi(id: 's1', name: 'S');
    final directEndpoints = SpiRouteQuery.directMonitorEndpointsOf(direct);
    final tailnet = monitorSpi(id: 's1', name: 'S', via: 'ts-acc');
    expect(
      entries(payload(servers: [tailnet], tokens: {'s1': tok('t')})),
      isEmpty,
    );
    expect(
      reusableEndpointTokens(
        serverIds: const ['s1'],
        lookup: (_) => tailnet,
        existing: {('s1', directEndpoints.single.nodeId): tok('live-token')},
        now: DateTime.utc(2026, 1, 1),
      ),
      isEmpty,
    );

    final queued = <String>[];
    revokeScopedTokensLeftBehind(
      direct,
      tailnet,
      oldEndpoints: directEndpoints,
      queueWatchEndpointRevoke: (_, ep) => queued.add('watch ${ep.nodeId}'),
      queueWidgetEndpointRevoke: (_, ep) => queued.add('widget ${ep.nodeId}'),
    );
    expect(queued, [
      'watch ${directEndpoints.single.nodeId}',
      'widget ${directEndpoints.single.nodeId}',
    ]);

    expect(WidgetSync.monitorServers(), isEmpty);
    expect(WatchSync.syncedServerIds(), isEmpty);
  });

  group('the client id a widget token is scoped to', () {
    test('names the server', () {
      expect(WidgetSync.widgetClientId('abc'), 'widget:abc');
    });

    test('is not the watch app\'s and stays under the 128-byte cap', () {
      // The agent keys `watch_tokens` by (subject, client_id), so these being
      // different strings is the whole reason unpairing a watch leaves the
      // widgets working, and removing a widget does not log a watch out. One
      // shared id would make either action revoke both.
      expect(
        WidgetSync.widgetClientId('abc'),
        isNot(WatchSync.watchClientId('abc')),
      );
      final widgetScoped = WidgetSync.widgetClientId('abc', 'mn-1');
      final widgetInstalled = WidgetSync.widgetClientId(
        'abc',
        'mn-1',
        'install-mac',
      );
      final widgetOtherInstall = WidgetSync.widgetClientId(
        'abc',
        'mn-1',
        'install-iphone',
      );
      final widgetOtherNode = WidgetSync.widgetClientId(
        'abc',
        'mn-2',
        'install-mac',
      );
      final watchScoped = WatchSync.watchClientId('abc', 'mn-1');
      expect(widgetScoped, startsWith('widget2:'));
      expect(widgetInstalled, startsWith('widget3:'));
      expect(watchScoped, startsWith('watch2:'));
      expect(widgetScoped, isNot(watchScoped));
      expect(widgetInstalled, isNot(widgetScoped));
      expect(widgetInstalled, isNot(widgetOtherInstall));
      expect(widgetInstalled, isNot(widgetOtherNode));
      expect(widgetInstalled, isNot(watchScoped));
      expect(widgetScoped.length, lessThanOrEqualTo(128));
      expect(widgetInstalled.length, lessThanOrEqualTo(128));
      expect(watchScoped.length, lessThanOrEqualTo(128));
      final longWidget = WidgetSync.widgetClientId(
        's' * 80,
        'n' * 80,
        'i' * 80,
      );
      final longWatch = WatchSync.watchClientId('s' * 80, 'n' * 80);
      expect(longWidget.length, lessThanOrEqualTo(128));
      expect(longWatch.length, lessThanOrEqualTo(128));

      // Embedded NUL bytes in crafted share IDs must never collide widget3 slots.
      expect(
        WidgetSync.widgetClientId('a\x00b', 'c', 'install'),
        isNot(WidgetSync.widgetClientId('a', 'b\x00c', 'install')),
      );
      expect(
        WidgetSync.widgetClientId('a', 'b', 'install\x00x'),
        isNot(WidgetSync.widgetClientId('x\x00a', 'b', 'install')),
      );
    });

    test('mints only primary direct widget token and excludes secondary & via-hop MonitorNodes (#2107)', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      Stores.credential.put(
        const route.MonitorCredential(id: 'mc-w', name: 'mc-w', pwd: 'secret'),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-w1',
          name: 'mn-w1',
          url: Uri.parse('https://10.0.0.1:3770'),
          credentialId: 'mc-w',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-w2',
          name: 'mn-w2',
          url: Uri.parse('https://wan.example.com:3770'),
          credentialId: 'mc-w',
        ),
      );
      Stores.node.put(
        const ProxyNode(
          id: 'px-w',
          name: 'px-w',
          type: ProxyType.socks5,
          host: '10.0.0.8',
          port: 1080,
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-w-via',
          name: 'mn-w-via',
          url: Uri.parse('https://10.0.0.5:3770'),
          credentialId: 'mc-w',
          via: 'px-w',
        ),
      );
      const spi = Spi(
        id: 'srv-w',
        name: 'WidgetMulti',
        routes: [
          ServerRoute(nodeId: 'mn-w1'),
          ServerRoute(nodeId: 'mn-w2'),
          ServerRoute(nodeId: 'mn-w-via'),
        ],
      );
      Stores.server.put(spi);

      final issuedIds = <String>[];
      Map<String, dynamic>? published;
      final sync = WidgetSync.forTest(
        issueEndpointToken: (s, ep, clientId) async {
          issuedIds.add(clientId);
          return ScopedToken(
            token: 'wtok-${ep.nodeId}',
            endpoint: ep.endpoint,
            expiresAt: 1900000000,
          );
        },
        revokeEndpointToken: (_, _, _) async {},
        writePayload: (json) async =>
            published = jsonDecode(json) as Map<String, dynamic>,
      );
      addTearDown(sync.dispose);

      await sync.push();

      expect(issuedIds, [
        WidgetSync.widgetClientId('srv-w', 'mn-w1', sync.ensureInstallationId()),
      ]);
      final row = entries(published!).single;
      expect(row['addr'], 'https://10.0.0.1:3770');
      // Independent MonitorNodes must not share the primary token via legacy
      // `fallbackAddr`, and secondary unstored endpoints must not be minted.
      expect(row['fallbackAddr'], isNull);
      expect(row['token'], 'wtok-mn-w1');
      final eps = (row['endpoints'] as List).cast<Map<Object?, Object?>>();
      expect(eps.map((e) => (e['nodeId'], e['token'])).toList(), [
        ('mn-w1', 'wtok-mn-w1'),
      ]);
    });

    test('omits token when minted endpoint mismatches resolved address', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      final result = WidgetSync.payloadFrom(
        servers: [monitorSpi(id: 'a', name: 'A', addr: 'https://10.0.0.9:3770')],
        tokens: {
          'a': const ScopedToken(
            token: 'stale-token',
            endpoint: 'https://10.0.0.1:3770',
            expiresAt: 1900000000,
          ),
        },
      );
      final row = entries(result).single;
      expect(row['addr'], 'https://10.0.0.9:3770');
      expect(row.containsKey('token'), isFalse);
      expect(row['expiresAt'], 0);
      final ep = (row['endpoints'] as List).single as Map;
      expect(ep.containsKey('token'), isFalse);
      expect(ep['expiresAt'], 0);
    });

    test('failed native persistence does not revoke legacy widget token', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-fail', name: 'Fail');
      final revoked = <String>[];
      final futureExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;
      final sync = WidgetSync.forTest(
        readTokenState: () async => jsonEncode([
          {'id': 'srv-fail', 'endpoint': addr, 'expiresAt': futureExpiry},
        ]),
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 'new-tok',
          endpoint: ep.endpoint,
          expiresAt: futureExpiry,
        ),
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (_) async => false,
      );
      addTearDown(sync.dispose);

      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(revoked, isEmpty);
    });

    test('revokeEndpoint checks live native token state without a prior push', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      final spi = monitorSpi(id: 'srv-live', name: 'Live');
      final revoked = <String>[];
      final legacyRevoked = Completer<void>();
      final sync = WidgetSync.forTest(
        readTokenState: () async => jsonEncode([
          {'id': 'srv-live', 'endpoint': addr, 'expiresAt': 1900000000},
        ]),
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 't',
          endpoint: ep.endpoint,
          expiresAt: 1900000000,
        ),
        revokeEndpointToken: (_, _, clientId) async {
          revoked.add(clientId);
          if (clientId == 'widget:srv-live' && !legacyRevoked.isCompleted) {
            legacyRevoked.complete();
          }
        },
        writePayload: (_) async {},
      );
      addTearDown(sync.dispose);

      sync.revokeEditedServer(spi);
      await legacyRevoked.future.timeout(const Duration(seconds: 2));
      expect(revoked, contains('widget:srv-live'));
    });

    test('primary reorder during push does not revoke legacy token whose replacement was omitted', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      Stores.credential.put(
        const route.MonitorCredential(id: 'mc-ro', name: 'mc-ro', pwd: 'secret'),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-a',
          name: 'mn-a',
          url: Uri.parse('https://10.0.0.40:3770'),
          credentialId: 'mc-ro',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-b',
          name: 'mn-b',
          url: Uri.parse('https://10.0.0.41:3770'),
          credentialId: 'mc-ro',
        ),
      );
      const spiA = Spi(
        id: 'srv-ro-a',
        name: 'A',
        routes: [ServerRoute(nodeId: 'mn-a'), ServerRoute(nodeId: 'mn-b')],
      );
      monitorSpi(
        id: 'srv-ro-b',
        name: 'B',
        addr: 'https://10.0.0.42:3770',
      );
      Stores.server.put(spiA);

      final otherStarted = Completer<void>();
      final releaseOther = Completer<void>();
      final mnBStarted = Completer<void>();
      final releaseMnB = Completer<void>();
      final revoked = <String>[];
      final futureExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;

      final sync = WidgetSync.forTest(
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-ro-a',
            'endpoint': 'https://10.0.0.40:3770',
            'expiresAt': futureExpiry,
          },
        ]),
        issueEndpointToken: (s, ep, _) async {
          if (s.id == 'srv-ro-b') {
            if (!otherStarted.isCompleted) otherStarted.complete();
            await releaseOther.future;
          }
          if (s.id == 'srv-ro-a' && ep.nodeId == 'mn-b') {
            if (!mnBStarted.isCompleted) mnBStarted.complete();
            await releaseMnB.future;
          }
          return ScopedToken(
            token: 'new-${s.id}-${ep.nodeId}',
            endpoint: ep.endpoint,
            expiresAt: futureExpiry,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (_) async => true,
      );
      addTearDown(sync.dispose);

      final firstPush = sync.push();
      await otherStarted.future.timeout(const Duration(seconds: 2));

      // Reorder mn-b ahead of mn-a while the push waits on srv-ro-b's mint.
      Stores.server.put(
        const Spi(
          id: 'srv-ro-a',
          name: 'A',
          routes: [ServerRoute(nodeId: 'mn-b'), ServerRoute(nodeId: 'mn-a')],
        ),
      );
      releaseOther.complete();
      await firstPush.timeout(const Duration(seconds: 2));
      await mnBStarted.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);

      // The acknowledged first payload published mn-b without any confirmed
      // replacement token yet, so mn-a's legacy token must NOT be revoked yet.
      expect(revoked, isNot(contains('widget:srv-ro-a')));

      // Once the follow-up push finishes minting and persisting mn-b's
      // replacement token, mn-a's displaced legacy token IS revoked cleanly.
      releaseMnB.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(revoked, contains('widget:srv-ro-a'));
    });

    test('partial native persistence records saved slot without reissuing and retries failed legacy delete on deletion', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      final spiA = monitorSpi(id: 'srv-pa', name: 'A', addr: 'https://10.0.0.51:3770');
      monitorSpi(id: 'srv-pb', name: 'B', addr: 'https://10.0.0.52:3770');

      final futureExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;
      var nativeState = [
        {'id': 'srv-pa', 'endpoint': 'https://10.0.0.51:3770', 'expiresAt': futureExpiry},
        {'id': 'srv-pb', 'endpoint': 'https://10.0.0.52:3770', 'expiresAt': futureExpiry},
      ];
      final issued = <String>[];
      final revoked = <String>[];
      var failLegacyDelete = true;

      final sync = WidgetSync.forTest(
        readTokenState: () async => jsonEncode(nativeState),
        issueEndpointToken: (s, ep, clientId) async {
          issued.add(clientId);
          return ScopedToken(
            token: 'new-${s.id}',
            endpoint: ep.endpoint,
            expiresAt: futureExpiry,
          );
        },
        revokeEndpointToken: (s, ep, clientId) async {
          revoked.add(clientId);
          if (clientId == 'widget:srv-pa' && failLegacyDelete) {
            throw StateError('offline');
          }
        },
        writePayloadAck: (_) async {
          // Simulate native saving A (with nodeId) while B fails.
          nativeState = [
            {
              'id': 'srv-pa',
              'nodeId': RouteIds.monitorNode('srv-pa'),
              'endpoint': 'https://10.0.0.51:3770',
              'expiresAt': futureExpiry,
            },
            {
              'id': 'srv-pb',
              'endpoint': 'https://10.0.0.52:3770',
              'expiresAt': futureExpiry,
            },
          ];
          return false;
        },
      );
      addTearDown(sync.dispose);

      await sync.push().timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);

      // A's replacement persisted -> A's legacy DELETE attempted (failed, kept
      // pending). B failed -> B's legacy DELETE NOT attempted.
      expect(revoked, ['widget:srv-pa']);
      expect(issued, hasLength(2));

      // Second push: A must NOT be reissued (its persisted nodeId is known),
      // while B retries minting.
      await sync.push().timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(
        issued.where(
          (c) =>
              c ==
              WidgetSync.widgetClientId(
                'srv-pa',
                RouteIds.monitorNode('srv-pa'),
                sync.ensureInstallationId(),
              ),
        ),
        hasLength(1),
      );
      expect(
        issued.where(
          (c) =>
              c ==
              WidgetSync.widgetClientId(
                'srv-pb',
                RouteIds.monitorNode('srv-pb'),
                sync.ensureInstallationId(),
              ),
        ),
        hasLength(2),
      );

      // Agent comes back online and user deletes A: persisted pending legacy
      // revoke must still fire `widget:srv-pa` during server deletion.
      failLegacyDelete = false;
      revoked.clear();
      sync.revokeServer(spiA);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(revoked, contains('widget:srv-pa'));
    });

    test('failed token-state read defers publish so removed legacy server is not stranded', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      // Server's only Monitor node is proxied (`via: 'ssh-jump'`), so it is
      // absent from `published` — yet native still holds a legacy widget token.
      Stores.credential.put(
        const route.MonitorCredential(id: 'mc-px', name: 'mc-px', pwd: 'secret'),
      );
      Stores.credential.put(
        const route.SshCredential(id: 'sc-px', name: 'sc-px', user: 'root'),
      );
      Stores.node.put(
        const SshNode(
          id: 'ssh-jump',
          name: 'ssh-jump',
          host: '10.0.0.1',
          port: 22,
          credentialId: 'sc-px',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-px',
          name: 'mn-px',
          url: Uri.parse('https://10.0.0.60:3770'),
          credentialId: 'mc-px',
          via: 'ssh-jump',
        ),
      );
      const spi = Spi(
        id: 'srv-px',
        name: 'Proxied',
        routes: [ServerRoute(nodeId: 'mn-px')],
      );
      Stores.server.put(spi);

      final futureExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;
      var failRead = true;
      final written = <String>[];
      final revoked = <String>[];

      final sync = WidgetSync.forTest(
        readTokenState: () async {
          if (failRead) throw Exception('channel temporarily unavailable');
          return jsonEncode([
            {
              'id': 'srv-px',
              'endpoint': 'https://10.0.0.60:3770',
              'expiresAt': futureExpiry,
            },
          ]);
        },
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 'unexpected',
          endpoint: ep.endpoint,
          expiresAt: futureExpiry,
        ),
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (raw) async {
          written.add(raw);
          return true;
        },
      );
      addTearDown(sync.dispose);

      // While native token-state read fails, publish must be deferred so
      // `srv-px` is not dropped without journaling and revoking its legacy token.
      await sync.push();
      expect(written, isEmpty);
      expect(revoked, isEmpty);

      // Once native token-state read recovers, push publishes the empty list
      // and revokes the legacy `widget:srv-px` token via the proxied node's
      // matching credentials.
      failRead = false;
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(written, hasLength(1));
      expect(revoked, contains('widget:srv-px'));
    });

    test('installationId persists in local sync_state and isolates synced devices', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-iso', name: 'Iso');

      final first = WidgetSync.forTest(
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 't1',
          endpoint: ep.endpoint,
          expiresAt: 1900000000,
        ),
        writePayload: (_) async {},
      );
      final second = WidgetSync.forTest(
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 't2',
          endpoint: ep.endpoint,
          expiresAt: 1900000000,
        ),
        writePayload: (_) async {},
      );
      addTearDown(first.dispose);
      addTearDown(second.dispose);

      expect(first.ensureInstallationId(), isNotEmpty);
      expect(second.ensureInstallationId(), first.ensureInstallationId());

      // Two separate installations (e.g. Mac + iPhone) never revoke each other's
      // tokens or touch `widget2:` when starting from empty native state.
      final macIssued = <String>[];
      final macRevoked = <String>[];
      final macSync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => '[]',
        issueEndpointToken: (_, ep, clientId) async {
          macIssued.add(clientId);
          return ScopedToken(
            token: 'mac-tok',
            endpoint: ep.endpoint,
            expiresAt: 1900000000,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => macRevoked.add(clientId),
        writePayloadAck: (_) async => true,
      );
      final phoneIssued = <String>[];
      final phoneRevoked = <String>[];
      final phoneSync = WidgetSync.forTest(
        installationId: 'install-iphone',
        readTokenState: () async => '[]',
        issueEndpointToken: (_, ep, clientId) async {
          phoneIssued.add(clientId);
          return ScopedToken(
            token: 'phone-tok',
            endpoint: ep.endpoint,
            expiresAt: 1900000000,
          );
        },
        revokeEndpointToken: (_, _, clientId) async =>
            phoneRevoked.add(clientId),
        writePayloadAck: (_) async => true,
      );
      addTearDown(macSync.dispose);
      addTearDown(phoneSync.dispose);

      await macSync.push();
      await phoneSync.push();
      await Future<void>.delayed(Duration.zero);

      final nodeId = RouteIds.monitorNode('srv-iso');
      expect(macIssued, [
        WidgetSync.widgetClientId('srv-iso', nodeId, 'install-mac'),
      ]);
      expect(phoneIssued, [
        WidgetSync.widgetClientId('srv-iso', nodeId, 'install-iphone'),
      ]);
      expect(macIssued.single, isNot(phoneIssued.single));
      expect(macRevoked, isEmpty);
      expect(phoneRevoked, isEmpty);
    });

    group('a credential', () {
      /// What the native side holds, as it stores what it is sent.
      late List<Map<String, Object?>> native;
      late List<String> issued;
      late WidgetSync sync;
      Future<void> Function(Spi spi)? beforeIssue;

      setUp(() async {
        await openTestDb();
        native = [];
        issued = [];
        beforeIssue = null;
        sync = WidgetSync.forTest(
          installationId: 'install-iphone',
          readTokenState: () async => jsonEncode(native),
          issueEndpointToken: (spi, ep, clientId) async {
            await beforeIssue?.call(spi);
            issued.add('${spi.id} ${ep.pwd}');
            return ScopedToken(token: 'tok${issued.length}', endpoint: ep.endpoint, expiresAt: 4000000000, clientId: clientId);
          },
          revokeEndpointToken: (_, _, _) async {},
          writePayloadAck: (raw) async {
            final servers = ((jsonDecode(raw) as Map<String, dynamic>)['servers'] as List).cast<Map<String, dynamic>>();
            final held = {for (final e in native) e['id']: e};
            native = [
              for (final s in servers)
                for (final ep in (s['endpoints'] as List).cast<Map<String, dynamic>>())
                  if (ep['token'] == null)
                    ?held[s['id']]
                  else
                    {
                      'id': s['id'],
                      'nodeId': ep['nodeId'],
                      'endpoint': ep['addr'],
                      'expiresAt': ep['expiresAt'],
                      'clientId': ep['clientId'],
                    },
            ];
            return true;
          },
        );
      });

      tearDown(() async {
        sync.dispose();
        await getIt.reset();
        await closeTestDb();
      });

      test('issued to another password is asked for again, once', () async {
        final bundle = monitorBundle(id: 'srv', name: 'S')..save();
        await sync.push();
        await sync.push();
        expect(issued, ['srv secret']);

        Stores.credential.put(route.MonitorCredential(id: 'srv:mon-cred', ownerServerId: 'srv', pwd: 'changed'));
        await sync.push();
        await sync.push();
        expect(issued, ['srv secret', 'srv changed']);
        expect(bundle.spi.id, 'srv');
      });

      test('the widget has dropped is asked for when the app is opened', () async {
        monitorSpi(id: 'srv', name: 'S');
        await sync.push();
        await sync.pushIfMissing();
        expect(issued, hasLength(1));
        // Refused by its agent: the widget let go of it.
        native = [];
        final reopened = WidgetSync.forTest(
          installationId: 'install-iphone',
          readTokenState: () async => jsonEncode(native),
          issueEndpointToken: (spi, ep, clientId) async {
            issued.add(spi.id);
            return ScopedToken(token: 'again', endpoint: ep.endpoint, expiresAt: 4000000000, clientId: clientId);
          },
          writePayloadAck: (_) async => true,
        );
        addTearDown(reopened.dispose);
        await reopened.pushIfMissing();
        expect(issued, hasLength(2));
      });

      test('is not held up by another server\'s', () async {
        monitorSpi(id: 'off', name: 'Off');
        monitorSpi(id: 'on', name: 'On', addr: 'https://10.0.0.2:3770');
        final reached = Completer<void>();
        beforeIssue = (spi) async {
          if (spi.id == 'on') return reached.complete();
          // As one that is out of reach: answers only after the other has.
          await reached.future.timeout(const Duration(seconds: 5));
        };
        await sync.push();
        expect(issued.toSet(), {'off secret', 'on secret'});
      });
    });

    test('upgrades existing widget2 slot to per-installation widget3 without revoking shared widget2', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      final spi = monitorSpi(id: 'srv-v2', name: 'V2');
      final nodeId = RouteIds.monitorNode('srv-v2');
      final expectedV3Id = WidgetSync.widgetClientId(
        'srv-v2',
        nodeId,
        'install-iphone',
      );
      final futureExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;
      final newerExpiry = futureExpiry + 3600;

      var nativeExpiry = futureExpiry;
      String? nativeClientId;
      var allowPersist = false;
      final issued = <String>[];
      final revoked = <String>[];

      final sync = WidgetSync.forTest(
        installationId: 'install-iphone',
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-v2',
            'nodeId': nodeId,
            'endpoint': addr,
            'expiresAt': nativeExpiry,
            'clientId': ?nativeClientId,
          },
        ]),
        issueEndpointToken: (_, ep, clientId) async {
          issued.add(clientId);
          return ScopedToken(
            token: 'v3-tok',
            endpoint: ep.endpoint,
            expiresAt: newerExpiry,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (raw) async {
          if (!allowPersist) return false;
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          final entry = (decoded['servers'] as List).single as Map<String, dynamic>;
          expect(entry['clientId'], expectedV3Id);
          nativeExpiry = newerExpiry;
          nativeClientId = entry['clientId'] as String?;
          return true;
        },
      );
      addTearDown(sync.dispose);

      // 1. Native persistence fails -> shared widget2 is not revoked and
      //    upgrade is not marked complete.
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, [expectedV3Id]);
      expect(revoked, isEmpty);

      // 2. Native persistence succeeds -> widget3 recorded, shared widget2 is
      //    left to expire naturally so other synced installations stay online.
      allowPersist = true;
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, hasLength(2));
      expect(revoked, isEmpty);

      // 3. Subsequent pushes reuse persisted widget3 (no re-mint, no revoke).
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, hasLength(2));
      expect(revoked, isEmpty);

      // 4. Deleting the server revokes only this installation's widget3 slot.
      sync.revokeServer(spi);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(revoked, [expectedV3Id]);
    });

    test('revokeEndpoint does not revoke shared widget2 slot when not yet upgraded', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      final spi = monitorSpi(id: 'srv-v2-edit', name: 'V2Edit');
      final nodeId = RouteIds.monitorNode('srv-v2-edit');
      final legacyV2Id = WidgetSync.legacyScopedWidgetClientId(
        'srv-v2-edit',
        nodeId,
      );
      final expectedV3Id = WidgetSync.widgetClientId(
        'srv-v2-edit',
        nodeId,
        'install-iphone',
      );
      final revoked = <String>[];
      final v3Revoked = Completer<void>();

      final sync = WidgetSync.forTest(
        installationId: 'install-iphone',
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-v2-edit',
            'nodeId': nodeId,
            'endpoint': addr,
            'expiresAt': 1900000000,
          },
        ]),
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 't',
          endpoint: ep.endpoint,
          expiresAt: 1900000000,
        ),
        revokeEndpointToken: (_, _, clientId) async {
          revoked.add(clientId);
          if (clientId == expectedV3Id && !v3Revoked.isCompleted) {
            v3Revoked.complete();
          }
        },
        writePayload: (_) async {},
      );
      addTearDown(sync.dispose);

      sync.revokeEditedServer(spi);
      await v3Revoked.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(revoked, [expectedV3Id]);
      expect(revoked, isNot(contains(legacyV2Id)));
    });

    test('offline widget3 renewal preserves upgraded metadata and never revokes widget2', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-renew', name: 'Renew');
      final nodeId = RouteIds.monitorNode('srv-renew');
      final farExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;
      final dueExpiry =
          DateTime.now().add(const Duration(days: 5)).millisecondsSinceEpoch ~/
          1000;

      var nativeState = <Map<String, Object?>>[];
      var offline = false;
      final issued = <String>[];
      final revoked = <String>[];

      final sync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => jsonEncode(nativeState),
        issueEndpointToken: (_, ep, clientId) async {
          if (offline) throw StateError('agent offline');
          issued.add(clientId);
          return ScopedToken(
            token: 'v3-tok-${issued.length}',
            endpoint: ep.endpoint,
            expiresAt: farExpiry,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (_) async {
          if (!offline) {
            nativeState = [
              {
                'id': 'srv-renew',
                'nodeId': nodeId,
                'endpoint': addr,
                'expiresAt': farExpiry,
              },
            ];
          }
          return true;
        },
      );
      addTearDown(sync.dispose);

      // 1. Initial mint on fresh Mac -> widget3 recorded.
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, hasLength(1));
      expect(revoked, isEmpty);

      // 2. Token enters 14-day renewal window while agent is offline; native
      //    keeps existing credential and returns persisted == true.
      nativeState = [
        {
          'id': 'srv-renew',
          'nodeId': nodeId,
          'endpoint': addr,
          'expiresAt': dueExpiry,
        },
      ];
      offline = true;
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(revoked, isEmpty);

      // 3. Agent comes back online -> renews widget3 cleanly without ever
      //    misclassifying the slot as widget2 or issuing DELETE widget2:.
      offline = false;
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, hasLength(2));
      expect(revoked, isEmpty);
    });

    test('offline upgrade of single-endpoint widget2 retains widget2 identity and never revokes v1 or shared widget2', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-single-v2', name: 'SingleV2');
      final nodeId = RouteIds.monitorNode('srv-single-v2');
      final farExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;

      // Seed legacy widget2 upgraded metadata (no installationId field).
      Stores.server.db.execute(
        'INSERT INTO sync_state (k, v) VALUES (?, ?) '
        'ON CONFLICT (k) DO UPDATE SET v = excluded.v;',
        [
          'local:widget_upgraded_slots',
          jsonEncode({
            'srv-single-v2': {
              'nodeId': nodeId,
              'endpoint': addr,
              'expiresAt': farExpiry,
            },
          }),
        ],
      );

      var offline = true;
      final issued = <String>[];
      final revoked = <String>[];
      final sync = WidgetSync.forTest(
        installationId: 'install-android',
        // Single-endpoint native build omits `nodeId`.
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-single-v2',
            'endpoint': addr,
            'expiresAt': farExpiry,
          },
        ]),
        issueEndpointToken: (_, ep, clientId) async {
          if (offline) throw StateError('offline');
          issued.add(clientId);
          return ScopedToken(
            token: 'v3-tok',
            endpoint: ep.endpoint,
            expiresAt: farExpiry + 60,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (_) async => true,
      );
      addTearDown(sync.dispose);

      // Offline push must preserve the widget2 metadata rather than dropping
      // it and falling back to v1 `widget:<id>`.
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(revoked, isEmpty);

      // Online upgrade mints widget3 and leaves shared widget2 untouched
      // (and does NOT falsely revoke v1 `widget:srv-single-v2`).
      offline = false;
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, [
        WidgetSync.widgetClientId('srv-single-v2', nodeId, 'install-android'),
      ]);
      expect(revoked, isEmpty);
    });

    test('superseded widget3 installationId revokes prior widget3 instead of widget2', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-old-v3', name: 'OldV3');
      final nodeId = RouteIds.monitorNode('srv-old-v3');
      final oldV3Id = WidgetSync.widgetClientId(
        'srv-old-v3',
        nodeId,
        'install-old',
      );
      final newV3Id = WidgetSync.widgetClientId(
        'srv-old-v3',
        nodeId,
        'install-new',
      );
      final farExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;

      Stores.server.db.execute(
        'INSERT INTO sync_state (k, v) VALUES (?, ?) '
        'ON CONFLICT (k) DO UPDATE SET v = excluded.v;',
        [
          'local:widget_upgraded_slots',
          jsonEncode({
            'srv-old-v3': {
              'nodeId': nodeId,
              'endpoint': addr,
              'expiresAt': farExpiry,
              'installationId': 'install-old',
            },
          }),
        ],
      );

      final issued = <String>[];
      final revoked = <String>[];
      final sync = WidgetSync.forTest(
        installationId: 'install-new',
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-old-v3',
            'nodeId': nodeId,
            'endpoint': addr,
            'expiresAt': farExpiry,
          },
        ]),
        issueEndpointToken: (_, ep, clientId) async {
          issued.add(clientId);
          return ScopedToken(
            token: 'new-v3-tok',
            endpoint: ep.endpoint,
            expiresAt: farExpiry + 60,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (_) async => true,
      );
      addTearDown(sync.dispose);

      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, [newV3Id]);
      expect(revoked, [oldV3Id]);
    });

    test('native-reported clientId recovers widget3 after crash before upgradedMeta write', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-crash', name: 'CrashRecovery');
      final nodeId = RouteIds.monitorNode('srv-crash');
      final v3Id = WidgetSync.widgetClientId(
        'srv-crash',
        nodeId,
        'install-mac',
      );
      final farExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;

      // Simulate app exit right after native persisted the widget3 credential
      // and before Dart wrote `local:widget_upgraded_slots` (table is empty).
      final issued = <String>[];
      final revoked = <String>[];
      final sync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-crash',
            'nodeId': nodeId,
            'clientId': v3Id,
            'endpoint': addr,
            'expiresAt': farExpiry,
          },
        ]),
        issueEndpointToken: (_, ep, clientId) async {
          issued.add(clientId);
          return ScopedToken(
            token: 'unexpected-mint',
            endpoint: ep.endpoint,
            expiresAt: farExpiry + 60,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (_) async => true,
      );
      addTearDown(sync.dispose);

      await sync.push();
      await Future<void>.delayed(Duration.zero);
      // Native clientId proves the slot is already this installation's widget3:
      // must reuse without re-minting (which would invalidate the live token).
      expect(issued, isEmpty);
      expect(revoked, isEmpty);
    });

    test('stale Keychain cleanup failure after empty-list removal still revokes remote legacy token', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      Stores.credential.put(
        const route.MonitorCredential(id: 'mc-rm', name: 'mc-rm', pwd: 'secret'),
      );
      Stores.credential.put(
        const route.SshCredential(
          id: 'ssh-cred-rm',
          name: 'ssh-cred-rm',
          user: 'root',
        ),
      );
      Stores.node.put(
        const SshNode(
          id: 'ssh-jump',
          name: 'ssh-jump',
          host: '10.0.0.1',
          port: 22,
          credentialId: 'ssh-cred-rm',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-rm',
          name: 'mn-rm',
          url: Uri.parse(addr),
          credentialId: 'mc-rm',
          via: 'ssh-jump',
        ),
      );
      Stores.server.put(
        const Spi(
          id: 'srv-rm-cleanup',
          name: 'RemovedCleanup',
          routes: [ServerRoute(nodeId: 'mn-rm')],
        ),
      );
      final farExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;
      var nativeRows = <Map<String, Object?>>[
        {
          'id': 'srv-rm-cleanup',
          'endpoint': addr,
          'expiresAt': farExpiry,
        },
      ];
      final revoked = <String>[];
      final sync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => jsonEncode(nativeRows),
        issueEndpointToken: (_, _, _) async =>
            throw StateError('no direct routes'),
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        // Native saved the empty server list (readback is now `[]`) but
        // returned `false` because local stale Keychain deletion failed.
        writePayloadAck: (_) async {
          nativeRows = [];
          return false;
        },
      );
      addTearDown(sync.dispose);

      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(revoked, ['widget:srv-rm-cleanup']);
    });

    test('revokeEndpoint does not revoke another node\'s slot sharing the same URL', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      Stores.credential.put(
        const route.MonitorCredential(
          id: 'mc-same',
          name: 'mc-same',
          pwd: 'secret',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-1',
          name: 'mn-1',
          url: Uri.parse(addr),
          credentialId: 'mc-same',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-2',
          name: 'mn-2',
          url: Uri.parse(addr),
          credentialId: 'mc-same',
        ),
      );
      const spi = Spi(
        id: 'srv-same-url',
        name: 'SameUrl',
        routes: [ServerRoute(nodeId: 'mn-1'), ServerRoute(nodeId: 'mn-2')],
      );
      Stores.server.put(spi);
      final ep2 = SpiRouteQuery.directMonitorEndpointsOf(spi)[1];
      final oldV3Node1 = WidgetSync.widgetClientId(
        'srv-same-url',
        'mn-1',
        'install-old',
      );
      final revoked = <String>[];

      final sync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-same-url',
            'nodeId': 'mn-1',
            'clientId': oldV3Node1,
            'endpoint': addr,
            'expiresAt': 1900000000,
          },
        ]),
        // Inject an issuer so widget sync is enabled on Linux runners too, and
        // decline minting from the automatic follow-up push so it cannot touch
        // `mn-1`'s slot.
        issueEndpointToken: (_, _, _) async =>
            throw StateError('decline follow-up mint'),
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayload: (_) async {},
      );
      addTearDown(sync.dispose);

      sync.revokeEndpoint(spi, ep2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        revoked,
        [WidgetSync.widgetClientId('srv-same-url', 'mn-2', 'install-mac')],
      );
      expect(revoked, isNot(contains(oldV3Node1)));
    });

    test('captures mint installationId before request even if sync_state recovers mid-flight', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-mid', name: 'MidRecover');
      final nodeId = RouteIds.monitorNode('srv-mid');
      final farExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;

      // Simulate `sync_state` temporarily unreadable before mint starts.
      Stores.server.db.execute('DROP TABLE sync_state;');

      String? firstMintedClientId;
      final issued = <String>[];
      final revoked = <String>[];
      var nativeRows = <Map<String, Object?>>[];

      final sync = WidgetSync.forTest(
        readTokenState: () async => jsonEncode(nativeRows),
        issueEndpointToken: (_, ep, clientId) async {
          issued.add(clientId);
          if (firstMintedClientId == null) {
            firstMintedClientId = clientId;
            // Storage recovers mid-request with a different persisted ID.
            Stores.server.db.execute(
              'CREATE TABLE sync_state (k TEXT PRIMARY KEY, v TEXT NOT NULL);',
            );
            Stores.server.db.execute(
              'INSERT INTO sync_state (k, v) VALUES (?, ?);',
              ['local:widget_installation_id', 'persisted-later'],
            );
          }
          return ScopedToken(
            token: 'tok-${issued.length}',
            endpoint: ep.endpoint,
            expiresAt: farExpiry + issued.length * 60,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (raw) async {
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          final entry =
              (decoded['servers'] as List).single as Map<String, dynamic>;
          nativeRows = [
            {
              'id': entry['id'],
              'nodeId': nodeId,
              'clientId': entry['clientId'],
              'endpoint': entry['addr'],
              'expiresAt': entry['expiresAt'],
            },
          ];
          return true;
        },
      );
      addTearDown(sync.dispose);

      // 1. First push records the ephemeral clientId actually minted, NOT
      //    `persisted-later` that became readable mid-request.
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      final persistedClientId = WidgetSync.widgetClientId(
        'srv-mid',
        nodeId,
        'persisted-later',
      );
      expect(firstMintedClientId, isNotNull);
      expect(firstMintedClientId, isNot(persistedClientId));
      expect(nativeRows.single['clientId'], firstMintedClientId);

      final metaRow = Stores.server.db
          .select('SELECT v FROM sync_state WHERE k = ? LIMIT 1;', [
            'local:widget_upgraded_slots',
          ])
          .firstOrNull;
      expect(metaRow, isNotNull);
      final metaMap =
          jsonDecode(metaRow!['v'] as String) as Map<String, dynamic>;
      final recordedInstallId =
          (metaMap['srv-mid'] as Map<String, dynamic>)['installationId']
              as String?;
      expect(recordedInstallId, isNotNull);
      expect(recordedInstallId, isNot('persisted-later'));
      expect(
        WidgetSync.widgetClientId('srv-mid', nodeId, recordedInstallId),
        firstMintedClientId,
      );

      // 2. Next push sees the recovered `persisted-later` ID, migrates to it,
      //    and revokes the exact superseded ephemeral `widget3:` slot.
      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, [firstMintedClientId, persistedClientId]);
      expect(revoked, [firstMintedClientId]);
    });

    test('sync_state recovery between token-state read and mint does not self-revoke replacement widget3', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-a', name: 'A');
      monitorSpi(id: 'srv-b', name: 'B', addr: 'https://10.0.0.2:3770');
      final nodeB = RouteIds.monitorNode('srv-b');
      final persistedB = WidgetSync.widgetClientId(
        'srv-b',
        nodeB,
        'persisted-id',
      );
      final farExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;

      // Simulate `sync_state` unreadable during `_heldTokens()` so `srv-b`'s
      // native `persisted-id` widget3 looks foreign; then recover during `srv-a`'s mint.
      Stores.server.db.execute('DROP TABLE sync_state;');

      final issued = <String>[];
      final revoked = <String>[];
      final sync = WidgetSync.forTest(
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-b',
            'nodeId': nodeB,
            'clientId': persistedB,
            'endpoint': 'https://10.0.0.2:3770',
            'expiresAt': farExpiry,
          },
        ]),
        issueEndpointToken: (spi, ep, clientId) async {
          issued.add(clientId);
          if (spi.id == 'srv-a') {
            Stores.server.db.execute(
              'CREATE TABLE sync_state (k TEXT PRIMARY KEY, v TEXT NOT NULL);',
            );
            Stores.server.db.execute(
              'INSERT INTO sync_state (k, v) VALUES (?, ?);',
              ['local:widget_installation_id', 'persisted-id'],
            );
          }
          return ScopedToken(
            token: 'tok-${spi.id}',
            endpoint: ep.endpoint,
            expiresAt: farExpiry + 60,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (_) async => true,
      );
      addTearDown(sync.dispose);

      await sync.push();
      await Future<void>.delayed(Duration.zero);
      expect(issued, contains(persistedB));
      expect(revoked, isNot(contains(persistedB)));
    });

    test('revokeServer revokes native widget3 token of a proxied/disabled node via pre-delete snapshot', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      Stores.credential.put(
        const route.MonitorCredential(
          id: 'mc-del-px',
          name: 'mc-del-px',
          pwd: 'secret',
        ),
      );
      Stores.credential.put(
        const route.SshCredential(
          id: 'sc-del-px',
          name: 'sc-del-px',
          user: 'root',
        ),
      );
      Stores.node.put(
        const SshNode(
          id: 'ssh-jump-del',
          name: 'ssh-jump-del',
          host: '10.0.0.1',
          port: 22,
          credentialId: 'sc-del-px',
        ),
      );
      Stores.node.put(
        MonitorNode(
          id: 'mn-del-px',
          name: 'mn-del-px',
          url: Uri.parse(addr),
          credentialId: 'mc-del-px',
          via: 'ssh-jump-del',
        ),
      );
      const spi = Spi(
        id: 'srv-del-px',
        name: 'DelProxied',
        routes: [ServerRoute(nodeId: 'mn-del-px')],
      );
      Stores.server.put(spi);
      final v3Id = WidgetSync.widgetClientId(
        'srv-del-px',
        'mn-del-px',
        'install-mac',
      );
      final revoked = <String>[];

      final sync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => jsonEncode([
          {
            'id': 'srv-del-px',
            'nodeId': 'mn-del-px',
            'clientId': v3Id,
            'endpoint': addr,
            'expiresAt': 1900000000,
          },
        ]),
        issueEndpointToken: (_, _, _) async =>
            throw StateError('unexpected mint'),
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayload: (_) async {},
      );
      addTearDown(sync.dispose);

      final finish = sync.beginServerDeletion(spi);
      Stores.server.deleteById(spi.id);
      sync.revokeServer(spi);
      finish();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(revoked, [v3Id]);
    });

    test('aborted deletion after a guarded push re-publishes the retained server', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      final spi = monitorSpi(id: 'srv-guard-push', name: 'GuardPush');
      final publishedIds = <List<String>>[];
      final recovered = Completer<void>();

      final sync = WidgetSync.forTest(
        installationId: 'install-mac',
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 'tok',
          endpoint: ep.endpoint,
          expiresAt: 1900000000,
        ),
        revokeEndpointToken: (_, _, _) async {},
        writePayload: (raw) async {
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          final ids = (decoded['servers'] as List)
              .map((e) => (e as Map<String, dynamic>)['id'] as String)
              .toList();
          publishedIds.add(ids);
          if (ids.contains('srv-guard-push') && !recovered.isCompleted) {
            recovered.complete();
          }
        },
      );
      addTearDown(sync.dispose);

      final finish = sync.beginServerDeletion(spi);
      await sync.push();
      expect(publishedIds.single, isEmpty);

      // Impact check rejects deletion -> releasing guard must re-publish.
      finish();
      await recovered.future.timeout(const Duration(seconds: 2));
      expect(publishedIds.last, ['srv-guard-push']);
    });

    group('classifyNativeTokenEntry', () {
      const install = 'install-mac';
      const oldInstall = 'install-old';
      const srv = 'srv-cls';
      const node = 'mn-1';
      final currentV3 = WidgetSync.widgetClientId(srv, node, install);
      final oldV3 = WidgetSync.widgetClientId(srv, node, oldInstall);
      final sharedV2 = WidgetSync.legacyScopedWidgetClientId(srv, node);
      final legacyV1 = WidgetSync.legacyWidgetClientId(srv);

      test('classifies native clientId with nodeId as current or legacy', () {
        final cur = WidgetSync.classifyNativeTokenEntryForTest(
          {
            'id': srv,
            'nodeId': node,
            'clientId': currentV3,
            'endpoint': '$addr/',
            'expiresAt': 1900000000,
          },
          currentInstallId: install,
        )!;
        expect(cur.isCurrent, isTrue);
        expect(cur.clientId, currentV3);
        expect(cur.resolvedNodeId, node);
        expect(cur.endpoint, addr);
        expect(cur.hasNativeClientId, isTrue);

        final foreign = WidgetSync.classifyNativeTokenEntryForTest(
          {
            'id': srv,
            'nodeId': node,
            'clientId': oldV3,
            'endpoint': addr,
            'expiresAt': 1900000000,
          },
          currentInstallId: install,
        )!;
        expect(foreign.isCurrent, isFalse);
        expect(foreign.clientId, oldV3);
        expect(foreign.resolvedNodeId, node);
      });

      test('classifies native clientId without nodeId via upgraded metadata or server lookup', () {
        final matchedViaMeta = WidgetSync.classifyNativeTokenEntryForTest(
          {
            'id': srv,
            'clientId': currentV3,
            'endpoint': addr,
            'expiresAt': 1900000000,
          },
          currentInstallId: install,
          upgraded: (nodeId: node, endpoint: addr, installationId: install),
        )!;
        expect(matchedViaMeta.isCurrent, isTrue);
        expect(matchedViaMeta.resolvedNodeId, node);

        final matchedViaEndpoints = WidgetSync.classifyNativeTokenEntryForTest(
          {
            'id': srv,
            'clientId': currentV3,
            'endpoint': addr,
            'expiresAt': 1900000000,
          },
          currentInstallId: install,
          endpointsOfServer: (_) => [
            DirectMonitorEndpoint(nodeId: node, url: addr),
          ],
        )!;
        expect(matchedViaEndpoints.isCurrent, isTrue);
        expect(matchedViaEndpoints.resolvedNodeId, node);

        final unmatched = WidgetSync.classifyNativeTokenEntryForTest(
          {
            'id': srv,
            'clientId': oldV3,
            'endpoint': addr,
            'expiresAt': 1900000000,
          },
          currentInstallId: install,
          upgraded: (nodeId: node, endpoint: addr, installationId: oldInstall),
        )!;
        expect(unmatched.isCurrent, isFalse);
        expect(unmatched.clientId, oldV3);
        expect(unmatched.resolvedNodeId, node);
      });

      test('classifies nodeId-only entries as current widget3, superseded widget3, or shared widget2', () {
        final cur = WidgetSync.classifyNativeTokenEntryForTest(
          {'id': srv, 'nodeId': node, 'endpoint': addr, 'expiresAt': 10},
          currentInstallId: install,
          upgraded: (nodeId: node, endpoint: addr, installationId: install),
        )!;
        expect(cur.isCurrent, isTrue);
        expect(cur.clientId, currentV3);

        final superseded = WidgetSync.classifyNativeTokenEntryForTest(
          {'id': srv, 'nodeId': node, 'endpoint': addr, 'expiresAt': 10},
          currentInstallId: install,
          upgraded: (nodeId: node, endpoint: addr, installationId: oldInstall),
        )!;
        expect(superseded.isCurrent, isFalse);
        expect(superseded.clientId, oldV3);

        final shared = WidgetSync.classifyNativeTokenEntryForTest(
          {'id': srv, 'nodeId': node, 'endpoint': addr, 'expiresAt': 10},
          currentInstallId: install,
          useUpgradedMetaFallback: false,
          upgraded: (nodeId: node, endpoint: addr, installationId: install),
        )!;
        expect(shared.isCurrent, isFalse);
        expect(shared.clientId, sharedV2);
        expect(WidgetSync.isSharedLegacyWidgetClientId(shared.clientId), isTrue);
      });

      test('classifies single-endpoint entries without nodeId or clientId as current widget3, shared widget2, or legacy v1', () {
        final cur = WidgetSync.classifyNativeTokenEntryForTest(
          {'id': srv, 'endpoint': addr, 'expiresAt': 10},
          currentInstallId: install,
          upgraded: (nodeId: node, endpoint: addr, installationId: install),
        )!;
        expect(cur.isCurrent, isTrue);
        expect(cur.clientId, currentV3);
        expect(cur.resolvedNodeId, node);

        final shared = WidgetSync.classifyNativeTokenEntryForTest(
          {'id': srv, 'endpoint': addr, 'expiresAt': 10},
          currentInstallId: install,
          upgraded: (nodeId: node, endpoint: addr, installationId: null),
        )!;
        expect(shared.isCurrent, isFalse);
        expect(shared.clientId, sharedV2);

        final v1 = WidgetSync.classifyNativeTokenEntryForTest(
          {'id': srv, 'endpoint': addr, 'expiresAt': 10},
          currentInstallId: install,
        )!;
        expect(v1.isCurrent, isFalse);
        expect(v1.clientId, legacyV1);
        expect(v1.resolvedNodeId, isNull);

        expect(
          WidgetSync.classifyNativeTokenEntryForTest(
            {'id': 123, 'endpoint': addr},
            currentInstallId: install,
          ),
          isNull,
        );
      });
    });

    test('corrupt pending-legacy and upgraded JSON in sync_state fail closed without crashing', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-corrupt-w', name: 'CorruptW');
      final futureExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;

      Stores.server.db.execute(
        'INSERT INTO sync_state (k, v) VALUES (?, ?) '
        'ON CONFLICT (k) DO UPDATE SET v = excluded.v;',
        ['local:widget_pending_legacy_revokes', '{corrupt'],
      );
      Stores.server.db.execute(
        'INSERT INTO sync_state (k, v) VALUES (?, ?) '
        'ON CONFLICT (k) DO UPDATE SET v = excluded.v;',
        ['local:widget_upgraded_slots', '[not-a-map]'],
      );

      final published = <Map<String, dynamic>>[];
      final revoked = <String>[];
      final sync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => jsonEncode([
          {'id': 'srv-corrupt-w', 'endpoint': addr, 'expiresAt': futureExpiry},
        ]),
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 'new-tok',
          endpoint: ep.endpoint,
          expiresAt: futureExpiry,
        ),
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (raw) async {
          published.add(jsonDecode(raw) as Map<String, dynamic>);
          return true;
        },
      );
      addTearDown(sync.dispose);

      // Because pending-legacy journaling fails on corrupt JSON, the replacement
      // token must be stripped so the legacy credential is not displaced or revoked.
      await sync.push();
      await pumpEventQueue();
      expect(published, hasLength(1));
      final row = entries(published.single).single;
      expect(row.containsKey('token'), isFalse);
      expect(revoked, isEmpty);
    });

    test('corrupt native token state JSON defers publish and schedules token-state retry', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-bad-native', name: 'BadNative');
      final written = <String>[];
      final sync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => '{bad-json',
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 'unexpected',
          endpoint: ep.endpoint,
          expiresAt: 1900000000,
        ),
        writePayloadAck: (raw) async {
          written.add(raw);
          return true;
        },
      );
      addTearDown(sync.dispose);

      await sync.push();
      expect(written, isEmpty);
      expect(sync.hasTokenStateRetryScheduledForTest, isTrue);
    });

    test('hard native publish PlatformException is caught locally, schedules retry, and reconciles readback', () async {
      await openTestDb();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });
      monitorSpi(id: 'srv-throw-a', name: 'ThrowA', addr: 'https://10.0.0.91:3770');
      monitorSpi(id: 'srv-throw-b', name: 'ThrowB', addr: 'https://10.0.0.92:3770');
      final nodeA = RouteIds.monitorNode('srv-throw-a');
      final nodeB = RouteIds.monitorNode('srv-throw-b');
      final futureExpiry =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch ~/
          1000;

      // Case 1: complete failure on throw -> no legacy revoke, publish retry scheduled.
      final revokedCompleteFail = <String>[];
      final completeFailSync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => jsonEncode([
          {'id': 'srv-throw-a', 'endpoint': 'https://10.0.0.91:3770', 'expiresAt': futureExpiry},
        ]),
        issueEndpointToken: (_, ep, _) async => ScopedToken(
          token: 'tok-${ep.nodeId}',
          endpoint: ep.endpoint,
          expiresAt: futureExpiry,
        ),
        revokeEndpointToken: (_, _, clientId) async =>
            revokedCompleteFail.add(clientId),
        writePayloadAck: (_) async {
          throw PlatformException(code: 'WIDGET_PUBLISH', message: 'disk full');
        },
      );
      addTearDown(completeFailSync.dispose);

      await completeFailSync.push();
      await pumpEventQueue();
      expect(revokedCompleteFail, isEmpty);
      expect(completeFailSync.hasPublishRetryScheduledForTest, isTrue);

      // Case 2: partial persistence before throw -> readback confirms slot A,
      // revokes A's legacy token, does not re-mint A on next push, and schedules retry.
      var nativeRows = <Map<String, Object?>>[
        {'id': 'srv-throw-a', 'endpoint': 'https://10.0.0.91:3770', 'expiresAt': futureExpiry},
        {'id': 'srv-throw-b', 'endpoint': 'https://10.0.0.92:3770', 'expiresAt': futureExpiry},
      ];
      final issued = <String>[];
      final revoked = <String>[];
      var throwOnPublish = true;
      final partialThrowSync = WidgetSync.forTest(
        installationId: 'install-mac',
        readTokenState: () async => jsonEncode(nativeRows),
        issueEndpointToken: (_, ep, clientId) async {
          issued.add(clientId);
          return ScopedToken(
            token: 'tok-${ep.nodeId}',
            endpoint: ep.endpoint,
            expiresAt: futureExpiry + 100,
          );
        },
        revokeEndpointToken: (_, _, clientId) async => revoked.add(clientId),
        writePayloadAck: (_) async {
          if (throwOnPublish) {
            nativeRows = [
              {
                'id': 'srv-throw-a',
                'nodeId': nodeA,
                'clientId': WidgetSync.widgetClientId(
                  'srv-throw-a',
                  nodeA,
                  'install-mac',
                ),
                'endpoint': 'https://10.0.0.91:3770',
                'expiresAt': futureExpiry + 100,
              },
              {
                'id': 'srv-throw-b',
                'endpoint': 'https://10.0.0.92:3770',
                'expiresAt': futureExpiry,
              },
            ];
            throw PlatformException(
              code: 'WIDGET_PUBLISH',
              message: 'partial write error',
            );
          }
          nativeRows = [
            nativeRows.first,
            {
              'id': 'srv-throw-b',
              'nodeId': nodeB,
              'clientId': WidgetSync.widgetClientId(
                'srv-throw-b',
                nodeB,
                'install-mac',
              ),
              'endpoint': 'https://10.0.0.92:3770',
              'expiresAt': futureExpiry + 100,
            },
          ];
          return true;
        },
      );
      addTearDown(partialThrowSync.dispose);

      await partialThrowSync.push();
      await pumpEventQueue();
      expect(partialThrowSync.hasPublishRetryScheduledForTest, isTrue);
      expect(revoked, ['widget:srv-throw-a']);
      expect(issued, hasLength(2));

      // Next push succeeds: A is NOT re-minted, B mints and completes cleanly.
      throwOnPublish = false;
      await partialThrowSync.push();
      await pumpEventQueue();
      expect(partialThrowSync.hasPublishRetryScheduledForTest, isFalse);
      expect(
        issued.where(
          (id) =>
              id ==
              WidgetSync.widgetClientId('srv-throw-a', nodeA, 'install-mac'),
        ),
        hasLength(1),
      );
      expect(
        issued.where(
          (id) =>
              id ==
              WidgetSync.widgetClientId('srv-throw-b', nodeB, 'install-mac'),
        ),
        hasLength(2),
      );
      expect(revoked, contains('widget:srv-throw-b'));
    });

    test(
      'in-flight revokeServer, revokeEndpoint, and beginServerDeletion settle safely after store teardown (#2469)',
      () async {
        await openTestDb();
        addTearDown(() async {
          await getIt.reset();
          await closeTestDb();
        });
        final bundle = monitorBundle(
          id: 'srv-teardown',
          name: 'Teardown',
          addr: 'https://10.0.0.99:3770',
        );
        bundle.save();
        final ep = endpointOf(bundle);

        final revokeGate = Completer<void>();
        final editGate = Completer<void>();
        var revokeCalls = 0;
        var publishes = 0;

        final sync = WidgetSync.forTest(
          installationId: 'install-teardown',
          readTokenState: () async => '[]',
          revokeEndpointToken: (spi, endpoint, clientId) {
            revokeCalls++;
            return revokeCalls == 1 ? revokeGate.future : editGate.future;
          },
          writePayloadAck: (_) async {
            publishes++;
            return true;
          },
        );
        addTearDown(sync.dispose);

        // Start a deletion guard + revokeServer and an edit revoke while stores
        // are still open; readTokenState resolves immediately so only the
        // remote DELETE futures stay in flight across teardown.
        final releaseDeletion = sync.beginServerDeletion(bundle.spi);
        sync.revokeServer(bundle.spi);
        sync.revokeEndpoint(bundle.spi, ep);
        await pumpEventQueue();
        expect(revokeCalls, 2);

        // First close SQLite while stores stay registered (vault reset / DB
        // wipe window): `Stores.isRegistered` is true, `Stores.isReady` false.
        await Future<void>.delayed(Duration.zero);
        await closeTables();
        await SqliteDb.close();
        expect(Stores.isRegistered, isTrue);
        expect(Stores.isReady, isFalse);
        expect(WidgetSync.monitorServers(), isEmpty);

        // Then finish full store teardown before the in-flight revokes settle.
        await getIt.reset();
        expect(Stores.isReady, isFalse);
        expect(WidgetSync.monitorServers(), isEmpty);

        // Release guard and complete both revokes against torn-down stores;
        // neither may throw `StateError` from GetIt or trigger a publish.
        releaseDeletion();
        revokeGate.complete();
        editGate.complete();
        await pumpEventQueue();

        expect(publishes, 0);
      },
    );

    test(
      'in-flight push aborts without reading closed stores, revoking, or publishing empty payload (#2469)',
      () async {
        await openTestDb();
        addTearDown(() async {
          await getIt.reset();
          await closeTestDb();
        });
        final bundle = monitorBundle(
          id: 'srv-teardown-push',
          name: 'TeardownPush',
          addr: 'https://10.0.0.100:3770',
        );
        bundle.save();

        final mintStarted = Completer<void>();
        final mintGate = Completer<ScopedToken>();
        var publishes = 0;
        var revokes = 0;

        final sync = WidgetSync.forTest(
          installationId: 'install-teardown-push',
          readTokenState: () async => '[]',
          issueEndpointToken: (spi, endpoint, clientId) {
            if (!mintStarted.isCompleted) mintStarted.complete();
            return mintGate.future;
          },
          revokeEndpointToken: (spi, endpoint, clientId) async {
            revokes++;
          },
          writePayloadAck: (_) async {
            publishes++;
            return true;
          },
        );
        addTearDown(sync.dispose);

        final pushFuture = sync.push();
        await mintStarted.future;

        // Tear down stores mid-mint so post-await revalidation runs against
        // unregistered/closed stores.
        await closeTestDb();
        mintGate.complete(
          ScopedToken(
            token: 'tok-late',
            endpoint: endpointOf(bundle).endpoint,
            expiresAt: 1800000000,
            clientId: WidgetSync.widgetClientId(
              bundle.spi.id,
              endpointOf(bundle).nodeId,
              'install-teardown-push',
            ),
          ),
        );
        await pushFuture;
        await pumpEventQueue();

        expect(revokes, 0);
        expect(publishes, 0);
      },
    );

    test(
      'teardown during token-state read or failed publish avoids spurious legacy revoke and publish retry (#2469)',
      () async {
        await openTestDb();
        addTearDown(() async {
          await getIt.reset();
          await closeTestDb();
        });
        final bundle = monitorBundle(
          id: 'srv-teardown-publish',
          name: 'TeardownPublish',
          addr: 'https://10.0.0.102:3770',
        );
        bundle.save();
        final ep = endpointOf(bundle);
        final currentClientId = WidgetSync.widgetClientId(
          bundle.spi.id,
          ep.nodeId,
          'install-teardown-pub',
        );

        // Part 1: teardown while `readTokenState` is in flight during
        // `revokeServer` must still classify a single-endpoint upgraded row
        // (no `nodeId`/`clientId` in native response) using the pre-await
        // `_upgradedMeta` snapshot instead of firing a spurious v1 DELETE.
        final tokenStateStarted = Completer<void>();
        final tokenStateGate = Completer<String>();
        var deferTokenRead = false;
        final revokedClientIds = <String>[];
        final revokeSync = WidgetSync.forTest(
          installationId: 'install-teardown-pub',
          readTokenState: () {
            if (!deferTokenRead) return Future.value('[]');
            if (!tokenStateStarted.isCompleted) tokenStateStarted.complete();
            return tokenStateGate.future;
          },
          issueEndpointToken: (_, endpoint, clientId) async => ScopedToken(
            token: 'tok-init',
            endpoint: endpoint.endpoint,
            expiresAt: 1800000000,
            clientId: clientId,
          ),
          revokeEndpointToken: (_, _, clientId) async {
            revokedClientIds.add(clientId);
          },
          writePayloadAck: (_) async => true,
        );
        addTearDown(revokeSync.dispose);

        // Seed `_upgradedMeta` in SQLite via a confirmed push first.
        await revokeSync.push();
        deferTokenRead = true;

        revokeSync.revokeServer(bundle.spi);
        await tokenStateStarted.future;
        await closeTestDb();
        tokenStateGate.complete(
          jsonEncode([
            {
              'id': bundle.spi.id,
              'endpoint': ep.endpoint,
              'expiresAt': 1800000000,
            },
          ]),
        );
        await pumpEventQueue();
        expect(revokedClientIds, [currentClientId]);

        // Part 2: teardown while a failing `writePayloadAck` is in flight
        // must not schedule a publish retry timer or trigger extra readbacks.
        await openTestDb();
        bundle.save();
        var readCalls = 0;
        final writeStarted = Completer<void>();
        final writeGate = Completer<bool>();
        final pubSync = WidgetSync.forTest(
          installationId: 'install-teardown-pub',
          readTokenState: () async {
            readCalls++;
            return '[]';
          },
          issueEndpointToken: (_, endpoint, clientId) async => ScopedToken(
            token: 'tok-pub',
            endpoint: endpoint.endpoint,
            expiresAt: 1800000000,
            clientId: clientId,
          ),
          writePayloadAck: (_) {
            if (!writeStarted.isCompleted) writeStarted.complete();
            return writeGate.future;
          },
        );
        addTearDown(pubSync.dispose);

        final pushFuture = pubSync.push();
        await writeStarted.future;
        final readsBeforeTeardown = readCalls;

        await closeTestDb();
        writeGate.complete(false);
        await pushFuture;
        await pumpEventQueue();

        expect(pubSync.hasPublishRetryScheduledForTest, isFalse);
        expect(readCalls, readsBeforeTeardown);
      },
    );
  });
}
