import 'dart:ui' show AppLifecycleState;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/utils/hardware_modifiers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  KeyDownEvent down(PhysicalKeyboardKey physical, LogicalKeyboardKey logical) =>
      KeyDownEvent(
        physicalKey: physical,
        logicalKey: logical,
        timeStamp: Duration.zero,
      );

  tearDown(() {
    final keyboard = HardwareKeyboard.instance;
    for (final physical in keyboard.physicalKeysPressed.toList()) {
      final logical = keyboard.lookUpLayout(physical);
      if (logical == null) continue;
      keyboard.handleKeyEvent(
        KeyUpEvent(
          physicalKey: physical,
          logicalKey: logical,
          timeStamp: Duration.zero,
        ),
      );
    }
  });

  test('releases modifiers Flutter still thinks are held', () {
    final keyboard = HardwareKeyboard.instance;
    final dispatched = <KeyEvent>[];
    bool record(KeyEvent event) {
      dispatched.add(event);
      return false;
    }

    keyboard.handleKeyEvent(
      down(PhysicalKeyboardKey.controlLeft, LogicalKeyboardKey.controlLeft),
    );
    keyboard.handleKeyEvent(
      down(PhysicalKeyboardKey.shiftLeft, LogicalKeyboardKey.shiftLeft),
    );
    keyboard.handleKeyEvent(
      down(PhysicalKeyboardKey.altRight, LogicalKeyboardKey.altGraph),
    );
    keyboard.handleKeyEvent(
      down(PhysicalKeyboardKey.metaLeft, LogicalKeyboardKey.metaLeft),
    );
    keyboard.handleKeyEvent(
      down(PhysicalKeyboardKey.keyA, LogicalKeyboardKey.keyA),
    );
    expect(
      keyboard.logicalKeysPressed,
      containsAll([
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.shiftLeft,
        LogicalKeyboardKey.altGraph,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.keyA,
      ]),
    );

    keyboard.addHandler(record);
    addTearDown(() => keyboard.removeHandler(record));

    releaseStaleModifiers();

    expect(
      keyboard.logicalKeysPressed,
      isNot(
        anyOf(
          contains(LogicalKeyboardKey.controlLeft),
          contains(LogicalKeyboardKey.shiftLeft),
          contains(LogicalKeyboardKey.altGraph),
          contains(LogicalKeyboardKey.metaLeft),
        ),
      ),
    );
    expect(dispatched, hasLength(4));
    expect(
      dispatched.every((e) => e is KeyUpEvent && e.synthesized),
      isTrue,
      reason: 'handlers should receive synthesized KeyUpEvents for modifiers',
    );
    // Ordinary keys are left alone.
    expect(keyboard.logicalKeysPressed, contains(LogicalKeyboardKey.keyA));
  });

  test(
    'releaseStaleModifiersForLifecycle clears on focus transitions only',
    () {
      final keyboard = HardwareKeyboard.instance;

      for (final state in const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.resumed,
      ]) {
        keyboard.handleKeyEvent(
          down(PhysicalKeyboardKey.controlLeft, LogicalKeyboardKey.controlLeft),
        );
        releaseStaleModifiersForLifecycle(state);
        expect(
          keyboard.logicalKeysPressed,
          isNot(contains(LogicalKeyboardKey.controlLeft)),
          reason: '$state should release stale modifiers',
        );
      }

      keyboard.handleKeyEvent(
        down(PhysicalKeyboardKey.controlLeft, LogicalKeyboardKey.controlLeft),
      );
      releaseStaleModifiersForLifecycle(AppLifecycleState.detached);
      expect(
        keyboard.logicalKeysPressed,
        contains(LogicalKeyboardKey.controlLeft),
        reason: 'detached should not synthesize key events',
      );
    },
  );

  test(
    'isHardwareModifierKey recognizes side-specific, generic, and AltGr',
    () {
      for (final key in const [
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.controlRight,
        LogicalKeyboardKey.control,
        LogicalKeyboardKey.shiftLeft,
        LogicalKeyboardKey.shiftRight,
        LogicalKeyboardKey.shift,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.altRight,
        LogicalKeyboardKey.alt,
        LogicalKeyboardKey.altGraph,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.metaRight,
        LogicalKeyboardKey.meta,
      ]) {
        expect(isHardwareModifierKey(key), isTrue, reason: '$key');
      }

      for (final key in const [
        LogicalKeyboardKey.keyA,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.escape,
        LogicalKeyboardKey.capsLock,
      ]) {
        expect(isHardwareModifierKey(key), isFalse, reason: '$key');
      }
    },
  );
}
