import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/loopback_bridge.dart';
import 'package:server_box/core/transport/route_transport.dart';

final class _FakeRouteTransport implements RouteTransport {
  _FakeRouteTransport({this.halfClose = true});

  final _inbound = StreamController<Uint8List>();
  final _outbound = StreamController<List<int>>();
  final _done = Completer<void>();

  final List<int> writtenBytes = [];
  var writeClosed = false;
  var closeWriteCalled = false;
  var sinkClosed = false;
  var destroyed = false;

  late final _sinkSub = _outbound.stream.listen(
    writtenBytes.addAll,
    onDone: () {
      sinkClosed = true;
    },
  );

  void ensureListening() {
    _sinkSub;
  }

  void pushInbound(String text) {
    if (!_inbound.isClosed) {
      _inbound.add(Uint8List.fromList(utf8.encode(text)));
    }
  }

  Future<void> finishInbound() async {
    if (!_inbound.isClosed) {
      await _inbound.close();
    }
  }

  void completeDone([Object? error]) {
    if (_done.isCompleted) return;
    if (error != null) {
      _done.completeError(error);
    } else {
      _done.complete();
    }
  }

  @override
  final bool halfClose;

  @override
  String? get remoteIp => '203.0.113.10';

  @override
  Stream<Uint8List> get stream => _inbound.stream;

  @override
  StreamSink<List<int>> get sink => _outbound.sink;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> closeWrite() async {
    closeWriteCalled = true;
    writeClosed = true;
    if (!_outbound.isClosed) {
      await _outbound.close();
    }
  }

  @override
  Future<void> flush() async {}

  @override
  void destroy() {
    destroyed = true;
    if (!_done.isCompleted) _done.complete();
    if (!_inbound.isClosed) unawaited(_inbound.close());
    if (!_outbound.isClosed) unawaited(_outbound.close());
  }
}

void main() {
  group('LoopbackSocketBridge', () {
    test('relays bytes bidirectionally and propagates half-close', () async {
      final transport = _FakeRouteTransport(halfClose: true)..ensureListening();
      final bridged = await LoopbackSocketBridge.bridge(transport);
      final sock = bridged.socket;

      final received = <int>[];
      final sockDone = Completer<void>();
      sock.listen(
        received.addAll,
        onDone: () {
          if (!sockDone.isCompleted) sockDone.complete();
        },
      );

      sock.add(utf8.encode('hello-remote'));
      await sock.flush();
      await sock.close(); // half-close write direction

      // Wait briefly for loopback to deliver outbound bytes + EOF.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(utf8.decode(transport.writtenBytes), 'hello-remote');
      expect(transport.writeClosed, isTrue);
      expect(
        transport.destroyed,
        isFalse,
        reason: 'half-close must keep inbound read open until peer finishes',
      );

      transport.pushInbound('reply-after-eof');
      await transport.finishInbound();

      await sockDone.future.timeout(const Duration(seconds: 2));
      expect(utf8.decode(received), 'reply-after-eof');
    });

    test('tears down non-half-close transport when loopback socket closes write', () async {
      final transport = _FakeRouteTransport(halfClose: false)..ensureListening();
      final bridged = await LoopbackSocketBridge.bridge(transport);
      final sock = bridged.socket;
      sock.listen((_) {});

      await sock.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(transport.destroyed, isTrue);
    });

    test('keepReadingOnLocalEof preserves inbound stream on non-half-close transport without calling closeWrite', () async {
      final transport = _FakeRouteTransport(halfClose: false)..ensureListening();
      final bridged = await LoopbackSocketBridge.bridge(
        transport,
        keepReadingOnLocalEof: true,
      );
      final sock = bridged.socket;

      final received = <int>[];
      final sockDone = Completer<void>();
      sock.listen(
        received.addAll,
        onDone: () {
          if (!sockDone.isCompleted) sockDone.complete();
        },
      );

      sock.add(utf8.encode('legacy-request'));
      await sock.flush();
      await sock.close();

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(utf8.decode(transport.writtenBytes), 'legacy-request');
      expect(transport.closeWriteCalled, isFalse);
      expect(transport.sinkClosed, isTrue);
      expect(transport.destroyed, isFalse);

      transport.pushInbound('legacy-reply');
      await transport.finishInbound();

      await sockDone.future.timeout(const Duration(seconds: 2));
      expect(utf8.decode(received), 'legacy-reply');
      expect(transport.destroyed, isTrue);
    });

    test('remote transport.done error tears down bridge and closes local socket', () async {
      final transport = _FakeRouteTransport(halfClose: true)..ensureListening();
      final bridged = await LoopbackSocketBridge.bridge(transport);
      final sock = bridged.socket;

      final sockDone = Completer<void>();
      sock.listen(
        (_) {},
        onError: (_) {},
        onDone: () {
          if (!sockDone.isCompleted) sockDone.complete();
        },
      );

      transport.completeDone(StateError('remote transport aborted'));

      await sockDone.future.timeout(const Duration(seconds: 2));
      expect(transport.destroyed, isTrue);
    });

    test('remote transport.done normal completion tears down once inbound finishes even when local write stays open', () async {
      final transport = _FakeRouteTransport(halfClose: true)..ensureListening();
      final bridged = await LoopbackSocketBridge.bridge(transport);
      final sock = bridged.socket;

      final received = <int>[];
      final sockDone = Completer<void>();
      sock.listen(
        received.addAll,
        onDone: () {
          if (!sockDone.isCompleted) sockDone.complete();
        },
      );

      // Completing transport.done while remote is still streaming must not cut
      // off pending inbound bytes.
      transport.pushInbound('final-payload');
      transport.completeDone();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(transport.destroyed, isFalse);

      await transport.finishInbound();
      await sockDone.future.timeout(const Duration(seconds: 2));
      expect(utf8.decode(received), 'final-payload');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(transport.destroyed, isTrue);
    });

    test('abort destroys underlying transport immediately and is idempotent', () async {
      final transport = _FakeRouteTransport()..ensureListening();
      final bridged = await LoopbackSocketBridge.bridge(transport);
      bridged.socket.listen((_) {});

      bridged.abort();
      bridged.abort();
      expect(transport.destroyed, isTrue);
    });

    test('pre-cancelled DialCancel destroys transport and throws DialCancelledException', () async {
      final transport = _FakeRouteTransport()..ensureListening();
      final cancel = DialCancel()..cancel();

      await expectLater(
        LoopbackSocketBridge.bridge(transport, cancel: cancel),
        throwsA(isA<DialCancelledException>()),
      );
      expect(transport.destroyed, isTrue);
    });

    test('startConnect cancellation settles immediately and destroys late transport', () async {
      final openerCompleter = Completer<RouteTransport>();
      final task = LoopbackSocketBridge.startConnect(
        (_) => openerCompleter.future,
      );

      task.cancel();
      await expectLater(
        task.socket.timeout(const Duration(seconds: 2)),
        throwsA(isA<DialCancelledException>()),
      );

      final lateTransport = _FakeRouteTransport()..ensureListening();
      openerCompleter.complete(lateTransport);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(lateTransport.destroyed, isTrue);
    });
  });
}
