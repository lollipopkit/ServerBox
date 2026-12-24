import 'package:clock/clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/terminal/modifier_latch.dart';
import 'package:server_box/data/model/terminal/virtual_key.dart';
import 'package:server_box/data/provider/virtual_keyboard.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:xterm_plus/core.dart';

import '../../helpers/test_db.dart';

TerminalKeyboardEvent _keyEvent(
  TerminalKey key, {
  bool ctrl = false,
  bool alt = false,
  bool shift = false,
}) => TerminalKeyboardEvent(
  key: key,
  shift: shift,
  ctrl: ctrl,
  alt: alt,
  state: Terminal(),
  altBuffer: false,
  platform: TerminalTargetPlatform.linux,
);

void main() {
  late ProviderContainer container;

  setUp(() async {
    await openTestDb();
    container = ProviderContainer();
  });

  tearDown(() async {
    container.dispose();
    await closeTestDb();
  });

  group('VirtualKeyboard', () {
    var now = DateTime(2026);
    late VirtualKeyboard keyboard;

    setUp(() => keyboard = container.read(virtualKeyboardProvider.notifier));

    /// Taps [key], [later] after the tap before.
    void tap(TerminalKey key, {Duration later = const Duration(seconds: 1)}) {
      now = now.add(later);
      withClock(Clock.fixed(now), () => expect(keyboard.tap(key), isTrue));
    }

    VirtKeyState state() => container.read(virtualKeyboardProvider);
    const quick = Duration(milliseconds: 150);

    test('a tap is for one key, and any other modifier waits its turn', () {
      tap(TerminalKey.control);
      expect(state(), const VirtKeyState(ctrl: ModifierLatch.once));
      // Ctrl+C -> ASCII ETX (\x03)
      expect(keyboard.call(_keyEvent(TerminalKey.keyC)), '\x03');
      expect(state(), const VirtKeyState());
    });

    test('a slow second tap turns it off', () {
      tap(TerminalKey.control);
      tap(TerminalKey.control);
      expect(state(), const VirtKeyState());
    });

    test('a quick second tap locks it until the next', () {
      tap(TerminalKey.control);
      tap(TerminalKey.control, later: quick);
      expect(state().ctrl, ModifierLatch.locked);
      for (var i = 0; i < 3; i++) {
        expect(keyboard.call(_keyEvent(TerminalKey.keyC)), '\x03');
      }
      expect(state().ctrl, ModifierLatch.locked);
      tap(TerminalKey.control);
      expect(state(), const VirtKeyState());
    });

    test('a third quick tap unlocks, and a fourth starts over', () {
      for (final latch in [
        ModifierLatch.once,
        ModifierLatch.locked,
        ModifierLatch.off,
        ModifierLatch.once,
      ]) {
        tap(TerminalKey.alt, later: quick);
        expect(state().alt, latch);
      }
    });

    test('two modifiers tapped quickly are one tap each', () {
      tap(TerminalKey.control);
      tap(TerminalKey.shift, later: quick);
      tap(TerminalKey.control, later: quick);
      expect(state(), const VirtKeyState(shift: ModifierLatch.once));
    });

    test('a locked one outlives one that is not', () {
      tap(TerminalKey.control);
      tap(TerminalKey.control, later: quick);
      tap(TerminalKey.alt);
      keyboard.call(_keyEvent(TerminalKey.keyC));
      expect(state(), const VirtKeyState(ctrl: ModifierLatch.locked));
    });

    test('without auto off, a tap stays on and the next turns it off', () {
      Stores.setting.sshVirtualKeyAutoOff.putSync(false);
      tap(TerminalKey.control);
      expect(keyboard.call(_keyEvent(TerminalKey.keyC)), '\x03');
      expect(state().ctrl, ModifierLatch.locked);
      tap(TerminalKey.control, later: quick);
      expect(state(), const VirtKeyState());
    });

    test('hiding a locked key releases it, and no other', () {
      for (final key in [TerminalKey.control, TerminalKey.alt]) {
        tap(key);
        tap(key, later: quick);
      }
      Stores.setting.sshVirtKeysDisabled.put([VirtualKey.ctrl.name]);
      expect(state(), const VirtKeyState(alt: ModifierLatch.locked));
    });

    test('a scroll is sent plain arrows, a pressed one is not', () {
      final sent = <String>[];
      final terminal = Terminal(onOutput: sent.add)..useAltBuffer();
      keyboard.attach(terminal);
      tap(TerminalKey.control);
      tap(TerminalKey.control, later: quick);

      // Alternate scroll mode (DECSET 1007) via mouseInput and explicit
      // simulatedScroll keyInput both leave sticky modifiers untouched.
      terminal.setAltBufferMouseScrollMode(true);
      expect(
        terminal.mouseInput(
          TerminalMouseButton.wheelUp,
          TerminalMouseButtonState.down,
          const CellOffset(0, 0),
        ),
        isTrue,
      );
      terminal.keyInput(TerminalKey.arrowDown, simulatedScroll: true);
      terminal.keyInput(TerminalKey.arrowUp);
      expect(sent, ['\x1b[A', '\x1b[B', '\x1b[1;5A']);
    });

    test('a key that is no modifier is left to the caller', () {
      expect(keyboard.tap(TerminalKey.escape), isFalse);
      expect(state(), const VirtKeyState());
    });
  });
}
