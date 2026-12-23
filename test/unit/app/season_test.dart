import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/res/season.dart';

void main() {
  test('winter is December to February', () {
    bool winterOn(int month, int day) {
      Season.clock = () => DateTime(2026, month, day);
      return Season.winter;
    }

    expect([for (var m = 1; m <= 12; m++) if (winterOn(m, 1)) m], [1, 2, 12]);
    expect(winterOn(11, 30), isFalse);
    expect(winterOn(2, 28), isTrue);
  });
}
