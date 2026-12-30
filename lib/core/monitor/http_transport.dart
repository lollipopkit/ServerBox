import 'dart:async';

import 'package:dio/dio.dart';

/// Narrow authenticated HTTP transport primitives exposed by
/// `MonitorHttpClient` for domain endpoint mixins and extensions.
///
/// Every method handles session sign-in, single-flight 401 token refresh,
/// protocol headers, TLS pinning, and mapping transport/HTTP errors to
/// `MonitorHttpErr` without exposing the underlying `Dio` instance.
abstract class MonitorHttpTransport {
  const MonitorHttpTransport();

  /// The agent's address without a trailing slash, which a proxy without a
  /// host of its own shares.
  Uri get agentUri;

  /// Sends an authenticated `GET` expecting a JSON object body.
  Future<Map<String, dynamic>> getObject(
    String path, {
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? receiveTimeout,
  });

  /// Sends an authenticated `POST` expecting a JSON object body.
  Future<Map<String, dynamic>> postObject(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? sendTimeout,
    Duration? receiveTimeout,
  });

  /// Sends an authenticated `PUT` expecting a JSON object body.
  Future<Map<String, dynamic>> putObject(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? sendTimeout,
    Duration? receiveTimeout,
  });

  /// Sends an authenticated `GET` and returns the raw response.
  ///
  /// Used for endpoints that answer with a bare JSON array or preserve
  /// structured non-2xx status codes via [validateStatus].
  Future<Response<dynamic>> getRaw(
    String path, {
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    bool Function(int? status)? validateStatus,
  });

  /// Sends an authenticated request with [method] and returns the raw
  /// response, preserving structured status codes accepted by [validateStatus].
  ///
  /// Status codes `401` and `426` are never swallowed by [validateStatus] so
  /// auth retry and protocol-upgrade handling stay enforced by the transport.
  Future<Response<dynamic>> requestRaw(
    String method,
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    bool Function(int? status)? validateStatus,
  });

  /// Sends an authenticated `POST` whose successful response carries no body.
  Future<void> postVoid(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  });

  /// Sends an authenticated `PUT` whose successful response carries no body.
  Future<void> putVoid(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  });

  /// Sends an authenticated `DELETE` request.
  Future<void> delete(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
  });

  /// Opens an authenticated streaming `GET` body as a byte stream.
  ///
  /// Stream errors after headers arrive are mapped to `MonitorHttpErr` (or
  /// `MonitorHttpErrType.cancelled` once [cancelToken] fires).
  Future<Stream<List<int>>> openByteStream(
    String path, {
    Map<String, dynamic>? query,
    CancelToken? cancelToken,
    Duration? receiveTimeout,
  });

  /// Streams a request body opened by [open] with stall detection and 401 retry.
  ///
  /// Passing [open] as a factory lets the transport open a fresh stream if the
  /// token expires and the upload has to retry after re-signing in.
  Future<Object?> uploadStream(
    String method,
    String path,
    Stream<List<int>> Function() open, {
    Map<String, Object?>? query,
    int? size,
    String type = 'application/octet-stream',
    CancelToken? cancelToken,
    Duration? idleTimeout,
  });
}
