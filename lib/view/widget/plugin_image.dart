import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:extended_image/extended_image.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:xml/xml.dart';

/// Maximum packaged plugin icon bytes (`128 KiB`).
const kMaxPluginIconBytes = 128 * 1024;

/// Maximum packaged plugin asset bytes (`512 KiB`).
const kMaxPluginAssetBytes = 512 * 1024;

/// Maximum inline `data:image/...;base64,...` URI string length (`192 KiB`).
const kMaxUiImageDataUriBytes = 192 * 1024;

/// Maximum remote `https://` image URL length.
const kMaxUiImageUrlBytes = 2048;

final _allowedAssetPathRe = RegExp(r'^[A-Za-z0-9._/-]{1,200}$');
final _allowedImageExtRe = RegExp(r'\.(png|webp|jpe?g|gif|svg)$', caseSensitive: false);
final _allowedDataUriRe = RegExp(
  r'^data:image/(png|webp|jpeg|gif|svg\+xml);base64,([A-Za-z0-9+/=]+)$',
);
const _allowedSvgTags = <String>{
  'svg', 'g', 'defs', 'symbol', 'use', 'title', 'desc', 'metadata',
  'path', 'rect', 'circle', 'ellipse', 'line', 'polyline', 'polygon',
  'text', 'tspan', 'textpath',
  'lineargradient', 'radialgradient', 'stop', 'pattern', 'clippath', 'mask',
  'marker', 'filter',
  'feblend', 'fecolormatrix', 'fecomponenttransfer', 'fecomposite',
  'feconvolvematrix', 'fediffuselighting', 'fedisplacementmap', 'fedistantlight',
  'fedropshadow', 'feflood', 'fefunca', 'fefuncb', 'fefuncg', 'fefuncr',
  'fegaussianblur', 'femerge', 'femergenode', 'femorphology', 'feoffset',
  'fepointlight', 'fespecularlighting', 'fespotlight', 'fetile', 'feturbulence',
};
const _disallowedSvgAttrs = <String>{'src', 'action', 'formaction', 'data', 'ping'};
const _maxSvgNodes = 4096;

bool _hasOnlyFragmentCssUrls(String value) {
  final lower = value.toLowerCase();
  var idx = 0;
  while (true) {
    final pos = lower.indexOf('url(', idx);
    if (pos == -1) return true;
    final end = lower.indexOf(')', pos + 4);
    if (end == -1) return false;
    final inner = lower.substring(pos + 4, end).trim();
    final unquoted = inner
        .replaceFirst(RegExp(r'''^['"]'''), '')
        .replaceFirst(RegExp(r'''['"]$'''), '')
        .trim();
    if (!unquoted.startsWith('#')) return false;
    idx = end + 1;
  }
}

