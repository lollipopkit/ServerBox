/// SFTP transfers and port forwards against a real local `sshd`, over a link
/// that can be slow and be lost: a transfer cut off ends with an error, and a
/// download nobody reads any more is not sent to its end.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/file/transfer_refs.dart';
import 'package:server_box/data/file/transfer_status.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/server/port_forward.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/port_forward.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/store/stores.dart';

import '../helpers/route_e2e_harness.dart';
import '../helpers/route_fixture.dart';
import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

/// A relay to [_target] that sends the client [bytesPerSecond] at most.
final class _Link {
  _Link._(this._server, this._target);

  final ServerSocket _server;
  final int _target;
  int bytesPerSecond = 1 << 30;

  /// Sent to the client, and taken from it.
  int down = 0;
  int up = 0;
  final _sockets = <Socket>[];

  int get port => _server.port;

  static Future<_Link> start(int target) async {
    final link = _Link._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), target);
    link._server.listen((client) => unawaited(link._relay(client)));
    return link;
  }

  Future<void> _relay(Socket client) async {
    final far = await Socket.connect(InternetAddress.loopbackIPv4, _target);
    _sockets.addAll([client, far]);
    void pace(Socket from, Socket to, void Function(int) count) {
      late final StreamSubscription<Uint8List> sub;
      sub = from.listen(
        (data) {
          to.add(data);
          count(data.length);
          sub.pause(Future<void>.delayed(Duration(microseconds: data.length * 1000000 ~/ bytesPerSecond)));
        },
        onError: (_) => to.destroy(),
        onDone: to.destroy,
      );
      unawaited(to.done.catchError((_) {}));
    }

    pace(client, far, (n) => up += n);
    pace(far, client, (n) => down += n);
  }

  void cut() {
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }

  Future<void> close() async {
    cut();
    await _server.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  final skip = (Platform.isLinux || Platform.isMacOS) &&
          resolveLocalSshdPath() != null &&
          resolveLocalSshKeygenPath() != null &&
          resolveLocalSshUser() != null
      ? null
      : 'needs a local sshd';

  group('over a link that is lost', skip: skip, () {
    late EphemeralSshd sshd;
    late _Link link;
    late Directory dir;
    late Spi spi;

    setUpAll(() async {
      await initRustLibForTest();
      sshd = await EphemeralSshd.start();
    });
    tearDownAll(() => sshd.stop());

    setUp(() async {
      await openTestDb();
      await Stores.setting.init();
      Stores.setting.timeout.put(3);
      link = await _Link.start(sshd.port);
      dir = await Directory.systemTemp.createTemp('sftp-lost-link-');
      Stores.key.put(PrivateKeyInfo(id: 'k', name: 'k', key: sshd.clientPrivateKeyPem));
      spi = seedSshServer(id: 'srv', name: 'srv', host: '127.0.0.1', port: link.port, user: sshd.user, keyId: 'k');
      Stores.setting.sshKnownHostFingerprints.put({
        hostKeyStorageKeyForNode('srv:ssh', 'ssh-ed25519'): sshd.hostFingerprint,
      });
    });
    tearDown(() async {
      await link.close();
      await dir.delete(recursive: true);
      await closeTestDb();
    });

    (FileTransferStatus, Future<bool>) start({required bool upload}) {
      final here = LocalFileRef('${dir.path}/here');
      final there = TransferRefs.sshForServer(spi, '${dir.path}/there');
      final done = Completer<bool>();
      final status = FileTransferStatus(
        // Replacing: this device's no-replace rename is native, and the isolate
        // has no library in a test.
        job: FileTransfer(from: upload ? here : there, to: upload ? there : here, replace: true),
        completer: done,
        notifyListeners: () {},
      );
      addTearDown(status.dispose);
      return (status, done.future);
    }

    Uint8List fill(String name, int length) {
      final random = Random(1);
      final bytes = Uint8List.fromList([for (var i = 0; i < length; i++) random.nextInt(256)]);
      File('${dir.path}/$name').writeAsBytesSync(bytes);
      return bytes;
    }

    test('a download is the whole file', () async {
      final bytes = fill('there', 12 * 1024 * 1024 + 17);
      final (status, done) = start(upload: false);
      expect(await done.timeout(const Duration(seconds: 30)), isTrue, reason: '${status.error}');
      expect(File('${dir.path}/here').readAsBytesSync(), bytes);
    });

    for (final upload in [false, true]) {
      test('${upload ? 'an upload' : 'a download'} cut off half way ends with an error', () async {
        fill(upload ? 'here' : 'there', 8 * 1024 * 1024);
        link.bytesPerSecond = 2 * 1024 * 1024;
        final (status, done) = start(upload: upload);
        await waitUntilCondition(() => (upload ? link.up : link.down) > 1024 * 1024);
        link.cut();
        expect(await done.timeout(const Duration(seconds: 25)), isFalse);
        expect(status.error, isNotNull);
        // Nothing under the name it was to have.
        expect(File('${dir.path}/${upload ? 'there' : 'here'}').existsSync(), isFalse);
      });
    }

    test('a forwarded download that is given up is not sent to its end', () async {
      const size = 64 * 1024 * 1024;
      final web = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(web.close);
      final served = Completer<void>();
      web.listen((socket) {
        socket.listen((_) {}, onError: (_) {});
        socket.add(Uint8List(size));
        unawaited(socket.close().then((_) {}, onError: (_) {}).whenComplete(served.complete));
      });
      link.bytesPerSecond = 16 * 1024 * 1024;

      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serversProvider);
      final forward = PortForwardConfig(
        id: 'f',
        serverId: spi.id,
        name: 'web',
        type: PortForwardType.local,
        localHost: '127.0.0.1',
        localPort: await pickFreeLoopbackPort(),
        remoteHost: '127.0.0.1',
        remotePort: web.port,
      );
      Stores.portForward.put(forward);
      final notifier = container.read(portForwardProvider(spi.id).notifier);
      await notifier.startForward(forward.id);
      addTearDown(() => notifier.stopForward(forward.id));

      final browser = await Socket.connect('127.0.0.1', forward.localPort);
      var read = 0;
      final enough = Completer<void>();
      browser.listen((data) {
        read += data.length;
        if (read > 1024 * 1024 && !enough.isCompleted) enough.complete();
      }, onError: (_) {});
      await enough.future.timeout(const Duration(seconds: 15));
      browser.destroy();
      await served.future.timeout(const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final sent = link.down;
      expect(sent, lessThan(size ~/ 2));
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(link.down - sent, lessThan(256 * 1024));
    });
  });
}
