import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/view/widget/snow/field.dart';

/// Snow over [child], piling up on the bar at its foot, where a finger pushes
/// it about.
///
/// What it costs a frame is one [SnowField.step], one `drawRawAtlas` for every
/// flake and one `drawVertices` for the pile, in a layer of its own: nothing
/// under it is built, laid out or painted again. Nothing runs at all while it
/// is off, while the snow lies still, or with motion reduced; and it stops
/// falling once nobody has touched it for [idleAfter].
class SnowScene extends StatefulWidget {
  const SnowScene({
    super.key,
    required this.enabled,
    required this.snowing,
    this.barKey,
    this.restsAtBottom = false,
    required this.child,
  });

  static const idleAfter = Duration(minutes: 1);

  final bool enabled;

  /// Whether it falls here, on the page being shown. The pile stays either way.
  final bool snowing;

  /// The bar the snow lies on. Null, or with nothing under it, there is none
  /// and the snow falls past the bottom.
  final GlobalKey? barKey;

  /// Lies on the scene's own bottom edge where there is no [barKey]: the bar
  /// is what the scene stands on.
  final bool restsAtBottom;

  final Widget child;

  @override
  State<SnowScene> createState() => _SnowSceneState();
}

class _SnowSceneState extends State<SnowScene>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _field = SnowField();
  final _frame = _Frame();
  final _paintKey = GlobalKey();
  late final Ticker _ticker = createTicker(_tick);
  Duration _last = Duration.zero;
  final _movedAt = <int, Duration>{};

  /// How long it has been snowing at nobody.
  Duration _idle = Duration.zero;

  static const _longestFrame = Duration(seconds: 1);

  bool get _snowing => widget.snowing && _idle < SnowScene.idleAfter;

  bool get _on => widget.enabled && !context.reduceMotion;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _attend();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(SnowScene old) {
    super.didUpdateWidget(old);
    if ((widget.snowing && !old.snowing) || (widget.enabled && !old.enabled)) {
      _idle = Duration.zero;
      if (widget.snowing) _field.resume();
    }
    _sync();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    _frame.dispose();
    super.dispose();
  }

  void _sync() {
    if (_on) {
      _wake();
    } else if (_ticker.isActive) {
      _ticker.stop();
    }
  }

  void _wake() {
    if (_ticker.isActive || !_on) return;
    _last = Duration.zero;
    _ticker.start();
  }

  /// Somebody is here: it snows on, or again.
  void _attend() {
    if (!_on) return;
    final stopped = _idle >= SnowScene.idleAfter;
    _idle = Duration.zero;
    if (stopped && widget.snowing) _field.resume();
    _wake();
  }

  void _tick(Duration elapsed) {
    final box = _paintKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    _field
      ..resize(box.size.width, box.size.height, snowing: _snowing)
      ..floor = _floor();
    // Bounded: after a stall the snow goes on from where it was.
    final passed = elapsed - _last;
    final dt = math.min(passed.inMicroseconds / 1e6, 1 / 30);
    _last = elapsed;
    // The whole of a slow frame, but not of the time spent under another page,
    // which comes as one frame.
    _idle = _field.touches.isEmpty
        ? _idle + (passed < _longestFrame ? passed : _longestFrame)
        : Duration.zero;
    final snowing = _snowing;
    _field.step(dt, snowing: snowing);
    _frame.changed();
    if (!snowing && _field.settled && _field.touches.isEmpty) _ticker.stop();
  }

  double? _floor() {
    if (widget.barKey == null) return widget.restsAtBottom ? _field.height : null;
    final bar = widget.barKey?.currentContext?.findRenderObject();
    if (bar is! RenderBox || !bar.hasSize || !bar.attached) return null;
    return bar.localToGlobal(Offset.zero, ancestor: context.findRenderObject()).dy;
  }

  void _down(PointerDownEvent e) {
    if (!_on) return;
    _movedAt[e.pointer] = e.timeStamp;
    _field.touchDown(e.pointer, e.localPosition.dx, e.localPosition.dy);
    _attend();
  }

  void _move(PointerMoveEvent e) {
    final last = _movedAt[e.pointer];
    if (last == null) return;
    _movedAt[e.pointer] = e.timeStamp;
    _field.touchMove(
      e.pointer,
      e.localPosition.dx,
      e.localPosition.dy,
      (e.timeStamp - last).inMicroseconds / 1e6,
    );
    _attend();
  }

  void _up(PointerEvent e) {
    _movedAt.remove(e.pointer);
    _field.touchUp(e.pointer);
  }

  @override
  Widget build(BuildContext context) {
    // Told of every pointer and claiming none: what is under the finger is
    // tapped and scrolled as ever.
    return Listener(
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _up,
      onPointerCancel: _up,
      onPointerHover: (_) => _attend(),
      onPointerSignal: (_) => _attend(),
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (_on)
            IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  key: _paintKey,
                  willChange: true,
                  painter: _SnowPainter(
                    field: _field,
                    frame: _frame,
                    dark: context.isDark,
                    pixelRatio: MediaQuery.devicePixelRatioOf(context),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// What is handed to the GPU, kept between frames and refilled.
final class _Frame extends ChangeNotifier {
  void changed() => notifyListeners();

  ui.Image? _atlas;
  double _ratio = 0;

  Float32List transforms = Float32List(0);
  Float32List rects = Float32List(0);
  Int32List colors = Int32List(0);
  bool? _dark;

  Float32List pile = Float32List(0);
  Int32List pileColors = Int32List(0);
  Uint16List pileIndices = Uint16List(0);

  /// One sprite's side, in points: a soft dot, and a crystal beside it.
  static const sprite = 16.0;

  ui.Image atlas(double ratio) {
    if (_atlas case final kept? when _ratio == ratio) return kept;
    _atlas?.dispose();
    _ratio = ratio;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(ratio);
    const centre = Offset(sprite / 2, sprite / 2);
    canvas.drawCircle(
      centre,
      sprite / 2,
      Paint()
        ..shader = ui.Gradient.radial(
          centre,
          sprite / 2,
          const [Color(0xFFFFFFFF), Color(0xFFFFFFFF), Color(0x00FFFFFF)],
          const [0, 0.55, 1],
        ),
    );
    final arm = Paint()
      ..color = const Color(0xFFFFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.3;
    canvas.translate(sprite * 1.5, sprite / 2);
    for (var k = 0; k < 6; k++) {
      canvas
        ..drawLine(Offset.zero, const Offset(0, -7), arm)
        ..drawLine(const Offset(0, -4), const Offset(-2, -5.8), arm)
        ..drawLine(const Offset(0, -4), const Offset(2, -5.8), arm)
        ..rotate(math.pi / 3);
    }
    final picture = recorder.endRecording();
    final image = picture.toImageSync(
      (sprite * 2 * ratio).ceil(),
      (sprite * ratio).ceil(),
    );
    picture.dispose();
    return _atlas = image;
  }

  void fit(SnowField field, bool dark, double ratio) {
    final n = field.count;
    if (transforms.length != n * 4) {
      transforms = Float32List(n * 4);
      rects = Float32List(n * 4);
      colors = Int32List(n);
      _dark = null;
    }
    final columns = field.depth.length;
    if (pile.length != columns * 6) {
      pile = Float32List(columns * 6);
      pileColors = Int32List(columns * 3);
      pileIndices = Uint16List((columns - 1) * 12);
      var at = 0;
      for (var c = 0; c + 1 < columns; c++) {
        for (var row = 0; row < 2; row++) {
          final a = c * 3 + row, b = a + 3;
          for (final v in [a, b, a + 1, a + 1, b, b + 1]) {
            pileIndices[at++] = v;
          }
        }
      }
      _dark = null;
    }
    if (_dark != dark) {
      _dark = dark;
      // White is nothing on a light page: there it is the shade of the snow
      // that is seen.
      final (rim, body, foot) = dark
          ? (0x00FFFFFF, 0xFFFFFFFF, 0xFFC9D8EC)
          : (0x007FA3D1, 0xFFB9CEEA, 0xFFF4F8FE);
      for (var c = 0; c < columns; c++) {
        pileColors[c * 3] = rim;
        pileColors[c * 3 + 1] = body;
        pileColors[c * 3 + 2] = foot;
      }
    }
  }

  @override
  void dispose() {
    _atlas?.dispose();
    super.dispose();
  }
}

final class _SnowPainter extends CustomPainter {
  _SnowPainter({
    required this.field,
    required this.frame,
    required this.dark,
    required this.pixelRatio,
  }) : super(repaint: frame);

  final SnowField field;
  final _Frame frame;
  final bool dark;
  final double pixelRatio;

  static final _paint = Paint()..filterQuality = FilterQuality.low;

  @override
  void paint(Canvas canvas, Size size) {
    if (field.count == SnowField.puffs) return;
    frame.fit(field, dark, pixelRatio);
    _paintPile(canvas);
    _paintFlakes(canvas);
  }

  void _paintPile(Canvas canvas) {
    final floor = field.floor;
    if (floor == null) return;
    final pile = frame.pile, depth = field.depth;
    var at = 0;
    for (var c = 0; c < depth.length; c++) {
      final x = c * SnowField.columnWidth, top = floor - depth[c];
      // The rim fades out over a point: an edge no triangle has by itself.
      pile[at] = x;
      pile[at + 1] = top - math.min(1.2, depth[c]);
      pile[at + 2] = x;
      pile[at + 3] = top;
      pile[at + 4] = x;
      pile[at + 5] = floor;
      at += 6;
    }
    final vertices = ui.Vertices.raw(
      ui.VertexMode.triangles,
      pile,
      colors: frame.pileColors,
      indices: frame.pileIndices,
    );
    canvas.drawVertices(vertices, BlendMode.modulate, _paint);
    vertices.dispose();
  }

  void _paintFlakes(Canvas canvas) {
    final atlas = frame.atlas(pixelRatio);
    final side = _Frame.sprite * pixelRatio;
    final transforms = frame.transforms, rects = frame.rects, colors = frame.colors;
    final tint = dark ? 0xFFFFFF : 0x86A8D2;
    for (var i = 0; i < field.count; i++) {
      final s = field.size[i], at = i * 4;
      // A crystal only where it is large enough to be seen as one.
      final crystal = s > 5;
      final scale = s * (crystal ? 1.9 : 1) / side;
      final cos = math.cos(field.angle[i]) * scale;
      final sin = math.sin(field.angle[i]) * scale;
      transforms[at] = cos;
      transforms[at + 1] = sin;
      transforms[at + 2] = field.x[i] - (cos - sin) * side / 2;
      transforms[at + 3] = field.y[i] - (sin + cos) * side / 2;
      final left = crystal ? side : 0.0;
      rects[at] = left;
      rects[at + 1] = 0;
      rects[at + 2] = left + side;
      rects[at + 3] = side;
      final alpha = s == 0 ? 0 : (110 + 18 * s).clamp(0, 235).toInt();
      colors[i] = alpha << 24 | tint;
    }
    canvas.drawRawAtlas(atlas, transforms, rects, colors, BlendMode.modulate, null, _paint);
  }

  @override
  bool shouldRepaint(_SnowPainter old) =>
      old.dark != dark || old.pixelRatio != pixelRatio;
}
