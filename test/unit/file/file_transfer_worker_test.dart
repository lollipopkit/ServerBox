import 'dart:async';
import 'dart:isolate';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/tailscale/engine.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/file/transfer_refs.dart';
import 'package:server_box/data/file/transfer_worker.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/frb_generated.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

void _silentReadyEntryPoint(SendPort mainSendPort) {
  final port = ReceivePort();
  mainSendPort.send(port.sendPort);
  port.listen((Object? _) {});
}

void _neverReadyEntryPoint(SendPort mainSendPort) {
  // Keeps the isolate alive without sending its command port.
  final port = ReceivePort();
  port.listen((Object? _) {});
}

void _throwingEntryPoint(SendPort mainSendPort) {
  final port = ReceivePort();
  mainSendPort.send(port.sendPort);
  port.listen((Object? _) {
    throw StateError('boom in transfer worker');
  });
}

void _prematureExitEntryPoint(SendPort mainSendPort) {
  final port = ReceivePort();
  mainSendPort.send(port.sendPort);
  port.listen((Object? _) {
    port.close();
  });
}

void _finishingEntryPoint(SendPort mainSendPort) {
  final port = ReceivePort();
  mainSendPort.send(port.sendPort);
  port.listen((Object? _) {
    mainSendPort.send(const TransferStageEvent(FileTransferStage.preparing));
    mainSendPort.send(const TransferSpentTimeEvent(Duration(milliseconds: 5)));
    mainSendPort.send(const TransferStageEvent(FileTransferStage.finished));
    port.close();
  });
}

void _unknownEventEntryPoint(SendPort mainSendPort) {
  final port = ReceivePort();
  mainSendPort.send(port.sendPort);
  port.listen((Object? _) {
    unawaited(isolateMessageHandler('not-a-transfer-event', mainSendPort));
  });
}

