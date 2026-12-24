import 'dart:async';

import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:server_box/data/model/terminal/modifier_latch.dart';
import 'package:server_box/data/model/terminal/virtual_key.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:xterm_plus/core.dart';

part 'virtual_keyboard.g.dart';
part 'virtual_keyboard.freezed.dart';

@freezed
abstract class VirtKeyState with _$VirtKeyState {
  const VirtKeyState._();

  const factory VirtKeyState({
    @Default(ModifierLatch.off) ModifierLatch ctrl,
    @Default(ModifierLatch.off) ModifierLatch alt,
    @Default(ModifierLatch.off) ModifierLatch shift,
  }) = _VirtKeyState;

  /// Null for a key that is no modifier.
  ModifierLatch? of(TerminalKey? key) => switch (key) {
    TerminalKey.control => ctrl,
    TerminalKey.alt => alt,
    TerminalKey.shift => shift,
    _ => null,
  };
}

// Kept alive: the notifier is the terminal's input handler, held by a
// `Terminal` long after the widget that read it is gone, and an auto-disposed
// one then threw on the next key (SERVERBOX-1Q7). Three modifier latches shared
// by every terminal cost nothing to keep.
@Riverpod(keepAlive: true)
class VirtualKeyboard extends _$VirtualKeyboard implements TerminalInputHandler {
  final _taps = ModifierTaps();

  /// Whether the arrow about to arrive is a scroll, see [_ScrollWatcher].
  var _scrolling = false;

  @override
  VirtKeyState build() {
    final hidden = Stores.setting.sshVirtKeysDisabled.listenable();
    hidden.addListener(_releaseHidden);
    ref.onDispose(() => hidden.removeListener(_releaseHidden));
    return const VirtKeyState();
  }

  /// A lock whose key left the bar could not be tapped off again.
  void _releaseHidden() {
    final hidden = Stores.setting.sshVirtKeysDisabled.fetch();
    ModifierLatch kept(VirtualKey key, ModifierLatch latch) =>
        hidden.contains(key.name) ? ModifierLatch.off : latch;
    state = VirtKeyState(
      ctrl: kept(VirtualKey.ctrl, state.ctrl),
      alt: kept(VirtualKey.alt, state.alt),
      shift: kept(VirtualKey.shift, state.shift),
    );
  }

  /// Puts the latches on what is typed into [terminal].
  void attach(Terminal terminal) {
    terminal.inputHandler = this;
    terminal.mouseHandler = _ScrollWatcher(this);
  }

  /// Taps [key], and says whether it is a modifier: any other is the caller's
  /// to send.
  bool tap(TerminalKey key) {
    final now = state.of(key);
    if (now == null) return false;
    final next = _taps.tap(
      key,
      now,
      holds: !Stores.setting.sshVirtualKeyAutoOff.fetch(),
    );
    state = switch (key) {
      TerminalKey.control => state.copyWith(ctrl: next),
      TerminalKey.alt => state.copyWith(alt: next),
      _ => state.copyWith(shift: next),
    };
    return true;
  }

  @override
  String? call(TerminalKeyboardEvent event) {
    if (_scrolling) return defaultInputHandler.call(event);
    final e = event.copyWith(
      ctrl: event.ctrl || state.ctrl.isOn,
      alt: event.alt || state.alt.isOn,
      shift: event.shift || state.shift.isOn,
    );
    state = VirtKeyState(
      ctrl: state.ctrl.used,
      alt: state.alt.used,
      shift: state.shift.used,
    );
    return defaultInputHandler.call(e);
  }
}

/// Tells a scroll's arrows from pressed ones.
///
/// A program that does not report the wheel is sent arrow keys instead, by the
/// same call a pressed arrow takes, in the same turn as the wheel it refused
/// here. They are not typed, so no modifier belongs on them.
// TODO(lollipopkit/xterm.dart#60): remove once xterm_plus marks a simulated
// scroll on the key event.
final class _ScrollWatcher implements TerminalMouseHandler {
  const _ScrollWatcher(this._keyboard);

  final VirtualKeyboard _keyboard;

  @override
  String? call(TerminalMouseEvent event) {
    final output = defaultMouseHandler.call(event);
    if (output == null && event.button.isWheel && !_keyboard._scrolling) {
      _keyboard._scrolling = true;
      scheduleMicrotask(() => _keyboard._scrolling = false);
    }
    return output;
  }
}
