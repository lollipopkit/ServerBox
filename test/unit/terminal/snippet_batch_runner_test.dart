import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart'
    show
        SSHChannelOpenError,
        SSHHostkeyRejected,
        SSHSession,
        SSHStateError;
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/ssh/shell_backend.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/model/terminal/shell_backend.dart';
import 'package:server_box/data/terminal/snippet_batch_runner.dart';
import 'package:server_box/data/terminal/snippet_batch_utils.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:xterm_plus/core.dart' show ShellMark, ShellMarkKind;

import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

final class _FakeExecSession implements SshShellSession {
  _FakeExecSession({
    this.exitCodeValue,
    String? stdoutText,
    this._gate,
  }) {
    if (stdoutText != null && stdoutText.isNotEmpty) {
      _stdout.add(Uint8List.fromList(utf8.encode(stdoutText)));
    }
    if (_gate == null) {
      unawaited(_finish());
    } else {
      unawaited(_gate.future.whenComplete(_finish));
    }
  }

  final int? exitCodeValue;
  final Completer<void>? _gate;
  final _stdout = StreamController<Uint8List>();
  final _stderr = StreamController<Uint8List>();
  final _done = Completer<void>();
  bool closed = false;

  Future<void> _finish() async {
    if (!_stdout.isClosed) await _stdout.close();
    if (!_stderr.isClosed) await _stderr.close();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  SSHSession get session => throw UnimplementedError();

  @override
  int? get exitCode => exitCodeValue;

  @override
  Stream<Uint8List>? get stdout => _stdout.stream;

  @override
  Stream<Uint8List>? get stderr => _stderr.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void write(List<int> data) {}

  @override
  void resizeTerminal(int width, int height) {}

  @override
  void close() {
    closed = true;
    if (!_stdout.isClosed) unawaited(_stdout.close());
    if (!_stderr.isClosed) unawaited(_stderr.close());
    if (!_done.isCompleted) _done.complete();
  }
}

final class _FakePtySession implements ShellSession {
  final _stdout = StreamController<Uint8List>();
  final _done = Completer<void>();
  final List<int> written = [];
  bool closed = false;
  void Function(String text)? onWrite;

  @override
  Stream<Uint8List>? get stdout => _stdout.stream;

  @override
  Stream<Uint8List>? get stderr => null;

  @override
  Future<void> get done => _done.future;

  @override
  void write(List<int> data) {
    written.addAll(data);
    onWrite?.call(utf8.decode(data, allowMalformed: true));
  }

  @override
  void resizeTerminal(int width, int height) {}

  void emit(String text) {
    if (!_stdout.isClosed) {
      _stdout.add(Uint8List.fromList(utf8.encode(text)));
    }
  }

  @override
  void close() {
    closed = true;
    if (!_stdout.isClosed) unawaited(_stdout.close());
    if (!_done.isCompleted) _done.complete();
  }
}

final class _FakeBackend implements ShellBackend {
  _FakeBackend({
    required this.transport,
    this.supportsExec = true,
    this.onExecute,
    this.onOpenShell,
    this.onPing,
  });

  final ServerTransport transport;
  @override
  final bool supportsExec;
  @override
  bool get supportsTmux => false;

  final Future<ShellSession> Function(String command)? onExecute;
  final Future<ShellSession> Function()? onOpenShell;
  final Future<void> Function()? onPing;

  bool closed = false;
  int pingCalls = 0;
  int execCalls = 0;
  int shellCalls = 0;

  @override
  bool get isClosed => closed;

  @override
  Future<ShellSession> execute(
    String command, {
    required int width,
    required int height,
    Map<String, String>? environment,
  }) async {
    execCalls++;
    final handler = onExecute;
    if (handler == null) throw UnimplementedError('execute');
    return handler(command);
  }

  @override
  Future<ShellSession> openShell({
    required int width,
    required int height,
    Map<String, String>? environment,
  }) async {
    shellCalls++;
    final handler = onOpenShell;
    if (handler == null) throw UnimplementedError('openShell');
    return handler();
  }

  @override
  Future<void> ping() async {
    pingCalls++;
    if (onPing != null) return onPing!();
  }

  @override
  void close() {
    closed = true;
  }
}

/// Test double for [TerminalSession] that injects fake backends and reports
/// their configured [ServerTransport] without opening real network sockets.
final class _ScriptedTerminalSession extends TerminalSession {
  _ScriptedTerminalSession({
    required super.source,
    required this.onConnect,
  });

