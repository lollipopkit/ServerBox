/// `withDirectMonitor`: one agent at the addresses a legacy primary/fallback
/// pair gave it, the next tried only when one cannot be connected to.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/monitor/monitor_login_devices.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/tailscale/engine.dart';
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/src/rust/api/protocol.dart';

import '../../helpers/rust_lib_helper.dart';

void main() {
  setUpAll(initRustLibForTest);

  final servers = <HttpServer>[];

  tearDown(() async {
    for (final s in servers) {
      await s.close(force: true);
    }
    servers.clear();
  });

  /// An agent on loopback, recording the paths it was asked.
  Future<(String, List<String>)> agent({int capabilities = 200}) async {
    final paths = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    servers.add(server);
    server.listen((req) async {
      await req.drain<void>();
      paths.add(req.uri.path);
      final (code, body) = switch (req.uri.path) {
        '/api/v1/health' => (200, {'protocol': monitorProtocol(), 'min_client_protocol': 1}),
        '/api/v1/login' => (200, {'token': 't'}),
        _ => (capabilities, <String, Object?>{}),
      };
      req.response
        ..statusCode = code
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await req.response.close();
    });
    return ('http://127.0.0.1:${server.port}', paths);
  }

  /// An address nothing listens on: a port bound and given back.
  Future<String> closed() async {
    final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = s.port;
    await s.close();
    return 'http://127.0.0.1:$port';
  }

  List<DirectMonitorEndpoint> pair(String primary, String fallback) =>
      DirectMonitorEndpoint(
        nodeId: 'mon',
        url: primary,
        pwd: 'pw',
        legacyPeer: DirectMonitorEndpoint(
          nodeId: 'mon-alt',
          url: fallback,
          pwd: 'pw',
        ),
      ).withLegacyPeer;

  Future<void> capabilities(List<DirectMonitorEndpoint> eps) =>
      withDirectMonitor(eps, (c) => c.capabilities());

  test('an address that cannot be connected to moves to the next', () async {
    final (addr, paths) = await agent();
    await capabilities(pair(await closed(), addr));
    expect(paths, ['/api/v1/health', '/api/v1/login', '/api/v1/capabilities']);
  });

  test('a reachable address is not left for the next', () async {
    final (addr, paths) = await agent();
    final (fallback, fallbackPaths) = await agent();
    await capabilities(pair(addr, fallback));
    expect(paths, isNotEmpty);
    expect(fallbackPaths, isEmpty);
  });

  test('an answer, even an error, is the agent and is not retried elsewhere', () async {
    final (addr, paths) = await agent(capabilities: 500);
    final (fallback, fallbackPaths) = await agent();
    await expectLater(capabilities(pair(addr, fallback)), throwsA(isA<MonitorHttpErr>()));
    expect(paths.last, '/api/v1/capabilities');
    expect(fallbackPaths, isEmpty);
  });

  // The agent answered `/health`, so it may have run what came after: sending
  // that again elsewhere could run it twice.
  test('a connection closed after `/health` answered is not resent elsewhere', () async {
    final dropping = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    servers.add(dropping);
    dropping.listen((req) async {
      await req.drain<void>();
      if (req.uri.path == '/api/v1/health') {
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'protocol': monitorProtocol(), 'min_client_protocol': 1}));
        await req.response.close();
        return;
      }
      (await req.response.detachSocket()).destroy();
    });
    final (fallback, fallbackPaths) = await agent();
    await expectLater(
      capabilities(pair('http://127.0.0.1:${dropping.port}', fallback)),
      throwsA(isA<MonitorHttpErr>()),
    );
    expect(fallbackPaths, isEmpty);
  });

  test('neither answering fails as the link it is', () async {
    await expectLater(
      capabilities(pair(await closed(), await closed())),
      throwsA(isA<MonitorHttpErr>().having((e) => e.type, 'type', MonitorHttpErrType.net)),
    );
  });

  test('a node edited since its endpoint was read keeps no device token', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    servers.add(server);
    server.listen((req) async {
      await req.drain<void>();
      final body = switch (req.uri.path) {
        '/api/v1/health' => {'protocol': monitorProtocol(), 'min_client_protocol': 1},
        '/api/v1/login' => {'token': 't', 'device': 'sbd_1'},
        _ => <String, Object?>{},
      };
      req.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await req.response.close();
    });
    final previous = MonitorLoginDevices.store;
    MonitorLoginDevices.store = MemoryDeviceTokenStore();
    MonitorLoginDevices.resetForTest();
    addTearDown(() {
      MonitorLoginDevices.store = previous;
      MonitorLoginDevices.resetForTest();
    });

    final url = 'http://127.0.0.1:${server.port}';
    final ep = DirectMonitorEndpoint(nodeId: 'mon', url: url, pwd: 'pw');
    await MonitorLoginDevices.dropForNode('mon');
    await capabilities([ep]);
    expect(await MonitorLoginDevices.of(url, nodeId: 'mon'), isNull);

    await capabilities([DirectMonitorEndpoint(nodeId: 'mon', url: url, pwd: 'pw')]);
    expect(await MonitorLoginDevices.of(url, nodeId: 'mon'), 'sbd_1');
  });

  test('through hops, a request for another address is refused', () async {
    final node = MonitorNode(
      id: 'mon',
      url: Uri.parse('http://100.64.0.1:3770'),
      credentialId: 'cred',
      via: 'hop',
    );
    final opener = buildMonitorClientForNode(
      node,
      context: RouteDialContext(
        spi: const Spi(id: 's', name: 's'),
        nodesById: const {},
        credentialsById: const {},
      ),
    ).transportOpener!;
    await expectLater(
      opener(Uri.parse('https://100.64.0.1/api/v1/health'), const Duration(seconds: 1), null),
      throwsA(isA<RouteConfigurationException>()),
    );
  });

  test('a redirect is the agent\'s answer, not followed', () async {
    final (target, targetPaths) = await agent();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    servers.add(server);
    server.listen((req) async {
      await req.drain<void>();
      if (req.uri.path == '/api/v1/health' || req.uri.path == '/api/v1/login') {
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(req.uri.path == '/api/v1/login'
              ? {'token': 't'}
              : {'protocol': monitorProtocol(), 'min_client_protocol': 1}));
        await req.response.close();
        return;
      }
      await req.response.redirect(Uri.parse('$target${req.uri.path}'));
    });
    await expectLater(
      withDirectMonitor(
        [DirectMonitorEndpoint(nodeId: 'mon', url: 'http://127.0.0.1:${server.port}', pwd: 'pw')],
        (c) => c.capabilities(),
      ),
      throwsA(isA<MonitorHttpErr>()),
    );
    expect(targetPaths, isEmpty);
  });

  test('through hops, a request on another scheme is refused', () async {
    final node = MonitorNode(
      id: 'mon',
      url: Uri.parse('https://100.64.0.1:3770'),
      credentialId: 'cred',
      via: 'hop',
    );
    final opener = buildMonitorClientForNode(
      node,
      context: RouteDialContext(
        spi: const Spi(id: 's', name: 's'),
        nodesById: const {},
        credentialsById: const {},
      ),
    ).transportOpener!;
    await expectLater(
      opener(Uri.parse('http://100.64.0.1:3770/api/v1/health'), const Duration(seconds: 1), null),
      throwsA(isA<RouteConfigurationException>()),
    );
  });

  test('a built-in Tailscale first hop defers plaintext to the peer check', () {
    MonitorHttpClient build(String? via, Map<String, Node> nodes) =>
        buildMonitorClientForNode(
      MonitorNode(
        id: 'mon',
        url: Uri.parse('http://100.64.0.1:3770'),
        credentialId: 'cred',
        via: via,
      ),
      context: RouteDialContext(
        spi: const Spi(id: 's', name: 's'),
        nodesById: nodes,
        credentialsById: const {},
      ),
    );

    // The attempt is allowed; the opener then refuses a destination that is
    // not one of the account's peers, before any request or token is sent.
    expect(
      build(
        'ts',
        const {'ts': TailscaleNode(id: 'ts', accountId: 'acct')},
      ).transportEncrypted,
      isTrue,
    );
    // Looking like a tailnet address, or hopping through anything else, is not
    // the same thing.
    expect(build(null, const {}).transportEncrypted, isFalse);
    expect(
      build(
        'jump',
        const {
          'jump': SshNode(id: 'jump', host: '10.0.0.2', credentialId: 'c'),
        },
      ).transportEncrypted,
      isFalse,
    );
  });

  group('a plaintext Monitor through the built-in tailnet', () {
    const account = TailscaleAccount(
      id: 'acct',
      name: 'Lab',
      authMode: TailscaleAuthMode.authKey,
      authKey: 'tskey-auth-1',
    );
    const hop = TailscaleNode(id: 'ts', accountId: 'acct');
    const tsNode = {'ts': hop};

    RouteDialContext context() => RouteDialContext(
      spi: const Spi(id: 's', name: 's'),
      nodesById: tsNode,
      credentialsById: const {},
      tailscaleAccountsById: const {'acct': account},
    );

    MonitorNode nodeAt(String url, {bool allowInsecure = false}) =>
        MonitorNode(
          id: 'mon',
          url: Uri.parse(url),
          credentialId: 'cred',
          via: hop.id,
          allowInsecure: allowInsecure,
        );

    /// Installs a manager whose dials fail: the opener opens no socket.
    void install(TailscaleEngine engine) {
      final previous = TailscaleManager.shared;
      TailscaleManager.shared = TailscaleManager(
        engine: engine,
        stateRootResolver: () async => '/fake/ts',
        defaultHostnameResolver: () => 'test-host',
      );
      addTearDown(() => TailscaleManager.shared = previous);
    }

    MonitorTransportOpener openerAt(MonitorNode node) =>
        buildMonitorClientForNode(node, context: context()).transportOpener!;

    /// Runs the opener and returns the peer-only flags the bridge was asked
    /// for. The dial always fails, so no socket is ever opened.
    Future<List<bool>> flagsFor(
      String url, {
      bool allowInsecure = false,
    }) async {
      final calls = <bool>[];
      install(_FakeTsEngine(calls: calls));
      final opener = openerAt(nodeAt(url, allowInsecure: allowInsecure));
      await expectLater(
        opener(Uri.parse('$url/api/v1/health'), const Duration(seconds: 1), null),
        throwsA(isA<NodeDialFailure>()),
      );
      return calls;
    }

    test('plaintext asks the bridge for a peer-only dial', () async {
      expect(await flagsFor('http://100.64.0.11:3770'), [true]);
    });

    test('https and an existing opt-in do not', () async {
      expect(await flagsFor('https://100.64.0.11:3770'), [false]);
      expect(
        await flagsFor('http://100.64.0.11:3770', allowInsecure: true),
        [false],
      );
    });

    test('a refused peer is a configuration error with the tailnet\'s words',
        () async {
      final calls = <bool>[];
      install(_FakeTsEngine(
        failWith: TailscaleErrType.notPeer,
        calls: calls,
      ));
      final opener = openerAt(nodeAt('http://100.64.0.11:3770'));
      await expectLater(
        opener(
          Uri.parse('http://100.64.0.11:3770/api/v1/health'),
          const Duration(seconds: 1),
          null,
        ),
        throwsA(
          isA<NodeDialFailure>()
              .having(
                (e) => e.failureClass,
                'class',
                DialFailureClass.configuration,
              )
              .having((e) => e.nodeId, 'nodeId', 'mon')
              .having(
                (e) => e.error,
                'error',
                isA<RouteConfigurationException>().having(
                  (e) => e.message,
                  'message',
                  contains('not a Lab Tailscale peer'),
                ),
              ),
        ),
      );
      expect(calls, [true]);
    });

    test('a dial that left the tailnet is a retryable transport failure',
        () async {
      final calls = <bool>[];
      install(_FakeTsEngine(
        failWith: TailscaleErrType.leftTailnet,
        calls: calls,
      ));
      final opener = openerAt(nodeAt('http://100.64.0.11:3770'));
      await expectLater(
        opener(
          Uri.parse('http://100.64.0.11:3770/api/v1/health'),
          const Duration(seconds: 1),
          null,
        ),
        throwsA(
          isA<NodeDialFailure>()
              .having(
                (e) => e.failureClass,
                'class',
                DialFailureClass.unreachable,
              )
              .having(
                (e) => e.error,
                'error',
                isA<SSHErr>().having(
                  (e) => e.retryable,
                  'retryable',
                  isTrue,
                ),
              ),
        ),
      );
      expect(calls, [true]);
    });

    /// The opener is not what callers see: a real dial runs
    /// [MonitorHttpClient.probeHealth], whose Dio error must come back out as
    /// the same [NodeDialFailure], not as a generic network error.
    test('a refused peer stays a configuration error through probeHealth',
        () async {
      install(_FakeTsEngine(failWith: TailscaleErrType.notPeer));
      final client = buildMonitorClientForNode(
        nodeAt('http://100.64.0.11:3770'),
        context: context(),
      );
      addTearDown(client.dispose);
      await expectLater(
        client.probeHealth(),
        throwsA(
          isA<NodeDialFailure>()
              .having(
                (e) => e.failureClass,
                'class',
                DialFailureClass.configuration,
              )
              .having((e) => e.nodeId, 'nodeId', 'mon'),
        ),
      );
    });

    test('a dial that left the tailnet stays retryable through probeHealth',
        () async {
      install(_FakeTsEngine(failWith: TailscaleErrType.leftTailnet));
      final client = buildMonitorClientForNode(
        nodeAt('http://100.64.0.11:3770'),
        context: context(),
      );
      addTearDown(client.dispose);
      await expectLater(
        client.probeHealth(),
        throwsA(
          isA<NodeDialFailure>()
              .having(
                (e) => e.failureClass,
                'class',
                DialFailureClass.unreachable,
              )
              .having((e) => e.error, 'error', isA<SSHErr>()),
        ),
      );
    });
  });

  test('no endpoint is an argument error', () {
    expect(
      () => withDirectMonitor(const [], (c) async {}),
      throwsArgumentError,
    );
  });
}

