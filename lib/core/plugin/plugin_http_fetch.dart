import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Typed failures raised by [PluginHttpFetcher] during bounded downloads.
sealed class PluginHttpFetchException implements Exception {
  const PluginHttpFetchException();
}

/// The fetcher was closed before the download could start.
final class PluginHttpFetcherClosedException extends PluginHttpFetchException {
  const PluginHttpFetcherClosedException();

  @override
  String toString() => 'PluginHttpFetcher has been closed';
}

/// The target URL or a redirect target failed scheme, host, userinfo, or
/// HTTPS-downgrade validation.
final class PluginHttpInvalidUrlException extends PluginHttpFetchException {
  final String detail;

  const PluginHttpInvalidUrlException(this.detail);

  @override
  String toString() => detail;
}

/// The remote server returned a non-200 HTTP status or empty response body.
final class PluginHttpStatusException extends PluginHttpFetchException {
  final int? statusCode;
  final String detail;

  const PluginHttpStatusException(this.detail, {this.statusCode});

  @override
  String toString() => detail;
}

/// Narrow bounded-download HTTP client exposed by [PluginService] to
/// [PluginCatalog] without leaking lifecycle disposal.
abstract interface class PluginDownloadClient {
  Future<Uint8List> downloadFsba(String url);

  Future<Uint8List> downloadBounded(String url, {required int maxBytes});

  Future<({Uint8List bytes, Uri finalUri})> downloadBoundedWithUri(
    String url, {
    required int maxBytes,
    Duration timeout = const Duration(seconds: 30),
  });
}

/// Bounded streaming HTTP downloader composed inside [PluginService].
class PluginHttpFetcher implements PluginDownloadClient {
  static const maxPackageBytes = 20 * 1024 * 1024;

  final Dio _dio;
  final bool _ownsDio;
  bool _disposed = false;

  PluginHttpFetcher({Dio? dio})
    : _dio = dio ?? Dio(),
      _ownsDio = dio == null;

  void close() {
    if (_disposed) return;
    _disposed = true;
    if (_ownsDio) {
      _dio.close(force: true);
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
      throw const PluginHttpFetcherClosedException();
    }
    final initial = Uri.tryParse(url.trim());
    if (initial == null ||
        (initial.scheme != 'http' && initial.scheme != 'https') ||
        initial.host.isEmpty ||
        initial.userInfo.isNotEmpty) {
      throw const PluginHttpInvalidUrlException('Invalid HTTP(S) URL');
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
          throw const PluginHttpInvalidUrlException('Too many redirects');
        }
        final location = resp.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.isEmpty) {
          throw const PluginHttpInvalidUrlException(
            'Redirect missing Location header',
          );
        }
        final next = current.resolve(location);
        if ((next.scheme != 'http' && next.scheme != 'https') ||
            next.host.isEmpty ||
            next.userInfo.isNotEmpty) {
          throw const PluginHttpInvalidUrlException(
            'Redirected to unsupported scheme',
          );
        }
        if (current.scheme == 'https' && next.scheme != 'https') {
          throw const PluginHttpInvalidUrlException(
            'Refused HTTPS to HTTP downgrade',
          );
        }
        current = next;
        continue;
      }

      if (status != 200) {
        cancelToken.cancel('httpError');
        await _abortResponseStream(resp.data);
        throw PluginHttpStatusException('HTTP $status', statusCode: status);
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
        throw const PluginHttpStatusException('Empty response body');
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
    throw const PluginHttpInvalidUrlException('Too many redirects');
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
