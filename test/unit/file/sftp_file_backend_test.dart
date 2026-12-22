import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/file/backend/sftp.dart';
import 'package:server_box/data/file/backend/sftp_escalation.dart';
import 'package:server_box/data/file/backend/transfer_timeout.dart';
import 'package:server_box/data/model/file/file_backend.dart';

import '../../helpers/rust_lib_helper.dart';

void main() {
  setUpAll(initRustLibForTest);
  test('only a missing path is reported as absent', () async {
    final client = _Client();
    final backend = SftpFileBackend(client);
    client.statError = SftpStatusError(SftpStatusCode.noSuchFile, 'missing');
    expect(await backend.stat('/x'), isNull);
    client.statError = SftpStatusError(
      SftpStatusCode.permissionDenied,
      'denied',
    );
    await expectLater(backend.stat('/x'), throwsA(same(client.statError)));
    expect(client.followedLink, isFalse);
    await backend.close();
    expect(client.closed, 1);
  });

  test('stat follows links when asked and returns target metadata', () async {
    final client = _Client()
      ..statReply = SftpFileAttrs(
        size: 42,
        modifyTime: 1700000000,
        mode: SftpFileMode.value(0x81A4), // regular file 0644
      );
    final backend = SftpFileBackend(client);

    final entry = await backend.stat('/etc/linked.conf', followLinks: true);

    expect(client.followedLink, isTrue);
    expect(entry, isNotNull);
    expect(entry!.kind, FileKind.file);
    expect(entry.size, 42);
    expect(
      entry.modified,
      DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000),
    );
    await backend.close();
  });

  test(
    'a failed read closes its handle and preserves the stream error',
    () async {
      final client = _Client();
      final failure = StateError('read failed');
      final file = _File(Stream.error(failure));
      client.opened.complete(file);
      final backend = SftpFileBackend(client);
      await expectLater(
        backend.read('/x', offset: 42).drain<void>(),
        throwsA(same(failure)),
      );
      expect(file.offset, 42);
      expect(file.closed, 1);
      await backend.close();
    },
  );

  test('cancelling a read closes its handle', () async {
    final bytes = StreamController<Uint8List>();
    final client = _Client();
    final file = _File(bytes.stream);
    client.opened.complete(file);
    final backend = SftpFileBackend(client);
    final first = backend.read('/x').first;
    bytes.add(Uint8List.fromList([1, 2]));
    expect(await first, [1, 2]);
    await file.closedSignal.future.timeout(const Duration(seconds: 1));
    expect(file.closed, 1);
    await bytes.close();
    await backend.close();
  });

  test('a timed out open closes the channel and a late handle', () async {
    final client = _Client();
    final backend = SftpFileBackend(
      client,
      timeout: const Duration(milliseconds: 10),
    );
    await expectLater(
      backend.read('/x').drain<void>(),
      throwsA(isA<TimeoutException>()),
    );
    expect(client.closed, 1);
    final file = _File(const Stream.empty());
    client.opened.complete(file);
    await file.closedSignal.future.timeout(const Duration(seconds: 1));
    expect(file.closed, 1);
  });

  test(
    'a stalled write closes the channel and skips removing staging on the dead channel',
    () {
      fakeAsync((async) {
        final client = _Client()..hangRemove = true;
        final file = _File(const Stream.empty(), hangWrite: true);
        client.opened.complete(file);
        final backend = SftpFileBackend(
          client,
          timeout: const Duration(seconds: 5),
        );

        Object? error;
        unawaited(
          backend
              .write('/tmp/out', () => Stream.value([1, 2, 3]))
              .then<void>((_) {}, onError: (Object e) => error = e),
        );

        async.elapse(kMinTransferStreamTimeout + const Duration(seconds: 1));
        expect(error, isA<TimeoutException>());
        expect(client.closed, 1);
        expect(client.removed, isEmpty);
        expect(file.closed, 0);
      });
    },
  );

  test(
    'a non-timeout write failure bounds staging cleanup instead of hanging forever',
    () {
      fakeAsync((async) {
        final client = _Client()..hangRemove = true;
        final failure = StateError('disk full');
        final file = _File(const Stream.empty(), writeError: failure);
        client.opened.complete(file);
        final backend = SftpFileBackend(
          client,
          timeout: const Duration(seconds: 5),
        );

        Object? error;
        unawaited(
          backend
              .write('/tmp/out', () => Stream.value([1, 2, 3]))
              .then<void>((_) {}, onError: (Object e) => error = e),
        );

        async.elapse(const Duration(seconds: 6));
        expect(error, same(failure));
        expect(client.removed, hasLength(1));
        expect(client.closed, 1);
      });
    },
  );

  test('a stalled read closes the channel without waiting on file.close', () {
    fakeAsync((async) {
      final client = _Client();
      final bytes = StreamController<Uint8List>(
        onCancel: () => Future<void>.value(),
      );
      final file = _File(bytes.stream, hangClose: true);
      client.opened.complete(file);
      final backend = SftpFileBackend(
        client,
        timeout: const Duration(seconds: 5),
      );

      Object? error;
      unawaited(
        backend
            .read('/tmp/in')
            .drain<void>()
            .then<void>((_) {}, onError: (Object e) => error = e),
      );

      async.flushMicrotasks();
      async.elapse(kMinTransferStreamTimeout + const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(error, isA<TimeoutException>());
      expect(client.closed, 1);
      expect(file.closeCalls, 0);
      unawaited(bytes.close());
    });
  });

  test(
    'recursive remove escalates once via rm instead of escalating listdir first',
    () async {
      final client = _Client()
        ..statReply = SftpFileAttrs(mode: SftpFileMode.value(0x41ED))
        ..listdirError = SftpStatusError(
          SftpStatusCode.permissionDenied,
          'denied',
        );
      final escalation = _FakeEscalation();
      final backend = SftpFileBackend(client, escalation: escalation);

      await backend.remove('/var/protected', recursive: true);

      expect(escalation.asked, 1);
      expect(escalation.commands, hasLength(1));
      expect(escalation.commands.single, contains('rm'));
      expect(escalation.commands.single, contains('/var/protected'));
      await backend.close();
    },
  );
}

