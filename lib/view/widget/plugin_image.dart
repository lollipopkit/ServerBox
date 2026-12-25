import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:extended_image/extended_image.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/plugin/plugin_http_policy.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/core/utils/blake3.dart';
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

/// Maximum intrinsic width or height (pixels) for decoded raster plugin images.
const kMaxPluginRasterDimension = 4096;

/// Maximum decoded pixel count (`width * height`) for raster plugin images
/// (4 MP = 16 MiB RGBA max), defending against compressed decompression bombs.
const kMaxPluginRasterPixels = 4 * 1024 * 1024;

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
const _maxSvgFilters = 16;
const _maxSvgFilterPrimitives = 32;
const _maxSvgFilterLayers = 64;
const _maxSvgFilterNesting = 1;
const _builtinSvgFilterInputs = <String>{
  'SourceGraphic',
  'SourceAlpha',
  'BackgroundImage',
  'BackgroundAlpha',
  'FillPaint',
  'StrokePaint',
};
const _binaryFilterPrimitives = <String>{
  'feblend',
  'fecomposite',
  'fedisplacementmap',
};
const _componentTransferChildren = <String>{
  'fefuncr',
  'fefuncg',
  'fefuncb',
  'fefunca',
};
const _lightingChildren = <String>{
  'fedistantlight',
  'fepointlight',
  'fespotlight',
};

({String? in1, String? in2, String? result})? _strictFilterAttrs(XmlElement el) {
  String? in1;
  String? in2;
  String? result;
  for (final attr in el.attributes) {
    final local = attr.name.local;
    final lower = local.toLowerCase();
    if (lower != 'in' && lower != 'in2' && lower != 'result') continue;
    // Reject prefixed (e.g. x:in) or non-lowercase (e.g. IN) shadowing attributes.
    if (attr.name.prefix != null || local != lower) return null;
    final raw = attr.value;
    if (raw.isEmpty || RegExp(r'\s').hasMatch(raw)) return null;
    if (lower == 'in') {
      if (in1 != null) return null;
      in1 = raw;
    } else if (lower == 'in2') {
      if (in2 != null) return null;
      in2 = raw;
    } else {
      if (result != null) return null;
      result = raw;
    }
  }
  return (in1: in1, in2: in2, result: result);
}

