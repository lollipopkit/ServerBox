import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_l10n;
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_issue.dart';
import 'package:server_box/data/model/terminal/shell_backend.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/monitor_terminal.dart';
import 'package:server_box/data/terminal/terminal_clipboard_image_paste.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/ssh/widget/terminal_shortcuts.dart';
import 'package:xterm_plus/core.dart';
import 'package:xterm_plus/ui.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

final class _TestCustomIntent extends Intent {
  const _TestCustomIntent();
}

final class _FakeShellSession implements ShellSession {
  _FakeShellSession(this.written);

  final List<String> written;
  final _done = Completer<void>();

  @override
  Stream<Uint8List>? get stdout => const Stream.empty();

  @override
  Stream<Uint8List>? get stderr => null;

  @override
  void write(List<int> data) => written.add(utf8.decode(data));

  @override
  void resizeTerminal(int width, int height) {}

  @override
  Future<void> get done => _done.future;

  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
  }
}

final class _FakeRemoteFileBackend extends FileBackend {
  _FakeRemoteFileBackend({
    this.roots = const [],
    Set<String>? existingDirs,
    Set<String>? readOnlyDirs,
    this.resolvedDot = '/home/alice',
    this.permissions = true,
    this.windowsPaths = false,
    this.failChmod = false,
    this.failWrite = false,
    this.writeError,
    this.entriesByDir = const {},
    this.mkdirGate,
    this.writeGate,
    this.fileChmodGate,
    this.statModified,
  }) : dirs = {...?existingDirs},
       readOnlyDirs = {...?readOnlyDirs};

  final List<String> roots;
  final Set<String> dirs;
  final Set<String> readOnlyDirs;
  final String resolvedDot;
  final bool permissions;
  final bool windowsPaths;
  final bool failChmod;
  final bool failWrite;
  final Object? writeError;
  final Map<String, List<FileEntry>> entriesByDir;
  final Completer<void>? mkdirGate;
  final Completer<void>? writeGate;
  final Completer<void>? fileChmodGate;
  final DateTime? statModified;

  final Map<String, Uint8List> writtenFiles = {};
  final Map<String, bool> writeReplaceFlags = {};
  final Map<String, int> chmods = {};
  final List<String> createdDirs = [];
  final List<String> removedPaths = [];
  final List<String> listedDirs = [];
  bool closed = false;

  @override
  FileBackendTraits get traits => FileBackendTraits(
    permissions: permissions,
    windowsPaths: windowsPaths,
  );

  @override
  Future<List<String>> reachableRoots() async => roots;

  @override
  Future<List<FileEntry>> list(String path) async {
    listedDirs.add(path);
    return entriesByDir[path] ?? const [];
  }

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async {
    if (dirs.contains(path)) {
      return FileEntry(
        name: path.split('/').lastWhere((s) => s.isNotEmpty, orElse: () => '/'),
        kind: FileKind.dir,
        modified: statModified,
      );
    }
    if (writtenFiles.containsKey(path)) {
      return FileEntry(
        name: path.split('/').last,
        kind: FileKind.file,
        size: writtenFiles[path]!.length,
        modified: statModified,
      );
    }
    return null;
  }

  @override
  Future<String> resolvePath(String path) async =>
      path == '.' ? resolvedDot : path;

  @override
  FileBackend withoutEscalation() => this;

  @override
  Future<void> mkdir(String path) async {
    for (final ro in readOnlyDirs) {
      final prefix = ro.endsWith('/') ? ro : '$ro/';
      if (path.startsWith(prefix)) {
        throw const FileSystemException('Read-only file system');
      }
    }
    if (mkdirGate != null) {
      await mkdirGate!.future;
    }
    if (closed) throw StateError('Backend closed');
    if (dirs.contains(path)) {
      throw StateError('Directory already exists: $path');
    }
    dirs.add(path);
    createdDirs.add(path);
  }