class _Client implements SftpClient {
  final opened = Completer<SftpFile>();
  Object? statError;
  SftpFileAttrs? statReply;
  Object? listdirError;
  bool? followedLink;
  bool hangRemove = false;
  final removed = <String>[];
  int closed = 0;
  @override
  Future<SftpFile> open(
    String filename, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) => opened.future;
  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    followedLink = followLink;
    if (statReply case final reply?) return reply;
    throw statError!;
  }

  @override
  Future<List<SftpName>> listdir(String path) async {
    if (listdirError case final err?) throw err;
    return const [];
  }

  @override
  Future<void> remove(String filename) {
    removed.add(filename);
    if (hangRemove) return Completer<void>().future;
    return Future.value();
  }

  @override
  Future<void> close() async {
    closed++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _File implements SftpFile {
  _File(
    this.bytes, {
    this.hangWrite = false,
    this.hangClose = false,
    this.writeError,
  });
  final Stream<Uint8List> bytes;
  final bool hangWrite;
  final bool hangClose;
  final Object? writeError;
  final closedSignal = Completer<void>();
  int closeCalls = 0;
  int closed = 0;
  int? offset;
  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    void Function(int)? onProgress,
    int chunkSize = 32768,
    int maxPendingRequests = 64,
  }) {
    this.offset = offset;
    return bytes;
  }

  @override
  SftpFileWriter write(
    Stream<Uint8List> stream, {
    int offset = 0,
    int chunkSize = 16384,
    int maxBytesOnTheWire = 65536,
    void Function(int bytesWritten)? onProgress,
  }) {
    if (hangWrite) {
      return _FakeWriter(Completer<void>().future);
    }
    if (writeError case final err?) {
      return _FakeWriter(Future<void>.error(err));
    }
    return _FakeWriter(stream.drain<void>());
  }

  @override
  Future<void> close() async {
    closeCalls++;
    if (hangClose) return Completer<void>().future;
    closed++;
    if (!closedSignal.isCompleted) closedSignal.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeWriter implements SftpFileWriter {
  _FakeWriter(this.done);

  @override
  final Future<void> done;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeEscalation implements SftpEscalation {
  @override
  bool get available => true;

  @override
  bool get always => false;

  var asked = 0;
  final commands = <String>[];

  @override
  Future<bool> confirmRetry() async {
    asked++;
    return true;
  }

  @override
  Future<String> run(String command) async {
    commands.add(command);
    return '';
  }

  @override
  void onEscalated() {}
}
