import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/server/remote_desktop.dart';
import 'package:server_box/data/provider/remote_desktop.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/src/rust/api/remote_desktop.dart' as ffi;
import 'package:server_box/view/page/remote_desktop/geometry.dart';
import 'package:server_box/view/page/remote_desktop/viewer_toolbar.dart';

class _FakeRemoteDesktopSessions extends RemoteDesktopSessions {
  final List<(String id, int code, bool down, bool extended)> keys = [];
  final List<(String id, int x, int y, int deltaX, int deltaY)> wheels = [];
  final List<String> clipboards = [];

  @override
  void sendKey(String id, int code, bool down, {bool extended = false}) {
    keys.add((id, code, down, extended));
  }

  @override
  void sendWheel(String id, int x, int y, {int deltaX = 0, int deltaY = 0}) {
    wheels.add((id, x, y, deltaX, deltaY));
  }

  @override
  Future<void> sendClipboard(String id) async {
    clipboards.add(id);
  }
}

RemoteDesktopSessionView _session({
  RemoteDesktopProtocol protocol = RemoteDesktopProtocol.rdp,
  ffi.RemoteDesktopConnectionState state =
      ffi.RemoteDesktopConnectionState.connected,
  bool viewOnly = false,
  String name = 'Workstation',
}) {
  return RemoteDesktopSessionView(
    profile: RemoteDesktopProfile.defaults(
      id: 'sess-1',
      serverId: 'srv-1',
      name: name,
      protocol: protocol,
    ),
    connectionState: state,
    viewOnly: viewOnly,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String? clipboardText;

  setUp(() {
    clipboardText = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          switch (call.method) {
            case 'Clipboard.setData':
              clipboardText =
                  (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
              return null;
            case 'Clipboard.getData':
              return clipboardText == null ? null : {'text': clipboardText};
            default:
              return null;
          }
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<void> pumpApp(
    WidgetTester tester,
    Widget child, {
    Size size = const Size(900, 600),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (_, child) => ToastHost(child: child!),
        home: Builder(
          builder: (context) {
            app_locale.l10n = AppLocalizations.of(context)!;
            context.setLibL10n();
            return Scaffold(body: child);
          },
        ),
      ),
    );
    await tester.pump();
  }

  test('remoteDesktopButtonMask maps primary, middle, and secondary buttons', () {
    expect(remoteDesktopButtonMask(0), 0);
    expect(remoteDesktopButtonMask(kPrimaryMouseButton), 1);
    expect(remoteDesktopButtonMask(kMiddleMouseButton), 2);
    expect(remoteDesktopButtonMask(kSecondaryMouseButton), 4);
    expect(
      remoteDesktopButtonMask(
        kPrimaryMouseButton | kMiddleMouseButton | kSecondaryMouseButton,
      ),
      7,
    );
  });

  test('sendRemoteDesktopCtrlAltDelete sends RDP scancodes down then reversed up', () {
    final fake = _FakeRemoteDesktopSessions();
    sendRemoteDesktopCtrlAltDelete(
      fake,
      _session(protocol: RemoteDesktopProtocol.rdp),
    );

    expect(fake.keys, [
      ('sess-1', 0x1d, true, false),
      ('sess-1', 0x38, true, false),
      ('sess-1', 0x53, true, true),
      ('sess-1', 0x53, false, true),
      ('sess-1', 0x38, false, false),
      ('sess-1', 0x1d, false, false),
    ]);
  });

  test('sendRemoteDesktopCtrlAltDelete sends VNC keysyms down then reversed up', () {
    final fake = _FakeRemoteDesktopSessions();
    sendRemoteDesktopCtrlAltDelete(
      fake,
      _session(protocol: RemoteDesktopProtocol.vnc),
    );

    expect(fake.keys, [
      ('sess-1', 0xffe3, true, false),
      ('sess-1', 0xffe9, true, false),
      ('sess-1', 0xffff, true, false),
      ('sess-1', 0xffff, false, false),
      ('sess-1', 0xffe9, false, false),
      ('sess-1', 0xffe3, false, false),
    ]);
  });

  test('sendRemoteDesktopWheel rounds point and scales inverted delta by 8', () {
    final fake = _FakeRemoteDesktopSessions();
    sendRemoteDesktopWheel(
      fake,
      'sess-1',
      const Offset(10.6, 20.4),
      const Offset(1.5, -2.0),
    );

    expect(fake.wheels, [('sess-1', 11, 20, -12, 16)]);
  });

  testWidgets('sendRemoteDesktopClipboard blocks non-Latin1 for VNC and allows Latin1/RDP', (
    tester,
  ) async {
    final fake = _FakeRemoteDesktopSessions();
    late BuildContext ctx;

    await pumpApp(
      tester,
      Builder(
        builder: (context) {
          ctx = context;
          return const SizedBox.shrink();
        },
      ),
    );

    // VNC + non-Latin1 -> a toast, no sendClipboard
    clipboardText = 'hello 世界';
    await sendRemoteDesktopClipboard(
      ctx,
      fake,
      _session(protocol: RemoteDesktopProtocol.vnc),
    );
    await tester.pump();
    expect(fake.clipboards, isEmpty);
    expect(
      find.text(app_locale.l10n.remoteDesktopVncClipboardLatin1Only),
      findsOneWidget,
    );

    // VNC + Latin1 -> allowed
    clipboardText = 'café';
    await sendRemoteDesktopClipboard(
      ctx,
      fake,
      _session(protocol: RemoteDesktopProtocol.vnc),
    );
    expect(fake.clipboards, ['sess-1']);

    // RDP + non-Latin1 -> allowed
    clipboardText = 'hello 世界';
    await sendRemoteDesktopClipboard(
      ctx,
      fake,
      _session(protocol: RemoteDesktopProtocol.rdp),
    );
    expect(fake.clipboards, ['sess-1', 'sess-1']);
  });

  group('RemoteDesktopImeField', () {
    late FocusNode focus;
    late List<String> sent;

    setUp(() {
      focus = FocusNode();
      sent = [];
    });
    tearDown(() => focus.dispose());

    Future<void> field(WidgetTester tester, {bool viewOnly = false}) async {
      await pumpApp(
        tester,
        RemoteDesktopImeField(
          focusNode: focus,
          viewOnly: viewOnly,
          onText: sent.add,
          onBackspace: () => sent.add('<backspace>'),
          onEnter: () => sent.add('<enter>'),
        ),
      );
      focus.requestFocus();
      await tester.pump();
    }

    TextEditingValue held(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!.value;

    /// What the keyboard makes of the field: [text] at the caret, the last
    /// [composing] characters of it not settled yet.
    void type(WidgetTester tester, String text, {int composing = 0}) {
      final all = '${held(tester).text}$text';
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: all,
          selection: TextSelection.collapsed(offset: all.length),
          composing: composing == 0
              ? TextRange.empty
              : TextRange(start: all.length - composing, end: all.length),
        ),
      );
    }

    testWidgets('sends what is typed, and nothing when only viewing', (tester) async {
      await field(tester);
      final idle = held(tester);
      type(tester, 'a');
      type(tester, ' ');
      type(tester, 'bc');
      expect(sent, ['a', ' ', 'bc']);
      expect(held(tester), idle);

      await field(tester, viewOnly: true);
      type(tester, 'xyz');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      expect(sent, ['a', ' ', 'bc']);
      expect(held(tester), idle);
    });

    testWidgets('sends Backspace and Enter, and keeps the keyboard', (tester) async {
      await field(tester);
      final idle = held(tester).text;
      for (var i = 0; i < 3; i++) {
        final less = idle.substring(1);
        tester.testTextInput.updateEditingValue(
          TextEditingValue(text: less, selection: TextSelection.collapsed(offset: less.length)),
        );
        expect(held(tester).text, idle);
      }
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(sent, ['<backspace>', '<backspace>', '<backspace>', '<enter>']);
      expect(focus.hasFocus, isTrue);
    });

    testWidgets('sends composed text once, when it is settled', (tester) async {
      await field(tester);
      final idle = held(tester).text;
      void compose(String text, {required bool settled}) {
        final all = '$idle$text';
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: all,
            selection: TextSelection.collapsed(offset: all.length),
            composing: settled ? TextRange.empty : TextRange(start: idle.length, end: all.length),
          ),
        );
      }

      compose('n', settled: false);
      compose('ni', settled: false);
      expect(sent, isEmpty);
      compose('你', settled: true);
      expect(sent, ['你']);

      // Settled as it was, which changes no text.
      compose('ㅎ', settled: false);
      compose('하', settled: false);
      compose('하', settled: true);
      expect(sent, ['你', '하']);

      // Given up.
      compose('n', settled: false);
      compose('', settled: true);
      expect(sent, ['你', '하']);

      // Enter with some of it unsettled.
      compose('ok', settled: false);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      expect(sent, ['你', '하', 'ok', '<enter>']);
    });

    testWidgets('resets unsettled composition on blur and viewOnly', (
      tester,
    ) async {
      await field(tester);
      final idle = held(tester);
      type(tester, 'ni', composing: 2);
      expect(held(tester).text, '${idle.text}ni');

      focus.unfocus();
      await tester.pump();
      expect(held(tester), idle);
      expect(sent, isEmpty);

      focus.requestFocus();
      await tester.pump();
      type(tester, 'ha', composing: 2);
      expect(held(tester).text, '${idle.text}ha');

      await field(tester, viewOnly: true);
      expect(held(tester), idle);
      expect(sent, isEmpty);

      // Composing while viewOnly stays discarded when leaving viewOnly.
      type(tester, 'zz', composing: 2);
      expect(held(tester), idle);
      await field(tester, viewOnly: false);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      expect(sent, ['<enter>']);
    });

    testWidgets('preserves trailing space and strips mid-sentinel spaces', (
      tester,
    ) async {
      await field(tester);
      // IME replaced one leading sentinel space and appended a trailing space.
      const replaced = ' hello ';
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: replaced,
          selection: TextSelection.collapsed(offset: replaced.length),
        ),
      );
      // Inserted between the two sentinel spaces (caret before trailing space).
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: ' a ',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );
      // Non-collapsed selection covering a trailing space typed by IME.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: ' hi ',
          selection: TextSelection(baseOffset: 1, extentOffset: 4),
        ),
      );
      expect(sent, ['hello ', 'a', 'hi ']);
    });
  });

  testWidgets('toggleRemoteDesktopFullScreen pushes when false and pops when true', (
    tester,
  ) async {
    late BuildContext rootCtx;
    late BuildContext fsCtx;

    await pumpApp(
      tester,
      Builder(
        builder: (context) {
          rootCtx = context;
          return const Text('normal-view');
        },
      ),
    );

    final pushFuture = toggleRemoteDesktopFullScreen(
      rootCtx,
      fullScreen: false,
      pageBuilder: (context) {
        fsCtx = context;
        return const Scaffold(body: Text('fullscreen-view'));
      },
    );
    await tester.pumpAndSettle();
    expect(find.text('fullscreen-view'), findsOneWidget);

    await toggleRemoteDesktopFullScreen(
      fsCtx,
      fullScreen: true,
      pageBuilder: (_) => const SizedBox.shrink(),
    );
    await tester.pumpAndSettle();
    await pushFuture;
    expect(find.text('normal-view'), findsOneWidget);
  });

  testWidgets('RemoteDesktopViewerToolbar renders actions, scale menu, and more menu', (
    tester,
  ) async {
    var viewOnlyToggled = 0;
    var keyboardShown = 0;
    RemoteDesktopScaleMode? selectedScaleMode;
    double? selectedCustomScale;
    var fullScreenToggled = 0;
    var clipboardSent = 0;
    var cadSent = 0;
    var reconnected = 0;
    var closed = 0;

    await pumpApp(
      tester,
      RemoteDesktopViewerToolbar(
        session: _session(name: 'DevBox'),
        fullScreen: false,
        showName: true,
        switcher: (position: 1, total: 2, onTap: () {}),
        scaleMode: RemoteDesktopScaleMode.fit,
        customScale: 1.0,
        touchMode: RemoteDesktopTouchMode.trackpad,
        viewOnlyKey: GlobalKey(),
        keyboardKey: GlobalKey(),
        moreKey: GlobalKey(),
        onToggleViewOnly: () => viewOnlyToggled++,
        onShowKeyboard: () => keyboardShown++,
        onSetScaleMode: (m) => selectedScaleMode = m,
        onSetCustomScale: (s) => selectedCustomScale = s,
        onToggleFullScreen: () => fullScreenToggled++,
        onSendClipboard: () => clipboardSent++,
        onSendCtrlAltDelete: () => cadSent++,
        onToggleTouchMode: () {},
        onReconnect: () => reconnected++,
        onCloseSession: () => closed++,
      ),
    );

    expect(find.text('DevBox'), findsOneWidget);
    expect(
      find.byTooltip(app_locale.l10n.remoteDesktopConnected),
      findsOneWidget,
    );

    await tester.tap(find.byIcon(Icons.lock_open));
    await tester.pump();
    expect(viewOnlyToggled, 1);

    await tester.tap(find.byIcon(Icons.keyboard));
    await tester.pump();
    expect(keyboardShown, 1);

    await tester.tap(find.byIcon(Icons.fullscreen));
    await tester.pump();
    expect(fullScreenToggled, 1);

    await tester.tap(find.byIcon(Icons.content_paste));
    await tester.pump();
    expect(clipboardSent, 1);

    // Open scale menu and pick actual size.
    await tester.tap(find.byIcon(Icons.fit_screen));
    await tester.pumpAndSettle();
    await tester.tap(find.text(app_locale.l10n.remoteDesktopActualSize));
    await tester.pumpAndSettle();
    expect(selectedScaleMode, RemoteDesktopScaleMode.actual);

    // Open scale menu and pick 150%.
    await tester.tap(find.byIcon(Icons.fit_screen));
    await tester.pumpAndSettle();
    await tester.tap(find.text('150%'));
    await tester.pumpAndSettle();
    expect(selectedCustomScale, 1.5);

    // Open more menu and invoke Ctrl+Alt+Del, Reconnect, Close.
    await tester.tap(find.byTooltip(app_locale.l10n.remoteDesktopMoreControls));
    await tester.pumpAndSettle();
    await tester.tap(find.text(app_locale.l10n.remoteDesktopSendCtrlAltDelete));
    await tester.pumpAndSettle();
    expect(cadSent, 1);

    await tester.tap(find.byTooltip(app_locale.l10n.remoteDesktopMoreControls));
    await tester.pumpAndSettle();
    await tester.tap(find.text(app_locale.l10n.remoteDesktopReconnect));
    await tester.pumpAndSettle();
    expect(reconnected, 1);

    await tester.tap(find.byTooltip(app_locale.l10n.remoteDesktopMoreControls));
    await tester.pumpAndSettle();
    await tester.tap(find.text(app_locale.l10n.remoteDesktopCloseSession));
    await tester.pumpAndSettle();
    expect(closed, 1);
  });

  testWidgets('RemoteDesktopViewerToolbar hides name when showName is false and disables input in viewOnly', (
    tester,
  ) async {
    var keyboardShown = 0;
    var clipboardSent = 0;

    await pumpApp(
      tester,
      RemoteDesktopViewerToolbar(
        session: _session(
          name: 'HiddenName',
          state: ffi.RemoteDesktopConnectionState.disconnected,
          viewOnly: true,
        ),
        fullScreen: true,
        showName: false,
        switcher: null,
        scaleMode: RemoteDesktopScaleMode.custom,
        customScale: 1.25,
        touchMode: RemoteDesktopTouchMode.direct,
        viewOnlyKey: GlobalKey(),
        keyboardKey: GlobalKey(),
        moreKey: GlobalKey(),
        onToggleViewOnly: () {},
        onShowKeyboard: () => keyboardShown++,
        onSetScaleMode: (_) {},
        onSetCustomScale: (_) {},
        onToggleFullScreen: () {},
        onSendClipboard: () => clipboardSent++,
        onSendCtrlAltDelete: () {},
        onToggleTouchMode: () {},
        onReconnect: () {},
        onCloseSession: () {},
      ),
    );

    expect(find.text('HiddenName'), findsNothing);
    expect(find.byIcon(Icons.lock), findsOneWidget);
    expect(find.byIcon(Icons.fullscreen_exit), findsOneWidget);
    expect(find.byIcon(Icons.zoom_in), findsOneWidget);
    expect(
      find.byTooltip(app_locale.l10n.remoteDesktopDisconnected),
      findsOneWidget,
    );

    await tester.tap(find.byIcon(Icons.keyboard));
    await tester.tap(find.byIcon(Icons.content_paste));
    await tester.pump();
    expect(keyboardShown, 0);
    expect(clipboardSent, 0);
  });
}