void _tailscaleLifecycleEntryPoint(SendPort mainSendPort) {
  final port = ReceivePort();
  mainSendPort.send(port.sendPort);
  port.listen((Object? msg) {
    if (msg is TransferStartJob) {
      mainSendPort.send(const TailscaleConnOpened(101));
      mainSendPort.send(const TailscaleConnClosed(101));
      mainSendPort.send(const TransferStageEvent(FileTransferStage.finished));
      port.close();
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await openTestDb();
  });

  tearDown(() async {
    await getIt.reset();
    await closeTestDb();
  });

  FileTransfer sampleJob() => FileTransfer(
    from: const LocalFileRef('/source'),
    to: const LocalFileRef('/destination'),
  );

  test(
    'dispose during spawn kills the isolate and prevents the job from starting',
    () async {
      final spawnStarted = Completer<void>();
      final spawnRelease = Completer<void>();
      final events = <Object>[];

      final worker = FileTransferWorker(
        onNotify: events.add,
        onAside: (_) => true,
        job: sampleJob(),
        entryPoint: _silentReadyEntryPoint,
        spawn: (entryPoint, message, {onError, onExit}) async {
          spawnStarted.complete();
          await spawnRelease.future;
          return Isolate.spawn(
            entryPoint,
            message,
            onError: onError,
            onExit: onExit,
          );
        },
      );

      final initializing = worker.init();
      await spawnStarted.future;
      worker.dispose();
      spawnRelease.complete();
      await initializing;

      expect(events, isEmpty);
    },
  );

  test(
    'dispose while waiting for isolate readiness returns without hanging',
    () async {
      final spawned = Completer<void>();
      final events = <Object>[];

      final worker = FileTransferWorker(
        onNotify: events.add,
        onAside: (_) => true,
        job: sampleJob(),
        entryPoint: _neverReadyEntryPoint,
        spawn: (entryPoint, message, {onError, onExit}) async {
          final isolate = await Isolate.spawn(
            entryPoint,
            message,
            onError: onError,
            onExit: onExit,
          );
          spawned.complete();
          return isolate;
        },
      );

      final initializing = worker.init();
      await spawned.future;
      worker.dispose();
      await initializing;

      expect(events, isEmpty);
    },
  );

  test('a question of the worker is answered with the password its dial bound', () async {
    final worker = FileTransferWorker(
      onNotify: (_) {},
      onAside: (_) => true,
      job: sampleJob(),
      entryPoint: _neverReadyEntryPoint,
    );
    addTearDown(worker.dispose);
    final spi = seedSshServer(name: 's', id: 's', host: '10.0.0.9', pwd: 'stored');

    for (final (override, answer) in [
      ((password: 'bound'), ['bound']),
      // Refused by the server: not sent again, and nobody here to ask.
      ((password: null), null),
      (null, ['stored']),
    ]) {
      final port = ReceivePort();
      await worker.mainMessageHandler(
        TransferKeyboardInteractivePrompt(
          id: 1,
          spi: spi,
          expiresAt: DateTime.now().add(const Duration(seconds: 5)),
          request: SSHUserInfoRequest('', '', [SSHUserInfoPrompt('Password: ', false)]),
          override: override,
        ),
        port.sendPort,
      );
      final response = await port.first as TransferKeyboardInteractiveResponse;
      expect(response.responses, answer, reason: '$override');
    }
  });

  test('uncaught isolate error is forwarded to onNotify', () async {
    final notified = Completer<TransferEvent>();
    final worker = FileTransferWorker(
      onAside: (_) => true,
      onNotify: (event) {
        if (!notified.isCompleted) notified.complete(event);
      },
      job: sampleJob(),
      entryPoint: _throwingEntryPoint,
    );
    addTearDown(worker.dispose);

    await worker.init();
    final event = await notified.future.timeout(const Duration(seconds: 5));

    expect(
      event,
      isA<TransferFailedEvent>().having(
        (e) => e.error,
        'error',
        isA<TransferWorkerException>().having(
          (e) => e.toString(),
          'message',
          contains('boom in transfer worker'),
        ),
      ),
    );
  });

  test('premature isolate exit is forwarded as an error to onNotify', () async {
    final notified = Completer<TransferEvent>();
    final worker = FileTransferWorker(
      onAside: (_) => true,
      onNotify: (event) {
        if (!notified.isCompleted) notified.complete(event);
      },
      job: sampleJob(),
      entryPoint: _prematureExitEntryPoint,
    );
    addTearDown(worker.dispose);

    await worker.init();
    final event = await notified.future.timeout(const Duration(seconds: 5));

    expect(
      event,
      isA<TransferFailedEvent>().having(
        (e) => e.error,
        'error',
        isA<TransferWorkerExitedException>(),
      ),
    );
  });

  test(
    'normal completion followed by isolate exit does not emit an exit error',
    () async {
      final finished = Completer<void>();
      final events = <TransferEvent>[];
      final worker = FileTransferWorker(
        onAside: (_) => true,
        onNotify: (event) {
          events.add(event);
          if (event == const TransferStageEvent(FileTransferStage.finished) &&
              !finished.isCompleted) {
            finished.complete();
          }
        },
        job: sampleJob(),
        entryPoint: _finishingEntryPoint,
      );
      addTearDown(worker.dispose);

      await worker.init();
      await finished.future.timeout(const Duration(seconds: 5));
      // Allow onExit to arrive after the isolate closes its ReceivePort.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(events, contains(const TransferStageEvent(FileTransferStage.finished)));
      expect(events.whereType<TransferFailedEvent>(), isEmpty);
    },
  );

  test(
    'unknown isolate event surfaces as TransferWorkerException via onError',
    () async {
      final notified = Completer<TransferEvent>();
      final worker = FileTransferWorker(
        onAside: (_) => true,
        onNotify: (event) {
          if (!notified.isCompleted) notified.complete(event);
        },
        job: sampleJob(),
        entryPoint: _unknownEventEntryPoint,
      );
      addTearDown(worker.dispose);

      await worker.init();
      final event = await notified.future.timeout(const Duration(seconds: 5));

      expect(
        event,
        isA<TransferFailedEvent>().having(
          (e) => e.error,
          'error',
          isA<TransferWorkerException>().having(
            (e) => e.toString(),
            'message',
            contains('unknown event'),
          ),
        ),
      );
    },
  );

  test('TransferEvent variants are handled exhaustively through mainMessageHandler', () async {
    final received = <TransferEvent>[];
    final worker = FileTransferWorker(
      onNotify: received.add,
      onAside: (_) => true,
      job: sampleJob(),
      entryPoint: _neverReadyEntryPoint,
    );
    addTearDown(worker.dispose);

    final dummyPort = ReceivePort();
    addTearDown(dummyPort.close);

    final allEvents = <TransferEvent>[
      const TransferStageEvent(FileTransferStage.preparing),
      const TransferStageEvent(FileTransferStage.connected),
      const TransferStageEvent(FileTransferStage.loading),
      const TransferSizeEvent(1024),
      const TransferProgressEvent(
        FileTransferProgress(percent: 50, transferredBytes: 512),
      ),
      const TransferStaging('/tmp/part'),
      const TransferLeftOut(['/tmp/sock']),
      const TransferSpentTimeEvent(Duration(seconds: 1)),
      const TransferStageEvent(FileTransferStage.finished),
      const TransferDestinationFailure('dest-err'),
      const TransferFailedEvent('fail-err'),
    ];

    for (final ev in allEvents) {
      await worker.mainMessageHandler(ev, dummyPort.sendPort);
    }
    expect(received, hasLength(allEvents.length));

    // Exhaustive switch check across every sealed subtype.
    final kinds = [
      for (final ev in received)
        switch (ev) {
          TransferStageEvent(:final stage) => 'stage:${stage.name}',
          TransferProgressEvent() => 'progress',
          TransferSizeEvent() => 'size',
          TransferSpentTimeEvent() => 'spent',
          TransferStaging() => 'staging',
          TransferLeftOut() => 'leftOut',
          TransferDestinationFailure() => 'destFailure',
          TransferFailedEvent() => 'failed',
        },
    ];
    expect(kinds, [
      'stage:preparing',
      'stage:connected',
      'stage:loading',
      'size',
      'progress',
      'staging',
      'leftOut',
      'spent',
      'stage:finished',
      'destFailure',
      'failed',
    ]);
  });

  test(
    'transferNeedsNativeLibrary covers SCP, local no-replace/dir, MonitorFileRef, and Monitor/Cloudflare SSH hops',
    () async {
      final sftpSpi = seedSshServer(name: 'srv', id: 'srv', host: '10.0.0.1');
      final scpSpi = seedSshServer(
        name: 'srv',
        id: 'srv-scp',
        host: '10.0.0.1',
        sshUsage: const SshUsage(fileTransport: SshFileTransport.scp),
      );
      final dualSpi = seedDualServer(
        name: 'dual',
        id: 'srv-dual',
        host: '10.0.0.2',
        monitorUrl: 'https://10.0.0.2:3770',
      );
      final sftpRef = TransferRefs.sshForServer(sftpSpi, '/remote/file.txt');
      final scpRef = TransferRefs.sshForServer(scpSpi, '/remote/file.txt');
      final dualSftpRef = TransferRefs.sshForServer(dualSpi, '/remote/file.txt');
      final monitorRef = TransferRefs.monitorForServer(dualSpi, '/remote/file.txt');
      const localRef = LocalFileRef('/tmp/file.txt');

      // Direct SFTP (including on a dual-transport server where Monitor is a
      // separate destination rather than a hop) does not need RustLib.
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: localRef, to: sftpRef, replace: false),
        ),
        isFalse,
      );
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: localRef, to: sftpRef, replace: true),
        ),
        isFalse,
      );
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: sftpRef, to: localRef, replace: true),
        ),
        isFalse,
      );
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: dualSftpRef, to: localRef, replace: true),
        ),
        isFalse,
      );

      // Local non-replace / dir commits and SCP require RustLib.
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: sftpRef, to: localRef, replace: false),
        ),
        isTrue,
      );
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: sftpRef, to: localRef, isDir: true, replace: true),
        ),
        isTrue,
      );
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: localRef, to: scpRef, replace: true),
        ),
        isTrue,
      );

      // MonitorFileRef on either end requires RustLib.
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: monitorRef, to: localRef, replace: true),
        ),
        isTrue,
      );
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: localRef, to: monitorRef, replace: true),
        ),
        isTrue,
      );

      // SshFileRef traversing an enabled MonitorNode hop requires RustLib.
      final monHopNode = MonitorNode(
        id: 'hop-mon',
        name: 'hop-mon',
        url: Uri.parse('https://relay.example.com:3770'),
        credentialId: 'cred-hop-mon',
      );
      const monHopCred = route.MonitorCredential(
        id: 'cred-hop-mon',
        name: 'hop-mon',
        pwd: 'pw',
      );
      const sshViaMonNode = SshNode(
        id: 'ssh-via-mon',
        ownerServerId: 'srv-via-mon',
        host: '10.0.0.5',
        port: 22,
        via: 'hop-mon',
        credentialId: 'cred-ssh-mon',
      );
      const sshViaMonCred = route.SshCredential(
        id: 'cred-ssh-mon',
        ownerServerId: 'srv-via-mon',
        user: 'root',
        pwd: 'pw',
      );
      Stores.credential.put(monHopCred);
      Stores.node.put(monHopNode);
      final viaMonSpi = Spi(
        id: 'srv-via-mon',
        name: 'via-mon',
        routes: const [ServerRoute(nodeId: 'ssh-via-mon')],
      );
      Stores.server.saveWithOwned(
        viaMonSpi,
        commit: OwnedRouteCommit(
          credentials: const [sshViaMonCred],
          nodes: const [sshViaMonNode],
        ),
      );
      final viaMonRef = TransferRefs.sshForServer(viaMonSpi, '/remote/a');
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: viaMonRef, to: localRef, replace: true),
        ),
        isTrue,
      );

      // Disabled route traversing a MonitorNode hop does NOT require RustLib.
      final disabledHopSpi = Spi(
        id: 'srv-disabled-hop',
        name: 'disabled-hop',
        routes: [
          const ServerRoute(nodeId: 'ssh-via-mon', enabled: false),
          ServerRoute(nodeId: sftpSpi.routes.single.nodeId),
        ],
      );
      Stores.server.put(disabledHopSpi);
      final disabledHopRef = TransferRefs.sshForServer(
        disabledHopSpi,
        '/remote/a',
      );
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: disabledHopRef, to: localRef, replace: true),
        ),
        isFalse,
      );

      // SshFileRef traversing an enabled CloudflareNode hop requires RustLib.
      const cfHopNode = CloudflareNode(
        id: 'hop-cf',
        name: 'hop-cf',
        hostname: 'ssh.example.com',
      );
      const sshViaCfNode = SshNode(
        id: 'ssh-via-cf',
        ownerServerId: 'srv-via-cf',
        host: '127.0.0.1',
        port: 22,
        via: 'hop-cf',
        credentialId: 'cred-ssh-cf',
      );
      const sshViaCfCred = route.SshCredential(
        id: 'cred-ssh-cf',
        ownerServerId: 'srv-via-cf',
        user: 'root',
        pwd: 'pw',
      );
      Stores.node.put(cfHopNode);
      final viaCfSpi = Spi(
        id: 'srv-via-cf',
        name: 'via-cf',
        routes: const [ServerRoute(nodeId: 'ssh-via-cf')],
      );
      Stores.server.saveWithOwned(
        viaCfSpi,
        commit: OwnedRouteCommit(
          credentials: const [sshViaCfCred],
          nodes: const [sshViaCfNode],
        ),
      );
      final viaCfRef = TransferRefs.sshForServer(viaCfSpi, '/remote/b');
      expect(
        transferNeedsNativeLibrary(
          FileTransfer(from: localRef, to: viaCfRef, replace: true),
        ),
        isTrue,
      );

      // Simulate an uninitialized RustLib in this isolate (the global test
      // config initializes RustLib for BLAKE3 route IDs).
      final wasInitialized = RustLib.instance.initialized;
      if (wasInitialized) {
        RustLib.dispose();
        addTearDown(initRustLibForTest);
      }

      final replies = ReceivePort();
      addTearDown(replies.close);
      await isolateMessageHandler(
        TransferStartJob(
          FileTransfer(from: sftpRef, to: localRef, replace: false),
        ),
        replies.sendPort,
      );
      final first = await replies.first.timeout(const Duration(seconds: 5));
      expect(
        first,
        isA<TransferFailedEvent>().having(
          (e) => e.error,
          'error',
          isA<TransferNativeLibraryMissing>(),
        ),
      );
    },
  );

  test('worker handles typed TailscaleConnOpened and TailscaleConnClosed lifecycle events', () async {
    final done = Completer<void>();
    final events = <TransferEvent>[];
    final worker = FileTransferWorker(
      job: FileTransfer(
        from: const LocalFileRef('/tmp/a'),
        to: const LocalFileRef('/tmp/b'),
      ),
      onAside: (_) => true,
      onNotify: (event) {
        events.add(event);
        if (event is TransferStageEvent &&
            event.stage == FileTransferStage.finished &&
            !done.isCompleted) {
          done.complete();
        }
      },
      entryPoint: _tailscaleLifecycleEntryPoint,
    );
    addTearDown(worker.dispose);

    await worker.init();
    await done.future.timeout(const Duration(seconds: 5));
    expect(
      events,
      const [TransferStageEvent(FileTransferStage.finished)],
    );
  });

  group('closeTransferClient', () {
    test('uses disconnect() on a graceful close of an open client', () async {
      final client = _FakeTransferSshClient();
      await closeTransferClient(
        client,
        graceful: true,
        timeout: const Duration(seconds: 5),
      );
      expect(client.disconnectCalls, 1);
      expect(client.closeCalls, 1);
      expect(client.isClosed, isTrue);
    });

    test('falls back to close() when disconnect() stalls past timeout', () async {
      final client = _FakeTransferSshClient(hangDisconnect: true);
      await closeTransferClient(
        client,
        graceful: true,
        timeout: const Duration(milliseconds: 20),
      );
      expect(client.disconnectCalls, 1);
      expect(client.closeCalls, 1);
      expect(client.isClosed, isTrue);
    });

    test('falls back to close() when disconnect() throws', () async {
      final client = _FakeTransferSshClient(
        disconnectError: StateError('flush failed'),
      );
      await closeTransferClient(
        client,
        graceful: true,
        timeout: const Duration(seconds: 5),
      );
      expect(client.disconnectCalls, 1);
      expect(client.closeCalls, 1);
      expect(client.isClosed, isTrue);
    });

    test('skips disconnect() on non-graceful, zero-timeout, or already-closed clients', () async {
      final failed = _FakeTransferSshClient();
      await closeTransferClient(
        failed,
        graceful: false,
        timeout: const Duration(seconds: 5),
      );
      expect(failed.disconnectCalls, 0);
      expect(failed.closeCalls, 1);

      final zeroTimeout = _FakeTransferSshClient();
      await closeTransferClient(
        zeroTimeout,
        graceful: true,
        timeout: Duration.zero,
      );
      expect(zeroTimeout.disconnectCalls, 0);
      expect(zeroTimeout.closeCalls, 1);

      final alreadyClosed = _FakeTransferSshClient(initiallyClosed: true);
      await closeTransferClient(
        alreadyClosed,
        graceful: true,
        timeout: const Duration(seconds: 5),
      );
      expect(alreadyClosed.disconnectCalls, 0);
      expect(alreadyClosed.closeCalls, 1);
    });

    test('clamps disconnect timeout to 2s and ignores late rejection after timeout', () {
      final unhandled = <Object>[];
      runZonedGuarded(
        () {
          fakeAsync((async) {
            final pending = Completer<void>();
            final client = _FakeTransferSshClient(disconnectCompleter: pending);
            var done = false;
            unawaited(
              closeTransferClient(
                client,
                graceful: true,
                timeout: const Duration(seconds: 30),
              ).then((_) => done = true),
            );

            async.elapse(const Duration(milliseconds: 1900));
            expect(done, isFalse);
            expect(client.closeCalls, 0);

            async.elapse(const Duration(milliseconds: 200));
            expect(done, isTrue);
            expect(client.disconnectCalls, 1);
            expect(client.closeCalls, 1);

            pending.completeError(StateError('late flush failure'));
            async.flushMicrotasks();
          });
        },
        (error, _) => unhandled.add(error),
      );
      expect(unhandled, isEmpty);
    });
  });

  group('closeSftpResources', () {
    test('closes SFTP channel before sending SSH disconnect on graceful close', () async {
      final order = <String>[];
      final sftp = _FakeTransferSftpClient(
        onClose: () async {
          order.add('sftp.close:start');
          await Future<void>.delayed(const Duration(milliseconds: 10));
          order.add('sftp.close:end');
        },
      );
      final client = _FakeTransferSshClient(
        onDisconnect: () => order.add('client.disconnect'),
        onClose: () => order.add('client.close'),
      );

      await closeSftpResources(
        sftp: sftp,
        client: client,
        graceful: true,
        timeout: const Duration(seconds: 5),
      );

      expect(order, [
        'sftp.close:start',
        'sftp.close:end',
        'client.disconnect',
        'client.close',
      ]);
    });

    test('falls back to client.close() without disconnect() if sftp.close() stalls', () async {
      final sftp = _FakeTransferSftpClient(hangClose: true);
      final client = _FakeTransferSshClient();

      await closeSftpResources(
        sftp: sftp,
        client: client,
        graceful: true,
        timeout: const Duration(milliseconds: 20),
      );

      expect(sftp.closeCalls, 1);
      expect(client.disconnectCalls, 0);
      expect(client.closeCalls, 1);
    });

    test('does not await sftp.close() on non-graceful teardown', () async {
      final sftp = _FakeTransferSftpClient(hangClose: true);
      final client = _FakeTransferSshClient();

      await closeSftpResources(
        sftp: sftp,
        client: client,
        graceful: false,
        timeout: const Duration(seconds: 5),
      );

      expect(sftp.closeCalls, 1);
      expect(client.disconnectCalls, 0);
      expect(client.closeCalls, 1);
    });
  });
}

