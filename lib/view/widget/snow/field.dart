import 'dart:math' as math;
import 'dart:typed_data';

/// A finger on the snow, in the field's own coordinates.
final class SnowTouch {
  double x = 0, y = 0;

  /// Points per second, falling to nothing while the finger rests.
  double vx = 0, vy = 0;
}

/// The snow itself: flakes falling, what they pile up into, and what a finger
/// does to both. No drawing and no clock of its own.
///
/// Everything is in arrays sized once per [resize]: a step allocates nothing,
/// so it can run on every frame without feeding the collector.
final class SnowField {
  SnowField({math.Random? random}) : _random = random ?? math.Random();

  final math.Random _random;

  /// How wide a column of the pile is.
  static const columnWidth = 3.0;

  /// The tallest the pile gets, where it is tallest.
  static const maxDepth = 24.0;

  /// Flakes kept for what a finger throws up, after the falling ones.
  static const puffs = 72;

  static const _touchRadius = 84.0;
  static const _digRadius = 26.0;

  /// The steepest the pile stands before it slides, per column.
  static const _slope = 2.4;

  double _width = 0, _height = 0;
  double get width => _width;
  double get height => _height;

  /// Where the pile rests, or null where flakes fall out of the bottom.
  double? floor;

  int _falling = 0;
  int get falling => _falling;
  int get count => _falling + puffs;

  // Per flake. `size` is 0 while a puff is not in the air.
  Float32List x = Float32List(0), y = Float32List(0), size = Float32List(0);
  Float32List angle = Float32List(0);
  Float32List _vx = Float32List(0), _vy = Float32List(0);
  Float32List _drift = Float32List(0), _phase = Float32List(0);

  /// The pile's height at every column's edge.
  Float32List depth = Float32List(0);

  /// How deep each column may get: uneven, as a drift is.
  Float32List _limit = Float32List(0);

  double _time = 0;
  int _nextPuff = 0;

  /// Whether anything still moves with no more snow falling.
  bool get settled => _airborne == 0 && !_sliding;
  int _airborne = 0;
  bool _sliding = false;

  final touches = <int, SnowTouch>{};

  /// Lays the field out for [width] by [height], keeping the pile where the
  /// width did not change. What falls starts over with a new number of flakes,
  /// and only where it is [snowing].
  void resize(double width, double height, {required bool snowing}) {
    if (width == _width && height == _height) return;
    final oldWidth = _width;
    _width = width;
    _height = height;
    // By area, so a tablet snows as a phone does; bounded, so a wall-sized
    // window does not.
    final wanted = (width * height / 3200).round().clamp(40, 260);
    if (wanted != _falling) {
      _falling = wanted;
      final n = count;
      x = Float32List(n);
      y = Float32List(n);
      size = Float32List(n);
      angle = Float32List(n);
      _vx = Float32List(n);
      _vy = Float32List(n);
      _drift = Float32List(n);
      _phase = Float32List(n);
      _airborne = 0;
      if (snowing) resume();
    }
    if (width != oldWidth) {
      final columns = (width / columnWidth).ceil() + 1;
      depth = Float32List(columns);
      _limit = Float32List(columns);
      final a = _random.nextDouble() * 6, b = _random.nextDouble() * 6;
      for (var c = 0; c < columns; c++) {
        final at = c * columnWidth;
        _limit[c] =
            maxDepth * (0.72 + 0.17 * math.sin(at / 47 + a) + 0.11 * math.sin(at / 19 + b));
      }
    }
  }

  void _spawn(int i, double top) {
    // Squared, so most are small and far and a few are large and near.
    final near = _random.nextDouble();
    size[i] = 2.2 + 5.8 * near * near;
    x[i] = _random.nextDouble() * _width;
    y[i] = top;
    _vx[i] = 0;
    _vy[i] = _fall(size[i]);
    _phase[i] = _random.nextDouble() * 2 * math.pi;
    _drift[i] = 8 + 16 * _random.nextDouble();
    angle[i] = _random.nextDouble() * math.pi;
  }

  static double _fall(double size) => 34 + 13 * size;

  double _depthAt(double at) {
    if (depth.isEmpty) return 0;
    final c = (at / columnWidth).round();
    return depth[c < 0 ? 0 : (c >= depth.length ? depth.length - 1 : c)];
  }

  /// Moves everything on by [dt] seconds. Nothing new falls unless [snowing]:
  /// what is in the air comes down and stays down.
  void step(double dt, {required bool snowing}) {
    _time += dt;
    final floor = this.floor;
    final easing = 1 - math.exp(-2.6 * dt);
    _airborne = 0;
    for (var i = 0; i < count; i++) {
      final s = size[i];
      if (s == 0) continue;
      final puff = i >= _falling;
      final sway = math.sin(_time * 0.9 + _phase[i]) * _drift[i];
      _vx[i] += ((puff ? 0 : sway) - _vx[i]) * easing;
      _vy[i] += (_fall(s) * (puff ? 1.5 : 1) - _vy[i]) * easing;
      for (final touch in touches.values) {
        final dx = x[i] - touch.x, dy = y[i] - touch.y;
        final squared = dx * dx + dy * dy;
        if (squared >= _touchRadius * _touchRadius) continue;
        final distance = math.sqrt(squared) + 0.01;
        final near = 1 - distance / _touchRadius;
        final push = 1500 * near * near * dt;
        final carry = math.min(1.0, 9 * near * dt);
        _vx[i] += dx / distance * push + (touch.vx - _vx[i]) * carry;
        _vy[i] += dy / distance * push + (touch.vy - _vy[i]) * carry;
      }
      x[i] += _vx[i] * dt;
      y[i] += _vy[i] * dt;
      angle[i] += (0.25 + _vx[i].abs() * 0.01) * dt * (i.isEven ? 1 : -1);

      final ground = floor == null ? _height + s : floor - _depthAt(x[i]);
      // Going up it cannot land, however deep it starts.
      if (y[i] >= ground && _vy[i] > 0) {
        if (floor != null) _deposit(x[i], s * (puff ? 0.55 : 0.5));
        if (puff || !snowing) {
          size[i] = 0;
        } else {
          _spawn(i, -s - _random.nextDouble() * 40);
        }
        continue;
      }
      if (!puff) {
        // Blown off one side, it is back on the other.
        if (x[i] < -12) x[i] += _width + 24;
        if (x[i] > _width + 12) x[i] -= _width + 24;
      }
      _airborne++;
    }
    for (final touch in touches.values) {
      final slowing = math.exp(-10 * dt);
      touch.vx *= slowing;
      touch.vy *= slowing;
    }
    _slide();
  }

