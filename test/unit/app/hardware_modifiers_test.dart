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
    keyboard.handleKeyEvent(
      down(PhysicalKeyboardKey.controlLeft, LogicalKeyboardKey.controlLeft),
    );
    keyboard.handleKeyEvent(
      down(PhysicalKeyboardKey.shiftLeft, LogicalKeyboardKey.shiftLeft),
    );
    keyboard.handleKeyEvent(
      down(PhysicalKeyboardKey.keyA, LogicalKeyboardKey.keyA),
    );
    expect(
      keyboard.logicalKeysPressed,
      containsAll([
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.shiftLeft,
        LogicalKeyboardKey.keyA,
      ]),
    );

    releaseStaleModifiers();

    expect(
      keyboard.logicalKeysPressed,
      isNot(contains(LogicalKeyboardKey.controlLeft)),
    );
    expect(
      keyboard.logicalKeysPressed,
      isNot(contains(LogicalKeyboardKey.shiftLeft)),
    );
    // A non-modifier key is not the list's selection modifier and is left alone.
    expect(keyboard.logicalKeysPressed, contains(LogicalKeyboardKey.keyA));
  });
}