  final Future<ShellBackend> Function(Set<ServerTransport> excludeTransports)
  onConnect;
  ShellBackend? _overrideBackend;
  bool _overrideAdopted = false;
  bool _overrideOwns = false;

  @override
  ShellBackend? get backend => _overrideBackend ?? super.backend;

  @override
  bool get hasAdoptedBackend =>
      _overrideBackend != null ? _overrideAdopted : super.hasAdoptedBackend;

  @override
  ServerTransport? get backendTransport {
    final b = backend;
    if (b is _FakeBackend) return b.transport;
    return super.backendTransport;
  }

  @override
  bool get canExec => backend?.supportsExec ?? false;

  void installAdopted(ShellBackend b, {bool owns = false}) {
    _overrideBackend = b;
    _overrideAdopted = true;
    _overrideOwns = owns;
  }

  @override
  Future<ShellBackend> connect({
    granted,
    agentCapabilities,
    activeTransport,
    Set<ServerTransport> excludeTransports = const {},
    context,
    onAgentCapabilities,
    onTransportConnected,
  }) async {
    if (isClosed) throw const TerminalSessionClosed();
    final next = await onConnect(excludeTransports);
    _overrideBackend = next;
    _overrideAdopted = false;
    _overrideOwns = true;
    if (next is _FakeBackend) {
      onTransportConnected?.call(next.transport);
    }
    return next;
  }

  @override
  Future<ShellSession?> execute(String command) => switch (backend) {
    final b? => b.execute(
      command,
      width: terminal.viewWidth,
      height: terminal.viewHeight,
      environment: environment,
    ),
    null => Future.value(),
  };

  @override
  Future<ShellSession?> openShell() async {
    final b = backend;
    if (b == null) return null;
    return b.openShell(
      width: terminal.viewWidth,
      height: terminal.viewHeight,
      environment: environment,
    );
  }

  @override
  void dropBackend({required bool alive, ShellSession? unbound}) {
    final prev = _overrideBackend;
    if (prev != null) {
      unbindForeground();
      if (_overrideOwns || !alive) {
        prev.close();
      }
      _overrideBackend = null;
      _overrideAdopted = false;
      _overrideOwns = false;
      return;
    }
    super.dropBackend(alive: alive, unbound: unbound);
  }

