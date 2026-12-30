import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/terminal/shell_backend.dart';
import 'package:server_box/data/terminal/monitor_terminal.dart';

class _RealHttp extends HttpOverrides {}

void main() {
  test(
    'MonitorShellSession implements PausableShell, propagates pause/resume to socket, and suspends watchdog while paused',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = <WebSocket>[];
      final peerReady = Completer<WebSocket>();
      var connects = 0;

      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        accepted.add(ws);
        connects++;
        ws.listen((frame) {
          if (frame is String) {
            final msg = jsonDecode(frame) as Map<String, dynamic>;
            if (msg['type'] == 'open' || msg['type'] == 'attach') {
              ws.add(
                jsonEncode({
                  'type': 'ready',
                  'session': 'test-handle',
                  'since': msg['since'] ?? 0,
                }),
              );
              if (!peerReady.isCompleted) peerReady.complete(ws);
            }
          }
        });
      });

      final session = await MonitorShellSession.openForTest(
        openSocket: () => WebSocket.connect('ws://127.0.0.1:${server.port}'),
        deadLink: const Duration(milliseconds: 120),
      );

      try {
        expect(session, isA<PausableShell>());
        final peer = await peerReady.future.timeout(const Duration(seconds: 5));

        final received = <String>[];
        final gotFirst = Completer<void>();
        final gotSecond = Completer<void>();
        final sub = session.stdout.listen((bytes) {
          final text = utf8.decode(bytes);
          received.add(text);
          if (text == 'first' && !gotFirst.isCompleted) gotFirst.complete();
          if (text == 'second' && !gotSecond.isCompleted) gotSecond.complete();
        });

        peer.add(utf8.encode('first'));
        await gotFirst.future.timeout(const Duration(seconds: 5));
        expect(session.isSocketPausedForTest, isFalse);

        // Pausing stdout pauses the underlying WebSocket subscription and
        // suspends the heartbeat watchdog so no spurious reconnect occurs.
        sub.pause();
        expect(session.isSocketPausedForTest, isTrue);

        peer.add(utf8.encode('second'));
        // Wait well past deadLink (120ms) while paused: must NOT disconnect or
        // deliver 'second' until resumed.
        await Future<void>.delayed(const Duration(milliseconds: 260));
        expect(connects, 1);
        expect(received, ['first']);

        // Resuming delivers buffered output cleanly without reconnect.
        sub.resume();
        expect(session.isSocketPausedForTest, isFalse);
        await gotSecond.future.timeout(const Duration(seconds: 5));
        expect(connects, 1);
        expect(received, ['first', 'second']);

        await sub.cancel();
      } finally {
        session.close();
        for (final ws in accepted) {
          await ws.close();
        }
        await server.close(force: true);
      }
    }, _RealHttp()),
  );

  test(
    'MonitorShellSession reconnects cleanly while stdout is paused and re-pauses after ready',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = <WebSocket>[];
      final secondReady = Completer<WebSocket>();
      var connects = 0;

      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        accepted.add(ws);
        final idx = ++connects;
        ws.listen((frame) {
          if (frame is String) {
            final msg = jsonDecode(frame) as Map<String, dynamic>;
            if (msg['type'] == 'open' || msg['type'] == 'attach') {
              ws.add(
                jsonEncode({
                  'type': 'ready',
                  'session': 'test-handle',
                  'since': msg['since'] ?? 0,
                }),
              );
              if (idx == 2 && !secondReady.isCompleted) {
                secondReady.complete(ws);
              }
            }
          }
        });
      });

      final session = await MonitorShellSession.openForTest(
        openSocket: () => WebSocket.connect('ws://127.0.0.1:${server.port}'),
      );

      try {
        final received = <String>[];
        final gotAfter = Completer<void>();
        final sub = session.stdout.listen((bytes) {
          final text = utf8.decode(bytes);
          received.add(text);
          if (text == 'after-reconnect' && !gotAfter.isCompleted) {
            gotAfter.complete();
          }
        });

        // Close the first socket and wait until the client has observed the
        // disconnect and paused state can apply after reconnect `ready`.
        final firstClosed = Completer<void>();
        unawaited(accepted.first.done.then((_) => firstClosed.complete()));
        await accepted.first.close();
        await firstClosed.future.timeout(const Duration(seconds: 5));
        // Let the client's onDone callback enter reconnect backoff before
        // pausing stdout.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        sub.pause();

        // Reconnect must still receive `ready` even though stdout is paused,
        // and then re-pause the new WebSocket subscription.
        final peer2 = await secondReady.future.timeout(
          const Duration(seconds: 5),
        );
        final pauseDeadline = DateTime.now().add(const Duration(seconds: 5));
        while (!session.isSocketPausedForTest &&
            DateTime.now().isBefore(pauseDeadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(session.isSocketPausedForTest, isTrue);

        peer2.add(utf8.encode('after-reconnect'));
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(received, isEmpty);

        sub.resume();
        expect(session.isSocketPausedForTest, isFalse);
        await gotAfter.future.timeout(const Duration(seconds: 5));
        expect(received, ['after-reconnect']);

        await sub.cancel();
      } finally {
        session.close();
        for (final ws in accepted) {
          await ws.close();
        }
        await server.close(force: true);
      }
    }, _RealHttp()),
  );
}
