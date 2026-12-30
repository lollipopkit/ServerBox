import 'dart:async';
import 'dart:io';

import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/route_transport.dart';
import 'package:server_box/core/transport/tcp_connect.dart';
import 'package:server_box/data/res/default.dart';

/// Bridges any [RouteTransport] onto a loopback `dart:io` [Socket] pair so
/// APIs requiring a native [Socket] (`HttpClient.connectionFactory`,
/// `SecureSocket.secure`, `ServerTcpDialer.connect`) work over arbitrary route
/// chains (SSH `direct-tcpip`, Monitor relay, SOCKS5/HTTP proxy, Tailscale)
/// without duplicating loopback bridge logic (#2107).
///
/// Security & flow-control invariants:
/// - Binds exclusively to `127.0.0.1:0` and verifies `far.remoteAddress` is
///   loopback and `far.remotePort == near.port`, rejecting any stray local
///   connection, then closes the listener immediately.
/// - Enables `tcpNoDelay` on both sockets.
/// - Applies 256 KiB high-water flush backpressure on both directions.
/// - Propagates half-close (`transport.closeWrite()` / `far.close()`) when
///   supported, and tears down both sides idempotently via [abort].
abstract final class LoopbackSocketBridge {
  static const _highWaterBytes = 256 * 1024;

