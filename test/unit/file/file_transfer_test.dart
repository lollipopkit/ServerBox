import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/file/copy_tree.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/file/transfer_refs.dart';
import 'package:server_box/data/file/transfer_status.dart';
import 'package:server_box/data/file/transfer_worker.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/server/capabilities.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

void main() {
  // A copy commits without replacing, through the native no-replace rename.
  setUpAll(initRustLibForTest);

  TestWidgetsFlutterBinding.ensureInitialized();

  group('FileRef', () {
    test('names itself after its last component', () {
      expect(const LocalFileRef('/a/b/notes.txt').name, 'notes.txt');
      expect(const LocalFileRef('/a/b/').name, 'b');
      expect(const LocalFileRef('/').name, '/');
    });

    test('a child of a directory is a path inside it', () {
      expect(const LocalFileRef('/a/b').child('c.txt').path, '/a/b/c.txt');
    });

    test('a root or a trailing slash joins without doubling', () {
      expect(const LocalFileRef('/').child('a').path, '/a');
      expect(const LocalFileRef('/a/').child('b').path, '/a/b');
      expect(const LocalFileRef('/a///').child('b').path, '/a/b');
      if (Platform.isWindows) {
        expect(const LocalFileRef(r'C:\').child('a').path, 'C:/a');
      }
    });

    test('duplicate and trailing slashes do not make two places', () {
      expect(const LocalFileRef('/a//b') == const LocalFileRef('/a/b'), isTrue);
      expect(const LocalFileRef('/a/b/') == const LocalFileRef('/a/b'), isTrue);
      expect(
        const LocalFileRef('/a/b/').hashCode,
        const LocalFileRef('/a/b').hashCode,
      );
    });

    test('two ends are the same place only when both halves match', () {
      expect(const LocalFileRef('/a/b') == const LocalFileRef('/a/b'), isTrue);
      expect(const LocalFileRef('/a/b') == const LocalFileRef('/a/c'), isFalse);
    });

    test('backslash normalization applies only on Windows', () {
      // Windows: backslashes fold to forward slashes, duplicate/trailing
      // slashes collapse.
      expect(normalizeLocalPath(r'C:\a\b', windows: true), 'C:/a/b');
      expect(normalizeLocalPath(r'C:\', windows: true), 'C:');
      expect(normalizeLocalPath(r'C:\\a\\b\\', windows: true), 'C:/a/b');
      expect(normalizeLocalPath('/', windows: true), '/');

      // POSIX: backslashes are valid filename characters and stay untouched,
      // while duplicate/trailing forward slashes still normalize.
      expect(normalizeLocalPath(r'/a\b', windows: false), r'/a\b');
      expect(normalizeLocalPath(r'/a\b/', windows: false), r'/a\b');
      expect(normalizeLocalPath(r'/a\\b//c/', windows: false), r'/a\\b/c');
      expect(normalizeLocalPath('/', windows: false), '/');

      if (Platform.isWindows) {
        expect(
          const LocalFileRef(r'C:\a\b') == const LocalFileRef('C:/a/b'),
          isTrue,
        );
        expect(
          const LocalFileRef(r'C:\a\b').hashCode,
          const LocalFileRef('C:/a/b').hashCode,
        );
        expect(const LocalFileRef(r'C:\a\b').name, 'b');
      } else {
        expect(
          const LocalFileRef(r'/tmp/a\b') == const LocalFileRef('/tmp/a/b'),
          isFalse,
        );
        expect(
          const LocalFileRef(r'/tmp/a\b').child('c').path,
          r'/tmp/a\b/c',
        );
        expect(const LocalFileRef(r'/tmp/a\b').name, r'a\b');
      }
    });

    test('remote refs join root and trailing slashes without doubling', () async {
      await openTestDb();
      addTearDown(closeTestDb);
      final monitor = TransferRefs.monitorForServer(
        seedMonitorServer(
          name: 'agent',
          id: 'agent',
          url: 'https://10.0.0.3:3770',
        ),
        '/',
      );
      expect(monitor.child('etc').path, '/etc');
      expect(
        MonitorFileRef(
          spi: monitor.spi,
          routeGraph: monitor.routeGraph,
          path: '/var///',
        ).child('log').path,
        '/var/log',
      );
      expect(
        MonitorFileRef(
          spi: monitor.spi,
          routeGraph: monitor.routeGraph,
          path: r'/tmp/a\b',
        ).name,
        r'a\b',
      );
    });
  });

  group('where a transfer runs', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('server-box-transfer-');
      await openTestDb();
      // Building an `SshFileRef` reads keys and jump servers out of these,
      // which is the work these tests are checking happens on this side.
    });

    tearDown(() async {
      await closeTestDb();
      await tempDir.delete(recursive: true);
    });

    test('a copy within this device needs no isolate', () {
      final job = FileTransfer(
        from: const LocalFileRef('/a/x'),
        to: const LocalFileRef('/b/x'),
      );

      // The isolate exists because SSH's symmetric crypto is pure Dart and
      // would peg the UI thread. A file copy has none of it.
      expect(job.needsIsolate, isFalse);
    });

    test('only SSH needs an isolate', () {
      // The isolate exists because SSH's symmetric crypto is pure Dart. A
      // monitor agent is reached over HTTPS, whose crypto is native, so a
      // transfer through one has no reason to leave this isolate.
      final monitor = TransferRefs.monitorForServer(
        seedMonitorServer(
          name: 'agent',
          id: 'agent',
          url: 'https://10.0.0.3:3770',
        ),
        '/srv/data/x',
      );

      expect(
        FileTransfer(
          from: monitor,
          to: const LocalFileRef('/a/x'),
        ).needsIsolate,
        isFalse,
      );
      expect(
        FileTransfer(
          from: const LocalFileRef('/a/x'),
          to: monitor,
        ).needsIsolate,
        isFalse,
      );
    });

    test('remote references include the configured endpoint in identity', () {
      final oldSsh = TransferRefs.sshForServer(
        seedSshServer(name: 'srv', id: 'same', host: '10.0.0.1'),
        '/tmp/x',
      );
      final newSsh = TransferRefs.sshForServer(
        seedSshServer(name: 'srv', id: 'same', host: '10.0.0.2'),
        '/tmp/x',
      );
      final oldMonitor = TransferRefs.monitorForServer(
        seedMonitorServer(
          name: 'agent',
          id: 'same',
          url: 'https://10.0.0.1:3770',
        ),
        '/tmp/x',
      );
      final newMonitor = TransferRefs.monitorForServer(
        seedMonitorServer(
          name: 'agent',
          id: 'same',
          url: 'https://10.0.0.2:3770',
        ),
        '/tmp/x',
      );

      expect(oldSsh, isNot(newSsh));
      expect(oldMonitor, isNot(newMonitor));

      // Same endpoint across separate snapshots preserves == and hashCode,
      // while changing credential/via changes identity.
      final sameSsh = TransferRefs.sshForServer(
        seedSshServer(name: 'srv', id: 'same', host: '10.0.0.2', user: 'root'),
        '/tmp/x',
      );
      expect(newSsh, equals(sameSsh));
      expect(newSsh.hashCode, equals(sameSsh.hashCode));

      final diffUserSsh = TransferRefs.sshForServer(
        seedSshServer(name: 'srv', id: 'same', host: '10.0.0.2', user: 'ops'),
        '/tmp/x',
      );
      expect(newSsh, isNot(diffUserSsh));

      final diffCredMonitor = TransferRefs.monitorForServer(
        seedMonitorServer(
          name: 'agent',
          id: 'same',
          url: 'https://10.0.0.2:3770',
          pwd: 'other',
        ),
        '/tmp/x',
      );
      expect(newMonitor, isNot(diffCredMonitor));
    });

    test('anything with SSH at either end needs one', () {
      final spi = seedSshServer(name: 'srv', id: 'srv', host: '10.0.0.1');
      final remote = TransferRefs.sshForServer(spi, '/tmp/x');

      expect(
        FileTransfer(from: const LocalFileRef('/a/x'), to: remote).needsIsolate,
        isTrue,
      );
      expect(
        FileTransfer(from: remote, to: const LocalFileRef('/a/x')).needsIsolate,
        isTrue,
      );
      expect(
        FileTransfer(
          from: remote,
          to: TransferRefs.sshForServer(
            seedSshServer(name: 'other', id: 'other', host: '10.0.0.2'),
            '/tmp/y',
          ),
        ).needsIsolate,
        isTrue,
      );
    });

    test('a local copy really copies, reporting the same events', () async {
      final source = File('${tempDir.path}/source.bin')
        ..writeAsBytesSync(List<int>.generate(4096, (i) => i % 256));
      final destPath = '${tempDir.path}/nested/dest.bin';
      await Directory('${tempDir.path}/nested').create();

      final done = Completer<bool>();
      final status = FileTransferStatus(
        job: FileTransfer(
          from: LocalFileRef(source.path),
          to: LocalFileRef(destPath),
        ),
        notifyListeners: () {},
        completer: done,
      );
      // The status object is what the list watches; the events are what it
      // watches for.
      await done.future.timeout(const Duration(seconds: 10));

      expect(status.status, FileTransferStage.finished);
      expect(status.error, isNull);
      expect(status.size, 4096);
      expect(status.transferredBytes, 4096);
      expect(File(destPath).readAsBytesSync(), source.readAsBytesSync());
      // No isolate was started for it.
      expect(status.worker, isNull);
    });

    test('a folder copies as a whole tree, on this isolate', () async {
      await Directory('${tempDir.path}/src/deep').create(recursive: true);
      File('${tempDir.path}/src/one.txt').writeAsStringSync('hello');
      File('${tempDir.path}/src/deep/two.txt').writeAsStringSync('world');

      final done = Completer<bool>();
      final status = FileTransferStatus(
        job: FileTransfer(
          from: LocalFileRef('${tempDir.path}/src'),
          to: LocalFileRef('${tempDir.path}/dst'),
          isDir: true,
        ),
        notifyListeners: () {},
        completer: done,
      );
      await done.future.timeout(const Duration(seconds: 10));

      expect(status.error, isNull);
      expect(status.size, 10, reason: 'both files, counted before copying');
      expect(status.transferredBytes, 10);
      expect(
        File('${tempDir.path}/dst/deep/two.txt').readAsStringSync(),
        'world',
      );
    });

    test('cancelling an inline transfer waits for backends to close before settling and cleaning up', () async {
      final monSpi = seedMonitorServer(
        id: 'mon-inline-cancel',
        name: 'mon-inline-cancel',
        url: 'https://10.0.0.99:3770',
      );
      final writeStarted = Completer<void>();
      final allowWriteExit = Completer<void>();
      final destClosed = Completer<void>();
      final events = <String>[];
      final stagingFile = File('${tempDir.path}/inline-cancel.sb-part-1');

      final srcBackend = _BlockingCancelBackend(
        statResult: const FileEntry(
          name: 'src.bin',
          kind: FileKind.file,
          size: 4,
        ),
        onRead: (_) async* {
          yield [1, 2, 3, 4];
        },
        onClose: () async {
          events.add('source-close');
        },
      );
      final dstBackend = _BlockingCancelBackend(
        onWrite: (path, open, {onStaging}) async {
          await stagingFile.writeAsBytes([1, 2, 3, 4]);
          onStaging?.call(stagingFile.path);
          writeStarted.complete();
          await allowWriteExit.future;
          events.add('write-exit');
          throw const CopyCancelled();
        },
        onClose: () async {
          events.add('dest-close');
          destClosed.complete();
        },
      );

      final prevOnMutated = LocalFileBackend.onMutated;
      final stagingCleaned = Completer<void>();
      LocalFileBackend.onMutated = (dir) {
        if (!stagingCleaned.isCompleted) stagingCleaned.complete();
        prevOnMutated?.call(dir);
      };
      addTearDown(() => LocalFileBackend.onMutated = prevOnMutated);

      final done = Completer<bool>();
      final status = FileTransferStatus(
        job: FileTransfer(
          from: TransferRefs.monitorForServer(monSpi, '/src.bin'),
          to: LocalFileRef('${tempDir.path}/dst.bin'),
        ),
        notifyListeners: () {},
        completer: done,
        backendFactory: (ref) =>
            ref is MonitorFileRef ? srcBackend : dstBackend,
      );

      await writeStarted.future.timeout(const Duration(seconds: 5));
      expect(status.cancel(), isTrue);

      // While write() is still active, settled/completer must NOT complete and
      // stagingFile must NOT be unlinked underneath the open writer.
      await pumpEventQueue();
      expect(status.isSettled, isFalse);
      expect(done.isCompleted, isFalse);
      expect(await stagingFile.exists(), isTrue);

      // Let write() unwind; backends must close before settled completes.
      allowWriteExit.complete();
      await status.settled.timeout(const Duration(seconds: 5));
      expect(await done.future.timeout(const Duration(seconds: 5)), isFalse);
      expect(destClosed.isCompleted, isTrue);
      expect(events, ['write-exit', 'source-close', 'dest-close']);

      // Fallback _discardStaging runs after _finalizeDispose and removes stagingFile.
      await stagingCleaned.future.timeout(const Duration(seconds: 5));
      expect(await stagingFile.exists(), isFalse);
    });

    test('a folder never takes the single-file fast path', () {
      final job = FileTransfer(
        from: TransferRefs.sshForServer(
          seedSshServer(name: 'srv', id: 'srv', host: '10.0.0.1'),
          '/var/log',
        ),
        to: const LocalFileRef('/tmp/log'),
        isDir: true,
      );

      // The download path moves one file: segmented reads and one write handle
      // are what makes it fast, and neither generalises to a tree.
      expect(job.isSingleFile, isFalse);
    });

    test('cancelling a local copy actually stops it', () async {
      // The isolate is stopped by killing it; a copy running here has to be
      // asked. Without that, cancelling removed the row and left it running.
      await Directory('${tempDir.path}/src').create();
      File(
        '${tempDir.path}/src/f0.bin',
      ).writeAsBytesSync(List<int>.filled(8192, 7));
      File(
        '${tempDir.path}/src/f1.bin',
      ).writeAsBytesSync(List<int>.filled(8192, 9));

      final moving = Completer<void>();
      final resumeRead = Completer<void>();
      final backend = _GatedReadLocalBackend(
        firstChunkSize: 4096,
        resumeRead: resumeRead.future,
      );

      final done = Completer<bool>();
      late final FileTransferStatus status;
      status = FileTransferStatus(
        job: FileTransfer(
          from: LocalFileRef('${tempDir.path}/src'),
          to: LocalFileRef('${tempDir.path}/dst'),
          isDir: true,
        ),
        autoStart: false,
        notifyListeners: () {
          if ((status.transferredBytes ?? 0) > 0 && !moving.isCompleted) {
            moving.complete();
          }
        },
        completer: done,
        backendFactory: (_) => backend,
      );
      status.start();

      // Once the first chunk has landed, pull the plug and unblock the stream
      // so cancellation unwinds deterministically.
      await moving.future.timeout(const Duration(seconds: 5));
      status.dispose();
      final atCancel = status.transferredBytes ?? 0;
      expect(atCancel, greaterThan(0));

      resumeRead.complete();
      await status.settled.timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(status.status, isNot(FileTransferStage.finished));
      expect(
        status.transferredBytes,
        atCancel,
        reason: 'nothing moved after the cancel',
      );
      // And it is not reported as a failure: the user asked for this.
      expect(status.error, isNull);
      // Which is exactly why the completer has to say so itself. A cancelled
      // transfer carries no error and, once cancelled, no row either — so a
      // caller reading only those two read this as a success, renamed a
      // staging file that was never finished over its destination, and opened
      // an editor on a download that never arrived.
      expect(
        await done.future.timeout(const Duration(seconds: 5)),
        isFalse,
        reason: 'the completer answers whether it finished',
      );
      // Nothing half-written left under a final or staging name once settled:
      // `_runCopy`'s catch removes the staged directory before `_runHere`
      // settles, and `dst` was never committed.
      final left = Directory(tempDir.path)
          .listSync()
          .where((e) => e.path.contains('sb-part'));
      expect(left, isEmpty);
      expect(Directory('${tempDir.path}/dst').existsSync(), isFalse);
    });

    test('two transfers queued together get different ids', () async {
      // `DateTime.now()` advances in millisecond steps on Windows, so two
      // transfers queued in one tap used to share an id — after which `get(id)`
      // threw out of `singleWhere`, was swallowed, and a failed transfer was
      // read as having succeeded.
      File('${tempDir.path}/a').writeAsStringSync('a');
      File('${tempDir.path}/b').writeAsStringSync('b');

      final firstDone = Completer<bool>();
      final secondDone = Completer<bool>();
      final first = FileTransferStatus(
        job: FileTransfer(
          from: LocalFileRef('${tempDir.path}/a'),
          to: LocalFileRef('${tempDir.path}/a2'),
        ),
        notifyListeners: () {},
        completer: firstDone,
      );
      final second = FileTransferStatus(
        job: FileTransfer(
          from: LocalFileRef('${tempDir.path}/b'),
          to: LocalFileRef('${tempDir.path}/b2'),
        ),
        notifyListeners: () {},
        completer: secondDone,
      );

      expect(first.id, isNot(second.id));
      await Future.wait([
        firstDone.future,
        secondDone.future,
      ]).timeout(const Duration(seconds: 10));
    });

    test('a local copy that cannot read reports the failure', () async {
      final status = FileTransferStatus(
        job: FileTransfer(
          from: LocalFileRef('${tempDir.path}/not-there'),
          to: LocalFileRef('${tempDir.path}/out'),
        ),
        notifyListeners: () {},
      );

      // Awaits `settled`: a failure disposes without completing a completer
      // nobody passed.
      await status.settled.timeout(const Duration(seconds: 5));
      expect(status.error, isNotNull);
      expect(File('${tempDir.path}/out').existsSync(), isFalse);
    });

    test('falls back from SSH to Monitor on main isolate when prepare fails', () async {
      final srcFile = File('${tempDir.path}/remote-src.txt')
        ..writeAsStringSync('hello via monitor fallback');
      final dstPath = '${tempDir.path}/local-dst.txt';
      final dualSpi = seedDualServer(
        name: 'dual-transfer',
        id: 'dual-transfer',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      final done = Completer<bool>();
      var probed = 0;

      final status = FileTransferStatus(
        job: FileTransfer(
          from: TransferRefs.sshForServer(dualSpi, srcFile.path),
          to: LocalFileRef(dstPath),
        ),
        completer: done,
        notifyListeners: () {},
        startWorker: false,
        probeMonitorAccess: (monitor) async {
          probed++;
          return true;
        },
        backendFactory: (ref) => const LocalFileBackend(),
      );

      status.onNotify(const TransferStageEvent(FileTransferStage.preparing));
      status.onNotify(
        const TransferFailedEvent(SocketException('ssh unreachable')),
      );

      expect(await done.future.timeout(const Duration(seconds: 5)), isTrue);
      expect(probed, 1);
      expect(status.activeJob.from, isA<MonitorFileRef>());
      expect(File(dstPath).readAsStringSync(), 'hello via monitor fallback');
    });

    test('does not fall back from SSH to Monitor on hostkey rejection', () async {
      final dualSpi = seedDualServer(
        name: 'dual-hostkey',
        id: 'dual-hostkey',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      final done = Completer<bool>();
      var probed = 0;

      final status = FileTransferStatus(
        job: FileTransfer(
          from: TransferRefs.sshForServer(dualSpi, '/tmp/a'),
          to: LocalFileRef('${tempDir.path}/out-hk'),
        ),
        completer: done,
        notifyListeners: () {},
        startWorker: false,
        probeMonitorAccess: (monitor) async {
          probed++;
          return true;
        },
      );

      status.onNotify(const TransferStageEvent(FileTransferStage.preparing));
      status.onNotify(
        TransferFailedEvent(
          SSHAuthAbortError('hostkey', SSHHostkeyError('mismatch')),
        ),
      );

      expect(await done.future.timeout(const Duration(seconds: 5)), isFalse);
      expect(probed, 0);
      expect(status.error, isNotNull);
    });

    test('does not fall back once transfer has entered loading stage', () async {
      final dualSpi = seedDualServer(
        name: 'dual-loading',
        id: 'dual-loading',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      final done = Completer<bool>();
      var probed = 0;

      final status = FileTransferStatus(
        job: FileTransfer(
          from: TransferRefs.sshForServer(dualSpi, '/tmp/b'),
          to: LocalFileRef('${tempDir.path}/out-load'),
        ),
        completer: done,
        notifyListeners: () {},
        startWorker: false,
        probeMonitorAccess: (monitor) async {
          probed++;
          return true;
        },
      );

      status.onNotify(const TransferStageEvent(FileTransferStage.preparing));
      status.onNotify(const TransferStageEvent(FileTransferStage.loading));
      status.onNotify(
        const TransferFailedEvent(SocketException('dropped mid-stream')),
      );

      expect(await done.future.timeout(const Duration(seconds: 5)), isFalse);
      expect(probed, 0);
      expect(status.error, isNotNull);
    });

    test('falls back from SSH to Monitor when second endpoint fails in connected stage', () async {
      final srcFile = File('${tempDir.path}/connected-src.txt')
        ..writeAsStringSync('hello after connected stage');
      final dstPath = '${tempDir.path}/connected-dst.txt';
      final dualSpi = seedDualServer(
        name: 'dual-connected',
        id: 'dual-connected',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      final done = Completer<bool>();
      var probed = 0;

      final status = FileTransferStatus(
        job: FileTransfer(
          from: TransferRefs.sshForServer(dualSpi, srcFile.path),
          to: LocalFileRef(dstPath),
        ),
        completer: done,
        notifyListeners: () {},
        startWorker: false,
        probeMonitorAccess: (monitor) async {
          probed++;
          return true;
        },
        backendFactory: (ref) => const LocalFileBackend(),
      );

      status.onNotify(const TransferStageEvent(FileTransferStage.preparing));
      status.onNotify(const TransferStageEvent(FileTransferStage.connected));
      status.onNotify(
        const TransferFailedEvent(
          SocketException('second endpoint unreachable'),
        ),
      );

      expect(await done.future.timeout(const Duration(seconds: 5)), isTrue);
      expect(probed, 1);
      expect(status.activeJob.from, isA<MonitorFileRef>());
      expect(File(dstPath).readAsStringSync(), 'hello after connected stage');
    });

    test('mixed dual-transport + SSH-only transfer switches only the Monitor-capable endpoint and keeps worker isolate', () async {
      final dualSpi = seedDualServer(
        name: 'dual-src',
        id: 'dual-src',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      final sshOnlySpi = seedSshServer(
        name: 'ssh-only-dst',
        id: 'ssh-only-dst',
        host: '10.0.0.2',
      );
      final done = Completer<bool>();
      var probed = 0;

      final status = FileTransferStatus(
        job: FileTransfer(
          from: TransferRefs.sshForServer(dualSpi, '/tmp/src.bin'),
          to: TransferRefs.sshForServer(sshOnlySpi, '/tmp/dst.bin'),
        ),
        completer: done,
        notifyListeners: () {},
        startWorker: false,
        probeMonitorAccess: (monitor) async {
          probed++;
          return true;
        },
      );
      addTearDown(status.dispose);

      status.onNotify(const TransferStageEvent(FileTransferStage.connected));
      status.onNotify(
        const TransferFailedEvent(SocketException('source ssh unreachable')),
      );
      await pumpEventQueue();

      expect(probed, 1);
      expect(status.activeJob.from, isA<MonitorFileRef>());
      expect(status.activeJob.to, isA<SshFileRef>());
      expect(status.activeJob.needsIsolate, isTrue);
      expect(status.worker, isNotNull);
      expect(status.status, FileTransferStage.preparing);
      expect(status.error, isNull);
    });

    test('never moves the destination the user picked to its agent', () async {
      final dualDst = seedDualServer(
        name: 'dual-dst',
        id: 'dual-dst',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      final srcFile = File('${tempDir.path}/pinned-src.txt')..writeAsStringSync('x');
      final done = Completer<bool>();
      var probed = 0;

      final status = FileTransferStatus(
        job: FileTransfer(
          from: LocalFileRef(srcFile.path),
          to: TransferRefs.sshForServer(dualDst, '/tmp/dst.txt'),
          replace: true,
        ),
        completer: done,
        notifyListeners: () {},
        startWorker: false,
        probeMonitorAccess: (monitor) async {
          probed++;
          return true;
        },
      );

      status.onNotify(const TransferStageEvent(FileTransferStage.preparing));
      status.onNotify(
        const TransferFailedEvent(
          SocketException('destination ssh unreachable'),
        ),
      );

      expect(await done.future.timeout(const Duration(seconds: 5)), isFalse);
      expect(probed, 0);
      expect(status.activeJob.to, isA<SshFileRef>());
      expect(status.error, isA<SocketException>());
    });

    test('a dismissed key passphrase prompt is not failed over', () async {
      final dualSpi = seedDualServer(
        name: 'dual-locked',
        id: 'dual-locked',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      final done = Completer<bool>();
      var probed = 0;

      final status = FileTransferStatus(
        job: FileTransfer(
          from: TransferRefs.sshForServer(dualSpi, '/tmp/a'),
          to: LocalFileRef('${tempDir.path}/out-locked'),
        ),
        completer: done,
        notifyListeners: () {},
        startWorker: false,
        probeMonitorAccess: (monitor) async {
          probed++;
          return true;
        },
      );

      status.onNotify(
        const TransferFailedEvent(
          SSHErr(type: SSHErrType.noPrivateKey, cause: SshAuthCancelled()),
        ),
      );

      expect(await done.future.timeout(const Duration(seconds: 5)), isFalse);
      expect(probed, 0);
    });

    test('destination open failure in server-to-server copy does not switch healthy source to Monitor', () async {
      final dualSrc = seedDualServer(
        name: 'dual-src',
        id: 'dual-src',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      final sshOnlyDst = seedSshServer(
        name: 'ssh-only-dst',
        id: 'ssh-only-dst',
        host: '10.0.0.2',
      );
      final done = Completer<bool>();
      var probed = 0;

      final status = FileTransferStatus(
        job: FileTransfer(
          from: TransferRefs.sshForServer(dualSrc, '/tmp/a'),
          to: TransferRefs.sshForServer(sshOnlyDst, '/tmp/b'),
        ),
        completer: done,
        notifyListeners: () {},
        startWorker: false,
        probeMonitorAccess: (monitor) async {
          probed++;
          return true;
        },
      );

      status.onNotify(const TransferStageEvent(FileTransferStage.preparing));
      status.onNotify(
        const TransferDestinationFailure(
          SocketException('destination ssh unreachable'),
        ),
      );

      expect(await done.future.timeout(const Duration(seconds: 5)), isFalse);
      expect(probed, 0);
      expect(status.activeJob.from, isA<SshFileRef>());
      expect(status.error, isA<SocketException>());
    });

    test('does not fall back in connected stage on path-level SFTP or local FileSystemException errors', () async {
      final dualSpi = seedDualServer(
        name: 'dual-path-err',
        id: 'dual-path-err',
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'https://10.0.0.1:3770',
      );
      for (final err in [
        SftpStatusError(SftpStatusCode.permissionDenied, 'denied'),
        SftpStatusError(SftpStatusCode.noSuchFile, 'missing'),
        const FileSystemException('local missing'),
      ]) {
        final done = Completer<bool>();
        var probed = 0;
        final status = FileTransferStatus(
          job: FileTransfer(
            from: TransferRefs.sshForServer(dualSpi, '/root/secret'),
            to: LocalFileRef('${tempDir.path}/out-denied'),
          ),
          completer: done,
          notifyListeners: () {},
          startWorker: false,
          probeMonitorAccess: (monitor) async {
            probed++;
            return true;
          },
        );
        status.onNotify(const TransferStageEvent(FileTransferStage.preparing));
        status.onNotify(const TransferStageEvent(FileTransferStage.connected));
        status.onNotify(TransferFailedEvent(err));

        expect(await done.future.timeout(const Duration(seconds: 5)), isFalse);
        expect(probed, 0, reason: '$err must not trigger Monitor fallback');
        expect(status.error, isNotNull);
      }
    });
  });

  group('the files capability', () {
    test('SSH carries files, and an agent carries them if it says so', () {
      expect(const SshCapabilities().files, isTrue);
      expect(
        const MonitorHttpCapabilities(MonitorAccess.none).files,
        isFalse,
      );
      expect(
        const MonitorHttpCapabilities(MonitorAccess.granted).files,
        isTrue,
      );
    });

    test('an agent that serves files still carries no byte stream', () {
      // Which is the whole case the endpoint exists for: a host with no
      // reachable sshd. The file tab must open it, and SFTP must not be
      // pointed at it.
      const caps = MonitorHttpCapabilities(MonitorAccess.granted);

      expect(caps.files, isTrue);
      expect(caps.byteStream, isFalse);
    });

    test('an agent that did not say grants nothing', () {
      expect(MonitorAccess.fromJson(const {}).ok, isFalse);
    });
  });
}

final class _BlockingCancelBackend extends FileBackend {
  _BlockingCancelBackend({
    this.statResult,
    this.onRead,
    this.onWrite,
    this.onClose,
  });

  final FileEntry? statResult;
  final Stream<List<int>> Function(String path)? onRead;
  final Future<void> Function(
    String path,
    Stream<List<int>> Function() open, {
    void Function(String staging)? onStaging,
  })?
  onWrite;
  final Future<void> Function()? onClose;

  @override
  FileBackendTraits get traits => const FileBackendTraits();

  @override
  Future<List<String>> reachableRoots() async => const [];

  @override
  Future<List<FileEntry>> list(String path) async => const [];

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async =>
      statResult;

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
      onRead?.call(path) ?? const Stream.empty();

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) async {
    if (onWrite != null) {
      await onWrite!(path, open, onStaging: onStaging);
    }
  }

  @override
  Future<void> close() async {
    if (onClose != null) await onClose!();
  }
}

/// Real [LocalFileBackend] whose first [read] yields [firstChunkSize] bytes
/// and then pauses on [resumeRead] before emitting the rest.
final class _GatedReadLocalBackend extends FileBackend {
  _GatedReadLocalBackend({
    required this.firstChunkSize,
    required this.resumeRead,
  });

  final int firstChunkSize;
  final Future<void> resumeRead;
  final _inner = const LocalFileBackend();
  var _gatedOnce = false;

  @override
  FileBackendTraits get traits => _inner.traits;

  @override
  Future<List<String>> reachableRoots() => _inner.reachableRoots();

  @override
  Future<List<FileEntry>> list(String path) => _inner.list(path);

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) =>
      _inner.stat(path, followLinks: followLinks);

  @override
  Future<String> resolvePath(String path) => _inner.resolvePath(path);

  @override
  FileBackend withoutEscalation() => this;

  @override
  Future<void> mkdir(String path) => _inner.mkdir(path);

  @override
  Future<void> remove(String path, {bool recursive = false}) =>
      _inner.remove(path, recursive: recursive);

  @override
  Future<void> rename(String from, String to, {bool replace = true}) =>
      _inner.rename(from, to, replace: replace);

  @override
  Future<void> chmod(String path, int mode) => _inner.chmod(path, mode);

  @override
  Stream<List<int>> read(String path, {int offset = 0}) async* {
    if (_gatedOnce) {
      yield* _inner.read(path, offset: offset);
      return;
    }
    _gatedOnce = true;
    final bytes = await File(LocalFileBackend.nativePath(path)).readAsBytes();
    final split = firstChunkSize.clamp(0, bytes.length);
    yield bytes.sublist(0, split);
    await resumeRead;
    if (split < bytes.length) {
      yield bytes.sublist(split);
    }
  }

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) => _inner.write(
    path,
    open,
    size: size,
    onStaging: onStaging,
    onWrittenEntry: onWrittenEntry,
    replace: replace,
  );

  @override
  Future<void> close() => _inner.close();
}