class _FakeTransferSftpClient implements SftpClient {
  _FakeTransferSftpClient({this.hangClose = false, this.onClose});

  final bool hangClose;
  final Future<void> Function()? onClose;
  int closeCalls = 0;

  @override
  Future<void> close() {
    closeCalls++;
    if (hangClose) return Completer<void>().future;
    return onClose?.call() ?? Future.value();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeTransferSshClient implements SSHClient {
  _FakeTransferSshClient({
    bool initiallyClosed = false,
    this.hangDisconnect = false,
    this.disconnectError,
    this.disconnectCompleter,
    this.onDisconnect,
    this.onClose,
  }) : _closed = initiallyClosed;

  final bool hangDisconnect;
  final Object? disconnectError;
  final Completer<void>? disconnectCompleter;
  final void Function()? onDisconnect;
  final void Function()? onClose;
  bool _closed;
  int disconnectCalls = 0;
  int closeCalls = 0;

  @override
  bool get isClosed => _closed;

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    onDisconnect?.call();
    if (disconnectCompleter case final pending?) {
      await pending.future;
    }
    if (hangDisconnect) {
      await Completer<void>().future;
    }
    if (disconnectError case final err?) {
      throw err;
    }
    close();
  }

  @override
  void close() {
    closeCalls++;
    _closed = true;
    onClose?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
