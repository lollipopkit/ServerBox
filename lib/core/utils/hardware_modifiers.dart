import 'dart:ui' show AppLifecycleState;

import 'package:flutter/services.dart';

/// Whether [key] is a hardware modifier key (Ctrl, Shift, Alt/AltGr, Meta).
bool isHardwareModifierKey(LogicalKeyboardKey key) =>
    key == LogicalKeyboardKey.controlLeft ||
    key == LogicalKeyboardKey.controlRight ||
    key == LogicalKeyboardKey.control ||
    key == LogicalKeyboardKey.shiftLeft ||
    key == LogicalKeyboardKey.shiftRight ||
    key == LogicalKeyboardKey.shift ||
    key == LogicalKeyboardKey.altLeft ||
    key == LogicalKeyboardKey.altRight ||
    key == LogicalKeyboardKey.alt ||
    key == LogicalKeyboardKey.altGraph ||
    key == LogicalKeyboardKey.metaLeft ||
    key == LogicalKeyboardKey.metaRight ||
    key == LogicalKeyboardKey.meta;

/// Releases modifier keys that Flutter still reports as held after the app
/// lost focus.
///
/// TODO(#2423): remove this workaround once upstream flutter/flutter#99330 is
/// fixed and ServerBox upgrades to a Flutter release that syncs keyboard state
/// across focus transitions.
///
/// A key released while another window has focus never reaches Flutter, so
/// [HardwareKeyboard.logicalKeysPressed] can keep it forever. Any caller
/// reading that state — server list and file browser selection, drag-drop Alt
/// modifiers, terminal/remote-desktop shortcuts — then treats later input as
/// modified.
void releaseStaleModifiers() {
  final keyboard = HardwareKeyboard.instance;
  for (final physicalKey in keyboard.physicalKeysPressed.toList()) {
    final logicalKey = keyboard.lookUpLayout(physicalKey);
    if (logicalKey == null || !isHardwareModifierKey(logicalKey)) continue;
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

/// Releases stale modifier keys across focus-loss and resume lifecycle edges.
///
/// Clearing on `inactive`/`hidden`/`paused` drops modifiers as soon as focus
/// leaves; clearing on `resumed` as well catches platforms where a focus return
/// arrives without a prior `inactive` transition.
void releaseStaleModifiersForLifecycle(AppLifecycleState state) {
  switch (state) {
    case AppLifecycleState.inactive:
    case AppLifecycleState.hidden:
    case AppLifecycleState.paused:
    case AppLifecycleState.resumed:
      releaseStaleModifiers();
    case AppLifecycleState.detached:
      break;
  }
}
