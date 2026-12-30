import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:server_box/core/ssh/direct_socket.dart';
import 'package:server_box/core/transport/half_close.dart';
import 'package:server_box/core/transport/route_transport.dart';

/// Adapts any [RouteTransport] to dartssh2's [SSHSocket] interface while
/// preserving [remoteIp] for Mosh peer extraction.
final class RouteTransportSshSocket implements SSHSocket {
  RouteTransportSshSocket(this.transport, {this.label});

  final RouteTransport transport;
  final String? label;

  /// Exact remote IP when backed by a direct TCP socket.
  String? get remoteIp => transport.remoteIp;

  @override
  Stream<Uint8List> get stream => transport.stream;

  @override
  StreamSink<List<int>> get sink => transport.sink;

  @override
  Future<void> get done => transport.done;

  @override
  Future<void> close() => transport.closeWrite();

  @override
  void destroy() => transport.destroy();

  @override
  Future<void> flush() => transport.flush();

  @override
  String toString() =>
      label ?? 'RouteTransportSshSocket(${remoteIp ?? 'tunneled'})';
}

/// [RouteTransport] backed by an existing [SSHSocket] (such as
/// `DirectSshSocket`, `SSHForwardChannel`, `TailscaleSocket`,
/// `ProxyCommandSocket`, or `OwningSocket`), with optional teardown callback
/// for releasing pooled hop leases.
///
/// Half-closes a [HalfClosableSshSocket] or an SSH channel (EOF); any other
/// socket closes both directions on [closeWrite].
final class SshSocketRouteTransport implements RouteTransport {
  SshSocketRouteTransport(
    this._socket, {
    String? remoteIp,
    this.onDestroy,
  }) : _remoteIp =
           remoteIp ??
           (_socket is DirectSshSocket
               ? _socket.remoteIp
               : _socket is RouteTransportSshSocket
               ? _socket.remoteIp
               : null) {
    if (onDestroy != null) {
      unawaited(
        _socket.done.whenComplete(_releaseOnce).catchError((_) {}),
      );
    }
  }

  final SSHSocket _socket;
  final String? _remoteIp;
  final void Function()? onDestroy;
  var _released = false;
  Future<void>? _writeCloseFuture;

  void _releaseOnce() {
    if (_released) return;
    _released = true;
    onDestroy?.call();
  }

  @override
  bool get halfClose =>
      _socket is HalfClosableSshSocket || _socket is SSHForwardChannel;

  @override
  String? get remoteIp => _remoteIp;

  @override
  Stream<Uint8List> get stream => _socket.stream;

  @override
  StreamSink<List<int>> get sink => _socket.sink;

  @override
  Future<void> get done => _socket.done;

  @override
  Future<void> closeWrite() => _writeCloseFuture ??= switch (_socket) {
    final HalfClosableSshSocket s => s.closeWrite(),
    // `SSHForwardChannel.close()` cancels its local stream consumer and fails
    // pending flush barriers immediately; flushing then closing `sink` drains
    // queued chunks through `_uploadLoop` before `SSH_MSG_CHANNEL_EOF`.
    final SSHForwardChannel s => _closeForwardWrite(s),
    final s => s.close(),
  };

  static Future<void> _closeForwardWrite(SSHForwardChannel channel) async {
    await channel.flush();
    await channel.sink.close();
  }

  @override
  Future<void> flush() => _socket.flush();

  @override
  void destroy() {
    try {
      _socket.destroy();
    } finally {
      _releaseOnce();
    }
  }
}
