import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:server_box/core/plugin/plugin_ffi_adapter.dart';
import 'package:server_box/core/plugin/plugin_http_policy.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Narrow bounded-download HTTP client exposed by [PluginService] to
/// [PluginCatalog] without leaking lifecycle disposal or guest fetch hooks.
abstract interface class PluginDownloadClient {
  Future<Uint8List> downloadFsba(String url);

  Future<Uint8List> downloadBounded(String url, {required int maxBytes});

  Future<({Uint8List bytes, Uri finalUri})> downloadBoundedWithUri(
    String url, {
    required int maxBytes,
    Duration timeout = const Duration(seconds: 30),
  });
}

/// Bounded streaming HTTP downloader and SSRF-hardened fetch client composed
/// inside [PluginService].
class PluginHttpFetcher implements PluginDownloadClient {
  static const maxPackageBytes = 20 * 1024 * 1024;
  static const _maxHttpBodyBytes = 8 * 1024 * 1024;
  static const _defaultHttpTimeoutSecs = 30;
  static const _maxHttpTimeoutSecs = 60;

  static const _allowedHttpMethods = <String>{
    'GET',
    'HEAD',
    'POST',
    'PUT',
    'PATCH',
    'DELETE',
    'OPTIONS',
  };

  static const _forbiddenHttpHeaders = <String>{
    'host',
    'proxy-authorization',
    'proxy-connection',
    'connection',
    'keep-alive',
    'transfer-encoding',
    'te',
    'trailer',
    'upgrade',
    'content-length',
    'expect',
  };

  static final _httpHeaderTokenRe = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

  final Dio _dio;
  final Dio? _injectedDio;
  Dio? _pluginHttpDio;
  final bool _ownsDio;
  bool _disposed = false;

