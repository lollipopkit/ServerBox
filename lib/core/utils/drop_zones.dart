import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;

/// Which drop targets a drag from another app is over right now.
///
/// On Android a drop's files are copied in before anything can read them
/// (`DropListener`), so the copy is made only where a target will take them:
/// the native side asks [accepting] before it starts and [takeConsumed] right
/// after `performOperation` so unconsumed copies are deleted immediately.
abstract final class DropZones {
  static final _hovered = <Object>{};
  static final _consumed = <String>{};

  static bool get accepting => _hovered.isNotEmpty;

  static void enter(Object zone) => _hovered.add(zone);

  static void leave(Object zone) => _hovered.remove(zone);

  static void markConsumed(Iterable<String> paths) {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    _consumed.addAll(paths);
  }

  static bool takeConsumed(List<String> paths) {
    if (paths.isEmpty) return false;
    var any = false;
    for (final path in paths) {
      if (_consumed.remove(path)) any = true;
    }
    return any;
  }
}
