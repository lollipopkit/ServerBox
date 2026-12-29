import 'dart:async';
import 'dart:typed_data';

import 'package:extended_image/extended_image.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/plugin/plugin_image_cache.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';

export 'package:server_box/core/plugin/plugin_image_cache.dart';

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
            service.readAsset,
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