/// Rejects `<filter>` graphs whose expanded layer count exceeds
/// [_maxSvgFilterLayers], or which use nested `fe*` subtrees, shadowed/spaced
/// filter identifiers, duplicate/unknown/forward `result` references, or
/// unbounded binary primitive chains.
bool _isBoundedSvgFilter(XmlElement filterEl) {
  final children = filterEl.childElements.toList();
  if (children.length > _maxSvgFilterPrimitives) return false;

  final declaredResults = <String>{};
  final parsed = <(XmlElement, String, ({String? in1, String? in2, String? result}))>[];
  for (final child in children) {
    final tag = child.name.local.toLowerCase();
    if (tag == 'title' || tag == 'desc' || tag == 'metadata') {
      if (child.childElements.isNotEmpty) return false;
      continue;
    }
    if (!tag.startsWith('fe')) return false;
    final attrs = _strictFilterAttrs(child);
    if (attrs == null) return false;
    if (attrs.result != null && !declaredResults.add(attrs.result!)) {
      return false;
    }
    parsed.add((child, tag, attrs));
  }

  final counts = <String, int>{};
  var prevCount = 1;
  var totalLayers = 0;

  int? resolveInput(String? ref) {
    if (ref == null) return prevCount;
    final resolved = counts[ref];
    if (resolved != null) return resolved;
    if (_builtinSvgFilterInputs.contains(ref)) return 1;
    return null;
  }

  for (final (child, tag, attrs) in parsed) {
    final subElements = child.childElements.toList();
    int layerCount;
    if (tag == 'femerge') {
      if (subElements.length > _maxSvgFilterLayers) return false;
      if (subElements.isEmpty) {
        layerCount = 1;
      } else {
        var sum = 0;
        for (final node in subElements) {
          if (node.name.local.toLowerCase() != 'femergenode') return false;
          if (node.childElements.isNotEmpty) return false;
          final mAttrs = _strictFilterAttrs(node);
          if (mAttrs == null) return false;
          final c = resolveInput(mAttrs.in1);
          if (c == null) return false;
          sum += c;
          if (sum > _maxSvgFilterLayers) return false;
        }
        layerCount = sum;
      }
    } else {
      if (tag == 'fecomponenttransfer') {
        for (final sub in subElements) {
          if (!_componentTransferChildren.contains(sub.name.local.toLowerCase()) ||
              sub.childElements.isNotEmpty) {
            return false;
          }
        }
      } else if (tag == 'fediffuselighting' || tag == 'fespecularlighting') {
        for (final sub in subElements) {
          if (!_lightingChildren.contains(sub.name.local.toLowerCase()) ||
              sub.childElements.isNotEmpty) {
            return false;
          }
        }
      } else if (subElements.isNotEmpty) {
        return false;
      }
      final in1 = resolveInput(attrs.in1);
      if (in1 == null) return false;
      if (_binaryFilterPrimitives.contains(tag) || attrs.in2 != null) {
        final in2 = resolveInput(attrs.in2);
        if (in2 == null) return false;
        layerCount = in1 + in2;
      } else {
        layerCount = in1;
      }
      if (layerCount > _maxSvgFilterLayers) return false;
    }
    totalLayers += layerCount;
    if (totalLayers > _maxSvgFilterLayers) return false;
    prevCount = layerCount;
    if (attrs.result != null) {
      counts[attrs.result!] = layerCount;
    }
  }
  return true;
}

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
  var filterCount = 0;
  final stack = <(XmlNode, int, bool)>[(doc, 0, false)];
  while (stack.isNotEmpty) {
    final (node, filterAttrDepth, inFilter) = stack.removeLast();
    if (++count > _maxSvgNodes) return false;
    if (node is XmlDoctype || node is XmlProcessing) return false;
    var nextDepth = filterAttrDepth;
    var nextInFilter = inFilter;
    if (node is XmlElement) {
      final tag = node.name.local.toLowerCase();
      if (!_allowedSvgTags.contains(tag)) return false;
      if (tag == 'filter') {
        if (inFilter) return false;
        if (++filterCount > _maxSvgFilters) return false;
        if (!_isBoundedSvgFilter(node)) return false;
        nextInFilter = true;
      } else if (tag.startsWith('fe') && !inFilter) {
        return false;
      }
      var appliesFilter = false;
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
        if (name == 'filter' && compact.isNotEmpty && compact != 'none') {
          appliesFilter = true;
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
          if (compact.contains('filter:')) {
            appliesFilter = true;
          }
          if (!_hasOnlyFragmentCssUrls(val)) return false;
        } else if (val.contains(r'\') && compact.contains('(')) {
          return false;
        } else if (compact.contains('url(') && !_hasOnlyFragmentCssUrls(val)) {
          return false;
        }
      }
      if (appliesFilter) {
        nextDepth += 1;
        if (nextDepth > _maxSvgFilterNesting) return false;
      }
    }
    for (final child in node.children) {
      stack.add((child, nextDepth, nextInFilter));
    }
  }
  return true;
}

