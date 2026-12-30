import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/file/transfer_status.dart';
import 'package:server_box/data/file/transfer_worker.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

void main() {
  // A copy commits without replacing, through the native no-replace rename.
  setUpAll(initRustLibForTest);

  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late ProviderContainer container;

  setUp(() async {
    await openTestDb();
    tempDir = await Directory.systemTemp.createTemp('sb-transfer-notifier-');
    container = ProviderContainer();
  });

  tearDown(() async {
    container.read(fileTransferProvider.notifier).dispose();
    container.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
    await getIt.reset();
    await closeTestDb();
  });

  test('add runs local copy, updates state, and completes completer true', () async {
    final src = File('${tempDir.path}/src.txt');
    final dst = File('${tempDir.path}/dst.txt');
    await src.writeAsString('transfer notifier payload');

    final notifier = container.read(fileTransferProvider.notifier);
    final done = Completer<bool>();
    final id = notifier.add(
      FileTransfer(from: LocalFileRef(src.path), to: LocalFileRef(dst.path)),
      completer: done,
    );

    expect(notifier.get(id), isNotNull);
    expect(container.read(fileTransferProvider).transfers, hasLength(1));

    final finished = await done.future.timeout(const Duration(seconds: 5));
    expect(finished, isTrue);
    expect(await dst.readAsString(), 'transfer notifier payload');

    final status = notifier.get(id)!;
    expect(status.status, FileTransferStage.finished);
    expect(status.error, isNull);
    expect(container.read(fileTransferProvider).revision, greaterThan(1));
  });

  test('cancel removes row and completes completer with false', () async {
    final src = File('${tempDir.path}/big.bin');
    final dst = File('${tempDir.path}/big-copy.bin');
    // Missing source isn't needed; cancel immediately after add before _runHere finishes.
    await src.writeAsBytes(List<int>.filled(2 * 1024 * 1024, 7));

    final notifier = container.read(fileTransferProvider.notifier);
    final done = Completer<bool>();
    final id = notifier.add(
      FileTransfer(from: LocalFileRef(src.path), to: LocalFileRef(dst.path)),
      completer: done,
    );

    notifier.cancel(id);

    expect(notifier.get(id), isNull);
    expect(container.read(fileTransferProvider).transfers, isEmpty);
    expect(await done.future, isFalse);
  });

  test('cancel during commit keeps row visible and retains error if commit fails', () async {
    final src = File('${tempDir.path}/commit-src.bin');
    final dst = File('${tempDir.path}/commit-dst.bin');
    await src.writeAsBytes(List<int>.filled(2 * 1024 * 1024, 9));

    final notifier = container.read(fileTransferProvider.notifier);
    final done = Completer<bool>();
    final id = notifier.add(
      FileTransfer(from: LocalFileRef(src.path), to: LocalFileRef(dst.path)),
      completer: done,
    );
    final status = notifier.get(id)!;

    expect(
      status.onAside(
        TransferAside('${tempDir.path}/dst.sb-part-1', '${tempDir.path}/dst'),
      ),
      isTrue,
    );

    notifier.cancel(id);

    expect(notifier.get(id), same(status));
    expect(status.cancelling, isTrue);
    expect(done.isCompleted, isFalse);

    final failure = Exception('commit failed');
    status.onNotify(TransferFailedEvent(failure));

    expect(notifier.get(id), same(status));
    expect(status.error, same(failure));
    expect(status.cancelling, isFalse);
    expect(await done.future, isFalse);
  });

  test('cancel with unknown id is a no-op', () {
    final notifier = container.read(fileTransferProvider.notifier);
    final revBefore = container.read(fileTransferProvider).revision;

    notifier.cancel(999999);

    expect(container.read(fileTransferProvider).revision, revBefore);
    expect(notifier.get(999999), isNull);
  });

  test('dispose clears all transfers', () async {
    final src = File('${tempDir.path}/a.txt');
    final dst = File('${tempDir.path}/b.txt');
    await src.writeAsString('abc');

    final notifier = container.read(fileTransferProvider.notifier);
    final done = Completer<bool>();
    notifier.add(
      FileTransfer(from: LocalFileRef(src.path), to: LocalFileRef(dst.path)),
      completer: done,
    );
    await done.future.timeout(const Duration(seconds: 5));
    expect(container.read(fileTransferProvider).transfers, hasLength(1));

    notifier.dispose();
    expect(container.read(fileTransferProvider).transfers, isEmpty);
  });

  test('refreshTransferSpeeds updates loading transfer speed and bumps revision', () async {
    final src = File('${tempDir.path}/s.txt');
    final dst = File('${tempDir.path}/d.txt');
    await src.writeAsString('hello');

    final notifier = container.read(fileTransferProvider.notifier);
    final done = Completer<bool>();
    final id = notifier.add(
      FileTransfer(from: LocalFileRef(src.path), to: LocalFileRef(dst.path)),
      completer: done,
    );
    await done.future.timeout(const Duration(seconds: 5));

    final status = notifier.get(id)!;
    // Simulate an active loading state with a deterministic sample delta
    // independent of the real copy's final progress timestamp.
    status.status = FileTransferStage.loading;
    final baseline = DateTime.now().add(const Duration(seconds: 1));
    status.transferredBytes = 0;
    status.refreshSpeed(baseline);
    status.transferredBytes = 1024;
    final revBefore = container.read(fileTransferProvider).revision;

    notifier.refreshTransferSpeeds(baseline.add(const Duration(seconds: 1)));

    expect(status.speedBytesPerSecond, 1024);
    expect(container.read(fileTransferProvider).revision, greaterThan(revBefore));
  });

  test(
    'cancelled inline transfer keeps Tailscale account tracked until settled',
    () async {
      final tsAccount = TailscaleAccount(
        id: 'ts-acct-1',
        name: 'work',
        controlUrl: 'https://control.example',
        authKey: 'tskey-auth-1',
      );
      final tsNode = TailscaleNode(
        id: 'ts-node-1',
        name: 'work-ts',
        accountId: tsAccount.id,
      );
      final monNode = MonitorNode(
        id: 'mon-node-1',
        name: 'mon',
        url: Uri.parse('https://100.64.0.1:3770'),
        credentialId: 'cred-1',
        via: tsNode.id,
      );
      final spi = Spi(
        id: 'srv-ts',
        name: 'srv-ts',
        routes: [ServerRoute(nodeId: monNode.id)],
      );
      final graph = RouteGraph(
        serverId: spi.id,
        serverName: spi.name,
        routes: spi.routes,
        nodes: {tsNode.id: tsNode, monNode.id: monNode},
        credentials: const {},
        tailscaleAccounts: {tsAccount.id: tsAccount},
      );
      final monRef = MonitorFileRef(
        spi: spi,
        path: '/remote/file.bin',
        routeGraph: graph,
      );

      final writeEntered = Completer<void>();
      final releaseClose = Completer<void>();
      final srcClosed = Completer<void>();

      final notifier = container.read(fileTransferProvider.notifier);
      final done = Completer<bool>();
      final id = notifier.add(
        FileTransfer(
          from: monRef,
          to: LocalFileRef('${tempDir.path}/ts-dst.bin'),
        ),
        completer: done,
        backendFactory: (ref) => _HeldCloseBackend(
          isSource: ref is MonitorFileRef,
          onWriteStart: () {
            if (!writeEntered.isCompleted) writeEntered.complete();
          },
          onClose: () async {
            await releaseClose.future;
            if (ref is MonitorFileRef && !srcClosed.isCompleted) {
              srcClosed.complete();
            }
          },
        ),
      );

      await writeEntered.future.timeout(const Duration(seconds: 5));
      expect(notifier.activeTailscaleAccountIds(), contains(tsAccount.id));

      // User cancels the transfer while its backend is still closing.
      notifier.cancel(id);
      expect(notifier.get(id), isNull);
      expect(notifier.activeTailscaleAccountIds(), contains(tsAccount.id));

      var teardownDone = false;
      final teardown = notifier
          .cancelUsingTailscaleAccount(tsAccount.id, account: tsAccount)
          .then((_) => teardownDone = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(teardownDone, isFalse);

      releaseClose.complete();
      await teardown.timeout(const Duration(seconds: 5));
      expect(teardownDone, isTrue);
      expect(srcClosed.isCompleted, isTrue);
      expect(await done.future.timeout(const Duration(seconds: 5)), isFalse);
      expect(notifier.activeTailscaleAccountIds(), isEmpty);
    },
  );

  test(
    'ref.onDispose tears down finished, active, and queued transfers without mutating state',
    () async {
      final src = File('${tempDir.path}/done-src.txt');
      final dst = File('${tempDir.path}/done-dst.txt');
      await src.writeAsString('done');

      final localContainer = ProviderContainer();
      final notifier = localContainer.read(fileTransferProvider.notifier);

      // 1 finished transfer remaining in state.transfers.
      final finishedDone = Completer<bool>();
      final finishedId = notifier.add(
        FileTransfer(from: LocalFileRef(src.path), to: LocalFileRef(dst.path)),
        completer: finishedDone,
      );
      expect(await finishedDone.future.timeout(const Duration(seconds: 5)), isTrue);
      final finishedStatus = notifier.get(finishedId)!;

      // Fill all active slots (maxConcurrent) + 1 queued transfer.
      final totalBlocked = FileTransferNotifier.maxConcurrent + 1;
      final entered = <Completer<void>>[];
      final completers = <Completer<bool>>[];
      final statuses = <FileTransferStatus>[];
      var closeCount = 0;

      for (var i = 0; i < totalBlocked; i++) {
        final writeEntered = Completer<void>();
        final done = Completer<bool>();
        entered.add(writeEntered);
        completers.add(done);
        final id = notifier.add(
          FileTransfer(
            from: LocalFileRef('${tempDir.path}/in-$i.bin'),
            to: LocalFileRef('${tempDir.path}/out-$i.bin'),
          ),
          completer: done,
          backendFactory: (ref) => _HeldCloseBackend(
            isSource: ref.path.contains('/in-'),
            onWriteStart: () {
              if (!writeEntered.isCompleted) writeEntered.complete();
            },
            onClose: () async {
              closeCount++;
            },
          ),
        );
        statuses.add(notifier.get(id)!);
      }

      await Future.wait([
        for (var i = 0; i < FileTransferNotifier.maxConcurrent; i++)
          entered[i].future,
      ]).timeout(const Duration(seconds: 5));

      // Dispose container directly without calling notifier.dispose() first.
      localContainer.dispose();

      // Active and queued transfers must all be cancelled/disposed cleanly.
      final results = await Future.wait(
        completers.map((c) => c.future),
      ).timeout(const Duration(seconds: 5));
      expect(results, everyElement(isFalse));
      expect(closeCount, greaterThan(0));

      // Post-dispose notifications and explicit dispose() must be safe no-ops.
      expect(
        () => finishedStatus.onNotify(
          const TransferStageEvent(FileTransferStage.finished),
        ),
        returnsNormally,
      );
      expect(
        () => statuses.first.onNotify(
          const TransferStageEvent(FileTransferStage.finished),
        ),
        returnsNormally,
      );
      expect(() => notifier.dispose(), returnsNormally);
    },
  );
}

final class _HeldCloseBackend extends FileBackend {
  _HeldCloseBackend({
    required this.isSource,
    required this.onWriteStart,
    required this.onClose,
  });

  final bool isSource;
  final void Function() onWriteStart;
  final Future<void> Function() onClose;

  @override
  FileBackendTraits get traits => const FileBackendTraits();

  @override
  Future<List<String>> reachableRoots() async => const [];

  @override
  Future<List<FileEntry>> list(String path) async => const [];

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async =>
      isSource
      ? const FileEntry(name: 'file.bin', kind: FileKind.file, size: 4)
      : null;

  @override
  Future<String> resolvePath(String path) async => path;

  @override
  FileBackend withoutEscalation() => this;

  @override
  Future<void> mkdir(String path) async {}

  @override
  Future<void> remove(String path, {bool recursive = false}) async {}

  @override
  Future<void> rename(String from, String to, {bool replace = true}) async {}

  @override
  Future<void> chmod(String path, int mode) async {}

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      Stream.value(const [1, 2, 3, 4]);

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) async {
    onWriteStart();
    await for (final _ in open()) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  @override
  Future<void> close() => onClose();
}
