/// Loopback `HttpServer` contract tests for every endpoint on
/// `MonitorAdminHttp` (`lib/core/monitor/http_admin.dart`):
/// verbs, paths, JSON request payloads, response parsing, empty/malformed
/// token guards, 403/reauth/400/404 error mapping, and 401 re-login retry.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/monitor/monitor_login_devices.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/monitor/monitor_api_token.dart';
import 'package:server_box/data/model/server/monitor/monitor_push.dart';
import 'package:server_box/data/model/server/monitor/monitor_settings.dart';

import '../../helpers/fake_agent_health.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';

typedef _RecordedRequest = ({
  String method,
  String path,
  String? auth,
  Object? body,
});

typedef _RouteReply = ({int status, Object? body});

void main() {
  setUpAll(initRustLibForTest);

  group('MonitorAdminHttp.mcpEndpointUrl', () {
    test('appends /api/v1/mcp and strips trailing slashes', () {
      for (final (addr, expected) in [
        ('https://agent.example.com:3770', 'https://agent.example.com:3770/api/v1/mcp'),
        ('https://agent.example.com:3770/', 'https://agent.example.com:3770/api/v1/mcp'),
        ('https://agent.example.com/sub///', 'https://agent.example.com/sub/api/v1/mcp'),
      ]) {
        final c = MonitorHttpClient(monitorNodeAt(addr), pwd: 'pw');
        addTearDown(c.dispose);
        expect(c.mcpEndpointUrl, expected);
      }
    });
  });

  group('MonitorAdminHttp loopback contract', () {
    late HttpServer server;
    late List<_RecordedRequest> seen;
    late _RouteReply Function(_RecordedRequest req) handler;
    late String activeToken;
    late int loginCount;

    setUp(() async {
      seen = [];
      activeToken = 'tok-1';
      loginCount = 0;
      handler = (_) => (status: 404, body: {'error': 'not_found'});

      MonitorLoginDevices.store = MemoryDeviceTokenStore();
      MonitorLoginDevices.resetForTest();

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      listenAgentTestServer(server, (req) async {
        if (await answerAgentHealth(req)) return;
        final raw = await utf8.decoder.bind(req).join();
        final body = raw.isEmpty ? null : jsonDecode(raw);
        final rec = (
          method: req.method,
          path: req.uri.path,
          auth: req.headers.value(HttpHeaders.authorizationHeader),
          body: body,
        );
        seen.add(rec);

        if (rec.path == '/api/v1/login') {
          loginCount++;
          activeToken = 'tok-$loginCount';
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'token': activeToken}));
          await req.response.close();
          return;
        }

        if (rec.auth != 'Bearer $activeToken') {
          req.response
            ..statusCode = 401
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'error': 'unauthorized'}));
          await req.response.close();
          return;
        }

        final reply = handler(rec);
        req.response.statusCode = reply.status;
        if (reply.body != null) {
          req.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(reply.body));
        }
        await req.response.close();
      });
    });

    tearDown(() => server.close(force: true));

    MonitorHttpClient newClient() {
      final c = MonitorHttpClient(
        monitorNodeAt('http://127.0.0.1:${server.port}'),
        pwd: 'pw',
      );
      addTearDown(c.dispose);
      return c;
    }

    test('issueWatchToken sends client_id, parses expires_at, defaults older agent to 0, and rejects empty/invalid token', () async {
      handler = (req) => (
        status: 200,
        body: {'token': 'sbw_watch_1', 'expires_at': 1790000000.0},
      );
      final c = newClient();
      final issued = await c.issueWatchToken('watch-apple-1');
      expect(issued.token, 'sbw_watch_1');
      expect(issued.expiresAt, 1790000000);
      expect(seen.last.method, 'POST');
      expect(seen.last.path, '/api/v1/watch-token');
      expect(seen.last.body, {'client_id': 'watch-apple-1'});

      // Older agent omitting `expires_at` reports 0.
      handler = (_) => (status: 200, body: {'token': 'sbw_legacy'});
      final legacy = await c.issueWatchToken('watch-old');
      expect(legacy.token, 'sbw_legacy');
      expect(legacy.expiresAt, 0);

      // Empty or non-string token maps to invalidResponse.
      for (final badBody in [
        <String, Object?>{'token': ''},
        <String, Object?>{'token': 42},
        <String, Object?>{},
      ]) {
        handler = (_) => (status: 200, body: badBody);
        await expectLater(
          c.issueWatchToken('watch-bad'),
          throwsA(
            isA<MonitorHttpErr>().having(
              (e) => e.type,
              'type',
              MonitorHttpErrType.invalidResponse,
            ),
          ),
        );
      }
    });

    test('revokeWatchToken sends DELETE /api/v1/watch-token with client_id', () async {
      handler = (_) => (status: 204, body: null);
      final c = newClient();
      await c.revokeWatchToken('watch-apple-1');
      expect(seen.last.method, 'DELETE');
      expect(seen.last.path, '/api/v1/watch-token');
      expect(seen.last.body, {'client_id': 'watch-apple-1'});
    });

    test('settings and saveSettings round-trip over GET/PUT /api/v1/settings', () async {
      handler = (req) {
        if (req.method == 'GET' && req.path == '/api/v1/settings') {
          return (
            status: 200,
            body: {
              'interval_seconds': 5,
              'extended_interval_secs': 90,
              'idle_pause_enabled': false,
              'idle_pause_threshold_secs': 30,
              'rules': [
                {
                  'name': 'Disk full',
                  'monitor_type': 'disk',
                  'threshold': '>=90%',
                  'matcher': '/',
                },
              ],
              'data_retention': {
                'metrics_days': 14,
                'alerts_days': 60,
                'cleanup_interval_hours': 6,
                'max_db_size_mb': 128,
              },
              'cors_allowed_origins': ['https://desk.example.com'],
              'disk_counts_network': true,
              'live_fields': ['extended_interval_secs', 'idle_pause_enabled'],
              'data_retention_defaults': {
                'metrics_days': 30,
                'alerts_days': 90,
                'cleanup_interval_hours': 24,
                'max_db_size_mb': 256,
              },
            },
          );
        }
        return (status: 204, body: null);
      };

      final c = newClient();
      final loaded = await c.settings();
      expect(seen.last.method, 'GET');
      expect(seen.last.path, '/api/v1/settings');
      expect(loaded.intervalSeconds, 5);
      expect(loaded.extendedIntervalSecs, 90);
      expect(loaded.idlePauseEnabled, isFalse);
      expect(loaded.idlePauseThresholdSecs, 30);
      expect(loaded.rules.single.name, 'Disk full');
      expect(loaded.dataRetention?.maxDbSizeMb, 128);
      expect(loaded.corsAllowedOrigins, ['https://desk.example.com']);
      expect(loaded.diskCountsNetwork, isTrue);
      expect(loaded.isLive('extended_interval_secs'), isTrue);

      final edited = loaded.copyWith(intervalSeconds: 10, diskCountsNetwork: false);
      await c.saveSettings(edited);
      expect(seen.last.method, 'PUT');
      expect(seen.last.path, '/api/v1/settings');
      expect(seen.last.body, edited.toPayload());
      final sent = seen.last.body! as Map<String, dynamic>;
      expect(sent.containsKey('live_fields'), isFalse);
      expect(sent.containsKey('data_retention_defaults'), isFalse);
      expect(sent['interval_seconds'], 10);
      expect(sent['disk_counts_network'], isFalse);
    });

    test('pushChannels, savePush, and testPush preserve withheld null credentials and parse responses', () async {
      handler = (req) => switch ((req.method, req.path)) {
        ('GET', '/api/v1/push') => (
          status: 200,
          body: {
            'pushes': [
              {
                'name': 'phone',
                'push_type': 'bark',
                'config': {'key': null, 'server': 'https://api.day.app'},
                'editable': true,
              },
              {
                'name': 'hook',
                'push_type': 'webhook',
                'config': {'url': 'https://example.invalid/hook'},
                'editable': true,
              },
            ],
            'push_rate': '2/1m',
            'push_types': ['bark', 'webhook', 'ios'],
            'applies_on_restart': true,
          },
        ),
        ('PUT', '/api/v1/push') => (
          status: 200,
          body: {
            'pushes': [
              {
                'name': 'hook',
                'push_type': 'webhook',
                'config': {'url': 'https://example.invalid/hook'},
                'editable': true,
              },
              {
                'name': 'phone-renamed',
                'push_type': 'bark',
                'config': {'key': null, 'server': 'https://api.day.app'},
                'editable': true,
              },
            ],
            'push_rate': '1/5m',
            'push_types': ['bark', 'webhook', 'ios'],
            'applies_on_restart': true,
          },
        ),
        ('POST', '/api/v1/push/test') => (
          status: 200,
          body: (req.body as Map)['message'] == 'fail-me'
              ? {'ok': false, 'error': 'upstream rejected'}
              : {'ok': true},
        ),
        _ => (status: 404, body: {'error': 'not_found'}),
      };

      final c = newClient();
      final list = await c.pushChannels();
      expect(seen.last.method, 'GET');
      expect(seen.last.path, '/api/v1/push');
      expect(list.pushRate, '2/1m');
      expect(list.pushTypes, ['bark', 'webhook', 'ios']);
      expect(list.pushes, hasLength(2));
      expect(list.pushes[0].fromIndex, 0);
      expect(list.pushes[0].config.containsKey('key'), isTrue);
      expect(list.pushes[0].config['key'], isNull);

      final reordered = MonitorPushList(
        pushes: [
          list.pushes[1],
          list.pushes[0].copyWith(name: 'phone-renamed'),
        ],
        pushRate: '1/5m',
      );
      final saved = await c.savePush(reordered);
      expect(seen.last.method, 'PUT');
      expect(seen.last.path, '/api/v1/push');
      final sentBody = seen.last.body! as Map<String, dynamic>;
      final sentPushes = sentBody['pushes'] as List<dynamic>;
      expect((sentPushes[0] as Map)['from_index'], 1);
      expect((sentPushes[1] as Map)['from_index'], 0);
      expect(((sentPushes[1] as Map)['config'] as Map).containsKey('key'), isTrue);
      expect(((sentPushes[1] as Map)['config'] as Map)['key'], isNull);
      // Read-back assigns fresh indices for subsequent edits.
      expect(saved.pushes.map((p) => (p.name, p.fromIndex)), [
        ('hook', 0),
        ('phone-renamed', 1),
      ]);

      final okRes = await c.testPush(saved.pushes[1], 'hello');
      expect(seen.last.method, 'POST');
      expect(seen.last.path, '/api/v1/push/test');
      expect(seen.last.body, {
        'push': saved.pushes[1].toJson(),
        'message': 'hello',
      });
      expect(okRes.ok, isTrue);
      expect(okRes.error, isNull);

      final refusedRes = await c.testPush(saved.pushes[1], 'fail-me');
      expect(refusedRes.ok, isFalse);
      expect(refusedRes.error, 'upstream rejected');
    });

    test('mcpPolicy and saveMcpPolicy contract including 403 reauth', () async {
      handler = (req) => switch ((req.method, req.path)) {
        ('GET', '/api/v1/api-tokens/policy') => (
          status: 200,
          body: {
            'scopes': ['read', 'exec'],
            'commands': {
              'mode': 'allowlist',
              'allow': ['df *'],
              'deny': ['rm *'],
            },
            'config_scopes': ['read', 'fs_read', 'exec'],
          },
        ),
        ('PUT', '/api/v1/api-tokens/policy')
            when (req.body as Map)['current_password'] != 'pw' => (
          status: 403,
          body: {'error': 'reauth', 'message': 'Wrong password'},
        ),
        ('PUT', '/api/v1/api-tokens/policy') => (
          status: 200,
          body: {
            'scopes': (req.body as Map)['scopes'],
            'commands': (req.body as Map)['commands'],
            'config_scopes': ['read', 'fs_read', 'exec'],
          },
        ),
        _ => (status: 404, body: {'error': 'not_found'}),
      };

      final c = newClient();
      final policy = await c.mcpPolicy();
      expect(seen.last.method, 'GET');
      expect(seen.last.path, '/api/v1/api-tokens/policy');
      expect(policy.scopes, ['read', 'exec']);
      expect(policy.configScopes, ['read', 'fs_read', 'exec']);
      expect(policy.commands.mode, MonitorMcpCommandPolicy.modeAllowlist);
      expect(policy.commands.allow, ['df *']);
      expect(policy.commands.deny, ['rm *']);

      await expectLater(
        c.saveMcpPolicy(
          scopes: const ['read'],
          commands: const MonitorMcpCommandPolicy(),
          password: 'wrong',
        ),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.reauth,
          ),
        ),
      );

      final updated = await c.saveMcpPolicy(
        scopes: const ['read', 'fs_read'],
        commands: const MonitorMcpCommandPolicy(
          mode: MonitorMcpCommandPolicy.modeAllowAll,
          deny: ['reboot'],
        ),
        password: 'pw',
      );
      expect(seen.last.method, 'PUT');
      expect(seen.last.path, '/api/v1/api-tokens/policy');
      expect(seen.last.body, {
        'scopes': ['read', 'fs_read'],
        'commands': {
          'mode': 'allow_all',
          'allow': <String>[],
          'deny': ['reboot'],
        },
        'current_password': 'pw',
      });
      expect(updated.scopes, ['read', 'fs_read']);
      expect(updated.commands.deny, ['reboot']);
    });

    test('apiTokens, createApiToken, updateApiToken, and revokeApiToken contracts', () async {
      handler = (req) => switch ((req.method, req.path)) {
        ('GET', '/api/v1/api-tokens') => (
          status: 200,
          body: [
            {
              'id': 11,
              'name': 'cli',
              'scopes': ['read'],
              'commands': {'mode': 'allow_all', 'allow': [], 'deny': []},
              'created_at': '2026-12-01 00:00:00',
              'expires_at': '2027-03-01 00:00:00',
              'expired': false,
              'last_used_at': '2026-12-10 12:30:00',
              'last_used_ip': '10.0.0.5',
            },
          ],
        ),
        ('POST', '/api/v1/api-tokens')
            when (req.body as Map)['password'] != 'pw' => (
          status: 403,
          body: {'error': 'reauth', 'message': 'Wrong password'},
        ),
        ('POST', '/api/v1/api-tokens') => (
          status: 201,
          body: {
            'id': 12,
            'name': (req.body as Map)['name'],
            'scopes': (req.body as Map)['scopes'] ?? MonitorApiToken.allScopes,
            'commands':
                (req.body as Map)['commands'] ??
                {'mode': 'allow_all', 'allow': [], 'deny': []},
            'created_at': '2026-12-29 00:00:00',
            'expires_at': '2027-01-28 00:00:00',
            'expired': false,
            'token_value': 'sbt_secret_once',
          },
        ),
        ('PUT', '/api/v1/api-tokens/12')
            when (req.body as Map)['current_password'] != 'pw' => (
          status: 403,
          body: {'error': 'reauth', 'message': 'Wrong password'},
        ),
        ('PUT', '/api/v1/api-tokens/12') => (
          status: 200,
          body: {
            'id': 12,
            'name': (req.body as Map)['name'],
            'scopes': (req.body as Map)['scopes'],
            'commands': (req.body as Map)['commands'],
            'created_at': '2026-12-29 00:00:00',
            'expires_at': '2027-01-28 00:00:00',
            'expired': false,
          },
        ),
        ('DELETE', '/api/v1/api-tokens/12') => (status: 204, body: null),
        _ => (status: 404, body: {'error': 'not_found', 'message': 'missing'}),
      };

      final c = newClient();
      final tokens = await c.apiTokens();
      expect(seen.last.method, 'GET');
      expect(seen.last.path, '/api/v1/api-tokens');
      expect(tokens, hasLength(1));
      expect(tokens.single.id, 11);
      expect(tokens.single.lastUsedIp, '10.0.0.5');

      // Minimal createApiToken omits null optional fields on wire.
      final minimal = await c.createApiToken(name: 'minimal', password: 'pw');
      expect(seen.last.method, 'POST');
      expect(seen.last.path, '/api/v1/api-tokens');
      expect(seen.last.body, {'name': 'minimal', 'password': 'pw'});
      expect(minimal.token.id, 12);
      expect(minimal.value, 'sbt_secret_once');

      // Full createApiToken sends scopes, commands, and days.
      final full = await c.createApiToken(
        name: 'full',
        password: 'pw',
        scopes: const [MonitorApiToken.scopeRead, MonitorApiToken.scopeExec],
        commands: const MonitorMcpCommandPolicy(
          mode: MonitorMcpCommandPolicy.modeAllowlist,
          allow: ['uptime'],
          deny: ['rm *'],
        ),
        days: 30,
      );
      expect(seen.last.body, {
        'name': 'full',
        'password': 'pw',
        'scopes': ['read', 'exec'],
        'commands': {
          'mode': 'allowlist',
          'allow': ['uptime'],
          'deny': ['rm *'],
        },
        'days': 30,
      });
      expect(full.token.name, 'full');

      // Wrong password on create maps to reauth.
      await expectLater(
        c.createApiToken(name: 'bad', password: 'nope'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.reauth,
          ),
        ),
      );

      // Update token sends PUT /api/v1/api-tokens/:id.
      final updated = await c.updateApiToken(
        12,
        name: 'renamed',
        scopes: const [MonitorApiToken.scopeRead],
        commands: const MonitorMcpCommandPolicy(),
        password: 'pw',
      );
      expect(seen.last.method, 'PUT');
      expect(seen.last.path, '/api/v1/api-tokens/12');
      expect(seen.last.body, {
        'name': 'renamed',
        'scopes': ['read'],
        'commands': {'mode': 'allow_all', 'allow': <String>[], 'deny': <String>[]},
        'current_password': 'pw',
      });
      expect(updated.name, 'renamed');
      expect(updated.scopes, ['read']);

      // Wrong password on update maps to reauth; unknown id maps to notFound.
      await expectLater(
        c.updateApiToken(
          12,
          name: 'x',
          scopes: const ['read'],
          commands: const MonitorMcpCommandPolicy(),
          password: 'wrong',
        ),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.reauth,
          ),
        ),
      );
      await expectLater(
        c.updateApiToken(
          999,
          name: 'x',
          scopes: const ['read'],
          commands: const MonitorMcpCommandPolicy(),
          password: 'pw',
        ),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.notFound,
          ),
        ),
      );

      // Revoke token sends DELETE /api/v1/api-tokens/:id.
      await c.revokeApiToken(12);
      expect(seen.last.method, 'DELETE');
      expect(seen.last.path, '/api/v1/api-tokens/12');
      await expectLater(
        c.revokeApiToken(999),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.notFound,
          ),
        ),
      );
    });

    test('createApiToken and updateApiToken reject malformed responses with invalidResponse', () async {
      final c = newClient();

      // Missing token_value defaults to empty string when row is valid.
      handler = (_) => (
        status: 201,
        body: {
          'id': 1,
          'name': 'no-secret',
          'scopes': ['read'],
          'created_at': '2026-12-29',
          'expires_at': '2027-01-29',
        },
      );
      final withoutSecret = await c.createApiToken(name: 'no-secret', password: 'pw');
      expect(withoutSecret.value, '');

      // Non-string token_value throws invalidResponse.
      handler = (_) => (
        status: 201,
        body: {'id': 1, 'name': 'bad', 'token_value': 12345},
      );
      await expectLater(
        c.createApiToken(name: 'bad', password: 'pw'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );

      // Invalid id (FormatException) on createApiToken throws invalidResponse.
      handler = (_) => (
        status: 201,
        body: {'id': 'not-an-int', 'name': 'bad', 'token_value': 'sbt_x'},
      );
      await expectLater(
        c.createApiToken(name: 'bad', password: 'pw'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );

      // Invalid id on updateApiToken throws invalidResponse.
      handler = (_) => (status: 200, body: {'id': null, 'name': 'bad'});
      await expectLater(
        c.updateApiToken(
          1,
          name: 'bad',
          scopes: const ['read'],
          commands: const MonitorMcpCommandPolicy(),
          password: 'pw',
        ),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.invalidResponse,
          ),
        ),
      );
    });

    test('changeOwnPassword sends PUT /api/v1/me/password and maps reauth', () async {
      handler = (req) {
        final body = req.body as Map;
        if (body['current_password'] != 'pw') {
          return (
            status: 403,
            body: {'error': 'reauth', 'message': 'Wrong password'},
          );
        }
        return (status: 204, body: null);
      };

      final c = newClient();
      await c.changeOwnPassword(currentPassword: 'pw', newPassword: 'new-pw');
      expect(seen.last.method, 'PUT');
      expect(seen.last.path, '/api/v1/me/password');
      expect(seen.last.body, {
        'current_password': 'pw',
        'new_password': 'new-pw',
      });

      await expectLater(
        c.changeOwnPassword(currentPassword: 'wrong', newPassword: 'new-pw'),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.reauth,
          ),
        ),
      );
    });

    test('403 forbidden, 403 insecure_transport, 400 badRequest, and 401 re-login map properly', () async {
      final c = newClient();

      handler = (_) => (
        status: 403,
        body: {'error': 'forbidden', 'message': 'insecure_transport'},
      );
      await expectLater(
        c.settings(),
        throwsA(
          isA<MonitorHttpErr>().having(
            (e) => e.type,
            'type',
            MonitorHttpErrType.notGranted,
          ),
        ),
      );

      handler = (_) => (
        status: 403,
        body: {'error': 'forbidden', 'message': 'not_admin'},
      );
      await expectLater(
        c.pushChannels(),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.forbidden)
              .having((e) => e.message, 'message', 'not_admin'),
        ),
      );

      handler = (_) => (
        status: 400,
        body: {'error': 'bad_request', 'message': 'invalid threshold'},
      );
      await expectLater(
        c.saveSettings(const MonitorSettings(intervalSeconds: 5)),
        throwsA(
          isA<MonitorHttpErr>()
              .having((e) => e.type, 'type', MonitorHttpErrType.badRequest)
              .having((e) => e.message, 'message', 'invalid threshold'),
        ),
      );

      // Force token expiration -> single automatic re-login retries admin request.
      final loginsBefore = loginCount;
      activeToken = 'expired-token';
      handler = (_) => (
        status: 200,
        body: {
          'scopes': ['read'],
          'commands': {'mode': 'allow_all', 'allow': [], 'deny': []},
          'config_scopes': ['read'],
        },
      );
      final policy = await c.mcpPolicy();
      expect(policy.scopes, ['read']);
      expect(loginCount, loginsBefore + 1);
    });
  });
}