final class _FakeTsEngine implements TailscaleEngine {
  _FakeTsEngine({
    this.failWith = TailscaleErrType.dialFailed,
    this.calls,
  });

  final TailscaleErrType failWith;
  final List<bool>? calls;
  static const _handle = 1;

  @override
  bool get isAvailable => true;

  @override
  Future<int> openNode({
    required TailscaleAccount account,
    required String stateDir,
    required String defaultHostname,
  }) async => _handle;

  @override
  int lookupNode(String accountId) => 0;

  @override
  Future<void> startNode(int handle) async {}

  @override
  Future<void> startLoginInteractive(int handle) async {}

  @override
  Future<void> waitUp(int handle, Duration timeout) async {}

  @override
  Future<TailscaleNodeState> getState(int handle) async =>
      const TailscaleNodeState(
        state: TailscaleBackendState.running,
        ips: ['100.64.0.2'],
      );

  @override
  Future<String> statusJson(int handle, Duration timeout) async => '{}';

  @override
  Future<TailscaleConn> dialTcp(
    int handle,
    String host,
    int port,
    Duration timeout, {
    bool peerOnly = false,
  }) async {
    calls?.add(peerOnly);
    throw TailscaleErr(type: failWith, message: 'fake dial');
  }

  @override
  Future<void> logoutNode(int handle, Duration timeout) async {}

  @override
  Future<void> closeNode(int handle) async {}

  @override
  void setAccountDeleted(String accountId, {required bool deleted}) {}

  @override
  bool validateTailcatAddr(String address) => true;

  @override
  Future<TailscaleConn> dialTailcatTcp(
    String address,
    int port, {
    String? derpMapUrl,
    required Duration timeout,
  }) => throw UnimplementedError();
}
