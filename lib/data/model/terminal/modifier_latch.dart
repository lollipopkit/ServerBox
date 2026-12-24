import 'dart:ui';

import 'package:clock/clock.dart';
import 'package:flutter/gestures.dart' show kDoubleTapTimeout;

/// What a tapped modifier on a key bar is doing.
enum ModifierLatch {
  off,

  /// On for the next key.
  once,

  /// On until it is tapped again.
  locked;

  bool get isOn => this != off;

  /// After a key was sent with it.
  ModifierLatch get used => this == once ? off : this;
}

/// Turns the taps on one key bar's modifiers into latches, as a phone keyboard
/// does with Shift: a tap is for one key, a second straight after locks.
///
/// Told by the time between them, not by a double tap recognizer, which would
/// hold the first tap back until it knew there was no second.
final class ModifierTaps {
  Object? _last;
  DateTime? _at;

  /// The latch of [modifier], at [now], once tapped.
  ///
  /// With [holds] a single tap already stays on, so there is nothing to lock.
  ModifierLatch tap(Object modifier, ModifierLatch now, {bool holds = false}) {
    final at = clock.now();
    final again =
        _last == modifier && at.difference(_at!).abs() <= kDoubleTapTimeout;
    _last = modifier;
    _at = at;
    return switch (now) {
      ModifierLatch.off => holds ? ModifierLatch.locked : ModifierLatch.once,
      // A screen reader's own double tap is one tap here, and a second within
      // the window is out of reach: there, the next one locks whenever it is.
      ModifierLatch.once when again || _hasScreenReader => ModifierLatch.locked,
      ModifierLatch.once || ModifierLatch.locked => ModifierLatch.off,
    };
  }

  static bool get _hasScreenReader =>
      PlatformDispatcher.instance.accessibilityFeatures.accessibleNavigation;
}
