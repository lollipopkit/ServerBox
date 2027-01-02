import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/view/page/ssh/widget/terminal_overlay_scope.dart';
import 'package:xterm_plus/core.dart';
import 'package:xterm_plus/ui.dart';

void main() {
  double currentShiftY(WidgetTester tester) {
    final tx = tester.widget<Transform>(
      find.byKey(const ValueKey('terminal-overlay-shift')),
    );
    return tx.transform.getTranslation().y;
  }

  Future<void> pumpHarness(
    WidgetTester tester, {
    required Terminal terminal,
    required ScrollController scroll,
    required TerminalController controller,
    required GlobalKey<TerminalViewState> termKey,
    required ValueNotifier<double> heightNoti,
    double statusBar = 54.0,
    double island = 46.0,
    bool hasTopBarAbove = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalTopOverlayScope(
            statusBarInset: statusBar,
            islandHeight: island,
            child: ValueListenableBuilder<double>(
              valueListenable: heightNoti,
              builder: (context, height, _) => Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  width: 390,
                  height: height,
                  child: TerminalOverlayViewport(
                    terminal: terminal,
                    scrollController: scroll,
                    hasTopBarAbove: hasTopBarAbove,
                    controller: controller,
                    terminalViewKey: termKey,
                    child: TerminalView(
                      terminal,
                      key: termKey,
                      controller: controller,
                      scrollController: scroll,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'fresh shell first line does not bounce to top during keyboard shrink or expand animation',
    (tester) async {
      final terminal = Terminal(maxLines: 1000);
      terminal.write('root@serverbox:/# ');
      final scroll = ScrollController();
      final controller = TerminalController();
      final termKey = GlobalKey<TerminalViewState>();
      final heightNoti = ValueNotifier<double>(720);
      addTearDown(() {
        scroll.dispose();
        controller.dispose();
        heightNoti.dispose();
      });

      const totalInset = 100.0;
      await pumpHarness(
        tester,
        terminal: terminal,
        scroll: scroll,
        controller: controller,
        termKey: termKey,
        heightNoti: heightNoti,
      );
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));

      // Simulate iOS keyboard sliding up frame-by-frame while RenderTerminal
      // defers Terminal.resize() and temporarily exposes non-zero
      // maxScrollExtent for the un-trimmed blank rows below the prompt.
      var sawTransientMaxExtent = false;
      for (final h in const [640.0, 560.0, 480.0, 400.0, 360.0]) {
        heightNoti.value = h;
        await tester.pump(const Duration(milliseconds: 32));
        if (scroll.hasClients && scroll.position.maxScrollExtent > 1.0) {
          sawTransientMaxExtent = true;
        }
        expect(
          currentShiftY(tester),
          closeTo(totalInset, 0.01),
          reason: 'must stay revealed while shrinking to height=$h',
        );
      }

      // Let deferred resize settle, then dismiss keyboard (expand back to 720).
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 32));
        expect(currentShiftY(tester), closeTo(totalInset, 0.01));
      }
      expect(sawTransientMaxExtent, isTrue);

      for (final h in const [440.0, 560.0, 720.0]) {
        heightNoti.value = h;
        await tester.pump(const Duration(milliseconds: 32));
        expect(currentShiftY(tester), closeTo(totalInset, 0.01));
      }
      await tester.pumpAndSettle();
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));
    },
  );

  testWidgets(
    'same-frame clear<Enter> with scrollback growth auto-reveals, survives keyboard shrink, and hides when scrolling into history',
    (tester) async {
      final terminal = Terminal(maxLines: 1000);
      final scroll = ScrollController();
      final controller = TerminalController();
      final termKey = GlobalKey<TerminalViewState>();
      final heightNoti = ValueNotifier<double>(720);
      addTearDown(() {
        scroll.dispose();
        controller.dispose();
        heightNoti.dispose();
      });

      const totalInset = 100.0;
      await pumpHarness(
        tester,
        terminal: terminal,
        scroll: scroll,
        controller: controller,
        termKey: termKey,
        heightNoti: heightNoti,
      );

      for (var i = 0; i < 80; i++) {
        terminal.write('line $i\r\n');
      }
      await tester.pumpAndSettle();
      final scrollBackBeforeClear = terminal.buffer.scrollBack;
      expect(scrollBackBeforeClear, greaterThan(0));
      expect(currentShiftY(tester), closeTo(0.0, 0.01));

      // Simulate typing `clear<Enter>` at the bottom line so scrollBack grows
      // and the screen clears in the exact same write/frame before
      // RenderTerminal.performLayout() updates ScrollPosition.pixels.
      terminal.write('clear\r\n\x1b[2J\x1b[Hroot@serverbox:/# ');
      await tester.pumpAndSettle();
      expect(terminal.buffer.scrollBack, greaterThan(scrollBackBeforeClear));
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));

      // Shrink viewport as if keyboard slides up: prompt must remain revealed
      // even while maxScrollExtent temporarily exceeds followOffset.
      var sawExtentPastFollow = false;
      for (final h in const [600.0, 480.0, 360.0]) {
        heightNoti.value = h;
        await tester.pump(const Duration(milliseconds: 32));
        final render = termKey.currentState?.laidOutRenderTerminal;
        if (render != null &&
            scroll.hasClients &&
            scroll.position.maxScrollExtent > render.followOffset + 1.0) {
          sawExtentPastFollow = true;
        }
        expect(currentShiftY(tester), closeTo(totalInset, 0.01));
      }
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 32));
        expect(currentShiftY(tester), closeTo(totalInset, 0.01));
      }
      expect(sawExtentPastFollow, isTrue);

      // Scrolling up into scrollback history genuinely leaves live bottom and
      // releases auto-reveal so history glides behind the floating header.
      final midHistory = (scroll.position.maxScrollExtent / 2).clamp(
        10.0,
        scroll.position.maxScrollExtent,
      );
      scroll.jumpTo(midHistory);
      await tester.pumpAndSettle();
      expect(currentShiftY(tester), closeTo(0.0, 0.01));
    },
  );

  testWidgets(
    'entering and exiting AltBuffer with existing scrollback restores auto-reveal cleanly',
    (tester) async {
      final terminal = Terminal(maxLines: 1000);
      final scroll = ScrollController();
      final controller = TerminalController();
      final termKey = GlobalKey<TerminalViewState>();
      final heightNoti = ValueNotifier<double>(720);
      addTearDown(() {
        scroll.dispose();
        controller.dispose();
        heightNoti.dispose();
      });

      const totalInset = 100.0;
      await pumpHarness(
        tester,
        terminal: terminal,
        scroll: scroll,
        controller: controller,
        termKey: termKey,
        heightNoti: heightNoti,
      );

      for (var i = 0; i < 80; i++) {
        terminal.write('line $i\r\n');
      }
      terminal.write('\x1b[2J\x1b[Hroot@serverbox:/# vim\r\n');
      terminal.write('hello\r\nworld\r\n');
      await tester.pumpAndSettle();
      expect(terminal.buffer.scrollBack, greaterThan(0));
      expect(terminal.buffer.cursorY, greaterThan(1));
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));

      // Enter AltBuffer (e.g. vim/htop): shift resets to 0 and layout shrinks.
      terminal.write('\x1b[?1049h\x1b[Hvim screen');
      await tester.pumpAndSettle();
      expect(terminal.isUsingAltBuffer, isTrue);
      expect(currentShiftY(tester), closeTo(0.0, 0.01));

      // Exit AltBuffer back to the short main buffer (cursorY > 1 with
      // scrollback above): post-frame sync must restore auto-reveal.
      terminal.write('\x1b[?1049l');
      await tester.pumpAndSettle();
      expect(terminal.isUsingAltBuffer, isFalse);
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));
    },
  );

  testWidgets(
    'keyboard shrink releases auto-reveal when cursorY exceeds narrowed safeRows',
    (tester) async {
      final terminal = Terminal(maxLines: 1000);
      final scroll = ScrollController();
      final controller = TerminalController();
      final termKey = GlobalKey<TerminalViewState>();
      final heightNoti = ValueNotifier<double>(720);
      addTearDown(() {
        scroll.dispose();
        controller.dispose();
        heightNoti.dispose();
      });

      const totalInset = 100.0;
      await pumpHarness(
        tester,
        terminal: terminal,
        scroll: scroll,
        controller: controller,
        termKey: termKey,
        heightNoti: heightNoti,
      );

      // Write 14 lines: fits comfortably below the top island at height=720,
      // but exceeds safeRows once the keyboard narrows the viewport to 300px.
      for (var i = 0; i < 14; i++) {
        terminal.write('row $i\r\n');
      }
      await tester.pumpAndSettle();
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));

      heightNoti.value = 300.0;
      await tester.pumpAndSettle();
      expect(currentShiftY(tester), closeTo(0.0, 0.01));
    },
  );

  testWidgets(
    'single continuous drag or fling to top of scrollback reveals line 1 without needing a second swipe',
    (tester) async {
      final terminal = Terminal(maxLines: 1000);
      final scroll = ScrollController();
      final controller = TerminalController();
      final termKey = GlobalKey<TerminalViewState>();
      final heightNoti = ValueNotifier<double>(600);
      addTearDown(() {
        scroll.dispose();
        controller.dispose();
        heightNoti.dispose();
      });

      const totalInset = 100.0;
      await pumpHarness(
        tester,
        terminal: terminal,
        scroll: scroll,
        controller: controller,
        termKey: termKey,
        heightNoti: heightNoti,
      );

      // Write modest scrollback (~200px) so a single drag reaches offset 0.
      for (var i = 0; i < 45; i++) {
        terminal.write('line $i\r\n');
      }
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(50));
      expect(currentShiftY(tester), closeTo(0.0, 0.01));

      // 1) Single continuous drag from bottom past offset 0 reveals top line
      //    immediately without requiring a second gesture.
      final center = tester.getCenter(find.byType(TerminalView));
      await tester.dragFrom(center, Offset(0, scroll.offset + 140));
      await tester.pumpAndSettle();
      expect(scroll.offset, closeTo(0.0, 0.5));
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));

      // Scrolling back down releases reveal cleanly.
      await tester.dragFrom(center, const Offset(0, -180));
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(10));
      expect(currentShiftY(tester), closeTo(0.0, 0.01));

      // 2) Single fling that coasts to offset 0 via inertia also reveals top
      //    line automatically.
      await tester.fling(find.byType(TerminalView), const Offset(0, 600), 2500);
      await tester.pumpAndSettle();
      expect(scroll.offset, closeTo(0.0, 0.5));
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));

      // 3) Reversing upward mid-drag after pulling past offset 0 hands back to
      //    Scrollable and never strands reveal open mid-scrollback.
      await tester.dragFrom(center, const Offset(0, -180));
      await tester.pumpAndSettle();
      final gesture = await tester.startGesture(center);
      await gesture.moveBy(const Offset(0, 40));
      await tester.pump();
      await gesture.moveBy(Offset(0, scroll.offset + 10));
      await tester.pump();
      expect(scroll.offset, closeTo(0.0, 0.5));
      await gesture.moveBy(const Offset(0, 80));
      await tester.pump();
      expect(currentShiftY(tester), greaterThan(40));
      await gesture.moveBy(const Offset(0, -60));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(5));
      expect(currentShiftY(tester), closeTo(0.0, 0.01));
    },
  );

  testWidgets(
    'cleared shell with scrollback allows pushing reveal back up at live bottom',
    (tester) async {
      final terminal = Terminal(maxLines: 1000);
      final scroll = ScrollController();
      final controller = TerminalController();
      final termKey = GlobalKey<TerminalViewState>();
      final heightNoti = ValueNotifier<double>(600);
      addTearDown(() {
        scroll.dispose();
        controller.dispose();
        heightNoti.dispose();
      });

      const totalInset = 100.0;
      await pumpHarness(
        tester,
        terminal: terminal,
        scroll: scroll,
        controller: controller,
        termKey: termKey,
        heightNoti: heightNoti,
      );

      for (var i = 0; i < 60; i++) {
        terminal.write('line $i\r\n');
      }
      terminal.write('clear\r\n\x1b[2J\x1b[Hroot@serverbox:/# ');
      await tester.pumpAndSettle();
      expect(scroll.position.maxScrollExtent, greaterThan(50));
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));

      // Dragging up while already at live bottom (no further downward scroll)
      // must dismiss the auto-reveal cleanly.
      final center = tester.getCenter(find.byType(TerminalView));
      await tester.dragFrom(center, const Offset(0, -140));
      await tester.pumpAndSettle();
      expect(currentShiftY(tester), closeTo(0.0, 0.01));
    },
  );

  testWidgets(
    'fling to top does not arm hidden reveal when hasTopBarAbove is true',
    (tester) async {
      final terminal = Terminal(maxLines: 1000);
      final scroll = ScrollController();
      final controller = TerminalController();
      final termKey = GlobalKey<TerminalViewState>();
      final heightNoti = ValueNotifier<double>(600);
      addTearDown(() {
        scroll.dispose();
        controller.dispose();
        heightNoti.dispose();
      });

      await pumpHarness(
        tester,
        terminal: terminal,
        scroll: scroll,
        controller: controller,
        termKey: termKey,
        heightNoti: heightNoti,
        hasTopBarAbove: true,
      );

      for (var i = 0; i < 60; i++) {
        terminal.write('line $i\r\n');
      }
      await tester.pumpAndSettle();
      await tester.fling(find.byType(TerminalView), const Offset(0, 600), 2500);
      await tester.pumpAndSettle();
      expect(scroll.offset, closeTo(0.0, 0.5));
      expect(currentShiftY(tester), closeTo(0.0, 0.01));
    },
  );

  testWidgets(
    'coalesced clear-screen followed by multi-line prompt in the same frame still auto-reveals',
    (tester) async {
      final terminal = Terminal(maxLines: 1000);
      final scroll = ScrollController();
      final controller = TerminalController();
      final termKey = GlobalKey<TerminalViewState>();
      final heightNoti = ValueNotifier<double>(600);
      addTearDown(() {
        scroll.dispose();
        controller.dispose();
        heightNoti.dispose();
      });

      const totalInset = 100.0;
      await pumpHarness(
        tester,
        terminal: terminal,
        scroll: scroll,
        controller: controller,
        termKey: termKey,
        heightNoti: heightNoti,
      );

      for (var i = 0; i < 60; i++) {
        terminal.write('line $i\r\n');
      }
      await tester.pumpAndSettle();
      expect(currentShiftY(tester), closeTo(0.0, 0.01));

      // Two separate writes before the next frame: clear to row 0, then advance
      // to row 2 with a multi-line prompt/banner that still fits safely.
      terminal.write('\x1b[2J\x1b[Hprompt');
      terminal.write('\r\nsecond\r\nthird');
      await tester.pumpAndSettle();
      expect(terminal.buffer.cursorY, 2);
      expect(currentShiftY(tester), closeTo(totalInset, 0.01));
    },
  );
}
