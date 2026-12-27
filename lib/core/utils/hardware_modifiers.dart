import 'package:flutter/services.dart';

/// Releases modifier keys that Flutter still reports as held after the app
/// lost focus.
///
/// A key released while another window has focus never reaches Flutter, so
/// [HardwareKeyboard.logicalKeysPressed] can keep it forever
/// (flutter/flutter#99330). Anything that reads that set on a click — such as
/// the server list's Ctrl/Shift-click selection — then treats every later
/// click as modified, even after the selection is cleared. Call this when the
/// window loses or regains focus.
void releaseStaleModifiers() {
  final keyboard = HardwareKeyboard.instance;
  for (final physicalKey in keyboard.physicalKeysPressed.toList()) {
    final logicalKey = keyboard.lookUpLayout(physicalKey);
    if (logicalKey == null || !_isModifier(logicalKey)) continue;
    keyboard.handleKeyEvent(
      KeyUpEvent(
        physicalKey: physicalKey,
        logicalKey: logicalKey,
        timeStamp: Duration.zero,
        synthesized: true,
      ),
    );
  }
}

bool _isModifier(LogicalKeyboardKey key) =>
    key == LogicalKeyboardKey.controlLeft ||
    key == LogicalKeyboardKey.controlRight ||
    key == LogicalKeyboardKey.shiftLeft ||
    key == LogicalKeyboardKey.shiftRight ||
    key == LogicalKeyboardKey.altLeft ||
    key == LogicalKeyboardKey.altRight ||
    key == LogicalKeyboardKey.metaLeft ||
    key == LogicalKeyboardKey.metaRight;