  /// Every flake not in the air is sent out from above the top, over a
  /// screenful: the snow arrives.
  void resume() {
    for (var i = 0; i < _falling; i++) {
      if (size[i] == 0) _spawn(i, -_random.nextDouble() * _height);
    }
  }

  void _deposit(double at, double amount) {
    final centre = (at / columnWidth).round();
    for (var o = -4; o <= 4; o++) {
      final c = centre + o;
      if (c < 0 || c >= depth.length) continue;
      final room = 1 - depth[c] / _limit[c];
      if (room <= 0) continue;
      depth[c] += amount * 0.34 * (1 - o.abs() / 5) * math.min(1, room * 2.5);
    }
  }

  /// Too steep slides, and what is left is eased: a heap, not a bar chart.
  void _slide() {
    _sliding = false;
    for (var c = 0; c + 1 < depth.length; c++) {
      final step = depth[c] - depth[c + 1];
      final over = step.abs() - _slope;
      if (over > 0) {
        final moved = (over * 0.4) * step.sign;
        depth[c] -= moved;
        depth[c + 1] += moved;
        if (over > 0.05) _sliding = true;
      } else {
        final eased = step * 0.02;
        depth[c] -= eased;
        depth[c + 1] += eased;
      }
    }
  }

  /// A finger down at ([atX], [atY]).
  void touchDown(int id, double atX, double atY) {
    touches[id] = SnowTouch()
      ..x = atX
      ..y = atY;
    _dig(atX, atY, 0, 0.5);
  }

  /// The finger [id] moved to ([atX], [atY]) in [dt] seconds.
  void touchMove(int id, double atX, double atY, double dt) {
    final touch = touches[id];
    if (touch == null) return;
    final dx = atX - touch.x, dy = atY - touch.y;
    if (dt > 0) {
      touch.vx = (touch.vx * 0.4 + dx / dt * 0.6).clamp(-1800.0, 1800.0);
      touch.vy = (touch.vy * 0.4 + dy / dt * 0.6).clamp(-1800.0, 1800.0);
    }
    // A quick swipe reports points far apart: ploughed all the way between.
    final length = math.sqrt(dx * dx + dy * dy);
    final steps = math.min(12, (length / 12).ceil());
    for (var k = 1; k <= steps; k++) {
      final t = k / steps;
      _dig(touch.x + dx * t, touch.y + dy * t, dx, math.min(0.5, length / steps / 24));
    }
    touch
      ..x = atX
      ..y = atY;
  }

  void touchUp(int id) => touches.remove(id);

  /// Clears the pile around ([atX], [atY]): half is pushed the way the finger
  /// goes, and the rest thrown up.
  void _dig(double atX, double atY, double towards, double strength) {
    final floor = this.floor;
    if (floor == null || depth.isEmpty) return;
    if (atY < floor - _depthAt(atX) - 14 || atY > floor + _digRadius) return;
    final centre = (atX / columnWidth).round();
    const reach = _digRadius ~/ columnWidth;
    var taken = 0.0;
    for (var o = -reach; o <= reach; o++) {
      final c = centre + o;
      if (c < 0 || c >= depth.length) continue;
      final near = 1 - (o / reach) * (o / reach);
      final cut = depth[c] * strength * near;
      depth[c] -= cut;
      taken += cut;
    }
    if (taken < 0.5) return;
    _sliding = true;

    final way = towards.sign.toInt();
    final banks = way == 0 ? const [-1, 1] : [way];
    for (final bank in banks) {
      for (var o = 0; o < 6; o++) {
        final c = centre + bank * (reach + o);
        if (c < 0 || c >= depth.length) continue;
        depth[c] = math.min(maxDepth * 1.35, depth[c] + taken * 0.5 / (6 * banks.length));
      }
    }

    final thrown = math.min(7, (taken / 9).ceil());
    for (var k = 0; k < thrown; k++) {
      final i = _falling + _nextPuff;
      _nextPuff = (_nextPuff + 1) % puffs;
      final spread = _random.nextDouble() * 2 - 1;
      size[i] = 1.8 + 3.2 * _random.nextDouble();
      x[i] = atX + spread * _digRadius * 0.7;
      y[i] = floor - _depthAt(x[i]) - 1;
      _vx[i] = spread * 90 + towards.clamp(-24.0, 24.0) * 7;
      _vy[i] = -(90 + 170 * _random.nextDouble());
      angle[i] = spread * math.pi;
    }
  }
}
