import 'dart:ui' as ui;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// Warms up Impeller's offscreen `saveLayer` and blur pipelines on Linux right
/// after the first frame so Mesa drivers compile their MSAA offscreen PSOs
/// during post-launch idle instead of stalling the user's first page transition.
///
/// The warmup paints tiny background-colored primitives at alpha 1/255 across
/// two painted frames after the initial frame, then turns itself into a
/// zero-cost passthrough for the rest of the process lifetime.
class LinuxRendererWarmup extends StatefulWidget {
  const LinuxRendererWarmup({super.key, required this.child});

  final Widget child;

  /// Overrides the platform check in tests.
  @visibleForTesting
  static bool? enabledOverride;

  /// Counts warmup frames painted in tests.
  @visibleForTesting
  static int debugWarmupFramesPainted = 0;

  static bool _warmedUp = false;

  @visibleForTesting
  static bool get debugWarmedUp => _warmedUp;

  @visibleForTesting
  static void resetForTest() {
    _warmedUp = false;
    enabledOverride = null;
    debugWarmupFramesPainted = 0;
  }

  @override
  State<LinuxRendererWarmup> createState() => _LinuxRendererWarmupState();
}

class _LinuxRendererWarmupState extends State<LinuxRendererWarmup> {
  static const _totalWarmupSteps = 2;

  // Fixed for the lifetime of this State so toggling warmup never changes the
  // parent chain of `widget.child` (which would remount Navigator state).
  late final bool _active =
      (LinuxRendererWarmup.enabledOverride ?? isLinux) &&
      !LinuxRendererWarmup._warmedUp;

  int _step = 0;
  int _scheduledAdvanceForStep = 0;

  @override
  void initState() {
    super.initState();
    if (_active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || LinuxRendererWarmup._warmedUp || _step != 0) return;
        setState(() => _step = 1);
      });
    }
  }

  void _handleStepPainted(int paintedStep) {
    if (!mounted ||
        paintedStep != _step ||
        _scheduledAdvanceForStep == paintedStep) {
      return;
    }
    _scheduledAdvanceForStep = paintedStep;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _step != paintedStep) return;
      if (_step < _totalWarmupSteps) {
        setState(() => _step++);
      } else {
        LinuxRendererWarmup._warmedUp = true;
        setState(() => _step = 0);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_active) return widget.child;
    final theme = Theme.of(context);
    final rawBg = theme.scaffoldBackgroundColor;
    // Custom backgrounds set scaffoldBackgroundColor to transparent; fall back
    // to the theme surface color instead of turning transparent into black.
    final bg = rawBg.a == 0 ? theme.colorScheme.surface : rawBg;
    return _WarmupRenderObjectWidget(
      step: _step,
      color: bg,
      onStepPainted: _handleStepPainted,
      child: widget.child,
    );
  }
}

class _WarmupRenderObjectWidget extends SingleChildRenderObjectWidget {
  const _WarmupRenderObjectWidget({
    required this.step,
    required this.color,
    required this.onStepPainted,
    required super.child,
  });

  final int step;
  final Color color;
  final ValueChanged<int> onStepPainted;

  @override
  _RenderLinuxRendererWarmup createRenderObject(BuildContext context) {
    return _RenderLinuxRendererWarmup(
      step,
      color,
      Directionality.maybeOf(context) ?? TextDirection.ltr,
      onStepPainted,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderLinuxRendererWarmup renderObject,
  ) {
    renderObject
      ..step = step
      ..color = color
      ..textDirection = Directionality.maybeOf(context) ?? TextDirection.ltr
      ..onStepPainted = onStepPainted;
  }
}

class _RenderLinuxRendererWarmup extends RenderProxyBox {
  _RenderLinuxRendererWarmup(
    this._step,
    this._color,
    this._textDirection,
    this.onStepPainted,
  );

  int _step;
  Color _color;
  TextDirection _textDirection;
  ValueChanged<int> onStepPainted;
  TextPainter? _textPainter;

  set step(int value) {
    if (_step == value) return;
    _step = value;
    if (_step == 0) {
      _disposeTextPainter();
    }
    markNeedsPaint();
  }

  set color(Color value) {
    if (_color == value) return;
    _color = value;
    _disposeTextPainter();
    if (_step > 0) markNeedsPaint();
  }

  set textDirection(TextDirection value) {
    if (_textDirection == value) return;
    _textDirection = value;
    _disposeTextPainter();
    if (_step > 0) markNeedsPaint();
  }

