import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/service/in_flight_work.dart';
import 'package:server_box/core/service/port_forward_keep_alive.dart';
import 'package:server_box/core/ssh/local_tunnel.dart';
import 'package:server_box/data/res/misc.dart';
import 'package:server_box/data/terminal/session_manager.dart';

typedef _IosSyncCall = ({
  bool active,
  String title,
  String subtitle,
  int transferredBytes,
});

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const mainChannel = MethodChannel('${Miscs.pkgName}/main_chan');

  late List<_IosSyncCall> iosCalls;
  late DateTime now;

  setUp(() {
    TermSessionManager.reset();
    PortForwardKeepAlive.reset();
    iosCalls = [];
    now = DateTime(2026, 12, 29, 12, 0, 0);
    TermSessionManager.push = () async {};
    PortForwardKeepAlive.clock = () => now;
    PortForwardKeepAlive.iosBgTaskSync = ({
      required active,
      required title,
      required subtitle,
      required transferredBytes,
    }) async {
      iosCalls.add((
        active: active,
        title: title,
        subtitle: subtitle,
        transferredBytes: transferredBytes,
      ));
    };
  });

  tearDown(() {
    PortForwardKeepAlive.reset();
    TermSessionManager.reset();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(mainChannel, null);
  });

  test('active port forwards hold Android FGS keep-alive, InFlightWork, and iOS BGContinuedProcessingTask', () {
    expect(TermSessionManager.serviceWantedForTesting, isFalse);
    expect(TermSessionManager.keepAliveWantedForTesting, isFalse);
    expect(InFlightWork.holds, 0);

    var stoppedFirst = false;
    final releaseFirst = PortForwardKeepAlive.register(
      key: 'srv1:pf1',
      serverId: 'srv1',
      serverName: 'Prod',
      name: 'web',
      displayAddr: 'localhost:8080 → 127.0.0.1:80',
      stop: () => stoppedFirst = true,
    );

    expect(PortForwardKeepAlive.activeCount, 1);
    expect(TermSessionManager.serviceWantedForTesting, isTrue);
    expect(TermSessionManager.keepAliveWantedForTesting, isTrue);
    expect(InFlightWork.holds, 1);

    final payload1 =
        jsonDecode(TermSessionManager.buildAndroidPayload()) as Map<String, dynamic>;
    expect(payload1['keepAlive'], isTrue);
    final sessions1 = payload1['sessions'] as List<dynamic>;
    expect(sessions1, hasLength(1));
    expect(sessions1.single['id'], 'pf:srv1:pf1');
    expect(sessions1.single['title'], 'Prod · web');
    expect(sessions1.single['program'], 'localhost:8080 → 127.0.0.1:80');

    expect(iosCalls, hasLength(1));
    expect(iosCalls.last.active, isTrue);
    expect(iosCalls.last.title, contains('web'));
    expect(iosCalls.last.subtitle, 'localhost:8080 → 127.0.0.1:80');
    expect(iosCalls.last.transferredBytes, 0);

    // Adding a second forward reuses the single InFlightWork hold and shows both.
    final releaseSecond = PortForwardKeepAlive.register(
      key: 'srv2:pf2',
      serverId: 'srv2',
      serverName: 'Dev',
      name: 'socks',
      displayAddr: 'localhost:1080 (SOCKS5)',
      stop: () {},
    );
    expect(PortForwardKeepAlive.activeCount, 2);
    expect(InFlightWork.holds, 1);
    final payload2 =
        jsonDecode(TermSessionManager.buildAndroidPayload()) as Map<String, dynamic>;
    expect(payload2['sessions'] as List<dynamic>, hasLength(2));
    expect(iosCalls.last.title, contains('(2)'));

    // Server rename updates active notification and iOS subtitle metadata.
    PortForwardKeepAlive.updateServerName('srv1', 'Prod-EU');
    expect(TermSessionManager.portForwards['srv1:pf1']?.notificationTitle, 'Prod-EU · web');
    expect(iosCalls.last.subtitle, contains('Prod-EU · web'));

    // Releasing the first keeps keep-alive active until the second also ends.
    releaseFirst();
    releaseFirst(); // Idempotent.
    expect(stoppedFirst, isFalse);
    expect(PortForwardKeepAlive.activeCount, 1);
    expect(TermSessionManager.serviceWantedForTesting, isTrue);
    expect(InFlightWork.holds, 1);

    releaseSecond();
    expect(PortForwardKeepAlive.activeCount, 0);
    expect(TermSessionManager.serviceWantedForTesting, isFalse);
    expect(TermSessionManager.keepAliveWantedForTesting, isFalse);
    expect(InFlightWork.holds, 0);
    expect(iosCalls.last.active, isFalse);
    expect(iosCalls.last.transferredBytes, 0);
  });

  test('superseded activation release does not unregister a newer forward with the same key', () {
    final oldRelease = PortForwardKeepAlive.register(
      key: 'srv1:pf1',
      serverId: 'srv1',
      serverName: 'Prod',
      name: 'web',
      displayAddr: 'localhost:8080 → 127.0.0.1:80',
      stop: () {},
    );
    final newRelease = PortForwardKeepAlive.register(
      key: 'srv1:pf1',
      serverId: 'srv1',
      serverName: 'Prod',
      name: 'web',
      displayAddr: 'localhost:8081 → 127.0.0.1:80',
      stop: () {},
    );

    oldRelease();
    expect(PortForwardKeepAlive.activeCount, 1);
    expect(InFlightWork.holds, 1);
    expect(
      TermSessionManager.portForwards['srv1:pf1']?.displayAddr,
      'localhost:8081 → 127.0.0.1:80',
    );

    newRelease();
    expect(PortForwardKeepAlive.activeCount, 0);
    expect(InFlightWork.holds, 0);
  });

  test('Android Stop All disconnects re-entrantly without restarting service and isolates errors', () async {
    var termDisconnected = false;
    var secondForwardStopped = false;
    final observedServiceWantedOnPush = <bool>[];
    TermSessionManager.push = () async {
      observedServiceWantedOnPush.add(TermSessionManager.serviceWantedForTesting);
    };

    late VoidCallback releaseFirst;
    releaseFirst = PortForwardKeepAlive.register(
      key: 'srv1:pf1',
      serverId: 'srv1',
      serverName: 'Prod',
      name: 'db',
      displayAddr: 'localhost:5432 → 127.0.0.1:5432',
      stop: () => throw StateError('boom'),
    );
    PortForwardKeepAlive.register(
      key: 'srv1:pf2',
      serverId: 'srv1',
      serverName: 'Prod',
      name: 'web',
      displayAddr: 'localhost:8080 → 127.0.0.1:80',
      stop: () => secondForwardStopped = true,
    );
    TermSessionManager.add(
      id: 'term1',
      title: 'Prod',
      serverId: 'srv1',
      startTimeMs: 1000,
      disconnect: () {
        termDisconnected = true;
        // Re-entrantly remove session + forward while Stop All is in progress.
        TermSessionManager.remove('term1');
        releaseFirst();
      },
    );
    TermSessionManager.setBackgrounded(true);
    await pumpEventQueue();
    observedServiceWantedOnPush.clear();

    TermSessionManager.stopAllConnections();
    await pumpEventQueue();

    expect(termDisconnected, isTrue);
    expect(secondForwardStopped, isTrue);
    expect(PortForwardKeepAlive.activeCount, 0);
    expect(TermSessionManager.portForwards, isEmpty);
    expect(TermSessionManager.serviceWantedForTesting, isFalse);
    expect(InFlightWork.holds, 0);
    expect(iosCalls.last.active, isFalse);
    // Re-entrant callbacks must never observe serviceWanted == true during Stop All.
    expect(observedServiceWantedOnPush, everyElement(isFalse));
  });

  test('iOS BGContinuedProcessingTask cancel stops all active forwards without disconnecting terminals and isolates errors', () {
    var termDisconnected = false;
    var secondStopped = false;

    TermSessionManager.add(
      id: 'term1',
      title: 'Prod',
      serverId: 'srv1',
      startTimeMs: 1000,
      disconnect: () => termDisconnected = true,
    );
    PortForwardKeepAlive.register(
      key: 'srv1:pf1',
      serverId: 'srv1',
      serverName: 'Prod',
      name: 'broken',
      displayAddr: 'localhost:8080 → 127.0.0.1:80',
      stop: () => throw StateError('stop failed'),
    );
    PortForwardKeepAlive.register(
      key: 'srv1:pf2',
      serverId: 'srv1',
      serverName: 'Prod',
      name: 'web',
      displayAddr: 'localhost:8081 → 127.0.0.1:81',
      stop: () => secondStopped = true,
    );

    PortForwardKeepAlive.stopAll();

    expect(termDisconnected, isFalse);
    expect(secondStopped, isTrue);
    expect(PortForwardKeepAlive.activeCount, 0);
    expect(TermSessionManager.portForwards, isEmpty);
    expect(InFlightWork.holds, 0);
    expect(iosCalls.last.active, isFalse);
  });

  test('registerPending tracks in-flight starts without activating keep-alive and cancels them on stopAll', () {
    var cancelledA = 0;
    var cancelledB = 0;
    final releaseA = PortForwardKeepAlive.registerPending(() => cancelledA++);
    final releaseB = PortForwardKeepAlive.registerPending(() => cancelledB++);

    // Pending starts must not activate keep-alive, FGS, or iOS bg tasks yet.
    expect(PortForwardKeepAlive.hasActive, isFalse);
    expect(InFlightWork.holds, 0);
    expect(TermSessionManager.serviceWantedForTesting, isFalse);
    expect(iosCalls, isEmpty);

    // Releasing A (idempotently) removes it before stopAll.
    releaseA();
    releaseA();

    PortForwardKeepAlive.stopAll();
    expect(cancelledA, 0);
    expect(cancelledB, 1);

    // Subsequent stopAll and late releaseB are no-ops.
    PortForwardKeepAlive.stopAll();
    releaseB();
    expect(cancelledB, 1);
  });

  test('TermSessionManager.stopAllConnections cancels pending port-forward starts via detach hook', () {
    var cancelled = 0;
    PortForwardKeepAlive.registerPending(() => cancelled++);

    TermSessionManager.stopAllConnections();
    expect(cancelled, 1);

    // Calling again is a no-op because pending starts were detached.
    TermSessionManager.stopAllConnections();
    expect(cancelled, 1);
  });

  test('MethodChans.registerHandler dispatches portForwardBgCancelled to callback', () async {
    var cancelled = false;
    MethodChans.registerHandler(onPortForwardBgCancelled: () => cancelled = true);

    final codec = const StandardMethodCodec();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      mainChannel.name,
      codec.encodeMethodCall(const MethodCall('portForwardBgCancelled')),
      (_) {},
    );

    expect(cancelled, isTrue);
  });

  test('recordBytes throttles with fakeAsync, handles clock rollback and invalid inputs, and cancels pending timer on release', () {
    fakeAsync((async) {
      final base = DateTime(2026, 12, 29, 12, 0, 0);
      var clockOffset = Duration.zero;
      PortForwardKeepAlive.clock = () => base.add(async.elapsed).add(clockOffset);

      // No active forwards or non-positive bytes are ignored.
      PortForwardKeepAlive.recordBytes(1024);
      expect(PortForwardKeepAlive.transferredBytes, 0);
      expect(iosCalls, isEmpty);

      final release = PortForwardKeepAlive.register(
        key: 'srv1:pf1',
        serverId: 'srv1',
        serverName: 'Prod',
        name: 'web',
        displayAddr: 'localhost:8080 → 127.0.0.1:80',
        stop: () {},
      );
      expect(iosCalls, hasLength(1));

      PortForwardKeepAlive.recordBytes(0);
      PortForwardKeepAlive.recordBytes(-10);
      expect(PortForwardKeepAlive.transferredBytes, 0);

      // Burst right after registration must wait until the 1000ms throttle deadline.
      PortForwardKeepAlive.recordBytes(2048);
      PortForwardKeepAlive.recordBytes(4096);
      expect(PortForwardKeepAlive.transferredBytes, 6144);
      expect(iosCalls, hasLength(1));

      async.elapse(const Duration(milliseconds: 999));
      expect(iosCalls, hasLength(1));

      async.elapse(const Duration(milliseconds: 1));
      expect(iosCalls, hasLength(2));
      expect(iosCalls.last.transferredBytes, 6144);
      expect(iosCalls.last.subtitle, contains('6 KB'));

      // Clock rollback must sync immediately instead of wedging the throttle timer.
      clockOffset = const Duration(minutes: -5);
      PortForwardKeepAlive.recordBytes(1024);
      expect(iosCalls, hasLength(3));
      expect(iosCalls.last.transferredBytes, 7168);

      // Pending throttle timer is cancelled when the last forward releases.
      PortForwardKeepAlive.recordBytes(512);
      expect(iosCalls, hasLength(3));
      release();
      expect(iosCalls, hasLength(4));
      expect(iosCalls.last.active, isFalse);

      async.elapse(const Duration(seconds: 2));
      expect(iosCalls, hasLength(4));
    });
  });

  test('SshTunnelBridge reports bidirectional bytes and isolates throwing onBytes callbacks', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);

    final accepted = server.first;
    final client = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    addTearDown(client.destroy);
    final peer = await accepted;
    addTearDown(peer.destroy);

    final incomingFromChannel = StreamController<List<int>>();
    final outgoingToChannel = StreamController<List<int>>();
    final channel = _MemoryChannel(
      incomingFromChannel.stream,
      outgoingToChannel.sink,
      onClose: () async {
        await incomingFromChannel.close();
        await outgoingToChannel.close();
      },
    );

    var counted = 0;
    var callbacks = 0;
    final bridge = SshTunnelBridge(
      peer,
      channel,
      onBytes: (n) {
        counted += n;
        if (++callbacks == 1) throw StateError('telemetry error');
      },
    );
    final piping = bridge.pipe();

    final receivedOnClient = Completer<List<int>>();
    final clientChunks = <int>[];
    final clientSub = client.listen((data) {
      clientChunks.addAll(data);
      if (clientChunks.length >= 5 && !receivedOnClient.isCompleted) {
        receivedOnClient.complete(clientChunks);
      }
    });
    addTearDown(clientSub.cancel);

    final receivedOnChannel = Completer<List<int>>();
    final channelChunks = <int>[];
    final channelSub = outgoingToChannel.stream.listen((data) {
      channelChunks.addAll(data);
      if (channelChunks.length >= 4 && !receivedOnChannel.isCompleted) {
        receivedOnChannel.complete(channelChunks);
      }
    });
    addTearDown(channelSub.cancel);

    client.add([1, 2, 3, 4]);
    incomingFromChannel.add([5, 6, 7, 8, 9]);

    expect(
      await receivedOnChannel.future.timeout(const Duration(seconds: 2)),
      [1, 2, 3, 4],
    );
    expect(
      await receivedOnClient.future.timeout(const Duration(seconds: 2)),
      [5, 6, 7, 8, 9],
    );
    expect(counted, 9);

    await bridge.close();
    await piping;
  });
}

final class _MemoryChannel implements SshTunnelChannel {
  _MemoryChannel(this.stream, this.sink, {required this.onClose});

  @override
  final Stream<List<int>> stream;

  @override
  final StreamSink<List<int>> sink;

  final Future<void> Function() onClose;

  @override
  Future<void> close() => onClose();
}
