import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:fl_tty/fl_tty.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_l10n;
import 'package:server_box/core/utils/hardware_modifiers.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_clipboard_image_paste.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:xterm_plus/core.dart';
import 'package:xterm_plus/ui.dart';

/// Display label for the optional `Ctrl+A/C` terminal shortcut toggle.
const termCtrlACLabel = 'Ctrl+A/C';

/// Merges [appShortcuts] ahead of [defaultTerminalShortcuts], keeping only
/// entries whose [Action] is mounted in [context] so an out-of-scope binding
/// (e.g. a workspace shortcut on a standalone SSH page) cannot shadow a default
/// terminal chord in Flutter's first-match [ShortcutManager].
Map<ShortcutActivator, Intent> mergeTerminalShortcuts(
  BuildContext context,
  Map<ShortcutActivator, Intent> appShortcuts,
) => {
  for (final MapEntry(:key, :value) in appShortcuts.entries)
    if (Actions.maybeFind<Intent>(context, intent: value) != null) key: value,
  ...defaultTerminalShortcuts,
};

final _imagePasteInFlight = Expando<bool>('terminalImagePasteInFlight');

bool _isPlainCtrlVPasteTrigger() {
  if (defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.iOS) {
    return false;
  }
  final hw = HardwareKeyboard.instance;
  return hw.isControlPressed &&
      !hw.isShiftPressed &&
      !hw.isAltPressed &&
      !hw.isMetaPressed &&
      hw.logicalKeysPressed.contains(LogicalKeyboardKey.keyV);
}

AppLocalizations _resolvePasteL10n(BuildContext? context) {
  if (context != null && context.mounted) {
    final fromCtx = AppLocalizations.of(context);
    if (fromCtx != null) return fromCtx;
  }
  return app_l10n.l10n;
}

String _resolvePasteCancelLabel(BuildContext? context) {
  if (context != null && context.mounted) {
    final fromCtx = LibLocalizations.of(context);
    if (fromCtx != null) return fromCtx.cancel;
  }
  return libL10n.cancel;
}

