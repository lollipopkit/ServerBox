import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/view/widget/snow/field.dart';

void main() {
  const frame = 1 / 60;

  SnowField field({double? floor = 700}) => SnowField(random: math.Random(1))
    ..resize(400, 800, snowing: true)
    ..floor = floor;

  void run(SnowField f, double seconds, {bool snowing = true}) {
    for (var t = 0.0; t < seconds; t += frame) {
      f.step(frame, snowing: snowing);
    }
  }

  double total(SnowField f) => f.depth.fold(0, (a, b) => a + b);

  test('snow piles up on the floor, and stops at its limit', () {
    final f = field();
    run(f, 20);
    final early = total(f);
    expect(early, greaterThan(0));
    run(f, 60);
    expect(total(f), greaterThan(early));
    run(f, 600);
    expect(f.depth.reduce(math.max), lessThanOrEqualTo(SnowField.maxDepth * 1.1));
    expect(f.depth.reduce(math.min), greaterThanOrEqualTo(0));
  });

  test('with no floor it falls past and nothing piles up', () {
    final f = field(floor: null);
    run(f, 40);
    expect(total(f), 0);
  });

  test('a finger across the pile clears a way through it', () {
    final f = field();
    run(f, 120);
    final before = f.depth[66];
    f.touchDown(1, 150, 690);
    for (var x = 150.0; x <= 250; x += 10) {
      f.touchMove(1, x, 690, frame);
      f.step(frame, snowing: true);
    }
    expect(f.depth[66], lessThan(before * 0.5));
    f.touchUp(1);
    expect(f.touches, isEmpty);
  });

  test('a finger above the pile leaves it alone', () {
    final f = field();
    run(f, 120);
    final before = total(f);
    f
      ..touchDown(1, 200, 300)
      ..touchMove(1, 260, 320, frame);
    expect(total(f), before);
  });

  test('flakes are pushed away from a finger', () {
    final f = field(floor: null);
    run(f, 12);
    f.touchDown(1, 200, 400);
    run(f, 0.5);
    final near = [
      for (var i = 0; i < f.falling; i++)
        if (math.sqrt(math.pow(f.x[i] - 200, 2) + math.pow(f.y[i] - 400, 2)) < 25) i,
    ];
    expect(near, isEmpty);
  });

  test('once nothing falls everything lands and lies still', () {
    final f = field();
    run(f, 20);
    run(f, 40, snowing: false);
    expect(f.settled, isTrue);
    final lying = total(f);
    f.resume();
    f.step(frame, snowing: true);
    expect(f.settled, isFalse);
    expect(total(f), closeTo(lying, 5));
  });

  test('laid out where it does not snow, nothing falls until it does', () {
    final f = SnowField(random: math.Random(1))
      ..resize(400, 800, snowing: false)
      ..floor = 700;
    run(f, 30, snowing: false);
    expect(f.size.every((s) => s == 0), isTrue);
    expect(total(f), 0);
    f.resume();
    run(f, 30);
    expect(total(f), greaterThan(0));
  });

  test('a new height keeps the pile, a new width starts another', () {
    final f = field();
    run(f, 60);
    final lying = total(f);
    f.resize(400, 760, snowing: true);
    expect(total(f), lying);
    f.resize(500, 760, snowing: true);
    expect(total(f), 0);
  });
}