  /// Bridges [transport] to a `dart:io` [Socket] plus an [abort] callback that
  /// immediately destroys both the loopback peer and [transport] (for example
  /// if TLS handshake or connection setup times out or is cancelled).
  ///
  /// When [keepReadingOnLocalEof] is true and [transport.halfClose] is false,
  /// local write-side EOF leaves the inbound read direction open until the
  /// remote peer finishes instead of tearing down both directions immediately
  /// (used for legacy Monitor relays without `stream_half_close`).
  static Future<({Socket socket, void Function() abort})> bridge(
    RouteTransport transport, {
    Duration timeout = kConnectTimeout,
    DialCancel? cancel,
    bool keepReadingOnLocalEof = false,
  }) async {
    if (cancel != null && cancel.isCancelled) {
      transport.destroy();
      throw const DialCancelledException();
    }

    ServerSocket? listener;
    StreamIterator<Socket>? accepted;
    Socket? near;
    Socket? far;
    void Function()? cancelDispose;

    try {
      final deadline = DateTime.now().add(timeout);
      Duration remaining() {
        final left = deadline.difference(DateTime.now());
        return left.isNegative ? Duration.zero : left;
      }

      listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      accepted = StreamIterator(listener);
      final firstAccept = accepted.moveNext()..ignore();

      cancelDispose = cancel?.listen(() {
        near?.destroy();
        far?.destroy();
        transport.destroy();
        unawaited(accepted?.cancel());
        unawaited(listener?.close());
      });

      near = await connectTcpSocket(
        InternetAddress.loopbackIPv4,
        listener.port,
        timeout: remaining(),
      );
      if (cancel != null && cancel.isCancelled) {
        throw const DialCancelledException();
      }
      var next = firstAccept;
      while (far == null) {
        if (!await next.timeout(remaining())) {
          if (cancel != null && cancel.isCancelled) {
            throw const DialCancelledException();
          }
          throw const SocketException('Loopback bridge listener closed');
        }
        final candidate = accepted.current;
        if (candidate.remoteAddress.isLoopback &&
            candidate.remotePort == near.port) {
          far = candidate;
        } else {
          candidate.destroy();
          next = accepted.moveNext()..ignore();
        }
      }
      await accepted.cancel();
      accepted = null;
      await listener.close();
      listener = null;
      if (cancel != null && cancel.isCancelled) {
        throw const DialCancelledException();
      }
    } catch (_) {
      cancelDispose?.call();
      try {
        await accepted?.cancel();
      } catch (_) {}
      try {
        await listener?.close();
      } catch (_) {}
      near?.destroy();
      far?.destroy();
      transport.destroy();
      rethrow;
    }

    cancelDispose?.call();
    try {
      near.setOption(SocketOption.tcpNoDelay, true);
      far.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final bridgedFar = far;
    var tornDown = false;
    var transportTornDown = false;
    var farClosedWrite = false;
    var transportClosedWrite = false;
    var transportDone = false;
    StreamSubscription<List<int>>? farSub;
    StreamSubscription<List<int>>? transportSub;
    Timer? farDrainGraceTimer;

    void releaseTransport() {
      if (transportTornDown) return;
      transportTornDown = true;
      unawaited(transportSub?.cancel());
      transport.destroy();
    }

    void teardown() {
      if (tornDown) return;
      tornDown = true;
      farDrainGraceTimer?.cancel();
      farDrainGraceTimer = null;
      unawaited(farSub?.cancel());
      releaseTransport();
      bridgedFar.destroy();
    }

    void maybeDone() {
      if (farClosedWrite && transportClosedWrite) {
        teardown();
        return;
      }
      // When the remote transport has ended and we already sent FIN to `near`
      // (`farClosedWrite`), release the remote transport immediately but keep
      // draining `farSub` until `near` finishes reading and closes its write
      // side (bounded by a short grace timer). Calling `bridgedFar.destroy()`
      // while `near` still has unread bytes or pending writes would emit a TCP
      // RST that truncates the response in `near`'s receive buffer.
      if (farClosedWrite && transportDone) {
        releaseTransport();
        if (farSub?.isPaused ?? false) farSub?.resume();
        farDrainGraceTimer ??= Timer(const Duration(seconds: 5), teardown);
      }
    }

    // Pump: loopback `far` -> `transport.sink` (with backpressure).
    var pendingToTransport = 0;
    farSub = bridgedFar.listen(
      (chunk) {
        if (tornDown || transportTornDown) return;
        try {
          transport.sink.add(chunk);
        } catch (_) {
          teardown();
          return;
        }
        pendingToTransport += chunk.length;
        if (pendingToTransport >= _highWaterBytes) {
          pendingToTransport = 0;
          farSub?.pause();
          unawaited(
            transport.flush().then<void>(
              (_) {
                if (!tornDown) farSub?.resume();
              },
              onError: (Object _) => teardown(),
            ),
          );
        }
      },
      onError: (_) => teardown(),
      onDone: () {
        if (tornDown) return;
        if (transportTornDown) {
          transportClosedWrite = true;
          maybeDone();
        } else if (transport.halfClose) {
          unawaited(
            transport.closeWrite().then<void>(
              (_) {
                transportClosedWrite = true;
                maybeDone();
              },
              onError: (Object _) => teardown(),
            ),
          );
        } else if (keepReadingOnLocalEof) {
          unawaited(
            transport.sink.close().then<void>(
              (_) {
                transportClosedWrite = true;
                maybeDone();
              },
              onError: (Object _) => teardown(),
            ),
          );
        } else {
          teardown();
        }
      },
      cancelOnError: true,
    );

    // Pump: `transport.stream` -> loopback `far` (with backpressure).
    var pendingToFar = 0;
    transportSub = transport.stream.listen(
      (chunk) {
        if (tornDown) return;
        try {
          bridgedFar.add(chunk);
        } catch (_) {
          teardown();
          return;
        }
        pendingToFar += chunk.length;
        if (pendingToFar >= _highWaterBytes) {
          pendingToFar = 0;
          transportSub?.pause();
          unawaited(
            bridgedFar.flush().then<void>(
              (_) {
                if (!tornDown) transportSub?.resume();
              },
              onError: (Object _) => teardown(),
            ),
          );
        }
      },
      onError: (_) => teardown(),
      onDone: () {
        if (tornDown) return;
        unawaited(
          bridgedFar.close().then<void>(
            (_) {
              farClosedWrite = true;
              maybeDone();
            },
            onError: (Object _) => teardown(),
          ),
        );
      },
      cancelOnError: true,
    );

    unawaited(
      transport.done.then<void>(
        (_) {
          if (tornDown) return;
          transportDone = true;
          maybeDone();
        },
        onError: (Object _) => teardown(),
      ),
    );
    unawaited(bridgedFar.done.catchError((Object _) => teardown()));

    return (socket: near, abort: teardown);
  }

  /// Wraps an asynchronous [openTransport] call into a `dart:io`
  /// [ConnectionTask] suitable for `HttpClient.connectionFactory`.
  static ConnectionTask<Socket> startConnect(
    Future<RouteTransport> Function(DialCancel cancel) openTransport, {
    Duration bridgeTimeout = kConnectTimeout,
    DialCancel? parentCancel,
  }) {
    final cancel = DialCancel.child(parentCancel);
    void Function()? abortBridged;

    final socketFuture = () async {
      try {
        final transport = await raceCancel(
          openTransport(cancel),
          cancel,
          onLateComplete: (t) => t.destroy(),
        );
        if (cancel.isCancelled) {
          transport.destroy();
          throw const DialCancelledException();
        }
        final bridged = await bridge(
          transport,
          timeout: bridgeTimeout,
          cancel: cancel,
        );
        abortBridged = bridged.abort;
        if (cancel.isCancelled) {
          bridged.abort();
          bridged.socket.destroy();
          throw const DialCancelledException();
        }
        return bridged.socket;
      } finally {
        cancel.detach();
      }
    }()..ignore();

    return ConnectionTask.fromSocket(
      socketFuture,
      () {
        cancel.cancel();
        abortBridged?.call();
      },
    );
  }
}
