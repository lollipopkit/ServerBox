import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/ssh/page/page.dart';

import '../helpers/fake_shell.dart';
import '../helpers/test_db.dart';

/// A hardware Escape belongs to the terminal once: the focus tree's
/// `TerminalView` sends it, and the page's global `HardwareKeyboard` handler
/// must not send a second copy.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(openTestDb);
  tearDown(closeTestDb);

  Future<({TerminalSession session, FocusNode focus})> pump(
    WidgetTester tester,
  ) async {
    Stores.setting.sshTermHelpShown.put(true);
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final session = TerminalSession(
      source: const LocalSource(),
      backend: FakeShellBackend(),
    );
    final focus = FocusNode();
    addTearDown(focus.dispose);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          // A session handed in is one the page adopts: already connected and
          // already running something, so it opens no shell of its own.
          home: SSHPage(
            args: SshPageArgs(
              source: const LocalSource(),
              session: session,
              focusNode: focus,
            ),
          ),
        ),
      ),
    );
    // Counted out rather than settled: a terminal always has something
    // scheduled, so `pumpAndSettle` would wait out its ten-minute default.
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    return (session: session, focus: focus);
  }

  testWidgets('a single Escape sends one \\x1b to the terminal', (
    tester,
  ) async {
    final (:session, :focus) = await pump(tester);
    final sent = <String>[];
    session.terminal.onOutput = sent.add;

    focus.requestFocus();
    await tester.pump();
    expect(focus.hasPrimaryFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();

    expect(sent, ['\x1b']);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