/// Unified terminal paste handler wired into `TerminalView.onPaste` and
/// right-click paste across all terminal hosts (#2401):
/// - Plain text on clipboard -> bracketed paste via [TerminalViewState.paste].
/// - No plain text, local desktop terminal with an image on the OS clipboard:
///   - Plain `Ctrl+V` on Windows/Linux -> forwards `^V` via
///     [TerminalViewState.sendTerminalKey] so foreground TUIs (e.g. opencode,
///     Claude Code) read the clipboard image natively.
///   - Non-`Ctrl+V` paste (right-click, toolbar, `Ctrl+Shift+V`,
///     `Shift+Insert`, `Cmd+V`) -> writes a private temporary PNG and pastes
///     its shell-safe path.
/// - No plain text, remote SSH/Monitor terminal with an image on the OS
///   clipboard -> uploads a private temporary PNG via the active session's
///   file backend (SFTP/SCP/Monitor) and pastes the remote path via
///   [TerminalSession.typeAsApp] so workspace sync input never mirrors it to
///   other hosts.
/// - Empty clipboard (neither text nor image) -> no-op (never sends stray `^V`).
Future<void> pasteIntoTerminal({
  required GlobalKey<TerminalViewState> termKey,
  required bool isLocal,
  String? shellPath,
  TerminalSession? session,
}) async {
  final initial = termKey.currentState;
  if (initial == null || !initial.mounted || initial.widget.readOnly) return;
  final expectedTerminal = initial.widget.terminal;
  final plainCtrlV = _isPlainCtrlVPasteTrigger();

  TerminalViewState? liveState() {
    final current = termKey.currentState;
    if (current == null ||
        !current.mounted ||
        current.widget.readOnly ||
        !identical(current.widget.terminal, expectedTerminal)) {
      return null;
    }
    return current;
  }

  String? text;
  try {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    text = data?.text;
  } on PlatformException {
    text = null;
  }

  // Plain text paste is never blocked by an in-flight remote image upload.
  if (text != null && text.isNotEmpty) {
    liveState()?.paste(text);
    return;
  }

  if (_imagePasteInFlight[expectedTerminal] == true) return;
  _imagePasteInFlight[expectedTerminal] = true;

  try {
    if (isLocal) {
      if (plainCtrlV) {
        if (!await checkClipboardHasImage()) return;
        liveState()?.sendTerminalKey(TerminalKey.keyV, ctrl: true);
        return;
      }

      final pngBytes = await readClipboardImagePng();
      if (pngBytes == null || pngBytes.isEmpty) return;
      final path = await writeTempClipboardImage(pngBytes);
      if (path == null || hasControlChars(path)) return;
      final formatted = quotePathForLocalShell(
        path,
        shellPath: shellPath ?? LocalShellBackend.shellPath,
      );
      final target = liveState();
      if (target == null) return;
      if (session != null) {
        session.typeAsApp(() => target.paste(formatted));
      } else {
        target.paste(formatted);
      }
      return;
    }

    if (session == null || !canAttemptRemoteImagePaste(session)) return;
    final toastTag = 'remote-img-paste-${identityHashCode(expectedTerminal)}';
    await RemoteImagePasteCoordinator(
      session: session,
      isTargetLive: () => liveState() != null,
      isErrorToastLive: () => liveState() != null,
      onPastePath: (pastedPath) => liveState()?.paste(pastedPath),
      onTooLarge: (maxMb) {
        final strings = _resolvePasteL10n(termKey.currentContext);
        Toast.error(strings.terminalImageTooLarge(maxMb), tag: toastTag);
      },
      onShowProgressToast: (onCancel) {
        final pasteCtx = termKey.currentContext;
        final strings = _resolvePasteL10n(pasteCtx);
        final cancelLabel = _resolvePasteCancelLabel(pasteCtx);
        Toast.show(
          strings.terminalImageUploading,
          tag: toastTag,
          level: ToastLevel.info,
          duration: Duration.zero,
          leading: const SizedLoading(
            16,
            padding: 0,
            builder: SizedLoading.circularBuilder,
          ),
          action: ToastAction(label: cancelLabel, onTap: onCancel),
        );
      },
      onDismissToast: () => Toast.dismiss(toastTag),
      onUploadError: (isTimeout) {
        final strings = _resolvePasteL10n(termKey.currentContext);
        Toast.error(
          isTimeout
              ? strings.terminalImageUploadTimeout
              : strings.terminalImageUploadFailed,
          tag: toastTag,
        );
      },
    ).run();
  } finally {
    _imagePasteInFlight[expectedTerminal] = null;
  }
}

/// Stateful handler for optional `Ctrl+A/C` terminal shortcuts:
/// - `Ctrl+C`: copies selected text when a non-empty selection is active,
///   otherwise falls through so the terminal sends `^C` (SIGINT).
/// - `Ctrl+A`: selects all terminal output.
///
/// Tracks whether the active `Ctrl+C` press performed a copy so holding the
/// key slightly after selection clears absorbs `KeyRepeatEvent` instead of
/// sending an accidental SIGINT (`^C`) to the running shell.
///
/// Because `CustomTextEdit` (used when `hardwareKeyboardOnly: false`) swallows
/// `KeyUpEvent` before `TerminalView.onKeyEvent` runs, the repeat guard
/// attaches a temporary [HardwareKeyboard] handler and [FocusManager] listener
/// only while a copied `Ctrl+C` is held, clearing itself immediately on key-up,
/// focus change, another key press, or [dispose].
final class TerminalCtrlACHandler {
  bool _ctrlCCopied = false;
  bool _hwHandlerAttached = false;
  bool _focusListenerAttached = false;
  FocusNode? _watchedFocusNode;

  bool get _active => Stores.setting.termCtrlAC.fetch();

  void _armCtrlCRepeatGuard(FocusNode focusNode) {
    _ctrlCCopied = true;
    _watchedFocusNode = FocusManager.instance.primaryFocus ?? focusNode;
    if (!_hwHandlerAttached) {
      HardwareKeyboard.instance.addHandler(_onHardwareKey);
      _hwHandlerAttached = true;
    }
    if (!_focusListenerAttached) {
      FocusManager.instance.addListener(_onFocusManagerChanged);
      _focusListenerAttached = true;
    }
  }

  void _disarmCtrlCRepeatGuard() {
    _ctrlCCopied = false;
    _watchedFocusNode = null;
    if (_hwHandlerAttached) {
      HardwareKeyboard.instance.removeHandler(_onHardwareKey);
      _hwHandlerAttached = false;
    }
    if (_focusListenerAttached) {
      FocusManager.instance.removeListener(_onFocusManagerChanged);
      _focusListenerAttached = false;
    }
  }