/// Parses intrinsic `(width, height)` pixel dimensions directly from PNG, GIF,
/// WebP, or JPEG headers before decoding.
(int, int)? parsePluginRasterDimensions(String mime, Uint8List bytes) {
  switch (mime) {
    case 'image/png':
      if (bytes.length < 24 ||
          bytes[0] != 0x89 ||
          bytes[1] != 0x50 ||
          bytes[2] != 0x4E ||
          bytes[3] != 0x47 ||
          bytes[4] != 0x0D ||
          bytes[5] != 0x0A ||
          bytes[6] != 0x1A ||
          bytes[7] != 0x0A ||
          bytes[12] != 0x49 ||
          bytes[13] != 0x48 ||
          bytes[14] != 0x44 ||
          bytes[15] != 0x52) {
        return null;
      }
      final w =
          (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
      final h =
          (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
      return (w, h);
    case 'image/gif':
      if (bytes.length < 10 ||
          bytes[0] != 0x47 ||
          bytes[1] != 0x49 ||
          bytes[2] != 0x46 ||
          bytes[3] != 0x38 ||
          (bytes[4] != 0x37 && bytes[4] != 0x39) ||
          bytes[5] != 0x61) {
        return null;
      }
      final w = bytes[6] | (bytes[7] << 8);
      final h = bytes[8] | (bytes[9] << 8);
      return (w, h);
    case 'image/webp':
      if (bytes.length < 16 ||
          bytes[0] != 0x52 ||
          bytes[1] != 0x49 ||
          bytes[2] != 0x46 ||
          bytes[3] != 0x46 ||
          bytes[8] != 0x57 ||
          bytes[9] != 0x45 ||
          bytes[10] != 0x42 ||
          bytes[11] != 0x50) {
        return null;
      }
      final c0 = bytes[12];
      final c1 = bytes[13];
      final c2 = bytes[14];
      final c3 = bytes[15];
      if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x20) {
        if (bytes.length < 30 ||
            bytes[23] != 0x9D ||
            bytes[24] != 0x01 ||
            bytes[25] != 0x2A) {
          return null;
        }
        return (
          (bytes[26] | (bytes[27] << 8)) & 0x3FFF,
          (bytes[28] | (bytes[29] << 8)) & 0x3FFF,
        );
      }
      if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x4C) {
        if (bytes.length < 25 || bytes[20] != 0x2F) return null;
        final bits =
            bytes[21] | (bytes[22] << 8) | (bytes[23] << 16) | (bytes[24] << 24);
        return ((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1);
      }
      if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x58) {
        if (bytes.length < 30) return null;
        return (
          1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16)),
          1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16)),
        );
      }
      return null;
    case 'image/jpeg':
      if (bytes.length < 4 ||
          bytes[0] != 0xFF ||
          bytes[1] != 0xD8 ||
          bytes[2] != 0xFF) {
        return null;
      }
      var pos = 2;
      while (pos < bytes.length) {
        if (bytes[pos] != 0xFF) return null;
        while (pos < bytes.length && bytes[pos] == 0xFF) {
          pos++;
        }
        if (pos >= bytes.length) break;
        final marker = bytes[pos++];
        if (marker == 0x00) return null;
        if (marker == 0xD9 || marker == 0xDA) break;
        if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
        if (pos + 2 > bytes.length) return null;
        final segLen = (bytes[pos] << 8) | bytes[pos + 1];
        if (segLen < 2 || pos + segLen > bytes.length) return null;
        if ((marker >= 0xC0 && marker <= 0xC3) ||
            (marker >= 0xC5 && marker <= 0xC7) ||
            (marker >= 0xC9 && marker <= 0xCB) ||
            (marker >= 0xCD && marker <= 0xCF)) {
          if (segLen < 7) return null;
          final h = (bytes[pos + 3] << 8) | bytes[pos + 4];
          final w = (bytes[pos + 5] << 8) | bytes[pos + 6];
          return (w, h);
        }
        pos += segLen;
      }
      return null;
    default:
      return null;
  }
}

