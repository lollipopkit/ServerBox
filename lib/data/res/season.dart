import 'package:flutter/foundation.dart' show visibleForTesting;

/// What the app offers for a part of the year only.
abstract final class Season {
  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  /// December to February by this device's date, everywhere: what it is for is
  /// the holidays and not the weather.
  static bool get winter {
    final month = clock().month;
    return month == 12 || month <= 2;
  }
}