  @override
  void close() {
    final prev = _overrideBackend;
    _overrideBackend = null;
    _overrideAdopted = false;
    if (prev != null && _overrideOwns) {
      prev.close();
    }
    super.close();
  }
}

void main() {
  setUpAll(initRustLibForTest);
  setUp(openTestDb);
  tearDown(closeTestDb);

  group('SnippetBatchRunner', () {
    test('bounds host concurrency to maxConcurrent (4)', () async {
      final servers = [
        for (var i = 0; i < 7; i++)
          seedSshServer(id: 'srv-$i', name: 'host-$i', host: '10.0.0.${i + 1}'),
      ];
      const snippet = Snippet(id: 'sn-1', name: 'uname', script: 'uname');

      var active = 0;
      var maxObserved = 0;
      final gates = <String, Completer<void>>{};
      final started = <String>[];

      final runner = SnippetBatchRunner(
        snippets: const [snippet],
        servers: servers,
        maxConcurrent: 4,
        onChanged: () {},
        createSession: (spi) => _ScriptedTerminalSession(
          source: ServerSource(spi),
          onConnect: (_) async => _FakeBackend(
            transport: ServerTransport.ssh,
            onExecute: (_) async {
              active++;
              if (active > maxObserved) maxObserved = active;
              started.add(spi.id);
              final gate = gates[spi.id] = Completer<void>();
              unawaited(gate.future.whenComplete(() => active--));
              return _FakeExecSession(
                exitCodeValue: 0,
                stdoutText: 'ok-${spi.id}\n',
                gate: gate,
              );
            },
          ),
        ),
      );
      addTearDown(runner.dispose);

      final runFuture = runner.startHosts(servers);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(maxObserved, 4);
      expect(started, hasLength(4));
      expect(runner.isRunning, isTrue);

      // Release first wave; remaining 3 hosts start and finish.
      for (final id in started.toList()) {
        gates[id]!.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(maxObserved, 4);
      expect(started, hasLength(7));

      for (final gate in gates.values) {
        if (!gate.isCompleted) gate.complete();
      }
      await runFuture;

      expect(runner.isRunning, isFalse);
      for (final spi in servers) {
        expect(runner.runs[spi.id]!.status, BatchHostStatus.done);
        expect(runner.runs[spi.id]!.stepStates, [BatchStepStatus.ok]);
      }
    });

    test('recovers dead adopted backend during initial health probe', () async {
      final spi = seedSshServer(id: 'srv-1', name: 'host-1', host: '10.0.0.1');
      const snippet = Snippet(id: 'sn-1', name: 'id', script: 'id');

      final staleAdopted = _FakeBackend(
        transport: ServerTransport.ssh,
        onPing: () async => throw SSHStateError('stale'),
      );
      final fresh = _FakeBackend(
        transport: ServerTransport.ssh,
        onExecute: (_) async =>
            _FakeExecSession(exitCodeValue: 0, stdoutText: 'uid=0\n'),
      );
      var connectCalls = 0;

      final runner = SnippetBatchRunner(
        snippets: const [snippet],
        servers: [spi],
        onChanged: () {},
        resolveHostHints: (_, {required isActive}) => SnippetBatchHostHints(
          adopt: (session) {
            (session as _ScriptedTerminalSession).installAdopted(
              staleAdopted,
              owns: false,
            );
          },
        ),
        createSession: (s) => _ScriptedTerminalSession(
          source: ServerSource(s),
          onConnect: (_) async {
            connectCalls++;
            return fresh;
          },
        ),
      );
      addTearDown(runner.dispose);

      await runner.startHosts([spi]);

      expect(staleAdopted.pingCalls, 1);
      expect(
        staleAdopted.closed,
        isTrue,
        reason: 'dead adopted backend must be closed so poller reconnects',
      );
      expect(connectCalls, 1);
      expect(fresh.execCalls, 1);
      expect(runner.runs[spi.id]!.status, BatchHostStatus.done);
      expect(runner.runs[spi.id]!.lastLine, 'uid=0');
    });

    test('retries adopted backend on pre-launch exec refusal while keeping alive shared client open', () async {
      final spi = seedSshServer(id: 'srv-1', name: 'host-1', host: '10.0.0.1');
      const snippet = Snippet(id: 'sn-1', name: 'id', script: 'id');

      final aliveAdopted = _FakeBackend(
        transport: ServerTransport.ssh,
        onExecute: (_) async => throw SSHChannelOpenError(1, 'max sessions'),
      );
      final dedicated = _FakeBackend(
        transport: ServerTransport.ssh,
        onExecute: (_) async =>
            _FakeExecSession(exitCodeValue: 0, stdoutText: 'dedicated-ok\n'),
      );

      final runner = SnippetBatchRunner(
        snippets: const [snippet],
        servers: [spi],
        onChanged: () {},
        resolveHostHints: (_, {required isActive}) => SnippetBatchHostHints(
          adopt: (session) {
            (session as _ScriptedTerminalSession).installAdopted(
              aliveAdopted,
              owns: false,
            );
          },
        ),
        createSession: (s) => _ScriptedTerminalSession(
          source: ServerSource(s),
          onConnect: (_) async => dedicated,
        ),
      );
      addTearDown(runner.dispose);

      await runner.startHosts([spi]);

      expect(aliveAdopted.execCalls, 1);
      expect(
        aliveAdopted.closed,
        isFalse,
        reason: 'healthy shared client stays open after channel-limit refusal',
      );
      expect(dedicated.execCalls, 1);
      expect(runner.runs[spi.id]!.status, BatchHostStatus.done);
      expect(runner.runs[spi.id]!.lastLine, 'dedicated-ok');
    });

    test('does not retry non-pre-launch exec error on adopted backend', () async {
      final spi = seedSshServer(id: 'srv-1', name: 'host-1', host: '10.0.0.1');
      const snippet = Snippet(id: 'sn-1', name: 'id', script: 'id');

      final adopted = _FakeBackend(
        transport: ServerTransport.ssh,
        onExecute: (_) async => throw SSHStateError('dropped after send'),
      );
      var connectCalls = 0;

      final runner = SnippetBatchRunner(
        snippets: const [snippet],
        servers: [spi],
        onChanged: () {},
        resolveHostHints: (_, {required isActive}) => SnippetBatchHostHints(
          adopt: (session) {
            (session as _ScriptedTerminalSession).installAdopted(
              adopted,
              owns: false,
            );
          },
        ),
        createSession: (s) => _ScriptedTerminalSession(
          source: ServerSource(s),
          onConnect: (_) async {
            connectCalls++;
            return _FakeBackend(transport: ServerTransport.ssh);
          },
        ),
      );
      addTearDown(runner.dispose);

      await runner.startHosts([spi]);

      expect(adopted.execCalls, 1);
      expect(connectCalls, 0);
      expect(runner.runs[spi.id]!.status, BatchHostStatus.failed);
      expect(runner.runs[spi.id]!.stepStates, [BatchStepStatus.failed]);
    });

    test('fails over across SSH and Monitor when primary PTY shell open fails', () async {
      final spi = seedDualServer(
        id: 'dual-1',
        name: 'dual',
        host: '10.0.0.10',
        monitorUrl: 'https://10.0.0.10:3770',
      );
      // Macro snippet forces PTY shell open so failover is exercised on openShell.
      const snippet = Snippet(
        id: 'sn-macro',
        name: 'pty-step',
        script: r'echo hi${enter}',
      );

      final excludedSeen = <Set<ServerTransport>>[];
      final recordedTransports = <ServerTransport>[];
      final fallbackPty = _FakePtySession();

      final runner = SnippetBatchRunner(
        snippets: const [snippet],
        servers: [spi],
        initialPromptWait: const Duration(milliseconds: 10),
        initialPromptSettle: Duration.zero,
        osc133Policy: const Osc133StepWaitPolicy(
          probeStartGrace: Duration(milliseconds: 20),
          knownStartGrace: Duration(milliseconds: 20),
        ),
        onChanged: () {},
        resolveHostHints: (_, {required isActive}) => SnippetBatchHostHints(
          onTransportConnected: (t, {excluded = const {}}) {
            recordedTransports.add(t);
          },
        ),
        createSession: (s) => _ScriptedTerminalSession(
          source: ServerSource(s),
          onConnect: (excluded) async {
            excludedSeen.add(Set<ServerTransport>.of(excluded));
            if (!excluded.contains(ServerTransport.ssh)) {
              return _FakeBackend(
                transport: ServerTransport.ssh,
                supportsExec: false,
                onOpenShell: () async => throw StateError('pty refused on ssh'),
              );
            }
            return _FakeBackend(
              transport: ServerTransport.monitorHttp,
              supportsExec: false,
              onOpenShell: () async => fallbackPty,
            );
          },
        ),
      );
      addTearDown(runner.dispose);

      await runner.startHosts([spi]);

      expect(excludedSeen, [
        <ServerTransport>{},
        {ServerTransport.ssh},
      ]);
      expect(recordedTransports, [
        ServerTransport.ssh,
        ServerTransport.monitorHttp,
      ]);
      expect(runner.runs[spi.id]!.status, BatchHostStatus.done);
      expect(runner.runs[spi.id]!.stepStates, [BatchStepStatus.sent]);
    });

    test('does not fail over when blocked error (hostkey rejected) occurs', () async {
      final spi = seedDualServer(
        id: 'dual-2',
        name: 'dual-blocked',
        host: '10.0.0.11',
        monitorUrl: 'https://10.0.0.11:3770',
      );
      const snippet = Snippet(
        id: 'sn-macro',
        name: 'pty-step',
        script: r'echo hi${enter}',
      );

      var connectCalls = 0;
      final runner = SnippetBatchRunner(
        snippets: const [snippet],
        servers: [spi],
        onChanged: () {},
        createSession: (s) => _ScriptedTerminalSession(
          source: ServerSource(s),
          onConnect: (_) async {
            connectCalls++;
            throw SSHHostkeyRejected('user declined');
          },
        ),
      );
      addTearDown(runner.dispose);

      await runner.startHosts([spi]);

      expect(connectCalls, 1);
      expect(runner.runs[spi.id]!.status, BatchHostStatus.failed);
    });

    test('stopOnError skips remaining steps on non-zero exit and on sentUnconfirmed', () async {
      final spi = seedSshServer(id: 'srv-1', name: 'host-1', host: '10.0.0.1');
      const snippets = [
        Snippet(id: 's1', name: 'step-1', script: 'cmd1'),
        Snippet(id: 's2', name: 'step-2', script: 'cmd2'),
        Snippet(id: 's3', name: 'step-3', script: 'cmd3'),
      ];

      final ran = <String>[];
      final runner = SnippetBatchRunner(
        snippets: snippets,
        servers: [spi],
        stopOnError: true,
        onChanged: () {},
        createSession: (s) => _ScriptedTerminalSession(
          source: ServerSource(s),
          onConnect: (_) async => _FakeBackend(
            transport: ServerTransport.ssh,
            onExecute: (cmd) async {
              ran.add(cmd);
              return _FakeExecSession(
                exitCodeValue: cmd == 'cmd2' ? 7 : 0,
              );
            },
          ),
        ),
      );
      addTearDown(runner.dispose);

      await runner.startHosts([spi]);

      expect(ran, ['cmd1', 'cmd2']);
      expect(runner.runs[spi.id]!.status, BatchHostStatus.failed);
      expect(runner.runs[spi.id]!.lastLine, 'exit 7');
      expect(runner.runs[spi.id]!.stepStates, [
        BatchStepStatus.ok,
        BatchStepStatus.failed,
        BatchStepStatus.skipped,
      ]);

      // With stopOnError: false, step 3 still executes after step 2 fails.
      final ranContinue = <String>[];
      final continueRunner = SnippetBatchRunner(
        snippets: snippets,
        servers: [spi],
        stopOnError: false,
        onChanged: () {},
        createSession: (s) => _ScriptedTerminalSession(
          source: ServerSource(s),
          onConnect: (_) async => _FakeBackend(
            transport: ServerTransport.ssh,
            onExecute: (cmd) async {
              ranContinue.add(cmd);
              return _FakeExecSession(exitCodeValue: cmd == 'cmd2' ? 7 : 0);
            },
          ),
        ),
      );
      addTearDown(continueRunner.dispose);

      await continueRunner.startHosts([spi]);

      expect(ranContinue, ['cmd1', 'cmd2', 'cmd3']);
      expect(continueRunner.runs[spi.id]!.status, BatchHostStatus.failed);
      expect(continueRunner.runs[spi.id]!.stepStates, [
        BatchStepStatus.ok,
        BatchStepStatus.failed,
        BatchStepStatus.ok,
      ]);

      // Interactive PTY step without OSC 133 returns sentUnconfirmed and skips
      // following steps when stopOnError is true.
      const ptySnippets = [
        Snippet(id: 'p1', name: 'macro', script: r'echo 1${enter}'),
        Snippet(id: 'p2', name: 'after', script: 'echo 2'),
      ];
      final pty = _FakePtySession();
      final ptyRunner = SnippetBatchRunner(
        snippets: ptySnippets,
        servers: [spi],
        stopOnError: true,
        initialPromptWait: const Duration(milliseconds: 10),
        initialPromptSettle: Duration.zero,
        osc133Policy: const Osc133StepWaitPolicy(
          probeStartGrace: Duration(milliseconds: 20),
          knownStartGrace: Duration(milliseconds: 20),
        ),
        onChanged: () {},
        createSession: (s) => _ScriptedTerminalSession(
          source: ServerSource(s),
          onConnect: (_) async => _FakeBackend(
            transport: ServerTransport.ssh,
            supportsExec: false,
            onOpenShell: () async => pty,
          ),
        ),
      );
      addTearDown(ptyRunner.dispose);

      await ptyRunner.startHosts([spi]);

      expect(ptyRunner.runs[spi.id]!.status, BatchHostStatus.failed);
      expect(ptyRunner.runs[spi.id]!.stepStates, [
        BatchStepStatus.sent,
        BatchStepStatus.skipped,
      ]);
    });

    test('stopAll cancels running and queued hosts and sends Ctrl-C to active PTY', () async {
      final servers = [
        seedSshServer(id: 'srv-1', name: 'host-1', host: '10.0.0.1'),
        seedSshServer(id: 'srv-2', name: 'host-2', host: '10.0.0.2'),
      ];
      const snippets = [
        Snippet(id: 's1', name: 'step-1', script: 'sleep 60'),
        Snippet(id: 's2', name: 'step-2', script: 'echo done'),
      ];

      final pty = _FakePtySession();
      final ptyStarted = Completer<void>();

      final runner = SnippetBatchRunner(
        snippets: snippets,
        servers: servers,
        maxConcurrent: 1,
        initialPromptWait: const Duration(milliseconds: 10),
        initialPromptSettle: Duration.zero,
        osc133Policy: const Osc133StepWaitPolicy(
          probeStartGrace: Duration(seconds: 5),
          knownStartGrace: Duration(seconds: 5),
        ),
        onChanged: () {},
        createSession: (spi) {
          late _ScriptedTerminalSession sess;
          sess = _ScriptedTerminalSession(
            source: ServerSource(spi),
            onConnect: (_) async => _FakeBackend(
              transport: ServerTransport.ssh,
              supportsExec: false,
              onOpenShell: () async {
                pty.onWrite = (_) {
                  // Simulate OSC 133;C command start so step waits for finish.
                  sess.status.shell.apply(
                    const ShellMark(ShellMarkKind.commandExecuted),
                  );
                  if (!ptyStarted.isCompleted) ptyStarted.complete();
                };
                return pty;
              },
            ),
          );
          return sess;
        },
      );
      addTearDown(runner.dispose);

      final runFuture = runner.startHosts(servers);
      await ptyStarted.future.timeout(const Duration(seconds: 2));

      expect(runner.runs['srv-1']!.status, BatchHostStatus.running);
      expect(runner.runs['srv-2']!.status, BatchHostStatus.queued);

      runner.stopAll();
      await runFuture.timeout(const Duration(seconds: 2));

      expect(runner.isRunning, isFalse);
      expect(pty.written, contains(0x03));
      expect(runner.runs['srv-1']!.status, BatchHostStatus.failed);
      expect(runner.runs['srv-1']!.stepStates, [
        BatchStepStatus.failed,
        BatchStepStatus.skipped,
      ]);
      expect(runner.runs['srv-2']!.status, BatchHostStatus.failed);
      expect(runner.runs['srv-2']!.stepStates, [
        BatchStepStatus.skipped,
        BatchStepStatus.skipped,
      ]);
    });

    test('cancelled queued host does not starve subsequent queued hosts and subset startHosts preserves running hosts', () async {
      final servers = [
        seedSshServer(id: 'srv-1', name: 'host-1', host: '10.0.0.1'),
        seedSshServer(id: 'srv-2', name: 'host-2', host: '10.0.0.2'),
        seedSshServer(id: 'srv-3', name: 'host-3', host: '10.0.0.3'),
      ];
      const snippets = [Snippet(id: 's1', name: 'step-1', script: 'echo ok')];

      final host1Started = Completer<void>();
      final host1Release = Completer<void>();
      final executed = <String>[];

      final runner = SnippetBatchRunner(
        snippets: snippets,
        servers: servers,
        maxConcurrent: 1,
        onChanged: () {},
        createSession: (spi) => _ScriptedTerminalSession(
          source: ServerSource(spi),
          onConnect: (_) async => _FakeBackend(
            transport: ServerTransport.ssh,
            onExecute: (_) async {
              executed.add(spi.id);
              if (spi.id == 'srv-1') {
                if (!host1Started.isCompleted) host1Started.complete();
                return _FakeExecSession(
                  exitCodeValue: 0,
                  stdoutText: 'ok\n',
                  gate: host1Release,
                );
              }
              return _FakeExecSession(exitCodeValue: 0, stdoutText: 'ok\n');
            },
          ),
        ),
      );
      addTearDown(runner.dispose);

      final batchFuture = runner.startHosts(servers);
      await host1Started.future.timeout(const Duration(seconds: 2));

      // Calling prepareHandoff on a queued host must be a no-op without
      // setting `cancelled = true`.
      final queuedHandoff = await runner.prepareHandoff(runner.runs['srv-2']!);
      expect(queuedHandoff.session, isNull);
      expect(runner.runs['srv-2']!.cancelled, isFalse);

      // Explicitly cancelling a queued host must not starve srv-3.
      runner.runs['srv-2']!.cancelled = true;
      host1Release.complete();
      await batchFuture.timeout(const Duration(seconds: 2));

      expect(executed, ['srv-1', 'srv-3']);
      expect(runner.runs['srv-1']!.status, BatchHostStatus.done);
      expect(runner.runs['srv-3']!.status, BatchHostStatus.done);
    });
  });
}