/// Validates image bytes against magic headers, intrinsic raster pixel bounds,
/// and static SVG safety for [mime].
bool validatePluginImageBytes(String mime, Uint8List bytes, int maxBytes) {
  if (bytes.isEmpty || bytes.length > maxBytes) return false;
  switch (mime) {
    case 'image/png':
    case 'image/webp':
    case 'image/jpeg':
    case 'image/gif':
      final dims = parsePluginRasterDimensions(mime, bytes);
      if (dims == null) return false;
      final (w, h) = dims;
      return w > 0 &&
          h > 0 &&
          w <= kMaxPluginRasterDimension &&
          h <= kMaxPluginRasterDimension &&
          w * h <= kMaxPluginRasterPixels;
    case 'image/svg+xml':
      return isSafePluginSvg(bytes);
    default:
      return false;
  }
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
/// `data:image/*;base64,`, or `https://` gated on [allowNetwork] and
/// [httpAllow]).
ParsedPluginImageSrc? parsePluginUiImageSrc(
  String? raw, {
  required bool allowNetwork,
  List<String> httpAllow = const [],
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
        !PluginHttpPolicy(httpAllow).checkUri(uri, httpsOnly: true)) {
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
  static final Map<String, int> _pluginEpochs = {};
  static final Map<String, Set<VoidCallback>> _pluginListeners = {};
  static int _epochBase = 0;
  static int _totalBytes = 0;

  static void addPluginListener(String pluginId, VoidCallback listener) {
    (_pluginListeners[pluginId] ??= <VoidCallback>{}).add(listener);
  }

  static void removePluginListener(String pluginId, VoidCallback listener) {
    final set = _pluginListeners[pluginId];
    if (set == null) return;
    set.remove(listener);
    if (set.isEmpty) _pluginListeners.remove(pluginId);
  }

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

  static int _epochFor(String pluginId) => _pluginEpochs[pluginId] ?? _epochBase;

  /// Evicts all cached packaged assets belonging to [pluginId] and bumps its
  /// local cache epoch so reinstalls that reset runtime generation to 1 never
  /// hit stale cached assets or allow in-flight reads from an earlier install
  /// to repopulate the cache.
  static void evictPlugin(String pluginId) {
    _pluginEpochs[pluginId] = _epochFor(pluginId) + 1;
    final prefix = 'asset:$pluginId:';
    final keys = _cache.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      final removed = _cache.remove(k);
      _negativeExpiry.remove(k);
      if (removed != null) _totalBytes -= removed.bytes.length;
    }
    _inFlight.removeWhere((k, _) => k.startsWith(prefix));
    final listeners = _pluginListeners[pluginId];
    if (listeners != null && listeners.isNotEmpty) {
      for (final listener in List<VoidCallback>.of(listeners)) {
        listener();
      }
    }
  }

  static String assetKey(String pluginId, BigInt? generation, String relPath) =>
      'asset:$pluginId:${_epochFor(pluginId)}:${generation ?? BigInt.zero}:$relPath';

  static String remoteKey(
    String url,
    String? expectedSha256,
    int maxBytes, {
    String? expectedBlake3,
    List<String> httpAllow = const [],
  }) {
    final fp = PluginHttpPolicy.cacheFingerprint(httpAllow);
    final normB3 = expectedBlake3?.trim().toLowerCase() ?? '';
    final normSha = expectedSha256?.trim().toLowerCase() ?? '';
    final digestKey = normB3.isNotEmpty ? 'b3=$normB3:sha=$normSha' : normSha;
    return fp.isEmpty
        ? 'https:$url:$digestKey:$maxBytes'
        : 'https:$url:$digestKey:$maxBytes:allow=$fp';
  }

  static Future<CachedPluginImage?> loadAsset(
    PluginService service, {
    required String pluginId,
    required BigInt? generation,
    required String relPath,
  }) {
    final epoch = _epochFor(pluginId);
    final key = assetKey(pluginId, generation, relPath);
    if (hasCached(key)) return Future.value(peek(key));
    final existing = _inFlight[key];
    if (existing != null) return existing;
    Future<CachedPluginImage?>? future;
    future = () async {
      try {
        final asset = await service.readAsset(pluginId, relPath);
        if (_epochFor(pluginId) != epoch) {
          return null;
        }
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
        if (future != null && identical(_inFlight[key], future)) {
          unawaited(_inFlight.remove(key));
        }
      }
    }();
    _inFlight[key] = future;
    return future;
  }

  static Future<CachedPluginImage?> loadRemoteHttps(
    Uri uri, {
    String? expectedBlake3,
    String? expectedSha256,
    int maxBytes = kMaxPluginAssetBytes,
    List<String> httpAllow = const [],
  }) {
    final policy = PluginHttpPolicy(httpAllow);
    if (!policy.checkUri(uri, httpsOnly: true)) {
      return Future.value(null);
    }
    final key = remoteKey(
      uri.toString(),
      expectedSha256,
      maxBytes,
      expectedBlake3: expectedBlake3,
      httpAllow: httpAllow,
    );
    if (hasCached(key)) {
      return Future.value(peek(key, maxBytes: maxBytes));
    }
    return _inFlight.putIfAbsent(key, () async {
      try {
        final outcome = await _fetchHttpsBounded(uri, maxBytes, policy);
        if (outcome.deterministicFailure) {
          _put(key, null, negativeTtl: _negativeTtl);
          return null;
        }
        final bytes = outcome.bytes;
        if (bytes == null || bytes.isEmpty || bytes.length > maxBytes) {
          return null;
        }
        final normBlake3 = expectedBlake3?.trim().toLowerCase();
        if (normBlake3 != null && normBlake3.isNotEmpty) {
          final actual = blake3HexDart(bytes).toLowerCase();
          if (actual != normBlake3) {
            _put(key, null, negativeTtl: _negativeTtl);
            return null;
          }
        }
        // TODO(#2369): remove legacy expectedSha256 check once catalogs drop iconSha256.
        final normSha256 = expectedSha256?.trim().toLowerCase();
        if (normSha256 != null && normSha256.isNotEmpty) {
          final actual = crypto.sha256.convert(bytes).toString().toLowerCase();
          if (actual != normSha256) {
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
  _fetchHttpsBounded(Uri uri, int maxBytes, PluginHttpPolicy policy) async {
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

    final client = PluginHttpPolicy.createPinnedHttpClient(
      policy,
      connectionTimeout: _httpTimeout,
    );
    try {
      var current = uri;
      for (var hop = 0; hop <= _maxRedirects; hop++) {
        if (!policy.checkUri(current, httpsOnly: true)) {
          return (bytes: null, deterministicFailure: true);
        }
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
          if (next.toString().length > kMaxUiImageUrlBytes ||
              !policy.checkUri(next, httpsOnly: true)) {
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
    var maxEpoch = _epochBase;
    for (final e in _pluginEpochs.values) {
      if (e > maxEpoch) maxEpoch = e;
    }
    _epochBase = maxEpoch + 1;
    _cache.clear();
    _negativeExpiry.clear();
    _inFlight.clear();
    _pluginEpochs.clear();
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
  final String? expectedBlake3;
  final String? expectedSha256;
  final bool allowNetwork;
  final List<String> httpAllow;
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
    this.expectedBlake3,
    this.expectedSha256,
    this.allowNetwork = false,
    this.httpAllow = const [],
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
  String? _listenedPluginId;
  int _reqSeq = 0;

  @override
  void initState() {
    super.initState();
    _syncSource();
  }

  @override
  void dispose() {
    _bindEvictionListener(null);
    super.dispose();
  }

  void _bindEvictionListener(String? pluginId) {
    if (_listenedPluginId == pluginId) return;
    if (_listenedPluginId != null) {
      PluginImageCache.removePluginListener(
        _listenedPluginId!,
        _onPluginCacheEvicted,
      );
    }
    _listenedPluginId = pluginId;
    if (pluginId != null) {
      PluginImageCache.addPluginListener(pluginId, _onPluginCacheEvicted);
    }
  }

  void _onPluginCacheEvicted() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(_syncSource);
      });
      return;
    }
    setState(_syncSource);
  }

  @override
  void didUpdateWidget(covariant PluginImageWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    final currentAssetKey = _currentAssetKey();
    final assetKeyChanged =
        currentAssetKey != null && currentAssetKey != _activeKey;
    if (assetKeyChanged ||
        oldWidget.src != widget.src ||
        oldWidget.bytes != widget.bytes ||
        oldWidget.mime != widget.mime ||
        oldWidget.pluginId != widget.pluginId ||
        oldWidget.pluginGeneration != widget.pluginGeneration ||
        oldWidget.expectedBlake3 != widget.expectedBlake3 ||
        oldWidget.expectedSha256 != widget.expectedSha256 ||
        oldWidget.allowNetwork != widget.allowNetwork ||
        !listEquals(oldWidget.httpAllow, widget.httpAllow) ||
        oldWidget.maxRemoteBytes != widget.maxRemoteBytes) {
      _syncSource();
    }
  }

  String? _currentAssetKey() {
    if (widget.bytes != null && widget.bytes!.isNotEmpty) return null;
    final pid = widget.pluginId;
    if (pid == null || pid.isEmpty) return null;
    final parsed = parsePluginUiImageSrc(
      widget.src,
      allowNetwork: widget.allowNetwork,
      httpAllow: widget.httpAllow,
    );
    if (parsed is ParsedPluginAssetSrc) {
      return PluginImageCache.assetKey(
        pid,
        widget.pluginGeneration,
        parsed.relPath,
      );
    }
    return null;
  }

  void _syncSource() {
    final seq = ++_reqSeq;
    final directBytes = widget.bytes;
    if (directBytes != null && directBytes.isNotEmpty) {
      _bindEvictionListener(null);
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
      httpAllow: widget.httpAllow,
    );
    switch (parsed) {
      case null:
        _bindEvictionListener(null);
        _activeKey = null;
        _loaded = null;
      case ParsedPluginBytesSrc(:final bytes, :final mime):
        _bindEvictionListener(null);
        _activeKey = null;
        _loaded = CachedPluginImage(bytes, mime);
      case ParsedPluginAssetSrc(:final relPath):
        final pid = widget.pluginId;
        if (pid == null || pid.isEmpty) {
          _bindEvictionListener(null);
          _activeKey = null;
          _loaded = null;
          return;
        }
        _bindEvictionListener(pid);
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
        _bindEvictionListener(null);
        final key = PluginImageCache.remoteKey(
          uri.toString(),
          widget.expectedSha256,
          widget.maxRemoteBytes,
          expectedBlake3: widget.expectedBlake3,
          httpAllow: widget.httpAllow,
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
            expectedBlake3: widget.expectedBlake3,
            expectedSha256: widget.expectedSha256,
            maxBytes: widget.maxRemoteBytes,
            httpAllow: widget.httpAllow,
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
        final dpr = (MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0)
            .clamp(1.0, 4.0);
        int? cacheW;
        int? cacheH;
        final intrinsic = parsePluginRasterDimensions(
          loaded.mime,
          loaded.bytes,
        );
        if (intrinsic != null && (w != null || h != null)) {
          final (iw, ih) = intrinsic;
          if (w != null && h != null) {
            final tw = (w * dpr).round().clamp(1, kMaxPluginRasterDimension);
            final th = (h * dpr).round().clamp(1, kMaxPluginRasterDimension);
            if (widget.fit == BoxFit.fill) {
              if (tw < iw || th < ih) {
                cacheW = tw < iw ? tw : iw;
                cacheH = th < ih ? th : ih;
              }
            } else {
              final scaleW = tw / iw;
              final scaleH = th / ih;
              final scale = widget.fit == BoxFit.cover
                  ? (scaleW > scaleH ? scaleW : scaleH)
                  : (scaleW < scaleH ? scaleW : scaleH);
              if (scale < 1.0) {
                cacheW = (iw * scale).round().clamp(1, iw);
              }
            }
          } else if (w != null) {
            final tw = (w * dpr).round().clamp(1, kMaxPluginRasterDimension);
            if (tw < iw) cacheW = tw;
          } else if (h != null) {
            final th = (h * dpr).round().clamp(1, kMaxPluginRasterDimension);
            if (th < ih) cacheH = th;
          }
        }
        img = ExtendedImage.memory(
          loaded.bytes,
          width: w,
          height: h,
          cacheWidth: cacheW,
          cacheHeight: cacheH,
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
