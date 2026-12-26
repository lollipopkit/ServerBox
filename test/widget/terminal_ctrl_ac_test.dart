import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/view/page/ssh/widget/terminal_shortcuts.dart';
import 'package:xterm_plus/core.dart';
import 'package:xterm_plus/ui.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

final class _TestCustomIntent extends Intent {
  const _TestCustomIntent();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String? clipboardText;
  bool failClipboardWrite = false;
  bool failClipboardRead = false;
  bool clipboardImagePresent = false;
  Uint8List? clipboardImagePng;
  late Directory tempPasteDir;

  setUp(() async {
    await openTestDb();
    tempPasteDir = await Directory.systemTemp.createTemp('sb-paste-test-');
    clipboardText = null;
    failClipboardWrite = false;
    failClipboardRead = false;
    clipboardImagePresent = false;
    clipboardImagePng = null;
    debugClipboardHasImageOverride = () async => clipboardImagePresent;
    debugClipboardReadImagePngOverride = () async => clipboardImagePng;
    debugClipboardImageParentDirOverride = tempPasteDir;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            if (failClipboardWrite) {
              throw PlatformException(code: 'clipboard_busy');
            }
            final args = call.arguments as Map<dynamic, dynamic>;
            clipboardText = args['text'] as String?;
            return null;
          }
          if (call.method == 'Clipboard.getData') {
            if (failClipboardRead) {
              throw PlatformException(code: 'clipboard_unavailable');
            }
            if (clipboardText == null) return null;
            return <String, dynamic>{'text': clipboardText};
          }
          return null;
        });
  });

  tearDown(() async {
    debugClipboardHasImageOverride = null;
    debugClipboardReadImagePngOverride = null;
    debugClipboardImageParentDirOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    await closeTestDb();
    if (await tempPasteDir.exists()) {
      await tempPasteDir.delete(recursive: true);
    }
  });

  Future<
    ({
      Terminal terminal,
      TerminalController controller,
      GlobalKey<TerminalViewState> termKey,
      FocusNode termFocus,
      FocusNode otherFocus,
      List<String> sent,
      List<Object> copyErrors,
    })
  >
  pumpTerminal(
    WidgetTester tester, {
    Map<ShortcutActivator, Intent> customShortcuts = const {},
    Map<Type, Action<Intent>> actions = const {},
    bool showToolbar = false,
    bool readOnly = false,
    bool isLocal = true,
  }) async {
    final sent = <String>[];
    final copyErrors = <Object>[];
    final terminal = Terminal(onOutput: sent.add);
    terminal.write('hello world\r\nsecond line');
    final controller = TerminalController();
    final termKey = GlobalKey<TerminalViewState>();
    final termFocus = FocusNode();
    final otherFocus = FocusNode();
    final handler = TerminalCtrlACHandler();
    addTearDown(() {
      handler.dispose();
      controller.dispose();
      termFocus.dispose();
      otherFocus.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Actions(
          actions: actions,
          child: Scaffold(
            body: Column(
              children: [
                Focus(focusNode: otherFocus, child: const SizedBox(height: 10)),
                SizedBox(
                  width: 600,
                  height: 300,
                  child: Builder(
                    builder: (termCtx) => TerminalView(
                      terminal,
                      key: termKey,
                      controller: controller,
                      focusNode: termFocus,
                      autofocus: true,
                      readOnly: readOnly,
                      showToolbar: showToolbar,
                      shortcuts: mergeTerminalShortcuts(
                        termCtx,
                        customShortcuts,
                      ),
                      onCopied: controller.clearSelection,
                      onCopyFailed: (e, _) => copyErrors.add(e),
                      onSelectAll: () => termKey
                          .currentState
                          ?.laidOutRenderTerminal
                          ?.selectAll(),
                      onPaste: () => unawaited(
                        pasteIntoTerminal(termKey: termKey, isLocal: isLocal),
                      ),
                      onKeyEvent: (focusNode, event) => handler.handle(
                        focusNode: focusNode,
                        event: event,
                        controller: controller,
                        termKey: termKey,
                        customShortcuts: customShortcuts,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return (
      terminal: terminal,
      controller: controller,
      termKey: termKey,
      termFocus: termFocus,
      otherFocus: otherFocus,
      sent: sent,
      copyErrors: copyErrors,
    );
  }

  testWidgets('termCtrlAC defaults to false and forwards Ctrl+A/C to shell', (
    tester,
  ) async {
    expect(Stores.setting.termCtrlAC.fetch(), isFalse);
    expect(SettingStore.deviceLocalKeys, contains('termCtrlAC'));
    final h = await pumpTerminal(tester);

    // Select all manually first, then press Ctrl+C: disabled option sends ^C.
    h.termKey.currentState!.laidOutRenderTerminal!.selectAll();
    await tester.pump();
    expect(h.controller.selection, isNotNull);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(clipboardText, isNull);
    expect(h.sent, ['\x03']);

    h.controller.clearSelection();
    h.sent.clear();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(h.controller.selection, isNull);
    expect(h.sent, ['\x01']);
  });

  testWidgets(
    'when enabled, Ctrl+A selects all, Ctrl+C copies/clears/hides toolbar, absorbs repeat across transient Shift, and sends ^C when empty',
    (tester) async {
      Stores.setting.termCtrlAC.put(true);
      final h = await pumpTerminal(tester, showToolbar: true);

      // Ctrl+A selects all without forwarding ^A (including key repeat).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(h.controller.selection, isNotNull);
      expect(h.sent, isEmpty);

      // Show selection toolbar before Ctrl+C and verify Ctrl+C hides it.
      h.termKey.currentState!.showSelectionToolbar(
        const Rect.fromLTWH(20, 20, 120, 20),
      );
      await tester.pump();
      expect(h.termKey.currentState!.isSelectionToolbarShown, isTrue);

      // Ctrl+C copies active selection, hides toolbar, clears selection, and
      // keeps absorbing KeyRepeatEvent even if Shift is tapped mid-hold.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      expect(h.termKey.currentState!.isSelectionToolbarShown, isFalse);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(clipboardText, contains('hello world'));
      expect(h.controller.selection, isNull);
      expect(h.sent, isEmpty);

      // Pressing Ctrl+C again with no selection sends ^C (and repeat sends ^C).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(h.sent, ['\x03', '\x03']);
    },
  );

  testWidgets(
    'repeat guard disarms on KeyUp (via HardwareKeyboard) and on focus change',
    (tester) async {
      Stores.setting.termCtrlAC.put(true);
      final h = await pumpTerminal(tester);

      // Copy selection, release C/Ctrl (KeyUp is swallowed by CustomTextEdit
      // but caught by the HardwareKeyboard handler), then simulate a bare
      // KeyRepeatEvent on Ctrl+C with no selection: must NOT stay absorbed.
      h.termKey.currentState!.laidOutRenderTerminal!.selectAll();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(h.controller.selection, isNull);
      expect(h.sent, isEmpty);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(h.sent, ['\x03']);

      // Copy again without sending KeyUp, switch focus away and back: focus
      // change must disarm the guard so a subsequent repeat forwards ^C.
      h.sent.clear();
      h.termKey.currentState!.laidOutRenderTerminal!.selectAll();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.pump();

      h.otherFocus.requestFocus();
      await tester.pump();
      h.termFocus.requestFocus();
      await tester.pump();

      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(h.sent, ['\x03']);

      // Holding both Left and Right Ctrl while copying: releasing only one
      // Ctrl must keep the repeat guard armed until C or the last Ctrl is up.
      h.sent.clear();
      h.termKey.currentState!.laidOutRenderTerminal!.selectAll();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlRight);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      expect(h.sent, isEmpty);

      // Releasing the last Ctrl disarms the guard.
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(h.sent, ['\x03']);
    },
  );

  testWidgets(
    'clipboard write failure keeps selection, reports error, and still absorbs repeat',
    (tester) async {
      Stores.setting.termCtrlAC.put(true);
      failClipboardWrite = true;
      final h = await pumpTerminal(tester);

      h.termKey.currentState!.laidOutRenderTerminal!.selectAll();
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.pump();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(h.copyErrors, hasLength(1));
      expect(h.controller.selection, isNotNull);
      expect(h.sent, isEmpty);
    },
  );

  testWidgets(
    'ignores Ctrl+Shift, Ctrl+Alt (AltGr), and Ctrl+Meta combos',
    (tester) async {
      Stores.setting.termCtrlAC.put(true);
      final h = await pumpTerminal(tester);

      // Ctrl+Alt+C (AltGr on Windows) is not intercepted as copy.
      h.termKey.currentState!.laidOutRenderTerminal!.selectAll();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(clipboardText, isNull);

      // Ctrl+Meta+C is not intercepted as copy.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(clipboardText, isNull);

      // Ctrl+Meta+A is not intercepted as select-all.
      h.controller.clearSelection();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(h.controller.selection, isNull);

      // Ctrl+Shift+C goes to defaultTerminalShortcuts (CopySelectionTextIntent),
      // NOT our handler — verify no SIGINT is sent when selection is empty.
      h.sent.clear();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(h.sent, isEmpty);
    },
  );

  testWidgets(
    'customShortcuts takes precedence only when its Action is enabled in scope',
    (tester) async {
      Stores.setting.termCtrlAC.put(true);
      const custom = <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.keyA, control: true):
            _TestCustomIntent(),
      };

      // Case 1: Action is mounted and enabled -> custom shortcut wins.
      var customInvoked = 0;
      final h1 = await pumpTerminal(
        tester,
        customShortcuts: custom,
        actions: {
          _TestCustomIntent: CallbackAction<_TestCustomIntent>(
            onInvoke: (_) {
              customInvoked++;
              return null;
            },
          ),
        },
      );

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(customInvoked, 1);
      expect(h1.controller.selection, isNull);
      expect(h1.sent, isEmpty);

      // Case 2: No Action in scope (e.g. workspace shortcut on standalone SSH
      // page) -> Ctrl+A still selects all instead of falling through to ^A.
      final h2 = await pumpTerminal(tester, customShortcuts: custom);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(h2.controller.selection, isNotNull);
      expect(h2.sent, isEmpty);
    },
  );

  testWidgets(
    'Windows/Linux paste handles text, image Ctrl+V passthrough, image file fallback, and empty clipboard no-op (#2401)',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        expect(Stores.setting.termCtrlAC.fetch(), isFalse);
        final h = await pumpTerminal(tester, isLocal: true);

        // 1. Plain text on clipboard -> pasted as text, not ^V.
        clipboardText = 'hello from clipboard';
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(h.sent, ['hello from clipboard']);

        // 2. Completely empty clipboard (no text, no image) -> no-op (no stray ^V).
        h.sent.clear();
        clipboardText = null;
        clipboardImagePresent = false;
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(h.sent, isEmpty);

        // 3. Local terminal + image on clipboard + plain Ctrl+V -> forwards ^V
        // (\x16) via TerminalViewState.sendTerminalKey so TUI apps read it natively.
        clipboardImagePresent = true;
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(h.sent, ['\x16']);

        // 4. PlatformException on text read with image present -> still forwards ^V.
        h.sent.clear();
        failClipboardRead = true;
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(h.sent, ['\x16']);

        // 5. Non-Ctrl+V paste (Ctrl+Shift+V / toolbar / right-click) with image
        // -> saves a temp PNG and pastes its path.
        failClipboardRead = false;
        clipboardImagePng = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47]);
        h.sent.clear();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        // Real filesystem I/O spans two awaits (createTemp + writeAsBytes)
        // across FakeAsync and the native I/O pool; pump between turns.
        for (var i = 0; i < 20 && h.sent.isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump();
        }
        expect(h.sent, hasLength(1));
        final pastedPath = h.sent.single.replaceAll('"', '').replaceAll("'", '');
        expect(pastedPath, endsWith('image.png'));
        expect(File(pastedPath).readAsBytesSync(), [0x89, 0x50, 0x4e, 0x47]);

        // 6. Remote terminal (isLocal: false) with image on clipboard does NOT
        // send stray ^V or local temp path to the remote host.
        final remote = await pumpTerminal(tester, isLocal: false);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(remote.sent, isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'Ctrl+V respects readOnly, customShortcuts, and macOS direct ^V passthrough',
    (tester) async {
      // macOS: Ctrl+V is never terminal paste (Cmd+V is), so ^V goes straight
      // through even when plain text is on the clipboard.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        clipboardText = 'mac clipboard text';
        final mac = await pumpTerminal(tester);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(mac.sent, ['\x16']);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }

      // Windows readOnly: Ctrl+V neither pastes nor sends ^V.
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        clipboardText = null;
        clipboardImagePresent = true;
        final ro = await pumpTerminal(tester, readOnly: true);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(ro.sent, isEmpty);

        // Windows customShortcuts binding on Ctrl+V takes precedence.
        var customCount = 0;
        const custom = <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.keyV, control: true):
              _TestCustomIntent(),
        };
        final customHost = await pumpTerminal(
          tester,
          customShortcuts: custom,
          actions: {
            _TestCustomIntent: CallbackAction<_TestCustomIntent>(
              onInvoke: (_) {
                customCount++;
                return null;
              },
            ),
          },
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(customCount, 1);
        expect(customHost.sent, isEmpty);

        // Unmounted custom shortcut on Ctrl+Shift+V must NOT shadow
        // defaultTerminalShortcuts' PasteTextIntent.
        clipboardText = 'fallback paste';
        const unmountedCustom = <ShortcutActivator, Intent>{
          SingleActivator(
            LogicalKeyboardKey.keyV,
            control: true,
            shift: true,
          ): _TestCustomIntent(),
        };
        final fallbackHost = await pumpTerminal(
          tester,
          customShortcuts: unmountedCustom,
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(fallbackHost.sent, ['fallback paste']);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test(
    'isLocalHostTerminalSource recognizes LocalSource and local ServerSource',
    () {
      expect(isLocalHostTerminalSource(const LocalSource()), isTrue);
      expect(
        isLocalHostTerminalSource(const LocalSource(rootfs: true)),
        isFalse,
      );
      expect(
        isLocalHostTerminalSource(
          ServerSource(seedLocalServer(id: 'local-1', name: 'This machine')),
        ),
        isTrue,
      );
      expect(
        isLocalHostTerminalSource(
          ServerSource(
            seedSshServer(id: 'remote-1', name: 'remote', host: '192.0.2.10'),
          ),
        ),
        isFalse,
      );
    },
  );

  test(
    'quotePathForLocalShell uses shell-specific literal quoting and leaves ordinary paths bare',
    () {
      const ordinaryWin =
          r'C:\Users\alice\AppData\Local\Temp\serverbox-paste-abc\image.png';
      const ordinaryPosix = '/tmp/serverbox-paste-abc/image.png';

      // PowerShell on Windows (pwsh.exe / powershell.exe): ordinary bare,
      // special paths single-quoted with doubled ASCII and Unicode apostrophes
      // (no $var, %VAR%, or backtick expansion).
      for (final ps in const [
        r'C:\Program Files\PowerShell\7\pwsh.exe',
        r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe',
        'PWSH.EXE',
      ]) {
        expect(
          quotePathForLocalShell(ordinaryWin, shellPath: ps, isWindows: true),
          ordinaryWin,
        );
        expect(
          quotePathForLocalShell(
            r'C:\Temp\$cache\image.png',
            shellPath: ps,
            isWindows: true,
          ),
          r"'C:\Temp\$cache\image.png'",
        );
        expect(
          quotePathForLocalShell(
            r'C:\Temp\%TEMP%\image.png',
            shellPath: ps,
            isWindows: true,
          ),
          r"'C:\Temp\%TEMP%\image.png'",
        );
        expect(
          quotePathForLocalShell(
            r'C:\Temp\a`nb\image.png',
            shellPath: ps,
            isWindows: true,
          ),
          r"'C:\Temp\a`nb\image.png'",
        );
        expect(
          quotePathForLocalShell(
            r"C:\Users\O'Brien\$cache\image.png",
            shellPath: ps,
            isWindows: true,
          ),
          r"'C:\Users\O''Brien\$cache\image.png'",
        );
        expect(
          quotePathForLocalShell(
            'C:\\Users\\O\u2019Brien\\image.png',
            shellPath: ps,
            isWindows: true,
          ),
          "'C:\\Users\\O\u2019\u2019Brien\\image.png'",
        );
      }

      // cmd.exe (and unknown Windows fallback): ordinary bare, special paths
      // double-quoted separately from PowerShell with Win32 backslash doubling.
      for (final cmd in const [r'C:\Windows\System32\cmd.exe', 'cmd', null]) {
        expect(
          quotePathForLocalShell(ordinaryWin, shellPath: cmd, isWindows: true),
          ordinaryWin,
        );
        expect(
          quotePathForLocalShell(
            r"C:\Users\O'Brien\Temp\image.png",
            shellPath: cmd,
            isWindows: true,
          ),
          r'''"C:\Users\O'Brien\Temp\image.png"''',
        );
        expect(
          quotePathForLocalShell(
            r'C:\Temp\$cache\image.png',
            shellPath: cmd,
            isWindows: true,
          ),
          r'"C:\Temp\$cache\image.png"',
        );
        expect(
          quotePathForLocalShell(
            r'C:\foo bar\',
            shellPath: cmd,
            isWindows: true,
          ),
          r'"C:\foo bar\\"',
        );
        expect(
          quotePathForLocalShell(
            r'C:\foo\"bar',
            shellPath: cmd,
            isWindows: true,
          ),
          r'"C:\foo\\\"bar"',
        );
      }

      // Git Bash on Windows: backslashes require POSIX single quotes even for
      // ordinary Windows paths.
      expect(
        quotePathForLocalShell(
          ordinaryWin,
          shellPath: r'C:\Program Files\Git\bin\bash.exe',
          isWindows: true,
        ),
        "'$ordinaryWin'",
      );
      expect(
        quotePathForLocalShell(
          r"C:\Users\O'Brien\$cache\image.png",
          shellPath: r'C:\Program Files\Git\bin\bash.exe',
          isWindows: true,
        ),
        r"'C:\Users\O'\''Brien\$cache\image.png'",
      );

      // POSIX shells (and unknown/null Unix fallback).
      for (final sh in const ['/bin/zsh', '/usr/local/bin/customsh', null]) {
        expect(
          quotePathForLocalShell(ordinaryPosix, shellPath: sh, isWindows: false),
          ordinaryPosix,
        );
        expect(
          quotePathForLocalShell(
            r"/tmp/o'brien/$cache/image.png",
            shellPath: sh,
            isWindows: false,
          ),
          r"'/tmp/o'\''brien/$cache/image.png'",
        );
      }

      // PowerShell on Unix.
      expect(
        quotePathForLocalShell(
          r"/tmp/o'brien/$cache/image.png",
          shellPath: '/opt/homebrew/bin/pwsh',
          isWindows: false,
        ),
        r"'/tmp/o''brien/$cache/image.png'",
      );

      // fish on Unix escapes \ and ' inside single quotes.
      expect(
        quotePathForLocalShell(
          r"/tmp/a\b'c/$cache/image.png",
          shellPath: '/opt/homebrew/bin/fish',
          isWindows: false,
        ),
        r"'/tmp/a\\b\'c/$cache/image.png'",
      );
    },
  );
}