/// Validates that SVG bytes parse as well-formed XML with `<svg>` root and
/// contain only static, self-contained SVG elements and safe decoded attributes
/// (rejecting DTDs, processing instructions, namespace-prefixed active tags,
/// `<style>`, `<foreignObject>`, SMIL animations, event handlers, and external fetches).
bool isSafePluginSvg(Uint8List bytes) {
  if (bytes.isEmpty || bytes.contains(0)) return false;
  final String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    return false;
  }
  final trimmed = text.replaceFirst('\uFEFF', '').trim();
  final lowerRaw = trimmed.toLowerCase();
  if (lowerRaw.contains('<!doctype') || lowerRaw.contains('<!entity')) {
    return false;
  }
  final XmlDocument doc;
  try {
    doc = XmlDocument.parse(trimmed);
  } on XmlException {
    return false;
  }
  final root = doc.rootElement;
  if (root.name.local.toLowerCase() != 'svg') return false;

  var count = 0;
  for (final node in doc.descendants) {
    if (++count > _maxSvgNodes) return false;
    if (node is XmlDoctype || node is XmlProcessing) return false;
    if (node is XmlElement) {
      final tag = node.name.local.toLowerCase();
      if (!_allowedSvgTags.contains(tag)) return false;
      for (final attr in node.attributes) {
        final name = attr.name.local.toLowerCase();
        if (name.startsWith('on') || _disallowedSvgAttrs.contains(name)) {
          return false;
        }
        final val = attr.value;
        final compact = val
            .replaceAll(RegExp(r'[\x00-\x20\x7F]+'), '')
            .toLowerCase();
        if (compact.contains('javascript:') ||
            compact.contains('vbscript:') ||
            compact.contains('data:')) {
          return false;
        }
        if (name == 'href') {
          final t = val.trim();
          if (t.isNotEmpty && !t.startsWith('#')) return false;
        }
        if (name == 'style') {
          if (val.contains(r'\') ||
              compact.contains('@import') ||
              compact.contains('expression(')) {
            return false;
          }
          if (!_hasOnlyFragmentCssUrls(val)) return false;
        } else if (val.contains(r'\') && compact.contains('(')) {
          return false;
        } else if (compact.contains('url(') && !_hasOnlyFragmentCssUrls(val)) {
          return false;
        }
      }
    }
  }
  return true;
}

/// Validates image bytes against magic headers (or static SVG safety) for [mime].
bool validatePluginImageBytes(String mime, Uint8List bytes, int maxBytes) {
  if (bytes.isEmpty || bytes.length > maxBytes) return false;
  return switch (mime) {
    'image/png' =>
      bytes.length >= 8 &&
          bytes[0] == 0x89 &&
          bytes[1] == 0x50 &&
          bytes[2] == 0x4E &&
          bytes[3] == 0x47 &&
          bytes[4] == 0x0D &&
          bytes[5] == 0x0A &&
          bytes[6] == 0x1A &&
          bytes[7] == 0x0A,
    'image/webp' =>
      bytes.length >= 12 &&
          bytes[0] == 0x52 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x46 &&
          bytes[8] == 0x57 &&
          bytes[9] == 0x45 &&
          bytes[10] == 0x42 &&
          bytes[11] == 0x50,
    'image/jpeg' =>
      bytes.length >= 3 &&
          bytes[0] == 0xFF &&
          bytes[1] == 0xD8 &&
          bytes[2] == 0xFF,
    'image/gif' =>
      bytes.length >= 6 &&
          bytes[0] == 0x47 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46 &&
          bytes[3] == 0x38 &&
          (bytes[4] == 0x37 || bytes[4] == 0x39) &&
          bytes[5] == 0x61,
    'image/svg+xml' => isSafePluginSvg(bytes),
    _ => false,
  };
}

/// Sniffs image MIME type from bytes (raster magic bytes or safe static SVG).
String? sniffPluginImageMime(Uint8List bytes, {int maxBytes = kMaxPluginAssetBytes}) {
  for (final mime in const [
    'image/png',
    'image/webp',
    'image/jpeg',
    'image/gif',
    'image/svg+xml',
  ]) {
    if (validatePluginImageBytes(mime, bytes, maxBytes)) return mime;
  }
  return null;
}

/// Parsed and validated declarative UI image source.
sealed class ParsedPluginImageSrc {
  const ParsedPluginImageSrc();
}

final class ParsedPluginAssetSrc extends ParsedPluginImageSrc {
  final String relPath;
  const ParsedPluginAssetSrc(this.relPath);
}

final class ParsedPluginBytesSrc extends ParsedPluginImageSrc {
  final Uint8List bytes;
  final String mime;
  const ParsedPluginBytesSrc(this.bytes, this.mime);
}

final class ParsedPluginHttpsSrc extends ParsedPluginImageSrc {
  final Uri uri;
  const ParsedPluginHttpsSrc(this.uri);
}

/// Validates and parses a declarative UI image source (`asset://`,
/// `data:image/*;base64,`, or `https://` gated on [allowNetwork]).
ParsedPluginImageSrc? parsePluginUiImageSrc(
  String? raw, {
  required bool allowNetwork,
}) {
  if (raw == null || raw.isEmpty) return null;
  for (var i = 0; i < raw.length; i++) {
    final code = raw.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) return null;
  }
  if (raw.startsWith('asset://')) {
    var rel = raw.substring('asset://'.length);
    if (rel.startsWith('./')) rel = rel.substring(2);
    if (!rel.startsWith('assets/') ||
        !_allowedAssetPathRe.hasMatch(rel) ||
        !_allowedImageExtRe.hasMatch(rel)) {
      return null;
    }
    if (rel.startsWith('/') || rel.contains(r'\')) return null;
    for (final seg in rel.split('/')) {
      if (seg.isEmpty || seg == '.' || seg == '..' || seg.startsWith('.')) {
        return null;
      }
    }
    return ParsedPluginAssetSrc(rel);
  }
  if (raw.startsWith('data:')) {
    if (raw.length > kMaxUiImageDataUriBytes) return null;
    final match = _allowedDataUriRe.firstMatch(raw);
    if (match == null) return null;
    final mime = 'image/${match.group(1)!}';
    try {
      final bytes = base64Decode(match.group(2)!);
      if (!validatePluginImageBytes(mime, bytes, kMaxUiImageDataUriBytes)) {
        return null;
      }
      return ParsedPluginBytesSrc(bytes, mime);
    } on FormatException {
      return null;
    }
  }
  if (raw.startsWith('https://')) {
    if (!allowNetwork || raw.length > kMaxUiImageUrlBytes) return null;
    if (RegExp(r'\s').hasMatch(raw)) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return ParsedPluginHttpsSrc(uri);
  }
  return null;
}

/// Decoded and validated image payload cached by [PluginImageCache].
final class CachedPluginImage {
  final Uint8List bytes;
  final String mime;
  const CachedPluginImage(this.bytes, this.mime);
}

/// Bounded in-memory LRU cache + single-flight loader for packaged plugin
/// assets (`asset://...`, `manifest.icon`) and verified HTTPS catalog icons.
abstract final class PluginImageCache {
  static const _maxEntries = 96;
  static const _maxTotalBytes = 8 * 1024 * 1024;
  static const _httpTimeout = Duration(seconds: 10);
  static const _negativeTtl = Duration(seconds: 60);
  static const _maxRedirects = 3;

  static final LinkedHashMap<String, CachedPluginImage?> _cache =
      LinkedHashMap();
  static final Map<String, DateTime> _negativeExpiry = {};
  static final Map<String, Future<CachedPluginImage?>> _inFlight = {};
  static int _totalBytes = 0;

  @visibleForTesting
  static Future<Uint8List?> Function(Uri uri, int maxBytes)? remoteFetcherOverride;

  static bool _isExpiredNegative(String key) {
    final exp = _negativeExpiry[key];
    if (exp == null) return false;
    if (DateTime.now().isAfter(exp)) {
      _negativeExpiry.remove(key);
      _cache.remove(key);
      return true;
    }
    return false;
  }

  static CachedPluginImage? peek(String key, {int? maxBytes}) {
    if (!_cache.containsKey(key) || _isExpiredNegative(key)) return null;
    final val = _cache.remove(key);
    _cache[key] = val;
    if (val != null && maxBytes != null && val.bytes.length > maxBytes) {
      return null;
    }
    return val;
  }

  static bool hasCached(String key) =>
      _cache.containsKey(key) && !_isExpiredNegative(key);

  static void _put(String key, CachedPluginImage? value, {Duration? negativeTtl}) {
    final prev = _cache.remove(key);
    if (prev != null) _totalBytes -= prev.bytes.length;
    _negativeExpiry.remove(key);
    if (value != null && value.bytes.length <= _maxTotalBytes) {
      _cache[key] = value;
      _totalBytes += value.bytes.length;
    } else if (value == null) {
      _cache[key] = null;
      if (negativeTtl != null) {
        _negativeExpiry[key] = DateTime.now().add(negativeTtl);
      }
    }
    while (_cache.length > _maxEntries || _totalBytes > _maxTotalBytes) {
      final oldestKey = _cache.keys.first;
      final oldest = _cache.remove(oldestKey);
      _negativeExpiry.remove(oldestKey);
      if (oldest != null) _totalBytes -= oldest.bytes.length;
    }
  }

  /// Evicts all cached packaged assets belonging to [pluginId].
  static void evictPlugin(String pluginId) {
    final prefix = 'asset:$pluginId:';
    final keys = _cache.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      final removed = _cache.remove(k);
      _negativeExpiry.remove(k);
      if (removed != null) _totalBytes -= removed.bytes.length;
    }
  }

  static String assetKey(String pluginId, BigInt? generation, String relPath) =>
      'asset:$pluginId:${generation ?? BigInt.zero}:$relPath';

  static String remoteKey(String url, String? expectedSha256, int maxBytes) =>
      'https:$url:${expectedSha256 ?? ''}:$maxBytes';

  static Future<CachedPluginImage?> loadAsset(
    PluginService service, {
    required String pluginId,
    required BigInt? generation,
    required String relPath,
  }) {
    final key = assetKey(pluginId, generation, relPath);
    if (hasCached(key)) return Future.value(peek(key));
    return _inFlight.putIfAbsent(key, () async {
      try {
        final asset = await service.readAsset(pluginId, relPath);
        if (!validatePluginImageBytes(
          asset.mime,
          asset.bytes,
          kMaxPluginAssetBytes,
        )) {
          _put(key, null);
          return null;
        }
        final result = CachedPluginImage(asset.bytes, asset.mime);
        _put(key, result);
        return result;
      } catch (_) {
        return null;
      } finally {
        unawaited(_inFlight.remove(key));
      }
    });
  }

  static Future<CachedPluginImage?> loadRemoteHttps(
    Uri uri, {
    String? expectedSha256,
    int maxBytes = kMaxPluginAssetBytes,
  }) {
    if (uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      return Future.value(null);
    }
    final key = remoteKey(uri.toString(), expectedSha256, maxBytes);
    if (hasCached(key)) {
      return Future.value(peek(key, maxBytes: maxBytes));
    }
    return _inFlight.putIfAbsent(key, () async {
      try {
        final outcome = await _fetchHttpsBounded(uri, maxBytes);
        if (outcome.deterministicFailure) {
          _put(key, null, negativeTtl: _negativeTtl);
          return null;
        }
        final bytes = outcome.bytes;
        if (bytes == null || bytes.isEmpty || bytes.length > maxBytes) {
          return null;
        }
        if (expectedSha256 != null && expectedSha256.isNotEmpty) {
          final actual = crypto.sha256.convert(bytes).toString();
          if (actual.toLowerCase() != expectedSha256.toLowerCase()) {
            _put(key, null, negativeTtl: _negativeTtl);
            return null;
          }
        }
        final mime = sniffPluginImageMime(bytes, maxBytes: maxBytes);
        if (mime == null) {
          _put(key, null, negativeTtl: _negativeTtl);
          return null;
        }
        final result = CachedPluginImage(bytes, mime);
        _put(key, result);
        return result;
      } catch (_) {
        return null;
      } finally {
        unawaited(_inFlight.remove(key));
      }
    });
  }

  static Future<({Uint8List? bytes, bool deterministicFailure})>
  _fetchHttpsBounded(Uri uri, int maxBytes) async {
    final override = remoteFetcherOverride;
    if (override != null) {
      final bytes = await override(uri, maxBytes);
      return (bytes: bytes, deterministicFailure: false);
    }
    final deadline = DateTime.now().add(_httpTimeout);
    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      return left.isNegative ? Duration.zero : left;
    }

    final client = HttpClient()..connectionTimeout = _httpTimeout;
    try {
      var current = uri;
      for (var hop = 0; hop <= _maxRedirects; hop++) {
        final rem = remaining();
        if (rem == Duration.zero) {
          return (bytes: null, deterministicFailure: false);
        }
        final req = await client.getUrl(current).timeout(rem);
        req.followRedirects = false;
        final res = await req.close().timeout(remaining());
        if (res.statusCode == HttpStatus.movedPermanently ||
            res.statusCode == HttpStatus.found ||
            res.statusCode == HttpStatus.seeOther ||
            res.statusCode == HttpStatus.temporaryRedirect ||
            res.statusCode == HttpStatus.permanentRedirect) {
          final loc = res.headers.value(HttpHeaders.locationHeader);
          await res.drain<void>().timeout(remaining());
          if (loc == null || loc.isEmpty || hop == _maxRedirects) {
            return (bytes: null, deterministicFailure: true);
          }
          final next = current.resolve(loc);
          if (next.scheme != 'https' ||
              next.host.isEmpty ||
              next.userInfo.isNotEmpty ||
              next.toString().length > kMaxUiImageUrlBytes) {
            return (bytes: null, deterministicFailure: true);
          }
          current = next;
          continue;
        }
        if (res.statusCode != HttpStatus.ok) {
          await res.drain<void>().timeout(remaining());
          final isClientErr =
              res.statusCode >= 400 &&
              res.statusCode < 500 &&
              res.statusCode != HttpStatus.tooManyRequests;
          return (bytes: null, deterministicFailure: isClientErr);
        }
        final contentLen = res.contentLength;
        if (contentLen > maxBytes) {
          return (bytes: null, deterministicFailure: true);
        }
        final builder = BytesBuilder(copy: false);
        var total = 0;
        final body = await () async {
          await for (final chunk in res) {
            total += chunk.length;
            if (total > maxBytes) return null;
            builder.add(chunk);
          }
          return builder.takeBytes();
        }().timeout(remaining());
        if (body == null) {
          return (bytes: null, deterministicFailure: true);
        }
        return (bytes: body, deterministicFailure: false);
      }
      return (bytes: null, deterministicFailure: true);
    } finally {
      client.close(force: true);
    }
  }

  /// Clears cached entries (used by tests).
  @visibleForTesting
  static void clear() {
    _cache.clear();
    _negativeExpiry.clear();
    _inFlight.clear();
    _totalBytes = 0;
  }
}

/// Converts [PluginUiImageFit] to Flutter [BoxFit].
BoxFit resolvePluginImageFit(PluginUiImageFit? fit) => switch (fit) {
  PluginUiImageFit.cover => BoxFit.cover,
  PluginUiImageFit.fill => BoxFit.fill,
  PluginUiImageFit.scaleDown => BoxFit.scaleDown,
  PluginUiImageFit.contain || null => BoxFit.contain,
};

/// Unified safe image renderer for plugin custom icons (`PluginGlyphBadge`),
/// `UiNode::Image`, and `ListTile.leadingImage`.
///
/// Reuses `extended_image` for raster rendering and `flutter_svg` for static
/// SVG rendering, falling back cleanly to [fallback] while loading or on error.
class PluginImageWidget extends ConsumerStatefulWidget {
  final String? src;
  final Uint8List? bytes;
  final String? mime;
  final String? pluginId;
  final BigInt? pluginGeneration;
  final String? expectedSha256;
  final bool allowNetwork;
  final int maxRemoteBytes;
  final String? alt;
  final double? width;
  final double? height;
  final BoxFit fit;
  final double? radius;
  final Widget? fallback;

  const PluginImageWidget({
    super.key,
    this.src,
    this.bytes,
    this.mime,
    this.pluginId,
    this.pluginGeneration,
    this.expectedSha256,
    this.allowNetwork = false,
    this.maxRemoteBytes = kMaxPluginAssetBytes,
    this.alt,
    this.width,
    this.height,
    this.fit = BoxFit.contain,
    this.radius,
    this.fallback,
  });

  @override
  ConsumerState<PluginImageWidget> createState() => _PluginImageWidgetState();
}

class _PluginImageWidgetState extends ConsumerState<PluginImageWidget> {
  CachedPluginImage? _loaded;
  String? _activeKey;
  int _reqSeq = 0;

  @override
  void initState() {
    super.initState();
    _syncSource();
  }

  @override
  void didUpdateWidget(covariant PluginImageWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.src != widget.src ||
        oldWidget.bytes != widget.bytes ||
        oldWidget.mime != widget.mime ||
        oldWidget.pluginId != widget.pluginId ||
        oldWidget.pluginGeneration != widget.pluginGeneration ||
        oldWidget.expectedSha256 != widget.expectedSha256 ||
        oldWidget.allowNetwork != widget.allowNetwork ||
        oldWidget.maxRemoteBytes != widget.maxRemoteBytes) {
      _syncSource();
    }
  }

  void _syncSource() {
    final seq = ++_reqSeq;
    final directBytes = widget.bytes;
    if (directBytes != null && directBytes.isNotEmpty) {
      final resolvedMime =
          widget.mime ?? sniffPluginImageMime(directBytes, maxBytes: kMaxPluginAssetBytes);
      if (resolvedMime != null &&
          validatePluginImageBytes(resolvedMime, directBytes, kMaxPluginAssetBytes)) {
        _activeKey = null;
        _loaded = CachedPluginImage(directBytes, resolvedMime);
      } else {
        _activeKey = null;
        _loaded = null;
      }
      return;
    }

    final parsed = parsePluginUiImageSrc(
      widget.src,
      allowNetwork: widget.allowNetwork,
    );
    switch (parsed) {
      case null:
        _activeKey = null;
        _loaded = null;
      case ParsedPluginBytesSrc(:final bytes, :final mime):
        _activeKey = null;
        _loaded = CachedPluginImage(bytes, mime);
      case ParsedPluginAssetSrc(:final relPath):
        final pid = widget.pluginId;
        if (pid == null || pid.isEmpty) {
          _activeKey = null;
          _loaded = null;
          return;
        }
        final key = PluginImageCache.assetKey(pid, widget.pluginGeneration, relPath);
        if (PluginImageCache.hasCached(key)) {
          _activeKey = key;
          _loaded = PluginImageCache.peek(key);
          return;
        }
        _activeKey = key;
        _loaded = null;
        final service = ref.read(pluginServiceProvider);
        unawaited(
          PluginImageCache.loadAsset(
            service,
            pluginId: pid,
            generation: widget.pluginGeneration,
            relPath: relPath,
          ).then((res) {
            if (!mounted || seq != _reqSeq || _activeKey != key) return;
            setState(() => _loaded = res);
          }),
        );
      case ParsedPluginHttpsSrc(:final uri):
        final key = PluginImageCache.remoteKey(
          uri.toString(),
          widget.expectedSha256,
          widget.maxRemoteBytes,
        );
        if (PluginImageCache.hasCached(key)) {
          _activeKey = key;
          _loaded = PluginImageCache.peek(key, maxBytes: widget.maxRemoteBytes);
          return;
        }
        _activeKey = key;
        _loaded = null;
        unawaited(
          PluginImageCache.loadRemoteHttps(
            uri,
            expectedSha256: widget.expectedSha256,
            maxBytes: widget.maxRemoteBytes,
          ).then((res) {
            if (!mounted || seq != _reqSeq || _activeKey != key) return;
            setState(() => _loaded = res);
          }),
        );
    }
  }

  Widget _wrap(Widget child) {
    Widget out = child;
    final r = widget.radius;
    if (r != null && r > 0) {
      out = ClipRRect(
        borderRadius: BorderRadius.circular(r.clamp(0.0, 256.0)),
        child: out,
      );
    }
    final alt = widget.alt;
    if (alt != null && alt.isNotEmpty) {
      out = Semantics(label: alt, image: true, child: out);
    }
    return out;
  }

  Widget _fallback() => widget.fallback ?? const SizedBox.shrink();

  @override
  Widget build(BuildContext context) {
    final w = widget.width?.clamp(1.0, 2048.0);
    final h = widget.height?.clamp(1.0, 2048.0);

    final loaded = _loaded;
    if (loaded != null) {
      Widget img;
      if (loaded.mime == 'image/svg+xml') {
        img = SvgPicture.memory(
          loaded.bytes,
          width: w,
          height: h,
          fit: widget.fit,
          placeholderBuilder: (_) => _fallback(),
          errorBuilder: (_, _, _) => _fallback(),
        );
      } else {
        img = ExtendedImage.memory(
          loaded.bytes,
          width: w,
          height: h,
          fit: widget.fit,
          gaplessPlayback: true,
          loadStateChanged: (state) {
            if (state.extendedImageLoadState == LoadState.failed) {
              return _fallback();
            }
            return null;
          },
        );
      }
      if (w == null || h == null) {
        final viewportWidth = MediaQuery.maybeSizeOf(context)?.width ?? 360.0;
        img = ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: w ?? viewportWidth,
            maxHeight: h ?? 512.0,
          ),
          child: img,
        );
      }
      return _wrap(img);
    }

    return _fallback();
  }
}
