import 'dart:async';
import 'dart:io';

import 'package:fl_tty/fl_tty.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/src/rust/api/clipboard.dart';
import 'package:server_box/src/rust/frb_generated.dart';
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

@visibleForTesting
Future<bool> Function()? debugClipboardHasImageOverride;

@visibleForTesting
Future<Uint8List?> Function()? debugClipboardReadImagePngOverride;

@visibleForTesting
Directory? debugClipboardImageParentDirOverride;

/// Whether [source] runs directly on this host OS (not a proot rootfs or
/// remote SSH/Monitor host), so foreground TUIs share the local OS clipboard
/// and can read local temp files.
bool isLocalHostTerminalSource(TerminalSource source) => switch (source) {
  LocalSource(rootfs: false) => true,
  ServerSource(:final spi) => SpiRouteQuery.isLocalServer(spi),
  _ => false,
};

final _pastingTerminals = Expando<bool>('terminalPasteInFlight');
const _pasteTempPrefix = 'serverbox-paste-';
const _pasteTempTtl = Duration(hours: 24);
final _safeBarePosixPathRe = RegExp(r'^[A-Za-z0-9_./:-]+$');
final _safeBareWindowsPathRe = RegExp(r'^[A-Za-z0-9_./:\\-]+$');
// PowerShell lexes ASCII `'` and Unicode single-quote variants as identical
// verbatim string delimiters.
final _psSingleQuoteRe = RegExp("['\u2018\u2019\u201A\u201B]");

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

Future<bool> _checkClipboardHasImage() async {
  final override = debugClipboardHasImageOverride;
  if (override != null) return override();
  if (!RustLib.instance.initialized) return false;
  try {
    return await clipboardHasImage();
  } catch (_) {
    return false;
  }
}

Future<Uint8List?> _readClipboardImagePng() async {
  final override = debugClipboardReadImagePngOverride;
  if (override != null) return override();
  if (!RustLib.instance.initialized) return null;
  try {
    return await clipboardReadImagePng();
  } catch (_) {
    return null;
  }
}

Future<String?> _writeTempClipboardImage(Uint8List pngBytes) async {
  try {
    final parent = debugClipboardImageParentDirOverride ?? Directory.systemTemp;
    unawaited(_pruneStalePasteDirs(parent));
    // `createTemp` uses OS mkdtemp (0700 on Unix), avoiding shared-/tmp symlink
    // races.
    final dir = await parent.createTemp(_pasteTempPrefix);
    final file = File('${dir.path}${Platform.pathSeparator}image.png');
    await file.writeAsBytes(pngBytes, flush: true);
    return file.path;
  } catch (_) {
    return null;
  }
}

Future<void> _pruneStalePasteDirs(Directory parent) async {
  try {
    final cutoff = DateTime.now().subtract(_pasteTempTtl);
    await for (final entity in parent.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = entity.uri.pathSegments
          .where((segment) => segment.isNotEmpty)
          .lastOrNull;
      if (name == null || !name.startsWith(_pasteTempPrefix)) continue;
      try {
        final stat = await entity.stat();
        if (stat.modified.isBefore(cutoff)) {
          await entity.delete(recursive: true);
        }
      } catch (_) {}
    }
  } catch (_) {}
}

enum _LocalShellKind { posix, fish, powershell, cmd }