  void _disposeTextPainter() {
    _textPainter?.dispose();
    _textPainter = null;
  }

  TextPainter _ensureTextPainter(Color paintColor) {
    final existing = _textPainter;
    if (existing != null) return existing;
    final painter = TextPainter(
      text: TextSpan(
        text: '0',
        style: TextStyle(fontSize: 10, color: paintColor),
      ),
      textDirection: _textDirection,
      maxLines: 1,
    )..layout();
    _textPainter = painter;
    return painter;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    final step = _step;
    if (step <= 0) return;
    if (size.width < 24 || size.height < 24) return;

    assert(() {
      LinuxRendererWarmup.debugWarmupFramesPainted++;
      return true;
    }());

    final canvas = context.canvas;
    // Match the scaffold/surface color so blending at alpha 1/255 leaves pixels
    // visually unchanged while preventing Impeller from eliding the layer.
    final baseColor = _color.withValues(alpha: 1.0);
    final layerPaint = Paint()..color = const Color.fromARGB(1, 255, 255, 255);
    final primarySize = step == 1 ? 16.0 : 20.0;
    final primaryRect = offset & Size.square(primarySize);

    canvas.save();
    try {
      canvas.clipRect(offset & const Size.square(24));

      // Warm up offscreen MSAA saveLayer + clip + solid/stroke/gradient/blur/
      // path/colorFilter/glyph pipelines.
      canvas.saveLayer(primaryRect, layerPaint);
      try {
        final rrect = RRect.fromRectAndRadius(
          primaryRect.deflate(1),
          const Radius.circular(4),
        );
        canvas.clipRRect(rrect);

        canvas.drawRRect(rrect, Paint()..color = baseColor);
        canvas.drawRRect(
          rrect,
          Paint()
            ..color = baseColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1,
        );
        canvas.drawRRect(
          rrect,
          Paint()
            ..shader = ui.Gradient.linear(
              primaryRect.topLeft,
              primaryRect.bottomRight,
              [baseColor, baseColor],
            ),
        );
        canvas.drawRRect(
          rrect,
          Paint()
            ..color = baseColor
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
        );
        final path = Path()
          ..moveTo(primaryRect.left + 2, primaryRect.bottom - 2)
          ..lineTo(primaryRect.center.dx, primaryRect.top + 3)
          ..lineTo(primaryRect.right - 2, primaryRect.bottom - 2)
          ..close();
        canvas.drawPath(path, Paint()..color = baseColor);
        canvas.drawPath(
          path,
          Paint()
            ..color = baseColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5,
        );
        canvas.drawCircle(primaryRect.center, 3, Paint()..color = baseColor);
        _ensureTextPainter(baseColor).paint(canvas, offset + const Offset(2, 2));
      } finally {
        canvas.restore();
      }

      // Exercise the GPU color-filter pipeline on a subpass texture; solid
      // primitives fold ColorFilter.mode on the CPU in Impeller.
      final filterRect = offset & const Size.square(12);
      final filterLayerPaint = Paint()
        ..color = const Color.fromARGB(1, 255, 255, 255)
        ..colorFilter = ColorFilter.mode(baseColor, BlendMode.srcIn);
      canvas.saveLayer(filterRect, filterLayerPaint);
      try {
        canvas.drawCircle(filterRect.center, 3, Paint()..color = baseColor);
      } finally {
        canvas.restore();
      }

      // Allocate a second offscreen layer with an ImageFilter.blur to warm up
      // BackdropFilter/GaussianBlur pipelines and flush Mesa's threaded context
      // queue across distinct texture sizes.
      final blurSize = step == 1 ? 24.0 : 18.0;
      final blurRect = offset & Size.square(blurSize);
      final blurLayerPaint = Paint()
        ..color = const Color.fromARGB(1, 255, 255, 255)
        ..imageFilter = ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4);
      canvas.saveLayer(blurRect, blurLayerPaint);
      try {
        canvas.drawRRect(
          RRect.fromRectAndRadius(blurRect.deflate(2), const Radius.circular(4)),
          Paint()..color = baseColor,
        );
      } finally {
        canvas.restore();
      }
    } finally {
      canvas.restore();
    }

    onStepPainted(step);
  }

  @override
  void dispose() {
    _disposeTextPainter();
    super.dispose();
  }
}
