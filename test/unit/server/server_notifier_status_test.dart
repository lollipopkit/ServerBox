import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/fl_tty.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/local/server.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/app/scripts/shell_func.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/provider/server/try_limiter.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart';
import 'package:server_box/src/rust/api/script.dart' as ffi;

import '../../helpers/fake_agent_health.dart';
import '../../helpers/plugin_hooks.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

/// What [ServerNotifier] does across a refresh, over a scripted [CommandExec]
/// (this device) or a loopback agent: what it runs, what it caches and what it
/// counts.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    await initRustLibForTest();
    tempDir = await Directory.systemTemp.createTemp('sbm-notifier-status-');
    Paths.doc = tempDir.path;
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(() async {
    await openTestDb(initStores: true);
    TryLimiter.clear();
  });

  tearDown(closeTestDb);

  group('this device', () {
    late Spi spi;
    final skip = LocalServer.isSupported
        ? null
        : 'this platform cannot read itself as a server';

    late _ScriptedExec exec;
    late ProviderContainer container;
    ServerNotifier notifier() => container.read(serverProvider(spi.id).notifier);
    ServerState state() => container.read(serverProvider(spi.id));

    setUp(() {
      spi = seedLocalServer(name: 'me', id: 'me');
      exec = _ScriptedExec(spi.id);
      container = ProviderContainer(
        overrides: [
          serverProvider(spi.id).overrideWith(() => _ExecNotifier(exec)),
        ],
      );
      container.read(serversProvider);
    });

    tearDown(() => container.dispose());

    test('an answer without segments reinstalls the script', () async {
      exec.status = [''];
      await notifier().refresh();
      expect(exec.installs, 1);
      expect(state().conn, ServerConn.failed);
      expect(
        state().status.err,
        isA<LocalServerErr>().having(
          (e) => e.type,
          'type',
          LocalServerErrType.getStatus,
        ),
      );

      exec.status = [_segment('time', '1710000000')];
      await notifier().refresh();
      expect(exec.installs, 2);
      expect(state().conn, ServerConn.finished);
      expect(state().status.err, isNull);
    }, skip: skip);

    test('failures count against the retry limit', () async {
      Stores.setting.maxRetryCount.put(2);
      exec.status = [''];
      await notifier().refresh();
      await notifier().refresh();
      expect(exec.statusRuns, 2);

      await notifier().refresh();
      expect(exec.statusRuns, 2, reason: 'the limiter stops the third');
      expect(state().conn, ServerConn.failed);

      TryLimiter.reset(spi.id);
      exec.status = [_segment('time', '1710000000')];
      await notifier().refresh();
      expect(exec.statusRuns, 3);
      expect(state().conn, ServerConn.finished);
    }, skip: skip);

    test('an edit that rewrites the script drops the cached extended '
        'output', () async {
      exec.status = [_segment('time', '1710000000')];
      exec.extended = _segment('ip', '10.0.0.9');
      await notifier().refresh();
      await notifier().refresh();
      expect(exec.extendedRuns, 1, reason: 'cached for the interval');

      notifier().updateSpi(state().spi.copyWith(tags: ['t']));
      await notifier().refresh();
      expect(exec.extendedRuns, 1, reason: 'a tag says nothing of the script');
      expect(exec.installs, 1);

      notifier().updateSpi(
        state().spi.copyWith(disabledCmdTypes: ['BSD.temp']),
      );
      await notifier().refresh();
      expect(exec.extendedRuns, 2);
      expect(exec.installs, 2);
    }, skip: skip);

    test('a failed install throws a ScriptErr and is tried again', () async {
      exec.installOk = false;
      await expectLater(
        notifier().ensureScriptExec(),
        throwsA(
          isA<ScriptErr>().having(
            (e) => e.type,
            'type',
            ScriptErrType.writeScript,
          ),
        ),
      );

      exec.installOk = true;
      expect(await notifier().ensureScriptExec(), same(exec));
      expect(await notifier().ensureScriptExec(), same(exec));
      expect(exec.installs, 2, reason: 'installed once it succeeded');
    });

    test('plugins are told how the connection goes', () async {
      final hooks = RecordingHooks([
        for (final kind in PluginHookKind.values)
          if (kind != PluginHookKind.serverStatus) kind,
      ]);
      container.dispose();
      container = ProviderContainer(
        overrides: [
          serverProvider(spi.id).overrideWith(() => _ExecNotifier(exec)),
          ...hooks.overrides,
        ],
      );
      container.read(serversProvider);
      await container.read(pluginsProvider.future);
      final failure = PluginHookEvent.serverError(
        serverId: spi.id,
        error: PluginServerErrorKind.status,
      );
      final connected = PluginHookEvent.serverConnected(
        serverId: spi.id,
        transport: 'local',
      );

      exec.status = [''];
      await notifier().refresh();
      await notifier().refresh();
      expect(hooks.take(), [failure]);

      TryLimiter.reset(spi.id);
      exec.status = [_segment('time', '1710000000')];
      await notifier().refresh();
      await notifier().refresh();
      expect(hooks.take(), [connected]);

      exec.status = [''];
      await notifier().refresh();
      expect(hooks.take(), [
        PluginHookEvent.serverDisconnected(
          serverId: spi.id,
          reason: PluginDisconnectReason.failed,
        ),
        failure,
      ]);

      exec.status = [_segment('time', '1710000000')];
      await notifier().refresh();
      expect(hooks.take(), [connected]);
      notifier().closeConnection();
      notifier().closeConnection();
      expect(hooks.take(), [
        PluginHookEvent.serverDisconnected(
          serverId: spi.id,
          reason: PluginDisconnectReason.closed,
        ),
      ]);
    }, skip: skip);
  });

  group('history', () {
    late HttpServer agent;
    late ProviderContainer container;
    var historyAsks = 0;
    var historyFails = false;
    late Spi spi;

    setUp(() async {
      // The test binding answers every request 400.
      final prevHttp = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttp);
      historyAsks = 0;
      historyFails = false;
      agent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      agent.listen((request) async {
        if (await answerAgentHealth(request)) return;
        await request.drain<void>();
        final response = request.response
          ..headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/api/v1/login':
            response.write(jsonEncode({'token': 'token'}));
          case '/api/v1/metrics/history':
            historyAsks++;
            if (historyFails) {
              response.statusCode = HttpStatus.internalServerError;
            } else {
              response.write('[]');
            }
          default:
            response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      });
      spi = seedMonitorServer(
        name: 'agent',
        id: 'agent',
        url: 'http://${agent.address.address}:${agent.port}',
        pwd: 'password',
      );
      container = ProviderContainer();
      container.read(serversProvider);
    });

    tearDown(() async {
      container.dispose();
      await agent.close(force: true);
    });

    ServerNotifier notifier() => container.read(serverProvider(spi.id).notifier);

    test('is seeded once per connection', () async {
      await notifier().seedHistory();
      await notifier().seedHistory();
      expect(historyAsks, 1);

      notifier().closeConnection();
      await notifier().seedHistory();
      await notifier().seedHistory();
      expect(historyAsks, 2);
    });

    test('a failed seed is asked again', () async {
      historyFails = true;
      await notifier().seedHistory();
      expect(historyAsks, greaterThanOrEqualTo(1));
      final failedAsks = historyAsks;

      historyFails = false;
      await notifier().seedHistory();
      expect(historyAsks, failedAsks + 1);
      await notifier().seedHistory();
      expect(historyAsks, failedAsks + 1);
    });
  });

  group('SSH status timeout fallback', () {
    test(
      'stale persistent shell timeout before dispose skips exec fallback and keeps persistent shell enabled',
      () async {
        final spi = seedSshServer(
          name: 'ssh-stale-before',
          id: 'ssh-stale-before',
          host: '10.0.0.41',
          customSystemType: SystemType.linux,
        );
        final statusCmd = ShellFunc.status.exec(
          spi.id,
          systemType: SystemType.linux,
          customDir: null,
        );
        final shEntered = Completer<void>();
        final shGate = Completer<SSHSession>();
        final staleClient = _TimeoutTestSshClient(
          statusCmd: statusCmd,
          onShell: () {
            if (!shEntered.isCompleted) shEntered.complete();
            return shGate.future;
          },
        );
        final freshClient = _TimeoutTestSshClient(
          statusCmd: statusCmd,
          onShell: () async =>
              _AnsweringShellSession(_segment('time', '1710000000')),
        );
        var dialCount = 0;
        final container = ProviderContainer(
          overrides: [
            serverProvider(spi.id).overrideWith(
              () => ServerNotifier(
                sshClientFactory: (
                  spi, {
                  required timeout,
                  onKeyboardInteractive,
                  unattended,
                }) async {
                  dialCount++;
                  return dialCount == 1 ? staleClient : freshClient;
                },
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.read(serversProvider);
        final notifier = container.read(serverProvider(spi.id).notifier);

        final firstRefresh = notifier.refresh();
        await shEntered.future;

        // Supersede the in-flight refresh before the timeout fires.
        notifier.closeConnection();
        shGate.completeError(TimeoutException('stale persistent shell'));
        await firstRefresh;

        expect(
          staleClient.execStatusCalls,
          0,
          reason: 'stale timeout must bail out before exec fallback',
        );

        // Next connection must still use the persistent shell path.
        await notifier.refresh();
        expect(dialCount, 2);
        expect(freshClient.shCalls, 1);
        expect(freshClient.execStatusCalls, 0);
        expect(container.read(serverProvider(spi.id)).conn, ServerConn.finished);
      },
    );

    test(
      'stale persistent shell timeout during dispose skips exec fallback',
      () async {
        final spi = seedSshServer(
          name: 'ssh-stale-during-dispose',
          id: 'ssh-stale-during-dispose',
          host: '10.0.0.42',
          customSystemType: SystemType.linux,
        );
        final statusCmd = ShellFunc.status.exec(
          spi.id,
          systemType: SystemType.linux,
          customDir: null,
        );
        final shEntered = Completer<void>();
        final shGate = Completer<SSHSession>();
        final staleClient = _TimeoutTestSshClient(
          statusCmd: statusCmd,
          onShell: () {
            if (!shEntered.isCompleted) shEntered.complete();
            return shGate.future;
          },
        );
        final container = ProviderContainer(
          overrides: [
            serverProvider(spi.id).overrideWith(
              () => ServerNotifier(
                sshClientFactory: (
                  spi, {
                  required timeout,
                  onKeyboardInteractive,
                  unattended,
                }) async => staleClient,
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        container.read(serversProvider);
        final notifier = container.read(serverProvider(spi.id).notifier);

        final refreshFuture = notifier.refresh();
        await shEntered.future;

        // Trigger timeout while current, then invalidate the generation on the
        // next microtask while `await _disposePersistentShell` is suspended.
        shGate.completeError(TimeoutException('timeout before dispose'));
        unawaited(Future<void>.microtask(notifier.closeConnection));
        await refreshFuture;

        expect(
          staleClient.execStatusCalls,
          0,
          reason: 'refresh superseded during shell dispose must not fall back to exec',
        );
      },
    );
  });
}

String _segment(String key, String body) =>
    '${ffi.scriptSegmentMarker(key: key, custom: false)}\n$body';

class _ExecNotifier extends ServerNotifier {
  _ExecNotifier(this.exec);

  final CommandExec exec;

  @override
  Future<CommandExec> ensureExec({VoidCallback? onSshDial}) async => exec;
}

/// Answers the install, the status function and the extended one, and counts
/// each.
class _ScriptedExec implements CommandExec {
  _ScriptedExec(this.id);

  final String id;
  bool installOk = true;

  /// Successive status answers; the last one repeats.
  List<String> status = [''];
  String extended = '';

  int installs = 0;
  int statusRuns = 0;
  int extendedRuns = 0;

  @override
  Future<ExecResult> run(
    String script, {
    String? entry,
    Map<String, String>? env,
    String? stdin,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) async {
    if (entry != null) {
      installs++;
      return ExecResult(
        exitCode: installOk ? 0 : 1,
        stdout: '',
        stderr: installOk ? '' : 'read-only file system',
      );
    }
    final system = LocalServer.systemType;
    if (script == ShellFunc.statusExt.exec(id, systemType: system, customDir: null)) {
      extendedRuns++;
      return ExecResult(exitCode: 0, stdout: extended, stderr: '');
    }
    if (script == ShellFunc.status.exec(id, systemType: system, customDir: null)) {
      final answer = status[statusRuns.clamp(0, status.length - 1)];
      statusRuns++;
      return ExecResult(exitCode: 0, stdout: answer, stderr: '');
    }
    throw StateError('unexpected command: $script');
  }
}

final class _TimeoutTestSshClient implements SSHClient {
  _TimeoutTestSshClient({required this.statusCmd, required this.onShell});

  final String statusCmd;
  final Future<SSHSession> Function() onShell;
  int shCalls = 0;
  int execStatusCalls = 0;
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> get authenticated => Future.value();

  @override
  Future<void> ping() async {}

  @override
  void close() => _closed = true;

  @override
  Future<SSHSession> execute(
    String command, {
    SSHPtyConfig? pty,
    SSHX11Config? x11,
    Map<String, String>? environment,
    bool forwardAgent = false,
  }) async {
    if (command == 'sh') {
      shCalls++;
      return onShell();
    }
    if (command == statusCmd) {
      execStatusCalls++;
    }
    return _QuietSession();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _QuietSession implements SSHSession {
  _QuietSession() {
    stdin.stream.listen((_) {});
  }

  @override
  final int? exitCode = 0;

  @override
  final Stream<Uint8List> stdout = const Stream.empty();

  @override
  final Stream<Uint8List> stderr = const Stream.empty();

  @override
  final StreamController<Uint8List> stdin = StreamController();

  @override
  Future<void> get done => Future.value();

  @override
  Future<int?> waitForExit({Duration? timeout}) async => exitCode;

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _AnsweringShellSession implements SSHSession {
  _AnsweringShellSession(this._output) {
    stdin.stream.listen((chunk) {
      final text = utf8.decode(chunk, allowMalformed: true);
      final match = RegExp(r'__SERVER_BOX_DONE__(\d+)').firstMatch(text);
      if (match != null) {
        final id = match.group(1)!;
        _stdout.add(
          Uint8List.fromList(utf8.encode('$_output\n__SERVER_BOX_DONE__$id:0\n')),
        );
      }
    });
  }

  final String _output;
  final _stdout = StreamController<Uint8List>();
  final _stderr = StreamController<Uint8List>();
  final _done = Completer<void>();

  @override
  Stream<Uint8List> get stdout => _stdout.stream;

  @override
  Stream<Uint8List> get stderr => _stderr.stream;

  @override
  final StreamController<Uint8List> stdin = StreamController();

  @override
  Future<void> get done => _done.future;

  @override
  int? get exitCode => null;

  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
    unawaited(_stdout.close());
    unawaited(_stderr.close());
    unawaited(stdin.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