  bool _onHardwareKey(KeyEvent event) {
    if (event is KeyUpEvent && _shouldDisarmOnKeyUp(event.logicalKey)) {
      _disarmCtrlCRepeatGuard();
    }
    return false;
  }

  void _onFocusManagerChanged() {
    if (_watchedFocusNode != null &&
        FocusManager.instance.primaryFocus != _watchedFocusNode) {
      _disarmCtrlCRepeatGuard();
    }
  }

  static bool _shouldDisarmOnKeyUp(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.keyC) return true;
    if (key == LogicalKeyboardKey.controlLeft ||
        key == LogicalKeyboardKey.controlRight) {
      return !HardwareKeyboard.instance.isControlPressed;
    }
    return false;
  }

  /// Releases any active global listeners. Must be called from the host's
  /// `State.dispose`.
  void dispose() => _disarmCtrlCRepeatGuard();

  /// Handles `TerminalView.onKeyEvent` before xterm's shortcut manager and
  /// terminal key encoder run.
  ///
  /// Pass [customShortcuts] when the host registers user-configurable app
  /// chords so explicit user bindings whose [Action] is currently enabled in
  /// [focusNode]'s context take precedence.
  KeyEventResult handle({
    required FocusNode focusNode,
    required KeyEvent event,
    required TerminalController controller,
    required GlobalKey<TerminalViewState> termKey,
    VoidCallback? onSelectAll,
    Map<ShortcutActivator, Intent> customShortcuts = const {},
  }) {
    final key = event.logicalKey;
    if (event is KeyUpEvent) {
      if (_shouldDisarmOnKeyUp(key)) {
        _disarmCtrlCRepeatGuard();
      }
      return KeyEventResult.ignored;
    }

    if (!_active) {
      _disarmCtrlCRepeatGuard();
      return KeyEventResult.ignored;
    }

    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    final hw = HardwareKeyboard.instance;
    if (!hw.isControlPressed) {
      _disarmCtrlCRepeatGuard();
      return KeyEventResult.ignored;
    }

    // Plain Ctrl only: Shift/Alt/Meta combos (including AltGr on Windows,
    // which sets both Ctrl and Alt) keep their normal shortcut/shell routing.
    // Keep the repeat guard intact across transient modifier changes while `C`
    // is still held so releasing Shift mid-hold does not send accidental ^C.
    if (hw.isShiftPressed || hw.isAltPressed || hw.isMetaPressed) {
      if (event is KeyDownEvent && !isHardwareModifierKey(key)) {
        _disarmCtrlCRepeatGuard();
      }
      return KeyEventResult.ignored;
    }

    final ctx = focusNode.context;
    if (ctx != null) {
      for (final MapEntry(key: activator, value: intent)
          in customShortcuts.entries) {
        if (activator.accepts(event, hw)) {
          final action = Actions.maybeFind<Intent>(ctx, intent: intent);
          if (action != null && action.isEnabled(intent)) {
            if (event is KeyDownEvent && !isHardwareModifierKey(key)) {
              _disarmCtrlCRepeatGuard();
            }
            return KeyEventResult.ignored;
          }
        }
      }
    }

    if (key == LogicalKeyboardKey.keyC) {
      if (event is KeyRepeatEvent) {
        return _ctrlCCopied ? KeyEventResult.handled : KeyEventResult.ignored;
      }
      final state = termKey.currentState;
      final selection = controller.selection;
      final selected = selection != null && !selection.isCollapsed
          ? state?.laidOutRenderTerminal?.selectedText
          : null;
      if (selected != null && selected.isNotEmpty) {
        _armCtrlCRepeatGuard(focusNode);
        state!.copySelection();
        state.hideSelectionToolbar();
        return KeyEventResult.handled;
      }
      _disarmCtrlCRepeatGuard();
      return KeyEventResult.ignored;
    }

    if (event is KeyDownEvent && !isHardwareModifierKey(key)) {
      _disarmCtrlCRepeatGuard();
    }

    if (key == LogicalKeyboardKey.keyA) {
      if (event is KeyDownEvent) {
        if (onSelectAll != null) {
          onSelectAll();
        } else {
          termKey.currentState?.laidOutRenderTerminal?.selectAll();
        }
      }
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }
}