  static Dio _buildPluginHttpDio() {
    final dio = Dio();
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () =>
          PluginHttpPolicy.createPinnedHttpClient(PluginHttpPolicy()),
    );
    return dio;
  }

  PluginHttpFetcher({Dio? dio})
    : _dio = dio ?? Dio(),
      _injectedDio = dio,
      _ownsDio = dio == null;

  Dio get _guestHttpDio => _pluginHttpDio ??= _injectedDio ?? _buildPluginHttpDio();

  void close() {
    if (_disposed) return;
    _disposed = true;
    if (_ownsDio) {
      _dio.close(force: true);
      _pluginHttpDio?.close(force: true);
      _pluginHttpDio = null;
    }
  }

  /// Downloads a `.fsba` archive from an HTTP(S) URL using bounded streaming
  /// (at most [maxPackageBytes]), enforcing a single total deadline and
  /// per-hop redirect validation (no HTTPS->HTTP downgrade).
  @override
  Future<Uint8List> downloadFsba(String url) =>
      downloadBounded(url, maxBytes: maxPackageBytes);

  /// Downloads arbitrary bounded bytes from an HTTP(S) URL with a single total
  /// deadline, per-hop redirect validation, and HTTPS->HTTP downgrade defense.
  @override
  Future<Uint8List> downloadBounded(
    String url, {
    required int maxBytes,
  }) async => (await downloadBoundedWithUri(url, maxBytes: maxBytes)).bytes;

  /// Same as [downloadBounded], also returning the final URI after redirects so
  /// relative links (e.g. in a catalog JSON) resolve against the final origin.
  @override
  Future<({Uint8List bytes, Uri finalUri})> downloadBoundedWithUri(
    String url, {
    required int maxBytes,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (_disposed) {
      throw StateError('PluginHttpFetcher has been closed');
    }
    final initial = Uri.tryParse(url.trim());
    if (initial == null ||
        (initial.scheme != 'http' && initial.scheme != 'https') ||
        initial.host.isEmpty ||
        initial.userInfo.isNotEmpty) {
      throw const FormatException('Invalid HTTP(S) URL');
    }
    var current = initial;
    const maxRedirects = 5;
    final deadline = DateTime.now().add(timeout);

    for (var hop = 0; hop <= maxRedirects; hop++) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('Download timed out');
      }
      final cancelToken = CancelToken();
      Response<ResponseBody> resp;
      try {
        resp = await _dio
            .get<ResponseBody>(
              current.toString(),
              cancelToken: cancelToken,
              options: Options(
                responseType: ResponseType.stream,
                followRedirects: false,
                validateStatus: (_) => true,
                sendTimeout: remaining,
                receiveTimeout: remaining,
              ),
            )
            .timeout(remaining);
      } on TimeoutException {
        cancelToken.cancel('timeout');
        rethrow;
      }

      final status = resp.statusCode ?? 0;
      if (status == 301 ||
          status == 302 ||
          status == 303 ||
          status == 307 ||
          status == 308) {
        cancelToken.cancel('redirect');
        await _abortResponseStream(resp.data);
        if (hop == maxRedirects) {
          throw const FormatException('Too many redirects');
        }
        final location = resp.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.isEmpty) {
          throw const FormatException('Redirect missing Location header');
        }
        final next = current.resolve(location);
        if ((next.scheme != 'http' && next.scheme != 'https') ||
            next.host.isEmpty ||
            next.userInfo.isNotEmpty) {
          throw const FormatException('Redirected to unsupported scheme');
        }
        if (current.scheme == 'https' && next.scheme != 'https') {
          throw const FormatException('Refused HTTPS to HTTP downgrade');
        }
        current = next;
        continue;
      }

      if (status != 200) {
        cancelToken.cancel('httpError');
        await _abortResponseStream(resp.data);
        throw FormatException('HTTP $status');
      }

      final contentLength = int.tryParse(
        resp.headers.value(HttpHeaders.contentLengthHeader) ?? '',
      );
      if (contentLength != null && contentLength > maxBytes) {
        cancelToken.cancel('tooLarge');
        await _abortResponseStream(resp.data);
        throw const ffi.PluginBridgeError.packageTooLarge();
      }

      final stream = resp.data?.stream;
      if (stream == null) {
        throw const FormatException('Empty response body');
      }
      final builder = BytesBuilder(copy: false);
      final iterator = StreamIterator<Uint8List>(stream);
      try {
        while (true) {
          final left = deadline.difference(DateTime.now());
          if (left <= Duration.zero) {
            cancelToken.cancel('timeout');
            throw TimeoutException('Download timed out');
          }
          if (!await iterator.moveNext().timeout(left)) break;
          final chunk = iterator.current;
          if (builder.length + chunk.length > maxBytes) {
            cancelToken.cancel('tooLarge');
            throw const ffi.PluginBridgeError.packageTooLarge();
          }
          builder.add(chunk);
        }
      } on TimeoutException {
        cancelToken.cancel('timeout');
        rethrow;
      } finally {
        await iterator.cancel();
      }
      return (bytes: builder.takeBytes(), finalUri: current);
    }
    throw const FormatException('Too many redirects');
  }

  /// Executes an SSRF-checked, header-validated, size-bounded plugin HTTP call.
  Future<ffi.PluginHostReply> handleHttpFetch(
    String method,
    String url,
    List<(String, String)> headers,
    Uint8List? body,
    int timeoutSecs, {
    PluginCancelHandle? cancel,
  }) async {
    if (_disposed || cancel?.isCancelled == true) {
      return const ffi.PluginHostReply.cancelled();
    }
    final normalizedMethod = method.trim().toUpperCase();
    if (!_allowedHttpMethods.contains(normalizedMethod)) {
      return const ffi.PluginHostReply.permissionDenied(
        detail: 'Unsupported HTTP method',
      );
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return const ffi.PluginHostReply.invalidArgument(detail: 'Invalid URL');
    }
    if (!PluginHttpPolicy().checkUri(uri)) {
      return const ffi.PluginHostReply.permissionDenied(
        detail: 'Blocked by SSRF policy',
      );
    }
    final headerMap = <String, List<String>>{};
    for (final (k, v) in headers) {
      if (!_httpHeaderTokenRe.hasMatch(k)) {
        return const ffi.PluginHostReply.invalidArgument(
          detail: 'Invalid HTTP header name',
        );
      }
      if (_forbiddenHttpHeaders.contains(k.toLowerCase())) {
        return ffi.PluginHostReply.permissionDenied(
          detail: 'Forbidden HTTP header: $k',
        );
      }
      if (v.codeUnits.any((c) => (c < 0x20 && c != 0x09) || c == 0x7f)) {
        return const ffi.PluginHostReply.invalidArgument(
          detail: 'Invalid HTTP header value',
        );
      }
      headerMap.putIfAbsent(k, () => <String>[]).add(v);
    }
    final clampedSecs = timeoutSecs <= 0
        ? _defaultHttpTimeoutSecs
        : timeoutSecs.clamp(1, _maxHttpTimeoutSecs);
    final timeout = Duration(seconds: clampedSecs);
    final deadline = DateTime.now().add(timeout);
    final cancelToken = CancelToken();
    if (cancel != null) {
      unawaited(cancel.onCancel.then((_) {
        if (!cancelToken.isCancelled) cancelToken.cancel('cancelled');
      }));
    }
    try {
      final resp = await _guestHttpDio
          .request<ResponseBody>(
            url,
            data: body,
            cancelToken: cancelToken,
            options: Options(
              method: normalizedMethod,
              headers: headerMap,
              responseType: ResponseType.stream,
              followRedirects: false,
              validateStatus: (_) => true,
              sendTimeout: timeout,
              receiveTimeout: timeout,
            ),
          )
          .timeout(timeout);
      if (cancel?.isCancelled == true) {
        cancelToken.cancel('cancelled');
        await _abortResponseStream(resp.data);
        return const ffi.PluginHostReply.cancelled();
      }
      final status = resp.statusCode ?? 0;
      final bodyless =
          normalizedMethod == 'HEAD' ||
          (status >= 100 && status < 200) ||
          status == 204 ||
          status == 304;
      final rawContentLength = resp.headers.value(Headers.contentLengthHeader);
      final parsedLength =
          rawContentLength == null ? null : int.tryParse(rawContentLength.trim());
      if (!bodyless && parsedLength != null && parsedLength > _maxHttpBodyBytes) {
        cancelToken.cancel('tooLarge');
        await _abortResponseStream(resp.data);
        return const ffi.PluginHostReply.unavailable(detail: 'tooLarge');
      }
      final stream = resp.data?.stream;
      if (stream == null) {
        return ffi.PluginHostReply.httpResponse(
          status: resp.statusCode ?? 0,
          body: Uint8List(0),
        );
      }
      final builder = BytesBuilder(copy: false);
      final iterator = StreamIterator<Uint8List>(stream);
      try {
        while (true) {
          if (cancel?.isCancelled == true) {
            cancelToken.cancel('cancelled');
            return const ffi.PluginHostReply.cancelled();
          }
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) {
            cancelToken.cancel('timeout');
            return const ffi.PluginHostReply.deadlineExceeded();
          }
          if (!await iterator.moveNext().timeout(remaining)) break;
          final chunk = iterator.current;
          if (builder.length + chunk.length > _maxHttpBodyBytes) {
            cancelToken.cancel('tooLarge');
            return const ffi.PluginHostReply.unavailable(detail: 'tooLarge');
          }
          builder.add(chunk);
        }
      } finally {
        await iterator.cancel();
      }
      return ffi.PluginHostReply.httpResponse(
        status: resp.statusCode ?? 0,
        body: builder.takeBytes(),
      );
    } on TimeoutException {
      cancelToken.cancel('timeout');
      return const ffi.PluginHostReply.deadlineExceeded();
    } on DioException catch (e) {
      if (cancel?.isCancelled == true || e.type == DioExceptionType.cancel) {
        return const ffi.PluginHostReply.cancelled();
      }
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        return const ffi.PluginHostReply.deadlineExceeded();
      }
      return ffi.PluginHostReply.unavailable(detail: e.type.name);
    } catch (e) {
      if (cancel?.isCancelled == true) {
        return const ffi.PluginHostReply.cancelled();
      }
      return ffi.PluginHostReply.internal(detail: e.toString());
    }
  }

  static Future<void> _abortResponseStream(ResponseBody? body) async {
    final stream = body?.stream;
    if (stream == null) return;
    try {
      final sub = stream.listen((_) {}, onError: (_) {});
      await sub.cancel().timeout(const Duration(seconds: 2), onTimeout: () {});
    } catch (_) {}
  }
}