  @override
  Future<void> remove(String path, {bool recursive = false}) async {
    if (closed) throw StateError('Backend closed');
    final prefix = path.endsWith('/') ? path : '$path/';
    final hasChildren = writtenFiles.keys.any((k) => k.startsWith(prefix));
    if (dirs.contains(path) && hasChildren && !recursive) {
      throw const FileSystemException('Directory not empty');
    }
    removedPaths.add(path);
    dirs.remove(path);
    writtenFiles.removeWhere(
      (k, _) => k == path || (recursive && k.startsWith(prefix)),
    );
  }

  @override
  Future<void> rename(String from, String to, {bool replace = true}) async =>
      throw UnimplementedError();

  @override
  Future<void> chmod(String path, int mode) async {
    if (fileChmodGate != null && path.endsWith('/image.png')) {
      await fileChmodGate!.future;
    }
    if (closed) throw StateError('Backend closed');
    if (failChmod) throw UnsupportedError('chmod unsupported');
    chmods[path] = mode;
  }

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      throw UnimplementedError();

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) async {
    if (writeGate != null) {
      await writeGate!.future;
    }
    if (closed) throw StateError('Backend closed');
    if (writeError != null) throw writeError!;
    if (failWrite) throw const FileSystemException('disk full');
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in open()) {
      bytes.add(chunk);
    }
    writtenFiles[path] = bytes.takeBytes();
    writeReplaceFlags[path] = replace;
  }

  @override
  Future<void> close() async {
    closed = true;
  }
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
    Toast.dismissAll();
    debugClipboardHasImageOverride = null;
    debugClipboardReadImagePngOverride = null;
    debugClipboardImageParentDirOverride = null;
    debugOpenRemoteFileBackendOverride = null;
    debugRemotePasteTimeoutOverride = null;
    debugRemotePruneTimeoutOverride = null;
    debugRemotePasteToastDelayOverride = null;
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
    TerminalSession? session,
    Terminal? existingTerminal,
    bool withToastHost = false,
  }) async {
    final sent = <String>[];
    final copyErrors = <Object>[];
    final terminal = existingTerminal ?? Terminal(onOutput: sent.add);
    if (existingTerminal == null) {
      terminal.write('hello world\r\nsecond line');
    }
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
        locale: withToastHost ? const Locale('en') : null,
        localizationsDelegates: withToastHost
            ? app_l10n.appLocalizationsDelegates
            : null,
        supportedLocales: withToastHost
            ? AppLocalizations.supportedLocales
            : const <Locale>[Locale('en', 'US')],
        builder: withToastHost
            ? (ctx, child) => ToastHost(child: child!)
            : null,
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
                        pasteIntoTerminal(
                          termKey: termKey,
                          isLocal: isLocal,
                          session: session,
                        ),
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

  test(
    'formatRemoteImagePastePath handles POSIX paths and rejects control chars and Windows paths',
    () {
      expect(
        formatRemoteImagePastePath('/tmp/serverbox-paste-abc/image.png'),
        '/tmp/serverbox-paste-abc/image.png',
      );
      expect(
        formatRemoteImagePastePath(
          "/home/o'brien/my dir/serverbox-paste-abc/image.png",
        ),
        r"'/home/o'\''brien/my dir/serverbox-paste-abc/image.png'",
      );

      // Control characters (PTY injection) and Windows drive/UNC paths must
      // be rejected fail-closed.
      for (final bad in const [
        '/tmp/evil\nrm -rf /image.png',
        '/tmp/evil\rdir/image.png',
        '/tmp/evil\x1b[201~cmd/image.png',
        '/tmp/evil\x00/image.png',
        '/C:/Users/alice/serverbox-paste-abc/image.png',
        'D:/Temp Dir/serverbox-paste-abc/image.png',
        '//fileserver/share/serverbox-paste-abc/image.png',
      ]) {
        expect(formatRemoteImagePastePath(bad), isNull, reason: bad);
      }
      expect(
        formatRemoteImagePastePath('/tmp/ok/image.png', windowsPaths: true),
        isNull,
      );
    },
  );

  test(
    'uploadRemoteClipboardImage enforces 0700/0600, validates malicious paths, handles read-only fallback, refuses Windows/no-permission remotes, and rolls back on failure',
    () async {
      final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2, 3]);

      // 1. Standard Linux/WSL SFTP: uses /tmp, 0700 dir, 0600 file, no-replace.
      final linuxBackend = _FakeRemoteFileBackend(existingDirs: {'/tmp'});
      final linuxRes = await uploadRemoteClipboardImage(linuxBackend, png);
      expect(linuxRes, isNotNull);
      expect(linuxRes!.baseDir, '/tmp');
      expect(
        linuxRes.pastedPath,
        matches(RegExp(r'^/tmp/serverbox-paste-[0-9a-f]{32}/image\.png$')),
      );
      expect(linuxBackend.chmods[linuxRes.dirPath], 0x1C0);
      expect(linuxBackend.chmods[linuxRes.pastedPath], 0x180);
      expect(linuxBackend.writtenFiles[linuxRes.pastedPath], png);
      expect(linuxBackend.writeReplaceFlags[linuxRes.pastedPath], isFalse);

      // 2. POSIX chmod 0700 failure fails closed before writing any bytes and
      // cleans up the created directory.
      final badChmodBackend = _FakeRemoteFileBackend(
        existingDirs: {'/tmp'},
        failChmod: true,
      );
      await expectLater(
        () => uploadRemoteClipboardImage(badChmodBackend, png),
        throwsA(isA<UnsupportedError>()),
      );
      expect(badChmodBackend.writtenFiles, isEmpty);
      expect(badChmodBackend.createdDirs, hasLength(1));
      expect(badChmodBackend.removedPaths, [badChmodBackend.createdDirs.single]);

      // 3. Read-only /tmp falls back cleanly to writable $HOME (including a
      // valid POSIX path with a trailing space preserved verbatim).
      for (final home in const ['/home/alice', '/home/alice ']) {
        final roTmpBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp', home},
          readOnlyDirs: {'/tmp'},
          resolvedDot: home,
        );
        final roTmpRes = await uploadRemoteClipboardImage(roTmpBackend, png);
        expect(roTmpRes, isNotNull, reason: home);
        expect(roTmpRes!.baseDir, home);
        expect(roTmpRes.dirPath.startsWith('$home/serverbox-paste-'), isTrue);
        if (home.endsWith(' ')) {
          expect(
            roTmpRes.pastedPath.startsWith("'$home/serverbox-paste-"),
            isTrue,
          );
        }
      }

      // 4. Native Windows remotes and backends without POSIX permissions are
      // refused fail-closed (no directory created, no bytes written).
      final noPermBackend = _FakeRemoteFileBackend(
        existingDirs: {'/tmp'},
        permissions: false,
      );
      expect(await uploadRemoteClipboardImage(noPermBackend, png), isNull);
      expect(noPermBackend.createdDirs, isEmpty);

      final winTraitBackend = _FakeRemoteFileBackend(
        roots: const ['C:/'],
        existingDirs: {'C:/'},
        windowsPaths: true,
      );
      expect(await uploadRemoteClipboardImage(winTraitBackend, png), isNull);
      expect(winTraitBackend.createdDirs, isEmpty);

      for (final winDir in const ['/C:/Users/alice', '/C:/', 'C:/']) {
        final winBackend = _FakeRemoteFileBackend(
          existingDirs: {winDir},
          resolvedDot: winDir,
          permissions: true,
        );
        expect(
          await uploadRemoteClipboardImage(winBackend, png),
          isNull,
          reason: winDir,
        );
        expect(winBackend.createdDirs, isEmpty);
      }

      // 5. Confined POSIX Monitor roots: skips /proc and read-only first root,
      // picks writable root and enforces 0700/0600.
      final monitorBackend = _FakeRemoteFileBackend(
        roots: const ['/proc', '/var/log', '/home/alice'],
        existingDirs: {'/proc', '/var/log', '/home/alice'},
        readOnlyDirs: {'/var/log'},
        permissions: true,
      );
      final monitorRes = await uploadRemoteClipboardImage(monitorBackend, png);
      expect(monitorRes, isNotNull);
      expect(monitorRes!.baseDir, '/home/alice');
      expect(monitorBackend.chmods[monitorRes.dirPath], 0x1C0);
      expect(monitorBackend.chmods[monitorRes.pastedPath], 0x180);

      // 6. Malicious / unsafe remote base directories (and UNC shares) are
      // rejected outright.
      for (final badDir in const [
        '/tmp/evil\nid',
        '/tmp/../etc',
        'relative/path',
        '/C:/Users/CON',
        '/C:/Users/bad"quote',
        r'/C:/Users/$(calc)',
        '/C:/Users/trailing ',
        '//fileserver/share',
      ]) {
        final evilBackend = _FakeRemoteFileBackend(
          roots: [badDir],
          existingDirs: {badDir},
        );
        expect(
          await uploadRemoteClipboardImage(evilBackend, png),
          isNull,
          reason: badDir,
        );
        expect(evilBackend.createdDirs, isEmpty);
      }

      // 7. Write failure removes the partially created remote directory.
      final failingBackend = _FakeRemoteFileBackend(
        existingDirs: {'/tmp'},
        failWrite: true,
      );
      await expectLater(
        () => uploadRemoteClipboardImage(failingBackend, png),
        throwsA(isA<FileSystemException>()),
      );
      expect(failingBackend.createdDirs, hasLength(1));
      expect(failingBackend.removedPaths, [failingBackend.createdDirs.single]);
    },
  );

  test(
    'MonitorShellBackend.openFileBackend pins node, enables permissions, and returns null after close',
    () {
      final spi = seedMonitorServer(id: 'mon-1', name: 'mon');
      final backend = MonitorShellBackend.forServer(
        spi,
        onlyNodeId: 'node-alpha',
      );
      final fileBackend = backend.openFileBackend();
      expect(fileBackend, isNotNull);
      expect(fileBackend!.traits.permissions, isTrue);
      expect(backend.pinnedNodeId, 'node-alpha');
      unawaited(fileBackend.close());

      backend.close();
      expect(backend.openFileBackend(), isNull);
    },
  );

  testWidgets(
    'remote terminal paste uploads on Cmd+V/Ctrl+V, skips workspace sync mirroring, prunes strictly, handles timeout and unmount cleanly, and never blocks text paste',
    (tester) async {
      final remoteSession = TerminalSession(
        source: ServerSource(
          seedSshServer(id: 'wsl-1', name: 'lkd-wsl', host: '192.0.2.20'),
        ),
      );
      addTearDown(remoteSession.dispose);
      final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 9, 8, 7]);
      clipboardImagePng = png;
      clipboardImagePresent = true;

      // 1. macOS Cmd+V into remote SSH terminal uploads PNG to /tmp and pastes
      // path via `typeAsApp` (does not mirror to workspace sync input, while
      // plain text paste still mirrors).
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final macBackend = _FakeRemoteFileBackend(existingDirs: {'/tmp'});
        debugOpenRemoteFileBackendOverride = (_) async => macBackend;
        final shellSent = <String>[];
        final fakeShell = _FakeShellSession(shellSent);
        remoteSession.bindForeground(fakeShell);
        final mirrored = <String>[];
        void onMirrored(String data) => mirrored.add(data);
        remoteSession.addTypedListener(onMirrored, keysOnly: true);
        addTearDown(() => remoteSession.removeTypedListener(onMirrored));
        await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          existingTerminal: remoteSession.terminal,
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();

        expect(shellSent, hasLength(1));
        expect(
          shellSent.single,
          matches(RegExp(r'^/tmp/serverbox-paste-[0-9a-f]{32}/image\.png$')),
        );
        expect(macBackend.writtenFiles[shellSent.single], png);
        expect(macBackend.closed, isTrue);
        expect(mirrored, isEmpty);

        // Plain text paste still fires `keysOnly: true` mirror listeners.
        clipboardText = 'mirrored text';
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
        expect(mirrored, ['mirrored text']);
        clipboardText = null;
        remoteSession.removeTypedListener(onMirrored);
        fakeShell.close();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }

      // 2. Windows plain Ctrl+V into remote terminal uploads PNG instead of
      // sending ^V, strictly prunes only stale 32-hex directories (never links
      // or non-hex names, and respects remote clock skew), and skips
      // `/private/tmp` & `/var/tmp`.
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        final remoteClock = DateTime.now().subtract(const Duration(days: 5));
        final staleRemote = remoteClock.subtract(const Duration(hours: 30));
        final recentRemote = remoteClock.subtract(const Duration(hours: 1));
        const validOldHex = 'serverbox-paste-0123456789abcdef0123456789abcdef';
        const validFreshHex =
            'serverbox-paste-fedcba9876543210fedcba9876543210';
        final fallbackBackend = _FakeRemoteFileBackend(
          roots: const ['/home/alice'],
          existingDirs: {'/home/alice'},
          permissions: true,
          statModified: remoteClock,
          entriesByDir: {
            '/home/alice': [
              FileEntry(
                name: validOldHex,
                kind: FileKind.dir,
                modified: staleRemote,
              ),
              FileEntry(
                name: validFreshHex,
                kind: FileKind.dir,
                modified: recentRemote,
              ),
              FileEntry(
                name: 'serverbox-paste-notes',
                kind: FileKind.dir,
                modified: staleRemote,
              ),
              FileEntry(
                name: 'serverbox-paste-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
                kind: FileKind.link,
                modified: staleRemote,
              ),
            ],
          },
        );
        debugOpenRemoteFileBackendOverride = (_) async => fallbackBackend;
        final h = await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();

        expect(h.sent, hasLength(1));
        expect(
          h.sent.single,
          matches(
            RegExp(r'^/home/alice/serverbox-paste-[0-9a-f]{32}/image\.png$'),
          ),
        );
        expect(fallbackBackend.removedPaths, ['/home/alice/$validOldHex']);
        expect(fallbackBackend.closed, isTrue);

        // Shared `/var/tmp` and `/private/tmp` are never listed/pruned.
        for (final shared in const ['/var/tmp', '/private/tmp']) {
          final sharedBackend = _FakeRemoteFileBackend(
            roots: [shared],
            existingDirs: {shared},
            permissions: true,
          );
          debugOpenRemoteFileBackendOverride = (_) async => sharedBackend;
          final sh = await pumpTerminal(
            tester,
            isLocal: false,
            session: remoteSession,
          );
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();
          expect(sh.sent, hasLength(1));
          expect(sharedBackend.listedDirs, isEmpty);
          expect(sharedBackend.closed, isTrue);
        }
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }

      // 3. Re-entrancy guard ignores overlapping image paste while an upload
      // is in flight, plain text paste still goes through immediately, and
      // unmounting mid-upload discards the paste and removes the uploaded dir
      // and file completely.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final gate = Completer<void>();
        var openCount = 0;
        final gatedBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          writeGate: gate,
        );
        debugOpenRemoteFileBackendOverride = (_) async {
          openCount++;
          return gatedBackend;
        };
        final h = await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        // Trigger a second image Cmd+V while the first upload is still blocked.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
        expect(openCount, 1);

        // Plain text paste must NOT be blocked by the in-flight image upload.
        clipboardText = 'urgent text';
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
        expect(h.sent, ['urgent text']);
        clipboardText = null;

        // Unmount the terminal before the upload completes.
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        gate.complete();
        await tester.pump();

        expect(h.sent, ['urgent text']);
        expect(gatedBackend.createdDirs, hasLength(1));
        expect(gatedBackend.removedPaths, [gatedBackend.createdDirs.single]);
        expect(gatedBackend.writtenFiles, isEmpty);
        expect(gatedBackend.closed, isTrue);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }

      // 4. Timeout during final file chmod cleans up the created directory
      // before closing the backend and produces no uncaught async exception.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        debugRemotePasteTimeoutOverride = const Duration(milliseconds: 30);
        debugRemotePruneTimeoutOverride = const Duration(milliseconds: 50);
        final chmodGate = Completer<void>();
        final timedOutBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          fileChmodGate: chmodGate,
        );
        debugOpenRemoteFileBackendOverride = (_) async => timedOutBackend;
        final h = await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump(const Duration(milliseconds: 60));
        // Release the stalled chmod after timeout + close to confirm no
        // uncaught async error escapes.
        chmodGate.complete();
        await tester.pump();

        expect(h.sent, isEmpty);
        expect(timedOutBackend.createdDirs, hasLength(1));
        expect(timedOutBackend.removedPaths, [
          timedOutBackend.createdDirs.single,
        ]);
        expect(timedOutBackend.writtenFiles, isEmpty);
        expect(timedOutBackend.closed, isTrue);
      } finally {
        debugRemotePasteTimeoutOverride = null;
        debugRemotePruneTimeoutOverride = null;
        debugDefaultTargetPlatformOverride = null;
      }

      // 5. Eligibility guard: disconnected session skips PNG decoding without
      // override, and oversized (>16 MiB) PNG is rejected before upload.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        debugOpenRemoteFileBackendOverride = null;
        var decodeCalls = 0;
        debugClipboardReadImagePngOverride = () async {
          decodeCalls++;
          return png;
        };
        final h = await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
        expect(decodeCalls, 0);
        expect(h.sent, isEmpty);

        // Oversized PNG (>16 MiB) is rejected before opening any file backend.
        var backendOpened = false;
        debugOpenRemoteFileBackendOverride = (_) async {
          backendOpened = true;
          return _FakeRemoteFileBackend(existingDirs: {'/tmp'});
        };
        debugClipboardReadImagePngOverride = () async =>
            Uint8List(16 * 1024 * 1024 + 1);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
        expect(backendOpened, isFalse);
        expect(h.sent, isEmpty);

        // Session foreground change during async PNG decoding aborts before
        // opening any remote file backend (zero bytes uploaded to new host).
        var openedAfterSwitch = false;
        final decodeGate = Completer<Uint8List?>();
        debugOpenRemoteFileBackendOverride = (_) async {
          openedAfterSwitch = true;
          return _FakeRemoteFileBackend(existingDirs: {'/tmp'});
        };
        debugClipboardReadImagePngOverride = () => decodeGate.future;
        final switchShell1 = _FakeShellSession(<String>[]);
        final switchShell2 = _FakeShellSession(<String>[]);
        remoteSession.bindForeground(switchShell1);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();

        // Foreground swaps while PNG decoding is still in flight.
        remoteSession.bindForeground(switchShell2);
        decodeGate.complete(png);
        await tester.pump();
        expect(openedAfterSwitch, isFalse);
        switchShell1.close();
        switchShell2.close();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'remote image paste shows anti-flicker progress toast with Cancel and surfaces timeout/failure/oversize errors',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      debugRemotePasteToastDelayOverride = const Duration(milliseconds: 50);
      final remoteSession = TerminalSession(
        source: ServerSource(
          seedSshServer(id: 'wsl-ui', name: 'lkd-wsl', host: '192.0.2.21'),
        ),
      );
      addTearDown(remoteSession.dispose);
      final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
      clipboardImagePng = png;
      clipboardImagePresent = true;

      Future<void> sendCmdV() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      }

      Future<void> settleToastExit() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
      }

      try {
        // 1. Fast upload (< 50ms) never flashes a progress toast.
        final fastBackend = _FakeRemoteFileBackend(existingDirs: {'/tmp'});
        debugOpenRemoteFileBackendOverride = (_) async => fastBackend;
        final fast = await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        final ctx = fast.termKey.currentContext!;
        final strings = AppLocalizations.of(ctx)!;
        final cancelLabel = LibLocalizations.of(ctx)!.cancel;

        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 100));
        expect(fast.sent, hasLength(1));
        expect(find.text(strings.terminalImageUploading), findsNothing);

        // 2. Slow upload past delay shows progress toast, then dismisses it
        // cleanly once upload succeeds and pastes the remote path.
        final successGate = Completer<void>();
        final slowOkBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          writeGate: successGate,
        );
        debugOpenRemoteFileBackendOverride = (_) async => slowOkBackend;
        final slowOk = await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 20));
        expect(find.text(strings.terminalImageUploading), findsNothing);
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(strings.terminalImageUploading), findsOneWidget);
        successGate.complete();
        await settleToastExit();
        expect(slowOk.sent, hasLength(1));
        expect(find.text(strings.terminalImageUploading), findsNothing);
        expect(slowOkBackend.closed, isTrue);

        // 3. Slow upload past delay shows progress toast; tapping Cancel aborts
        // upload, cleans up remote dir, closes backend, and shows no error toast.
        final cancelGate = Completer<void>();
        final slowBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          writeGate: cancelGate,
        );
        debugOpenRemoteFileBackendOverride = (_) async => slowBackend;
        final slow = await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(strings.terminalImageUploading), findsOneWidget);
        expect(find.text(cancelLabel), findsOneWidget);

        await tester.tap(find.text(cancelLabel));
        await settleToastExit();
        cancelGate.complete();
        await tester.pump();
        expect(slow.sent, isEmpty);
        expect(slowBackend.createdDirs, hasLength(1));
        expect(slowBackend.removedPaths, [slowBackend.createdDirs.single]);
        expect(slowBackend.closed, isTrue);
        expect(find.text(strings.terminalImageUploading), findsNothing);
        expect(find.text(strings.terminalImageUploadFailed), findsNothing);

        // 4. Cancel while `mkdir` is still in flight still records the target
        // dir path and issues bounded cleanup before closing the backend.
        final mkdirGate = Completer<void>();
        final mkdirBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          mkdirGate: mkdirGate,
        );
        debugOpenRemoteFileBackendOverride = (_) async => mkdirBackend;
        await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(cancelLabel), findsOneWidget);
        await tester.tap(find.text(cancelLabel));
        await settleToastExit();
        expect(mkdirBackend.removedPaths, hasLength(1));
        expect(mkdirBackend.removedPaths.single, startsWith('/tmp/serverbox-paste-'));
        expect(mkdirBackend.closed, isTrue);
        mkdirGate.complete();
        await tester.pump();
        expect(
          mkdirBackend.dirs.where((d) => d.startsWith('/tmp/serverbox-paste-')),
          isEmpty,
        );

        // 4b. Direct unit checks:
        // - If a pending fallback `mkdir` finishes after cancellation cleared
        //   `createdDirPath` (following an earlier read-only dir error),
        //   `uploadRemoteClipboardImage` removes the late dir and returns null
        //   instead of rethrowing the stale directory error.
        final lateMkdirGate = Completer<void>();
        final lateMkdirBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp', '/home/alice'},
          readOnlyDirs: {'/tmp'},
          mkdirGate: lateMkdirGate,
        );
        final lateCancel = RemoteImageUploadCancel();
        final lateUploadFuture = uploadRemoteClipboardImage(
          lateMkdirBackend,
          png,
          cancel: lateCancel,
        );
        await tester.pump();
        expect(
          lateCancel.createdDirPath,
          startsWith('/home/alice/serverbox-paste-'),
        );
        lateCancel.cancelled = true;
        lateCancel.createdDirPath = null;
        lateMkdirGate.complete();
        expect(await lateUploadFuture, isNull);
        expect(lateMkdirBackend.createdDirs, hasLength(1));
        expect(lateMkdirBackend.removedPaths, lateMkdirBackend.createdDirs);
        expect(
          lateMkdirBackend.dirs.where(
            (d) => d.startsWith('/home/alice/serverbox-paste-'),
          ),
          isEmpty,
        );

        // - If cancellation clears `createdDirPath` while `write` is in flight
        //   on a still-open backend, `removeCreatedDir` cleans up the dir.
        final lateWriteGate = Completer<void>();
        final lateWriteBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          writeGate: lateWriteGate,
        );
        final lateWriteCancel = RemoteImageUploadCancel();
        final lateWriteFuture = uploadRemoteClipboardImage(
          lateWriteBackend,
          png,
          cancel: lateWriteCancel,
        );
        await tester.pump();
        expect(
          lateWriteCancel.createdDirPath,
          startsWith('/tmp/serverbox-paste-'),
        );
        lateWriteCancel.cancelled = true;
        lateWriteCancel.createdDirPath = null;
        lateWriteGate.complete();
        expect(await lateWriteFuture, isNull);
        expect(lateWriteBackend.removedPaths, lateWriteBackend.createdDirs);
        expect(
          lateWriteBackend.dirs.where(
            (d) => d.startsWith('/tmp/serverbox-paste-'),
          ),
          isEmpty,
        );

        // 5. Cancel while opening remote FileBackend closes the late backend
        // without starting an upload or showing an error toast.
        final openGate = Completer<FileBackend?>();
        final lateBackend = _FakeRemoteFileBackend(existingDirs: {'/tmp'});
        debugOpenRemoteFileBackendOverride = (_) => openGate.future;
        await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text(cancelLabel));
        await settleToastExit();
        openGate.complete(lateBackend);
        await tester.pump();
        expect(lateBackend.closed, isTrue);
        expect(lateBackend.createdDirs, isEmpty);
        expect(find.text(strings.terminalImageUploadFailed), findsNothing);

        // 6. Failure after progress toast appears replaces it in-place with the
        // failure toast (no lingering progress toast, and fast retry clears it).
        final failGate = Completer<void>();
        final failBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          failWrite: true,
          writeGate: failGate,
        );
        debugOpenRemoteFileBackendOverride = (_) async => failBackend;
        final failHost = await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(strings.terminalImageUploading), findsOneWidget);
        failGate.complete();
        await settleToastExit();
        expect(failHost.sent, isEmpty);
        expect(find.text(strings.terminalImageUploading), findsNothing);
        expect(find.text(strings.terminalImageUploadFailed), findsOneWidget);

        // Fast retry on the same terminal dismisses the lingering error toast.
        final retryBackend = _FakeRemoteFileBackend(existingDirs: {'/tmp'});
        debugOpenRemoteFileBackendOverride = (_) async => retryBackend;
        await sendCmdV();
        await settleToastExit();
        expect(failHost.sent, hasLength(1));
        expect(find.text(strings.terminalImageUploadFailed), findsNothing);

        // 7. Timeout after progress toast appears replaces it with the timeout
        // toast, and wrapped timeout errors (SftpUnavailable) classify as timeout.
        debugRemotePasteToastDelayOverride = const Duration(milliseconds: 30);
        debugRemotePasteTimeoutOverride = const Duration(milliseconds: 100);
        debugRemotePruneTimeoutOverride = const Duration(milliseconds: 50);
        final timeoutGate = Completer<void>();
        final timeoutBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          writeGate: timeoutGate,
        );
        debugOpenRemoteFileBackendOverride = (_) async => timeoutBackend;
        await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 40));
        expect(find.text(strings.terminalImageUploading), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 80));
        await settleToastExit();
        expect(find.text(strings.terminalImageUploading), findsNothing);
        expect(find.text(strings.terminalImageUploadTimeout), findsOneWidget);
        timeoutGate.complete();
        await tester.pump();

        Toast.dismissAll();
        await settleToastExit();
        debugRemotePasteTimeoutOverride = null;
        final wrappedTimeoutBackend = _FakeRemoteFileBackend(
          existingDirs: {'/tmp'},
          writeError: SftpUnavailable(TimeoutException('sftp stalled')),
        );
        debugOpenRemoteFileBackendOverride = (_) async => wrappedTimeoutBackend;
        await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text(strings.terminalImageUploadTimeout), findsOneWidget);

        // 8. Oversized image (>16 MiB) shows size-limit error toast directly.
        Toast.dismissAll();
        await settleToastExit();
        debugClipboardReadImagePngOverride = () async =>
            Uint8List(16 * 1024 * 1024 + 1);
        await pumpTerminal(
          tester,
          isLocal: false,
          session: remoteSession,
          withToastHost: true,
        );
        await sendCmdV();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text(strings.terminalImageTooLarge(16)), findsOneWidget);
        // Drain pending auto-dismiss timers before FakeAsync tears down.
        Toast.dismissAll();
        await tester.pump(const Duration(seconds: 4));
      } finally {
        Toast.dismissAll();
        debugRemotePasteToastDelayOverride = null;
        debugRemotePasteTimeoutOverride = null;
        debugRemotePruneTimeoutOverride = null;
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
