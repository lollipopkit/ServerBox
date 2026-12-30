/// A script on a server's agent for longer than its `/exec` allows, against an
/// agent that runs what it is sent.
@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/monitor/detached_run.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/utils/privileged_exec.dart';
import 'package:server_box/data/provider/server/monitor_http_source.dart';
import 'package:server_box/data/terminal/monitor_terminal.dart';

import '../../helpers/fake_agent_health.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

void main() {
  setUpAll(initRustLibForTest);

  late HttpServer server;
  late Directory tmp;
  /// Answers a command itself, or null to have it run.
  late Map<String, dynamic>? Function(String cmd) answer;
  late int refused;
  String? path;

  setUp(() async {
    await openTestDb();
    tmp = await Directory.systemTemp.createTemp('sbm-detached-');
    answer = (_) => null;
    refused = 0;
    path = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      if (await answerAgentHealth(req)) return;
      final body = await utf8.decoder.bind(req).join();
      final Map<String, dynamic> resp;
      switch (req.uri.path) {
        case '/api/v1/login':
          resp = {'token': 'tok-1'};
        case '/api/v1/capabilities':
          resp = {'access': {'ok': true}, 'features': <String>[]};
        case '/api/v1/exec' when refused > 0:
          refused--;
          req.response.statusCode = 502;
          await req.response.close();
          return;
        case '/api/v1/exec':
          final asked = jsonDecode(body) as Map<String, dynamic>;
          final cmd = asked['cmd'] as String;
          resp = answer(cmd) ?? await _run(cmd, asked['stdin'] as String?, {'TMPDIR': tmp.path, 'PATH': ?path});
        default:
          req.response.statusCode = 404;
          await req.response.close();
          return;
      }
      req.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(resp));
      await req.response.close();
    });
  });

  tearDown(() async {
    await RouteDialService.resetPoolsForTesting();
    await server.close(force: true);
    await closeTestDb();
    await tmp.delete(recursive: true);
  });

  MonitorShellBackend backend() {
    final spi = seedMonitorServer(id: 'srv', name: 'mon', url: 'http://127.0.0.1:${server.port}', allowInsecure: true);
    final backend = MonitorShellBackend.forServer(spi);
    addTearDown(backend.close);
    return backend;
  }

  /// The folders runs were given and that are still there.
  List<String> left() => [
    for (final e in tmp.listSync())
      if (e.path.contains('sbm-run.')) e.path,
  ];

  test('is followed to its end, across answers that fail', () async {
    final printed = StringBuffer();
    final code = await backend().runScript(
      "echo one; sleep 1; printf 'zwei ü'; exit 3",
      onOutput: (bytes) {
        printed.write(utf8.decode(bytes));
        refused = 1;
      },
      cancel: Completer<void>().future,
    );
    expect(code, 3);
    expect('$printed', 'one\nzwei ü');
    await _until(() => left().isEmpty);
  });

  test('is stopped with what it started', () async {
    final cancel = Completer<void>();
    final marker = 'sleep ${60000 + (pid % 900000)}';
    final code = await backend().runScript(
      'echo on; ($marker) | cat; echo after',
      onOutput: (bytes) {
        if (!cancel.isCompleted) cancel.complete();
      },
      cancel: cancel.future,
    );
    expect(code, isNull);
    await _until(() => left().isEmpty);
    final running = await Process.run('ps', ['-eo', 'args=']);
    expect(const LineSplitter().convert('${running.stdout}'), isNot(contains(marker)));
  });

  test('takes a password to sudo', () async {
    // Reads the password as `sudo -S` does, and says what it was run as.
    final bin = await Directory('${tmp.path}/bin').create();
    final sudo = File('${bin.path}/sudo')
      ..writeAsStringSync(r'''
#!/bin/sh
while [ "$1" != sh ]; do shift; done
IFS= read -r p
[ "$p" = "pass word" ] || exit 1
SUDO=1 exec "$@"
''');
    await Process.run('chmod', ['755', sudo.path]);
    path = '${bin.path}:${Platform.environment['PATH']}';
    final spi = seedMonitorServer(id: 'srv', name: 'mon', url: 'http://127.0.0.1:${server.port}', allowInsecure: true);
    final lease = await RouteDialService.acquireMonitor(spi);
    addTearDown(lease.release);
    final source = MonitorHttpDataSource.fromRouteLease(lease, spi: spi);
    final printed = StringBuffer();
    final code = await PrivilegedExec.streamVerified(
      source.exec,
      'echo "as \$SUDO"; exit 5',
      isRoot: false,
      password: 'pass word',
      onStdout: printed.write,
    );
    expect((code, '$printed'), (5, 'as 1\n'));
    await _until(() => left().isEmpty);
  });

  test('says so where there is no sh, with nothing run', () async {
    final asked = <String>[];
    answer = (cmd) {
      asked.add(cmd);
      return {'stdout': '', 'stderr': "The term 'umask' is not recognized", 'exit_code': 1};
    };
    await expectLater(
      backend().runScript('echo hi', onOutput: (_) {}, cancel: Completer<void>().future),
      throwsA(isA<DetachedRunUnavailable>()),
    );
    expect(asked, hasLength(1));
  });
}

Future<Map<String, dynamic>> _run(String cmd, String? stdin, Map<String, String> env) async {
  final process = await Process.start('sh', ['-c', cmd], environment: env);
  process.stdin.write(stdin ?? '');
  await process.stdin.close();
  final out = process.stdout.transform(utf8.decoder).join();
  final err = process.stderr.transform(utf8.decoder).join();
  final code = await process.exitCode;
  return {'stdout': await out, 'stderr': await err, 'exit_code': code};
}

Future<void> _until(bool Function() done) async {
  final end = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('not in time');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