String _shellBasename(String shellPath) {
  final trimmed = shellPath.trim();
  if (trimmed.isEmpty) return '';
  final lastSlash = trimmed.lastIndexOf('/');
  final lastBackslash = trimmed.lastIndexOf(r'\');
  final sep = lastSlash > lastBackslash ? lastSlash : lastBackslash;
  var name = (sep >= 0 ? trimmed.substring(sep + 1) : trimmed).toLowerCase();
  if (name.endsWith('.exe')) {
    name = name.substring(0, name.length - 4);
  }
  return name;
}

_LocalShellKind _resolveLocalShellKind({
  required bool isWindows,
  String? shellPath,
}) {
  final name = shellPath == null ? '' : _shellBasename(shellPath);
  return switch (name) {
    'pwsh' || 'powershell' => _LocalShellKind.powershell,
    'cmd' => _LocalShellKind.cmd,
    'fish' => _LocalShellKind.fish,
    'sh' ||
    'bash' ||
    'zsh' ||
    'dash' ||
    'ash' ||
    'ksh' ||
    'mksh' => _LocalShellKind.posix,
    _ => isWindows ? _LocalShellKind.cmd : _LocalShellKind.posix,
  };
}

String _quoteForCmd(String path) {
  // Win32 CommandLineToArgvW doubles backslashes immediately preceding `"` or
  // the closing quote. Interactive cmd.exe still expands `%VAR%` inside double
  // quotes because cmd.exe has no universal literal-string delimiter.
  final buf = StringBuffer('"');
  var backslashes = 0;
  for (var i = 0; i < path.length; i++) {
    final ch = path[i];
    if (ch == r'\') {
      backslashes++;
    } else if (ch == '"') {
      buf
        ..write(r'\' * (backslashes * 2 + 1))
        ..write('"');
      backslashes = 0;
    } else {
      if (backslashes > 0) {
        buf.write(r'\' * backslashes);
        backslashes = 0;
      }
      buf.write(ch);
    }
  }
  if (backslashes > 0) {
    buf.write(r'\' * (backslashes * 2));
  }
  buf.write('"');
  return buf.toString();
}

/// Quotes [path] using literal quoting for the active local shell so spaces,
/// quotes, and shell metacharacters (such as PowerShell `$var` and backticks)
/// survive intact while ordinary bare paths remain unquoted. Note that
/// interactive `cmd.exe` has no literal quote delimiter that suppresses `%VAR%`.
@visibleForTesting
String quotePathForLocalShell(
  String path, {
  String? shellPath,
  bool? isWindows,
}) {
  final windows = isWindows ?? Platform.isWindows;
  final kind = _resolveLocalShellKind(isWindows: windows, shellPath: shellPath);
  final safeRe = switch (kind) {
    _LocalShellKind.cmd => _safeBareWindowsPathRe,
    _LocalShellKind.powershell =>
      windows ? _safeBareWindowsPathRe : _safeBarePosixPathRe,
    _LocalShellKind.posix || _LocalShellKind.fish => _safeBarePosixPathRe,
  };
  if (safeRe.hasMatch(path)) return path;
  return switch (kind) {
    _LocalShellKind.powershell =>
      "'${path.replaceAllMapped(_psSingleQuoteRe, (m) => '${m[0]}${m[0]}')}'",
    _LocalShellKind.cmd => _quoteForCmd(path),
    _LocalShellKind.fish =>
      "'${path.replaceAll(r'\', r'\\').replaceAll("'", r"\'")}'",
    _LocalShellKind.posix => "'${path.replaceAll("'", r"'\''")}'",
  };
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
/// - Empty clipboard (neither text nor image) -> no-op (never sends stray `^V`).
Future<void> pasteIntoTerminal({
  required GlobalKey<TerminalViewState> termKey,
  required bool isLocal,
  String? shellPath,
}) async {
  final initial = termKey.currentState;
  if (initial == null || !initial.mounted || initial.widget.readOnly) return;
  final expectedTerminal = initial.widget.terminal;
  if (_pastingTerminals[expectedTerminal] == true) return;
  _pastingTerminals[expectedTerminal] = true;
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

  try {
    String? text;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      text = data?.text;
    } on PlatformException {
      text = null;
    }

    if (text != null && text.isNotEmpty) {
      liveState()?.paste(text);
      return;
    }

    if (!isLocal) return;

    if (plainCtrlV) {
      if (!await _checkClipboardHasImage()) return;
      liveState()?.sendTerminalKey(TerminalKey.keyV, ctrl: true);
      return;
    }

    final pngBytes = await _readClipboardImagePng();
    if (pngBytes == null || pngBytes.isEmpty) return;
    final path = await _writeTempClipboardImage(pngBytes);
    if (path == null) return;
    liveState()?.paste(
      quotePathForLocalShell(
        path,
        shellPath: shellPath ?? LocalShellBackend.shellPath,
      ),
    );
  } finally {
    _pastingTerminals[expectedTerminal] = null;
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

  static bool _isModifierKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.controlLeft ||
      key == LogicalKeyboardKey.controlRight ||
      key == LogicalKeyboardKey.shiftLeft ||
      key == LogicalKeyboardKey.shiftRight ||
      key == LogicalKeyboardKey.altLeft ||
      key == LogicalKeyboardKey.altRight ||
      key == LogicalKeyboardKey.metaLeft ||
      key == LogicalKeyboardKey.metaRight;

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
      if (event is KeyDownEvent && !_isModifierKey(key)) {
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
            if (event is KeyDownEvent && !_isModifierKey(key)) {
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

    if (event is KeyDownEvent && !_isModifierKey(key)) {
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
