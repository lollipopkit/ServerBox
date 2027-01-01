/// `MonitorHttpClient` transport contracts against a real loopback HTTP server:
/// - `_openWs` maps WebSocket/HTTP/socket errors to `MonitorHttpErr(net)` and
///   names the endpoint's purpose on timeout.
/// - `_authed` avoids redundant re-logins when concurrent requests fail with
///   401 for the same expired token.
/// - `fsRoots` does not cache across calls on the shared client.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/route_dialer.dart';
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/core/transport/route_transport.dart';
import 'package:server_box/data/model/app/error.dart';

import '../../helpers/fake_agent_health.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';

void main() {
  setUpAll(initRustLibForTest);

  group('_openWs error contract', () {
    late HttpServer server;
    late void Function(HttpRequest req) onWs;

    setUp(() async {
      onWs = (req) async {
        req.response.statusCode = 200;
        await req.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        if (req.uri.path.endsWith('/ws')) {
          onWs(req);
          return;
        }
        await req.drain<void>();
        final data = switch (req.uri.path) {
          '/api/v1/login' => {'token': 't1'},
          '/api/v1/ws-ticket' => {'ticket': 'k1'},
          _ => null,
        };
        req.response
          ..statusCode = data == null ? 404 : 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(data ?? {'error': 'not_found'}));
        await req.response.close();
      });
    });

    tearDown(() => server.close(force: true));

    MonitorHttpClient client() {
      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);
      return c;
    }

    test('maps WebSocketException (non-upgrade response) to MonitorHttpErr(net) with cause', () async {
      onWs = (req) async {
        req.response
          ..statusCode = 200
          ..write('not a websocket');
        await req.response.close();
      };
      final c = client();

      await expectLater(
        c.openStream(timeout: const Duration(seconds: 5)),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having((e) => e.cause, 'cause', isA<WebSocketException>()),
        ),
      );
    });

    test('maps abrupt socket close during upgrade to MonitorHttpErr(net) with cause', () async {
      onWs = (req) async {
        final socket = await req.response.detachSocket(writeHeaders: false);
        socket.destroy();
      };
      final c = client();

      await expectLater(
        c.openTerminal(timeout: const Duration(seconds: 5)),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having(
                (e) => e.cause,
                'cause',
                anyOf(isA<HttpException>(), isA<SocketException>()),
              ),
        ),
      );
    });

    test('timeout message includes purpose and TimeoutException cause for stream and listen', () async {
      final hold = Completer<void>();
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      onWs = (req) async {
        await hold.future;
        try {
          await req.response.close();
        } catch (_) {}
      };
      final c = client();

      await expectLater(
        c.openStream(timeout: const Duration(milliseconds: 120)),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having((e) => e.message, 'message', 'Timed out opening the monitor stream')
              .having(
                (e) => e.cause,
                'cause',
                isA<TimeoutException>().having(
                  (t) => t.duration,
                  'duration',
                  const Duration(milliseconds: 120),
                ),
              ),
        ),
      );

      await expectLater(
        c.openListen(timeout: const Duration(milliseconds: 120)),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having((e) => e.message, 'message', 'Timed out opening the monitor listen')
              .having(
                (e) => e.cause,
                'cause',
                isA<TimeoutException>().having(
                  (t) => t.duration,
                  'duration',
                  const Duration(milliseconds: 120),
                ),
              ),
        ),
      );
    });

    test('_openWs rethrows non-transport errors with original stack trace', () async {
      Never throwSentinelFromOpener() {
        throw StateError('custom opener failure');
      }

      var failOpener = false;
      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
        transportOpener: (uri, timeout, cancel) async {
          if (failOpener && uri.path.endsWith('/ws')) {
            throwSentinelFromOpener();
          }
          final sock = await Socket.connect(
            InternetAddress.loopbackIPv4,
            server.port,
            timeout: timeout,
          );
          return SocketRouteTransport(sock);
        },
      );
      addTearDown(c.dispose);

      await c.authenticate();
      failOpener = true;

      try {
        await c.openTerminal(timeout: const Duration(seconds: 5));
        fail('Expected StateError to be rethrown');
      } on StateError catch (e, s) {
        expect(e.message, 'custom opener failure');
        expect(s.toString(), contains('throwSentinelFromOpener'));
      }
    });
  });

  group('_authed 401 concurrent relogin race', () {
    test('second 401 arriving after refresh reuses fresh token without re-logging in', () async {
      var logins = 0;
      var activeToken = 't1';
      var expiredHits = 0;
      final second401Gate = Completer<void>();
      final bothHitExpired = Completer<void>();

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        await req.drain<void>();
        if (req.uri.path == '/api/v1/login') {
          logins++;
          activeToken = 't$logins';
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'token': activeToken}));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/v1/fs/roots') {
          final auth = req.headers.value(HttpHeaders.authorizationHeader);
          if (auth != 'Bearer $activeToken') {
            expiredHits++;
            final hit = expiredHits;
            if (hit == 2 && !bothHitExpired.isCompleted) {
              bothHitExpired.complete();
            }
            // Delay the second 401 until the first request has installed the
            // refreshed token and retried with it.
            if (hit == 2) {
              await second401Gate.future;
            } else {
              await bothHitExpired.future;
            }
            req.response
              ..statusCode = 401
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'error': 'unauthorized'}));
            await req.response.close();
            return;
          }
          if (auth == 'Bearer t2' && !second401Gate.isCompleted) {
            second401Gate.complete();
          }
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'roots': ['/']}));
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);

      // Prime initial login (t1).
      expect(await c.fsRoots(), ['/']);
      expect(logins, 1);

      // Expire t1 on the server side; both concurrent requests carry t1.
      activeToken = 'expired';
      final results = await Future.wait([c.fsRoots(), c.fsRoots()]);
      expect(results, [
        ['/'],
        ['/'],
      ]);
      // Only one re-login should have occurred despite both failing with 401.
      expect(logins, 2);
    });
  });

  test('a connection is kept for the next request as long as the agent keeps it', () async {
    final before = MonitorHttpClient.idleTimeouts;
    addTearDown(() => MonitorHttpClient.idleTimeouts = before);
    expect(before.legacy, lessThan(const Duration(seconds: 5)));
    expect(before.current, lessThan(const Duration(seconds: 60)));
    MonitorHttpClient.idleTimeouts = (
      legacy: const Duration(milliseconds: 100),
      current: const Duration(seconds: 30),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var features = const <String>[];
    var activeToken = 't1';
    var loginCount = 0;
    var ports = <int>{};
    server.listen((req) async {
      ports.add(req.connectionInfo!.remotePort);
      if (await answerAgentHealth(req)) return;
      await req.drain<void>();
      req.response.headers.contentType = ContentType.json;
      if (req.uri.path == '/api/v1/login') {
        activeToken = 't${++loginCount}';
        req.response.write(jsonEncode({'token': activeToken}));
        await req.response.close();
        return;
      }
      if (req.uri.path != '/api/v1/ws-ticket' &&
          req.headers.value(HttpHeaders.authorizationHeader) !=
              'Bearer $activeToken') {
        req.response
          ..statusCode = 401
          ..write(jsonEncode({'error': 'unauthorized'}));
        await req.response.close();
        return;
      }
      req.response.write(
        jsonEncode(switch (req.uri.path) {
          '/api/v1/capabilities' => {'features': features},
          '/api/v1/ws-ticket' => {'ticket': 'k1'},
          _ => {'roots': const ['/']},
        }),
      );
      await req.response.close();
    });

    final c = MonitorHttpClient(
      monitorNodeAt('http://127.0.0.1:${server.port}'),
      pwd: 'pw',
    );
    addTearDown(c.dispose);

    /// The connections two requests take, a pause apart.
    Future<int> connections({bool readCapabilities = true}) async {
      // An upgrade has a client of its own, which is not the one that is told.
      await expectLater(c.openStream(), throwsA(isA<MonitorHttpErr>()));
      if (readCapabilities) await c.capabilities();
      ports = {};
      await c.fsRoots();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await c.fsRoots();
      return ports.length;
    }

    expect(await connections(), 2);
    features = const ['keep_alive'];
    expect(await connections(), 1);
    // A 401 re-login may follow an agent restart/downgrade, so keep-alive
    // resets to the conservative legacy timeout until capabilities are re-read.
    activeToken = 'expired';
    expect(await connections(readCapabilities: false), 2);
    expect(loginCount, 2);
    // Replaced by an earlier one.
    features = const [];
    expect(await connections(), 2);
  });

  group('fsRoots uncached', () {
    test('queries the agent on every call', () async {
      var rootsCalls = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        await req.drain<void>();
        final data = switch (req.uri.path) {
          '/api/v1/login' => {'token': 't1'},
          '/api/v1/fs/roots' => {'roots': ['/${++rootsCalls}']},
          _ => null,
        };
        req.response
          ..statusCode = data == null ? 404 : 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(data ?? {'error': 'not_found'}));
        await req.response.close();
      });

      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);

      expect(await c.fsRoots(), ['/1']);
      expect(await c.fsRoots(), ['/2']);
      expect(rootsCalls, 2);
    });
  });

  group('MonitorHttpErr.cause propagation', () {
    test('exec HTTP 404 maps to agentTooOld with DioException cause', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        await req.drain<void>();
        if (req.uri.path == '/api/v1/login') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'token': 't1'}));
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = 404
          ..write('Not Found');
        await req.response.close();
      });

      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);

      await expectLater(
        c.exec('echo hi'),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.agentTooOld)
              .having((e) => e.cause, 'cause', isA<DioException>()),
        ),
      );
    });

    test('openByteStream maps abrupt mid-stream socket close to MonitorHttpErr(net) with cause', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        await req.drain<void>();
        if (req.uri.path == '/api/v1/login') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'token': 't1'}));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/v1/fs/download') {
          final socket = await req.response.detachSocket(writeHeaders: false);
          socket.write(
            'HTTP/1.1 200 OK\r\n'
            'Content-Type: application/octet-stream\r\n'
            'Content-Length: 1000\r\n'
            '\r\n'
            'partial',
          );
          await socket.flush();
          socket.destroy();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);

      final stream = await c.openByteStream('/api/v1/fs/download');
      await expectLater(
        stream.drain<void>(),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having(
                (e) => e.cause,
                'cause',
                anyOf(isA<HttpException>(), isA<SocketException>()),
              ),
        ),
      );
    });

    test('uploadStream stall throws MonitorHttpErr(net) with TimeoutException cause', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        if (req.uri.path == '/api/v1/login') {
          await req.drain<void>();
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'token': 't1'}));
          await req.response.close();
          return;
        }
        // Drain upload chunks silently; the client's idle timer fires before
        // the request body completes.
        unawaited(req.drain<void>().catchError((_) {}));
      });

      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);

      final controller = StreamController<List<int>>();
      addTearDown(controller.close);
      const idle = Duration(milliseconds: 80);

      await expectLater(
        c.uploadStream(
          'PUT',
          '/api/v1/fs/upload',
          () => controller.stream,
          idleTimeout: idle,
        ),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having(
                (e) => e.cause,
                'cause',
                isA<TimeoutException>().having((t) => t.duration, 'duration', idle),
              ),
        ),
      );
    });

    test('Dio receiveTimeout and 500 unknown propagate DioException cause', () async {
      final hold = Completer<void>();
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        await req.drain<void>();
        if (req.uri.path == '/api/v1/login') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'token': 't1'}));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/v1/slow') {
          await hold.future;
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }
        req.response
          ..statusCode = 500
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'error': 'boom'}));
        await req.response.close();
      });

      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);

      await expectLater(
        c.getObject('/api/v1/slow', receiveTimeout: const Duration(milliseconds: 80)),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having(
                (e) => e.cause,
                'cause',
                isA<DioException>().having(
                  (d) => d.type,
                  'type',
                  DioExceptionType.receiveTimeout,
                ),
              ),
        ),
      );

      await expectLater(
        c.getObject('/api/v1/fail'),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.unknown)
              .having((e) => e.cause, 'cause', isA<DioException>()),
        ),
      );
    });

    test('NodeDialFailure from transportOpener after login preserves underlying error as cause', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        await req.drain<void>();
        if (req.uri.path == '/api/v1/login') {
          req.response
            ..statusCode = 200
            ..headers.set(HttpHeaders.connectionHeader, 'close')
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'token': 't1'}));
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        await req.response.close();
      });

      const hopErr = TailscaleErr(
        type: TailscaleErrType.timeout,
        message: 'tailscale hop timed out',
      );
      var failTransport = false;
      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
        transportOpener: (uri, timeout, cancel) async {
          if (failTransport) {
            throw NodeDialFailure(
              nodeId: 'ts1',
              failureClass: DialFailureClass.unreachable,
              error: hopErr,
              stackTrace: StackTrace.current,
            );
          }
          final sock = await Socket.connect(
            InternetAddress.loopbackIPv4,
            server.port,
            timeout: timeout,
          );
          return SocketRouteTransport(sock);
        },
      );
      addTearDown(c.dispose);

      await c.authenticate();
      failTransport = true;

      await expectLater(
        c.fsRoots(),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having((e) => e.cause, 'cause', same(hopErr)),
        ),
      );

      final fixture = monitorServerFixture(
        id: 'mon-hop-cause',
        name: 'MonHop',
        url: 'http://127.0.0.1:${server.port}',
        allowInsecure: true,
      );
      addTearDown(RouteDialService.resetPoolsForTesting);

      await expectLater(
        RouteDialService.acquireMonitor(
          fixture.spi,
          graph: fixture.graph,
          dialer: RouteDialer(
            verifyMonitor: (_, {required cancel}) async => throw hopErr,
          ),
        ),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.net)
              .having((e) => e.cause, 'cause', same(hopErr)),
        ),
      );
    });

    test('RouteDialService.acquireMonitor preserves CloudflareAccessErr.loginRequired without wrapping', () async {
      addTearDown(RouteDialService.resetPoolsForTesting);
      final fixture = monitorServerFixture(
        id: 'mon-cf-login',
        name: 'MonCf',
        url: 'https://mon.example.com',
      );
      const cfLogin = CloudflareAccessErr(
        type: CloudflareAccessErrType.loginRequired,
        host: 'mon.example.com',
        tokenRevision: 7,
      );

      await expectLater(
        RouteDialService.acquireMonitor(
          fixture.spi,
          graph: fixture.graph,
          dialer: RouteDialer(
            verifyMonitor: (_, {required cancel}) async => throw cfLogin,
          ),
        ),
        throwsA(same(cfLogin)),
      );

      final wrappedInSsh = SSHErr(
        type: SSHErrType.connect,
        message: 'sign in',
        cause: cfLogin,
      );
      await expectLater(
        RouteDialService.acquireMonitor(
          fixture.spi,
          graph: fixture.graph,
          dialer: RouteDialer(
            verifyMonitor: (_, {required cancel}) async => throw wrappedInSsh,
          ),
        ),
        throwsA(
          isA<SSHErr>().having(
            (e) => CloudflareAccessErr.loginRequiredIn(e),
            'loginRequiredIn',
            same(cfLogin),
          ),
        ),
      );
    });
  });

  group('malformed JSON responses map to MonitorHttpErr(invalidResponse)', () {
    late HttpServer server;
    late Object? Function(HttpRequest req) handler;

    setUp(() async {
      handler = (_) => const <String, Object?>{};
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (await answerAgentHealth(req)) return;
        await req.drain<void>();
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/api/v1/login') {
          req.response.write(jsonEncode({'token': 't1'}));
          await req.response.close();
          return;
        }
        final body = handler(req);
        if (body != null) {
          req.response.write(jsonEncode(body));
        }
        await req.response.close();
      });
    });

    tearDown(() => server.close(force: true));

    MonitorHttpClient client() {
      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);
      return c;
    }

    test('history rejects non-object elements with invalidResponse', () async {
      handler = (_) => ['not-an-object'];
      final c = client();
      await expectLater(
        c.history(),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );
    });

    test('fsList rejects non-object elements with invalidResponse', () async {
      handler = (_) => [42];
      final c = client();
      await expectLater(
        c.fsList('/'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );
    });

    test('fsWrite rejects non-object or non-string version with invalidResponse', () async {
      final c = client();
      handler = (_) => {'version': 123};
      await expectLater(
        c.fsWrite('/a', () => Stream.value(const [1]), size: 1),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );

      handler = (_) => ['unexpected'];
      await expectLater(
        c.fsWrite('/a', () => Stream.value(const [1]), size: 1),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );

      handler = (_) => {'version': 'v2'};
      expect(
        await c.fsWrite('/a', () => Stream.value(const [1]), size: 1),
        'v2',
      );
    });

    test('issueWatchToken and createApiToken reject wrong-typed fields with invalidResponse', () async {
      final c = client();
      handler = (_) => {'token': 999};
      await expectLater(
        c.issueWatchToken('watch:1'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );

      handler = (_) => {'id': 'bad', 'token_value': 'sbt_x'};
      await expectLater(
        c.createApiToken(name: 't', password: 'pw'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );

      handler = (_) => {'id': 1, 'token_value': 42};
      await expectLater(
        c.createApiToken(name: 't', password: 'pw'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );
    });

    test('updateStatus and pushChannels hit read-only GET endpoints', () async {
      final c = client();
      handler = (req) => switch (req.uri.path) {
        '/api/v1/update' => {'version': '0.6.0', 'outdated': false},
        '/api/v1/push' => {'pushes': const [], 'push_types': const ['webhook']},
        _ => const <String, Object?>{},
      };
      final status = await c.updateStatus();
      expect(status.version, '0.6.0');
      final channels = await c.pushChannels();
      expect(channels.pushes, isEmpty);
      expect(channels.pushTypes, ['webhook']);
    });

    test('takesWatchToken maps status codes, disposed state, network errors, and NodeDialFailure', () async {
      var statusCode = 200;
      final watchServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => watchServer.close(force: true));
      watchServer.listen((req) async {
        await req.drain<void>();
        req.response
          ..statusCode = statusCode
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'ok': statusCode == 200}));
        await req.response.close();
      });

      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${watchServer.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);

      expect(await c.takesWatchToken('tok-ok'), isTrue);
      statusCode = 401;
      expect(await c.takesWatchToken('tok-revoked'), isFalse);
      statusCode = 503;
      expect(await c.takesWatchToken('tok-other'), isNull);

      c.dispose();
      await expectLater(
        c.takesWatchToken('tok-disposed'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.cancelled,
          ),
        ),
      );

      // Network failure (closed port) maps to MonitorHttpErr(net), never DioException.
      final dead = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:1'),
        pwd: 'pw',
      );
      addTearDown(dead.dispose);
      await expectLater(
        dead.takesWatchToken('tok-net'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.net,
          ),
        ),
      );

      // Route dial error via transportOpener rethrows NodeDialFailure directly.
      final dialErr = NodeDialFailure(
        nodeId: 'hop-1',
        failureClass: DialFailureClass.unreachable,
        error: const SocketException('hop down'),
        stackTrace: StackTrace.current,
      );
      final routed = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${watchServer.port}'),
        pwd: 'pw',
        transportOpener: (uri, timeout, cancel) async => throw dialErr,
      );
      addTearDown(routed.dispose);
      await expectLater(
        routed.takesWatchToken('tok-dial'),
        throwsA(same(dialErr)),
      );
    });
  });
}
