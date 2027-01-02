import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show Composer, Llm, LlmL10nX;
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/server/server_picker_sort.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/app/terminal_shell.dart';
import 'package:server_box/data/provider/tag_registry.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/agent/view.dart';
import 'package:server_box/view/page/setting/app_page.dart';
import 'package:server_box/view/page/ssh/page/page.dart';
import 'package:server_box/view/page/ssh/tab.dart';
import 'package:server_box/view/page/ssh/widget/terminal_header.dart';
import 'package:server_box/view/page/ssh/widget/terminal_title_format_sheet.dart';
import 'package:server_box/view/page/ssh/widget/virtual_key_metrics.dart';
import 'package:xterm_plus/core.dart';
import 'package:xterm_plus/ui.dart';

import '../helpers/fake_shell.dart';
import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

/// The terminal tab: what a cold start opens, and what its bar offers.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('server-box-sshtab-');
    await openTestDb();
    // In memory: this tree writes as it builds, and a test has no
    // business leaving a database behind.
    // The rail draws each server's distribution mark, which reads this.
  });

  tearDown(() async {
    await closeTestDb();
    await tempDir.delete(recursive: true);
  });

  Future<void> pump(
    WidgetTester tester, {
    Size size = const Size(1200, 900),
    double textScale = 1.0,
    ValueNotifier<double>? textScaleNotifier,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) {
            Widget wrap(double scale) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            );
            if (textScaleNotifier == null) return wrap(textScale);
            return ValueListenableBuilder<double>(
              valueListenable: textScaleNotifier,
              builder: (_, scale, _) => wrap(scale),
            );
          },
          // In a Scaffold, as the home page hosts it: the tab strip's buttons
          // are `InkWell`s and want a Material above them.
          home: const Scaffold(body: SSHTabPage()),
        ),
      ),
    );
    // Counted out: a page holding terminals always has something scheduled.
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('a cold start opens no terminal', (tester) async {
    // A terminal left open in the last run is not reopened.
    seedSshServer(id: 'srv-1', name: 'web', host: 'h', user: 'u');

    await pump(tester);

    expect(find.byType(SSHPage), findsNothing);
  });

  testWidgets('terminal settings are editable from the terminal page', (
    tester,
  ) async {
    await pump(tester);

    expect(
      find.byKey(const ValueKey('terminal-settings')),
      findsOneWidget,
      reason: 'a split terminal page should not show the action twice',
    );
    await tester.tap(
      find.byKey(const ValueKey('terminal-settings')).hitTestable().first,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byType(SettingsSectionPage), findsOneWidget);
    expect(find.text(l10n.wakeLock), findsOneWidget);

    final wakeLock = find.ancestor(
      of: find.text(l10n.wakeLock),
      matching: find.byType(ListTile),
    );
    await tester.tap(
      find.descendant(of: wakeLock, matching: find.byType(Switch)),
    );
    await tester.pump();

    expect(Stores.setting.sshWakeLock.fetch(), isFalse);
  });

  testWidgets(
    'terminal sort defaults to sequence, persists selection, and reacts to store updates',
    (tester) async {
      seedSshServer(id: 'srv-z', name: 'Zulu', host: 'h1', user: 'u');
      seedSshServer(id: 'srv-a', name: 'Alpha', host: 'h2', user: 'u');
      seedSshServer(id: 'srv-m', name: 'Mike', host: 'h3', user: 'u');
      Stores.setting.serverOrder.put(['srv-z', 'srv-m', 'srv-a']);

      await pump(tester, size: const Size(400, 800));

      double yOf(String name) => tester.getTopLeft(find.text(name).first).dy;

      // Default order follows `serverOrder` (Sequence): Zulu -> Mike -> Alpha.
      expect(Stores.setting.sshPageSortBy.fetch(), ServerPickerSortField.manual);
      expect(yOf('Zulu'), lessThan(yOf('Mike')));
      expect(yOf('Mike'), lessThan(yOf('Alpha')));

      // Open sort sheet and switch to By name (A-Z).
      await tester.tap(find.byTooltip(libL10n.sort).hitTestable().first);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(find.text(libL10n.sequence), findsOneWidget);
      expect(find.text('${libL10n.sortByName} (A-Z)'), findsOneWidget);
      expect(find.text('${libL10n.sortByName} (Z-A)'), findsOneWidget);
      expect(
        find.text('${l10n.sortByJoinTime} (${libL10n.ascending})'),
        findsOneWidget,
      );
      expect(
        find.text('${l10n.sortByJoinTime} (${libL10n.descending})'),
        findsOneWidget,
      );

      await tester.tap(find.text('${libL10n.sortByName} (A-Z)'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }

      expect(Stores.setting.sshPageSortBy.fetch(), ServerPickerSortField.name);
      expect(Stores.setting.sshPageSortAsc.fetch(), isTrue);
      expect(yOf('Alpha'), lessThan(yOf('Mike')));
      expect(yOf('Mike'), lessThan(yOf('Zulu')));

      // Re-mounting the tab remembers the last selected sort order.
      await tester.pumpWidget(const SizedBox());
      await pump(tester, size: const Size(400, 800));
      expect(yOf('Alpha'), lessThan(yOf('Mike')));
      expect(yOf('Mike'), lessThan(yOf('Zulu')));

      // External store update (e.g. sync restore / MCP) updates the list live.
      Stores.setting.sshPageSortBy.put(ServerPickerSortField.manual);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(yOf('Zulu'), lessThan(yOf('Mike')));
      expect(yOf('Mike'), lessThan(yOf('Alpha')));
    },
  );

  group('the text view', () {
    /// A phone's terminal leaves timers running; they end with the tree.
    Future<void> closeAll(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(minutes: 1));
    }

    Future<void> openOnPhone(WidgetTester tester) async {
      // A phone opens the terminal's help once; not what this is about.
      Stores.setting.sshTermHelpShown.put(true);
      final spi = seedSshServer(id: 'srv-1', name: 'web', host: 'h', user: 'u');
      await pump(tester, size: const Size(400, 800));
      ProviderScope.containerOf(tester.element(find.byType(SSHTabPage)))
          .read(terminalRequestsProvider.notifier)
          .add(spi);
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(SSHPage), findsOneWidget);
    }

    testWidgets('is behind the menu, taking no button from the bar', (
      tester,
    ) async {
      await openOnPhone(tester);
      expect(find.byTooltip(l10n.termTextView), findsNothing);

      await tester.tap(find.byTooltip(libL10n.more));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text(l10n.termTextView), findsOneWidget);
      await closeAll(tester);
    });

    testWidgets('is a button of its own for a screen reader', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await openOnPhone(tester);
      expect(find.byTooltip(l10n.termTextView), findsOneWidget);
      await closeAll(tester);
    });
  });

  group('redesigned terminal tab', () {
    Future<void> closeAll(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(minutes: 1));
    }

    Future<void> settleFrames(WidgetTester tester, [int count = 20]) async {
      for (var i = 0; i < count; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets(
      'wide launchpad opens session, shows protocol header & overflow, and live pill jumps without duplicating',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final web = seedSshServer(
          id: 'srv-web',
          name: 'prod-web',
          host: '10.0.0.10',
          user: 'ops',
        );
        final db = seedSshServer(
          id: 'srv-db',
          name: 'prod-db',
          host: '10.0.0.20',
          user: 'dba',
        );

        await pump(tester, size: const Size(1200, 900));

        // Cold start shows the launchpad quick-launch cards without a duplicate rail.
        expect(find.byType(SSHPage), findsNothing);
        expect(find.byKey(ValueKey(web.id)), findsOneWidget);
        expect(find.byKey(ValueKey('srv-${web.id}')), findsNothing);

        // Tapping the launchpad card opens a terminal and reveals the side rail.
        await tester.tap(find.byKey(ValueKey(web.id)));
        await settleFrames(tester);

        expect(find.byType(SSHPage), findsOneWidget);
        expect(find.byKey(ValueKey('srv-${web.id}')), findsOneWidget);
        expect(find.text('SSH'), findsAtLeastNWidgets(1));
        expect(find.byTooltip(l10n.termLiveSessions(1)), findsOneWidget);

        // Wide header overflow menu omits redundant "New shell here".
        await tester.tap(find.byType(ContextMenuButton));
        await settleFrames(tester, 8);
        expect(find.text(l10n.termNewShellHere), findsNothing);
        expect(find.text(libL10n.setting), findsOneWidget);
        await tester.tapAt(const Offset(10, 10));
        await settleFrames(tester, 6);

        // Opening a second shell on the same server increments its live count.
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        container.read(terminalRequestsProvider.notifier).add(web);
        await settleFrames(tester);

        // Same server now has 2 live sessions.
        expect(find.byTooltip(l10n.termLiveSessions(2)), findsOneWidget);

        // Open db from the rail so active session switches away from web.
        await tester.tap(find.byKey(ValueKey('srv-${db.id}')));
        await settleFrames(tester);
        expect(find.byTooltip(l10n.termLiveSessions(1)), findsOneWidget);

        // Single-pane wide tabs omit the redundant pane header; verify db is
        // active in the top strip and its private remote address stays hidden.
        expect(find.byType(TerminalHeaderTitle), findsNothing);
        final strip = find.byKey(const ValueKey('desk-terminal-strip'));
        expect(
          find.descendant(of: strip, matching: find.text('prod-db')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: strip,
            matching: find.text(SpiRouteQuery.displayAddrOf(db)),
          ),
          findsNothing,
        );

        // Tapping web's live-count pill jumps back to web without opening a 3rd shell.
        final webRailRow = find.byKey(ValueKey('srv-${web.id}'));
        await tester.tap(
          find.descendant(
            of: webRailRow,
            matching: find.byTooltip(l10n.termLiveSessions(2)),
          ),
        );
        await settleFrames(tester, 10);
        final activeSsh = tester
            .stateList<SSHPageState>(find.byType(SSHPage))
            .single;
        expect(activeSsh.widget.args.spi?.id, web.id);
        expect(
          find.descendant(
            of: strip,
            matching: find.text(SpiRouteQuery.displayAddrOf(web)),
          ),
          findsNothing,
        );
        expect(find.byTooltip(l10n.termLiveSessions(2)), findsOneWidget);
        expect(find.byTooltip(l10n.termLiveSessions(3)), findsNothing);

        await closeAll(tester);
      },
    );

    testWidgets('tag filter narrows servers in rail and launchpad', (
      tester,
    ) async {
      final web = seedSshServer(
        id: 'srv-prod',
        name: 'prod-api',
        host: '10.0.1.1',
        user: 'root',
        tags: ['prod'],
      );
      final dev = seedSshServer(
        id: 'srv-dev',
        name: 'dev-box',
        host: '10.0.1.2',
        user: 'root',
        tags: ['dev'],
      );

      await pump(tester, size: const Size(1200, 900));

      expect(find.byKey(ValueKey(web.id)), findsOneWidget);
      expect(find.byKey(ValueKey(dev.id)), findsOneWidget);

      await tester.tap(find.text('prod').first);
      await settleFrames(tester, 8);

      expect(find.byKey(ValueKey(web.id)), findsOneWidget);
      expect(find.byKey(ValueKey(dev.id)), findsNothing);

      await tester.tap(find.text(libL10n.all).first);
      await settleFrames(tester, 8);

      expect(find.byKey(ValueKey(dev.id)), findsOneWidget);
    });

    testWidgets(
      'phone uses compact Session Pill header + Live Session Deck sheet and returns to launchpad',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final web = seedSshServer(
          id: 'srv-p1',
          name: 'edge-1',
          host: '10.1.0.1',
          user: 'ops',
        );
        final db = seedSshServer(
          id: 'srv-p2',
          name: 'edge-2',
          host: '10.1.0.2',
          user: 'ops',
        );

        await pump(tester, size: const Size(400, 800));

        final pillFinder = find.byKey(const ValueKey('phone-session-pill'));
        final deckFinder = find.byKey(const ValueKey('live-session-deck-sheet'));

        // Open first session: compact Session Pill header appears with no
        // bottom session dock taking vertical space.
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        container.read(terminalRequestsProvider.notifier).add(web);
        await settleFrames(tester);

        expect(pillFinder, findsOneWidget);
        expect(find.byType(TerminalHeaderTitle), findsOneWidget);
        expect(find.byKey(const ValueKey('phone-snippets-btn')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('edge-1'),
          ),
          findsOneWidget,
        );

        // Emit output so Live Session Deck renders a real tail preview.
        final firstState = tester.state<SSHPageState>(find.byType(SSHPage));
        firstState.terminal.write('edge-1 ready\r\n');
        await settleFrames(tester, 4);

        // Open second session: both active edge-2 and sibling edge-1 render
        // side by side beside the downward sessions indicator.
        container.read(terminalRequestsProvider.notifier).add(db);
        await settleFrames(tester);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('edge-2'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('phone-sessions-indicator')),
          findsOneWidget,
        );
        expect(find.text('edge-1'), findsOneWidget);

        // Tap Session Pill title to open Live Session Deck sheet with both
        // session cards and live terminal tail preview.
        await tester.tap(
          find.byKey(const ValueKey('terminal-header-title-tap')),
        );
        await settleFrames(tester, 8);
        expect(deckFinder, findsOneWidget);
        expect(find.text('edge-1 ready'), findsOneWidget);

        // Tap edge-1 card in deck to switch straight to edge-1.
        await tester.tap(
          find.descendant(of: deckFinder, matching: find.text('edge-1')),
        );
        await settleFrames(tester, 10);
        expect(deckFinder, findsNothing);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('edge-1'),
          ),
          findsOneWidget,
        );

        // Open launchpad via the Live Session Deck '+' action.
        await tester.tap(pillFinder);
        await settleFrames(tester, 8);
        expect(deckFinder, findsOneWidget);
        await tester.tap(
          find.descendant(of: deckFinder, matching: find.byTooltip(libL10n.select)),
        );
        await settleFrames(tester, 10);
        expect(
          find.byKey(const ValueKey('phone-launchpad-deck-pill')),
          findsOneWidget,
        );

        // Tapping the launchpad top pill opens the redesigned Live Session Deck
        // instead of the legacy SessionTabBar sheet.
        await tester.tap(find.byKey(const ValueKey('phone-launchpad-deck-pill')));
        await settleFrames(tester, 8);
        expect(deckFinder, findsOneWidget);
        Navigator.of(tester.element(find.byType(SSHTabPage))).pop();
        await settleFrames(tester, 8);

        // Launchpad displays Running section and live-count pills for both
        // servers, while keeping remote server IPs hidden at rest until
        // revealed via menu.
        expect(find.text(libL10n.running.toUpperCase()), findsOneWidget);
        expect(find.byTooltip(l10n.termLiveSessions(1)), findsNWidgets(2));
        final webAddr = SpiRouteQuery.displayAddrOf(web);
        final dbAddr = SpiRouteQuery.displayAddrOf(db);
        expect(find.text(webAddr), findsNothing);
        expect(find.text(dbAddr), findsNothing);

        final webTile = find.byKey(ValueKey(web.id));
        await tester.tap(
          find.descendant(
            of: webTile,
            matching: find.byType(ContextMenuButton),
          ),
        );
        await settleFrames(tester, 8);
        await tester.tap(find.text(libL10n.host));
        await settleFrames(tester, 8);
        expect(find.text(webAddr), findsOneWidget);
        expect(find.text(dbAddr), findsNothing);

        // Tapping edge-2's live-count pill jumps straight back to edge-2
        // without creating a duplicate third session.
        final dbTile = find.byKey(ValueKey(db.id));
        await tester.tap(
          find.descendant(
            of: dbTile,
            matching: find.byTooltip(l10n.termLiveSessions(1)),
          ),
        );
        await settleFrames(tester, 10);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('edge-2'),
          ),
          findsOneWidget,
        );

        final states = tester
            .stateList<SSHPageState>(find.byType(SSHPage, skipOffstage: false))
            .toList();
        final edge1Session = states
            .firstWhere((s) => s.widget.args.spi?.id == web.id)
            .session;
        final edge2Session = states
            .firstWhere((s) => s.widget.args.spi?.id == db.id)
            .session;

        // Close edge-1 via its Live Session Deck card close button: cancel
        // keeps it open, confirm closes and disposes it while edge-2 stays live.
        final deckCloseButtons = find.byWidgetPredicate(
          (w) =>
              w.key is ValueKey<String> &&
              (w.key! as ValueKey<String>).value.startsWith('deck-close-'),
        );
        await tester.tap(
          find.byKey(const ValueKey('terminal-header-title-tap')),
        );
        await settleFrames(tester, 12);
        await tester.tap(deckCloseButtons.first);
        await settleFrames(tester, 16);
        expect(find.text(libL10n.attention), findsOneWidget);
        await tester.tapAt(const Offset(10, 10));
        await settleFrames(tester, 12);
        expect(edge1Session.isClosed, isFalse);

        await tester.tap(
          find.byKey(const ValueKey('terminal-header-title-tap')),
        );
        await settleFrames(tester, 12);
        await tester.tap(deckCloseButtons.first);
        await settleFrames(tester, 16);
        await tester.tap(find.text(libL10n.ok));
        await settleFrames(tester, 16);
        expect(edge1Session.isClosed, isTrue);
        expect(edge2Session.isClosed, isFalse);

        // Close the final session and return to launchpad.
        await tester.tap(
          find.byKey(const ValueKey('terminal-header-title-tap')),
        );
        await settleFrames(tester, 12);
        await tester.tap(deckCloseButtons.first);
        await settleFrames(tester, 16);
        await tester.tap(find.text(libL10n.ok));
        await settleFrames(tester, 16);
        expect(edge2Session.isClosed, isTrue);
        expect(find.byType(SSHPage), findsNothing);

        await closeAll(tester);
      },
    );

    testWidgets(
      'wide launchpad hides the left sidebar and restores it when returning to a session',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final srv = seedSshServer(
          id: 'srv-lp-rail',
          name: 'rail-node',
          host: '10.2.1.1',
          user: 'ops',
        );

        await pump(tester, size: const Size(1200, 900));

        // On Launchpad, the sidebar and its toggle are hidden.
        expect(
          find.byKey(const ValueKey('terminal-rail-toggle')),
          findsNothing,
        );
        expect(find.byKey(ValueKey('srv-${srv.id}')), findsNothing);

        // Opening a server reveals the sidebar and the rail toggle.
        await tester.tap(find.byKey(ValueKey(srv.id)));
        await settleFrames(tester);
        expect(
          find.byKey(const ValueKey('terminal-rail-toggle')),
          findsOneWidget,
        );
        expect(find.byKey(ValueKey('srv-${srv.id}')), findsOneWidget);

        // Switching back to Launchpad via '+' collapses the sidebar again.
        await tester.tap(find.byKey(const ValueKey('terminal-new-tab')));
        await settleFrames(tester, 10);
        expect(
          find.byKey(const ValueKey('terminal-rail-toggle')),
          findsNothing,
        );
        expect(find.byKey(ValueKey('srv-${srv.id}')), findsNothing);

        // Returning to the open tab restores the sidebar.
        await tester.tap(
          find.byWidgetPredicate(
            (w) =>
                w is Material &&
                w.key is ValueKey<String> &&
                (w.key! as ValueKey<String>).value.startsWith('desk-tab-'),
          ),
        );
        await settleFrames(tester, 10);
        expect(
          find.byKey(const ValueKey('terminal-rail-toggle')),
          findsOneWidget,
        );
        expect(find.byKey(ValueKey('srv-${srv.id}')), findsOneWidget);

        await closeAll(tester);
      },
    );

    testWidgets(
      'split panes, broadcast input mirroring, maximize, and quick switcher work end to end',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final s1 = seedSshServer(
          id: 'srv-sp-1',
          name: 'pve',
          host: '10.3.0.1',
          user: 'root',
        );
        seedSshServer(
          id: 'srv-sp-2',
          name: 'gpu01',
          host: '10.3.0.2',
          user: 'lk',
        );

        await pump(tester, size: const Size(1200, 900));
        await tester.tap(find.byKey(ValueKey(s1.id)));
        await settleFrames(tester);
        expect(find.byType(SSHPage), findsOneWidget);

        // Open Quick Switcher and split gpu01 into the active tab.
        await tester.tap(find.byKey(const ValueKey('terminal-quick-switch')));
        await settleFrames(tester, 8);
        expect(
          find.byKey(const ValueKey('terminal-quick-switcher-sheet')),
          findsOneWidget,
        );
        final gpuRow = find.ancestor(
          of: find.text('gpu01'),
          matching: find.byType(SheetChoiceTile),
        );
        await tester.tap(
          find.descendant(
            of: gpuRow,
            matching: find.byTooltip(l10n.workspaceSplitRight),
          ),
        );
        await settleFrames(tester);

        expect(find.byType(SSHPage), findsNWidgets(2));

        // Enable broadcast input and verify typing in pane 1 mirrors to pane 2.
        await tester.tap(find.byKey(const ValueKey('terminal-broadcast-btn')));
        await settleFrames(tester, 8);
        expect(
          find.byKey(const ValueKey('terminal-broadcast-bar')),
          findsOneWidget,
        );

        final paneStates = tester
            .stateList<SSHPageState>(find.byType(SSHPage))
            .toList();
        expect(paneStates, hasLength(2));
        final shells = [FakeShellSession(), FakeShellSession()];
        for (var i = 0; i < 2; i++) {
          paneStates[i].session.bindForeground(shells[i]);
          shells[i].written.clear();
        }
        paneStates[0].session.terminal.textInput('uptime\n');
        paneStates[0].session.typeAsApp(
          () => paneStates[0].session.terminal.textInput('secret\n'),
        );
        expect(shells[0].written.toString(), 'uptime\nsecret\n');
        expect(shells[1].written.toString(), 'uptime\n');

        // Maximize focused pane keeps both SSHPageStates mounted (one offstage).
        await tester.tap(find.byTooltip(l10n.workspaceMaximize).first);
        await settleFrames(tester, 8);
        expect(find.byType(SSHPage), findsOneWidget);
        expect(find.byType(SSHPage, skipOffstage: false), findsNWidgets(2));

        // Restore split and check narrow viewport cycles focused pane via chip.
        await tester.tap(find.byTooltip(l10n.workspaceRestore));
        await settleFrames(tester, 8);
        expect(find.byType(SSHPage), findsNWidgets(2));

        tester.view.physicalSize = const Size(400, 800);
        await settleFrames(tester, 10);
        expect(find.byType(SSHPage), findsOneWidget);
        expect(find.byType(SSHPage, skipOffstage: false), findsNWidgets(2));
        expect(find.byKey(const ValueKey('phone-pane-cycle')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('phone-pane-cycle')));
        await settleFrames(tester, 8);
        expect(tester.takeException(), isNull);

        await closeAll(tester);
      },
    );

    testWidgets(
      'non-macOS split shortcuts dispatch distinct row and column splits',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final srv = seedSshServer(
          id: 'srv-kbd',
          name: 'linux-node',
          host: '10.3.9.1',
          user: 'ops',
        );

        await pump(tester, size: const Size(1200, 900));
        await tester.tap(find.byKey(ValueKey(srv.id)));
        await settleFrames(tester);
        expect(find.byType(SSHPage), findsOneWidget);

        // Ctrl+Shift+D splits horizontally (side-by-side).
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await settleFrames(tester);

        expect(find.byType(SSHPage), findsNWidgets(2));
        final rowLeft = tester.getTopLeft(find.byType(SSHPage).at(0));
        final rowRight = tester.getTopLeft(find.byType(SSHPage).at(1));
        expect(rowRight.dx, greaterThan(rowLeft.dx));
        expect(rowRight.dy, closeTo(rowLeft.dy, 1.0));

        // Ctrl+Shift+E splits vertically (stacked).
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyE);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyE);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await settleFrames(tester);

        expect(find.byType(SSHPage), findsNWidgets(3));
        final colTop = tester.getTopLeft(find.byType(SSHPage).at(1));
        final colBottom = tester.getTopLeft(find.byType(SSHPage).at(2));
        expect(colBottom.dy, greaterThan(colTop.dy));
        expect(colBottom.dx, closeTo(colTop.dx, 1.0));

        await closeAll(tester);
      },
    );

    testWidgets(
      'quick switcher runs snippet macros per pane and stale pane close confirm ignores exited pane',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final s1 = seedSshServer(
          id: 'srv-qs-1',
          name: 'node-1',
          host: '10.4.1.1',
          user: 'ops',
        );
        seedSshServer(
          id: 'srv-qs-2',
          name: 'node-2',
          host: '10.4.1.2',
          user: 'ops',
        );
        Stores.snippet.put(
          const Snippet(
            id: 'snip-host-echo',
            name: 'Host Echo',
            script: r'echo ${host}',
          ),
        );

        await pump(tester, size: const Size(1200, 900));
        await tester.tap(find.byKey(ValueKey(s1.id)));
        await settleFrames(tester);

        // Split node-2 into the same tab via Quick Switcher.
        await tester.tap(find.byKey(const ValueKey('terminal-quick-switch')));
        await settleFrames(tester, 10);
        final node2Row = find.ancestor(
          of: find.text('node-2'),
          matching: find.byType(SheetChoiceTile),
        );
        await tester.tap(
          find.descendant(
            of: node2Row,
            matching: find.byTooltip(l10n.workspaceSplitRight),
          ),
        );
        await settleFrames(tester);

        // Enable broadcast and bind fake shells.
        await tester.tap(find.byKey(const ValueKey('terminal-broadcast-btn')));
        await settleFrames(tester, 8);
        final paneStates = tester
            .stateList<SSHPageState>(find.byType(SSHPage))
            .toList();
        expect(paneStates, hasLength(2));
        final shells = [FakeShellSession(), FakeShellSession()];
        for (var i = 0; i < 2; i++) {
          paneStates[i].session.bindForeground(shells[i]);
          shells[i].written.clear();
        }

        // Run snippet via Quick Switcher: each pane expands its own `${host}`
        // without echoing into its peer.
        await tester.tap(find.byKey(const ValueKey('terminal-quick-switch')));
        await settleFrames(tester, 10);
        await tester.tap(find.text('Host Echo'));
        await settleFrames(tester, 12);
        expect(shells[0].written.toString(), 'echo 10.4.1.1');
        expect(shells[1].written.toString(), 'echo 10.4.1.2');

        // Open close confirmation for pane 0, have pane 0 end on its own before
        // confirming, and verify pane 1 survives.
        await tester.tap(find.byTooltip(l10n.workspaceClosePane).first);
        await settleFrames(tester, 10);
        expect(find.text(libL10n.attention), findsOneWidget);
        paneStates[0].widget.args.onSessionEnd?.call();
        await settleFrames(tester, 8);
        await tester.tap(find.text(libL10n.ok));
        await settleFrames(tester, 12);

        expect(find.byType(SSHPage), findsOneWidget);
        expect(paneStates[1].session.isClosed, isFalse);

        await closeAll(tester);
      },
    );

    testWidgets(
      'resizing across split and narrow breakpoints preserves live SSHPage state',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final web = seedSshServer(
          id: 'srv-resize-1',
          name: 'node-a',
          host: '10.2.0.1',
          user: 'ops',
        );
        final db = seedSshServer(
          id: 'srv-resize-2',
          name: 'node-b',
          host: '10.2.0.2',
          user: 'ops',
        );

        await pump(tester, size: const Size(1200, 900));

        await tester.tap(find.byKey(ValueKey(web.id)));
        await settleFrames(tester);
        await tester.tap(find.byKey(ValueKey('srv-${db.id}')));
        await settleFrames(tester);

        final statesBefore = tester
            .stateList<SSHPageState>(find.byType(SSHPage, skipOffstage: false))
            .toList();
        expect(statesBefore, hasLength(2));

        expect(find.byKey(const ValueKey('desk-terminal-strip')), findsOneWidget);
        expect(find.byKey(const ValueKey('phone-session-pill')), findsNothing);

        // Shrink across breakpoint to narrow layout and expand back.
        tester.view.physicalSize = const Size(400, 800);
        await settleFrames(tester, 10);
        expect(find.byKey(const ValueKey('phone-session-pill')), findsOneWidget);
        final statesNarrow = tester
            .stateList<SSHPageState>(find.byType(SSHPage, skipOffstage: false))
            .toList();
        expect(statesNarrow, hasLength(2));
        for (var i = 0; i < statesBefore.length; i++) {
          expect(identical(statesBefore[i], statesNarrow[i]), isTrue);
        }

        tester.view.physicalSize = const Size(1200, 900);
        await settleFrames(tester, 10);
        expect(find.byKey(const ValueKey('desk-terminal-strip')), findsOneWidget);
        final statesAfter = tester
            .stateList<SSHPageState>(find.byType(SSHPage, skipOffstage: false))
            .toList();
        expect(statesAfter, hasLength(2));
        for (var i = 0; i < statesBefore.length; i++) {
          expect(identical(statesBefore[i], statesAfter[i]), isTrue);
        }

        await closeAll(tester);
      },
    );

    testWidgets(
      'high text scale renders wide and narrow terminal layouts without overflow',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final srv = seedSshServer(
          id: 'srv-scale',
          name: 'very-long-production-cluster-node-01',
          host: '10.3.0.1',
          user: 'administrator',
          tags: ['production'],
        );

        await pump(tester, size: const Size(1200, 900), textScale: 1.6);
        await tester.tap(find.byKey(ValueKey(srv.id)));
        await settleFrames(tester);
        expect(tester.takeException(), isNull);

        tester.view.physicalSize = const Size(390, 800);
        await settleFrames(tester, 10);
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(const ValueKey('phone-session-pill')));
        await settleFrames(tester, 10);
        expect(tester.takeException(), isNull);

        await closeAll(tester);
      },
    );

    testWidgets(
      'floated narrow session keeps Session Pill header accessible',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final srv = seedSshServer(
          id: 'srv-float-dock',
          name: 'float-node',
          host: '10.3.2.1',
          user: 'ops',
        );

        await pump(tester, size: const Size(400, 800));
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        container.read(terminalRequestsProvider.notifier).add(srv);
        await settleFrames(tester);

        final sshState = tester.state<SSHPageState>(find.byType(SSHPage));
        container
            .read(terminalShellProvider.notifier)
            .float(sshState.session, title: srv.name);
        await settleFrames(tester, 8);

        expect(find.text(l10n.termInFloatWindow), findsOneWidget);
        expect(find.byKey(const ValueKey('phone-session-pill')), findsOneWidget);

        container.read(terminalShellProvider.notifier).hide();
        await settleFrames(tester, 6);
        await closeAll(tester);
      },
    );

    testWidgets(
      'tag rename while viewing a narrow terminal updates the active filter',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final web = seedSshServer(
          id: 'srv-tr-1',
          name: 'prod-api',
          host: '10.4.0.1',
          user: 'root',
          tags: ['prod'],
        );
        final dev = seedSshServer(
          id: 'srv-tr-2',
          name: 'dev-box',
          host: '10.4.0.2',
          user: 'root',
          tags: ['dev'],
        );

        await pump(tester, size: const Size(400, 800));

        // Select 'prod' filter on narrow launchpad.
        await tester.tap(find.text('prod'));
        await settleFrames(tester, 8);
        expect(find.byKey(ValueKey(web.id)), findsOneWidget);
        expect(find.byKey(ValueKey(dev.id)), findsNothing);

        // Open terminal so narrow launchpad is offscreen.
        await tester.tap(find.byKey(ValueKey(web.id)));
        await settleFrames(tester);
        expect(find.byType(SSHPage), findsOneWidget);

        // Rename 'prod' -> 'production' while in terminal view.
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        await tester.runAsync(
          () => container
              .read(tagRegistryProvider(TagScope.server).notifier)
              .renameTag('prod', 'production'),
        );
        await settleFrames(tester, 8);

        // Return to launchpad: filter follows renamed tag instead of resetting.
        await tester.tap(find.byKey(const ValueKey('phone-session-pill')));
        await settleFrames(tester, 8);
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('live-session-deck-sheet')),
            matching: find.byTooltip(libL10n.select),
          ),
        );
        await settleFrames(tester, 10);
        expect(find.text('production'), findsOneWidget);
        expect(find.byKey(ValueKey(web.id)), findsOneWidget);
        expect(find.byKey(ValueKey(dev.id)), findsNothing);

        await closeAll(tester);
      },
    );

    testWidgets(
      'remote server addresses stay hidden at rest and reveal on hover',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final srv = seedSshServer(
          id: 'srv-priv',
          name: 'secret-box',
          host: '10.9.9.9',
          user: 'ops',
        );
        final localSrv = seedLocalServer(id: 'srv-local', name: 'local-host');
        final srvAddr = SpiRouteQuery.displayAddrOf(srv);
        final localAddr = SpiRouteQuery.displayAddrOf(localSrv);

        await pump(tester, size: const Size(1200, 900), textScale: 1.6);

        // Wide launchpad hides remote IP at rest and reveals it on hover,
        // while non-private local entries stay two-line at rest; hovering must
        // keep card height invariant even above the 60px minHeight floor.
        expect(find.text(srvAddr), findsNothing);
        expect(find.text(localAddr), findsOneWidget);
        final restSize = tester.getSize(find.byKey(ValueKey(srv.id)));
        final localSize = tester.getSize(find.byKey(ValueKey(localSrv.id)));
        expect(restSize.height, greaterThan(60));
        expect(restSize.height, equals(localSize.height));

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);

        await mouse.moveTo(tester.getCenter(find.byKey(ValueKey(srv.id))));
        await settleFrames(tester, 8);
        expect(find.text(srvAddr), findsOneWidget);
        expect(
          tester.getSize(find.byKey(ValueKey(srv.id))).height,
          equals(restSize.height),
        );

        await mouse.moveTo(Offset.zero);
        await settleFrames(tester, 8);
        expect(find.text(srvAddr), findsNothing);
        expect(
          tester.getSize(find.byKey(ValueKey(srv.id))).height,
          equals(restSize.height),
        );

        // Open the server session: header and rail both hide the IP at rest.
        await tester.tap(find.byKey(ValueKey(srv.id)));
        await settleFrames(tester);
        expect(find.text(srvAddr), findsNothing);

        // Moving to the rail server row reveals only that row's address.
        await mouse.moveTo(
          tester.getCenter(find.byKey(ValueKey('srv-${srv.id}'))),
        );
        await settleFrames(tester, 8);
        expect(
          find.descendant(
            of: find.byKey(ValueKey('srv-${srv.id}')),
            matching: find.text(srvAddr),
          ),
          findsOneWidget,
        );

        await closeAll(tester);
      },
    );

    testWidgets(
      'unified AppBar renders customizable title, OSC 7501 line 2, progress hairline, and inline dismiss',
      (tester) async {
        String b64(String v) => base64.encode(utf8.encode(v));
        Stores.setting.sshTermHelpShown.put(true);
        final srv = seedSshServer(
          id: 'srv-osc',
          name: 'pve',
          host: '10.8.0.1',
          user: 'ops',
        );

        await pump(tester, size: const Size(400, 800), textScale: 1.6);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        container.read(terminalRequestsProvider.notifier).add(srv);
        await settleFrames(tester);

        final sshState = tester.state<SSHPageState>(find.byType(SSHPage));
        final session = sshState.session;

        // Before OSC signals, falls back to server name and hides Line 2.
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('pve'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('terminal-status-line')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('terminal-status-progress')),
          findsNothing,
        );

        // Emit OSC 7 cwd and OSC 2 title: default template `{dir} · {bin}`.
        session.terminal.write('\x1b]7;file://pve/home/ops/proj/sbm\x07');
        session.terminal.write('\x1b]2;cargo build --release\x07');
        await settleFrames(tester, 6);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('~/proj/sbm · cargo'),
          ),
          findsOneWidget,
        );

        // Emit complete OSC 7501 working sequence through the terminal parser:
        // Line 2 + 2px progress hairline appear without overflowing even at
        // 1.6x textScale on narrow width.
        session.terminal.write(
          '\x1b]7501;state=working:id=build:app=cargo:progress=78:'
          'title=${b64('Build release')}:msg=${b64('Compiling sbm')}\x07',
        );
        await settleFrames(tester, 6);
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const ValueKey('terminal-status-line')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('terminal-status-progress')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('terminal-status-dismiss')),
          findsNothing,
        );

        // Tapping Line 2 opens the terminal status sheet.
        await tester.tap(find.byKey(const ValueKey('terminal-status-line')));
        await settleFrames(tester, 8);
        expect(find.text('Build release'), findsOneWidget);
        Navigator.of(tester.element(find.byType(SSHTabPage))).pop();
        await settleFrames(tester, 8);

        // Switching to persistent `done` via OSC 7501 shows inline dismiss and
        // hides the progress bar.
        session.terminal.write(
          '\x1b]7501;state=done:id=build:app=cargo:title=${b64('Build release')}\x07',
        );
        await settleFrames(tester, 6);
        expect(
          find.byKey(const ValueKey('terminal-status-progress')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('terminal-status-dismiss')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('terminal-status-dismiss')));
        await settleFrames(tester, 6);
        expect(
          find.byKey(const ValueKey('terminal-status-line')),
          findsNothing,
        );

        // Updating format setting updates the header immediately.
        Stores.setting.termTitleFormat.put('{server} — {bin}');
        await settleFrames(tester, 6);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('pve — cargo'),
          ),
          findsOneWidget,
        );

        // Overflow menu stays lean (redundant actions removed; title format
        // lives in terminal settings).
        await tester.tap(find.byTooltip(libL10n.more));
        await settleFrames(tester, 8);
        expect(find.text(l10n.termTitleFormat), findsNothing);
        expect(find.text(l10n.termNewShellHere), findsNothing);
        expect(find.text(l10n.workspaceQuickOpen), findsNothing);
        expect(find.text(libL10n.select), findsNothing);
        await tester.tapAt(const Offset(10, 10));
        await settleFrames(tester, 6);

        // Title format customizer sheet still works directly from settings.
        final ctx = tester.element(find.byType(SSHTabPage));
        unawaited(showTerminalTitleFormatSheet(ctx, sampleServer: 'pve'));
        await settleFrames(tester, 8);
        expect(find.text(l10n.termTitleFormatPresets), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Switching to Template, typing a custom template, and previewing
        // Blocks without editing must preserve the custom template in storage.
        await tester.tap(find.text(l10n.termTitleModeTemplate));
        await settleFrames(tester, 6);
        await tester.enterText(find.byType(TextField), '[{server}] {dir}');
        await settleFrames(tester, 6);
        expect(Stores.setting.termTitleFormat.fetch(), '[{server}] {dir}');

        await tester.tap(find.text(l10n.termTitleModeBlocks));
        await settleFrames(tester, 6);
        expect(Stores.setting.termTitleFormat.fetch(), '[{server}] {dir}');

        // Selecting a preset updates the setting cleanly.
        final presetFinder = find.text('{bin} — {dir}');
        await tester.ensureVisible(presetFinder);
        await settleFrames(tester, 4);
        await tester.tap(presetFinder);
        await settleFrames(tester, 6);
        expect(Stores.setting.termTitleFormat.fetch(), '{bin} — {dir}');
        expect(tester.takeException(), isNull);

        await closeAll(tester);
      },
    );

    testWidgets(
      'closing a single tab disposes session safely and narrow title tap opens switcher',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final s1 = seedSshServer(
          id: 'srv-close-1',
          name: 'alpha',
          host: '10.6.0.1',
          user: 'ops',
        );
        final s2 = seedSshServer(
          id: 'srv-close-2',
          name: 'beta',
          host: '10.6.0.2',
          user: 'ops',
        );

        await pump(tester, size: const Size(400, 800));
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        container.read(terminalRequestsProvider.notifier).add(s1);
        await settleFrames(tester);
        container.read(terminalRequestsProvider.notifier).add(s2);
        await settleFrames(tester);

        // Tap narrow Line 1 title to open Live Session Deck and switch to alpha.
        await tester.tap(
          find.byKey(const ValueKey('terminal-header-title-tap')),
        );
        await settleFrames(tester, 8);
        final deck = find.byKey(const ValueKey('live-session-deck-sheet'));
        expect(deck, findsOneWidget);
        await tester.tap(
          find.descendant(of: deck, matching: find.text('alpha')),
        );
        await settleFrames(tester, 8);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('alpha'),
          ),
          findsOneWidget,
        );

        // Capture both sessions before closing alpha so we can assert disposal.
        final sshStates = tester
            .stateList<SSHPageState>(find.byType(SSHPage, skipOffstage: false))
            .toList();
        expect(sshStates, hasLength(2));
        final alphaSession = sshStates
            .firstWhere((s) => s.widget.args.spi?.id == s1.id)
            .session;
        final betaSession = sshStates
            .firstWhere((s) => s.widget.args.spi?.id == s2.id)
            .session;

        // Close alpha via overflow menu: must close alpha without throwing
        // use-after-dispose while keeping beta open and active.
        await tester.tap(find.byTooltip(libL10n.more));
        await settleFrames(tester, 8);
        await tester.tap(find.text(libL10n.close));
        await settleFrames(tester, 8);
        await tester.tap(find.text(libL10n.ok));
        await settleFrames(tester, 12);
        expect(tester.takeException(), isNull);
        expect(alphaSession.isClosed, isTrue);
        expect(betaSession.isClosed, isFalse);
        expect(find.byType(SSHPage), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('beta'),
          ),
          findsOneWidget,
        );

        await closeAll(tester);
      },
    );

    testWidgets(
      'standalone SSHPage renders unified header without overflow on narrow screens',
      (tester) async {
        String b64(String v) => base64.encode(utf8.encode(v));
        Stores.setting.sshTermHelpShown.put(true);
        final srv = seedSshServer(
          id: 'srv-standalone',
          name: 'standalone-node-01',
          host: '10.7.0.1',
          user: 'ops',
        );

        tester.view.physicalSize = const Size(360, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              localizationsDelegates: appLocalizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(1.4)),
                child: child!,
              ),
              home: SSHPage(
                args: SshPageArgs(
                  source: ServerSource(srv),
                  notFromTab: true,
                ),
              ),
            ),
          ),
        );
        await settleFrames(tester);

        final sshState = tester.state<SSHPageState>(find.byType(SSHPage));
        sshState.session.status.shell
          ..apply(
            ProgramStatusReport.parse([
              'state=done:id=a:app=cargo:title=${b64('Build release')}:msg=${b64('Finished in 42s')}',
            ])!,
          )
          ..apply(
            ProgramStatusReport.parse([
              'state=working:id=b:app=rustc:progress=55:title=${b64('Compile')}',
            ])!,
          );
        await settleFrames(tester, 6);

        expect(find.byType(TerminalHeaderTitle), findsOneWidget);
        expect(
          find.byKey(const ValueKey('terminal-status-line')),
          findsOneWidget,
        );
        // `done` outranks `working`, showing inline dismiss + `+1` without overflow.
        expect(
          find.byKey(const ValueKey('terminal-status-dismiss')),
          findsOneWidget,
        );
        expect(find.byType(ContextMenuButton), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Dismissing `done` reveals the `working` 55% progress hairline cleanly.
        await tester.tap(find.byKey(const ValueKey('terminal-status-dismiss')));
        await settleFrames(tester, 6);
        expect(
          find.byKey(const ValueKey('terminal-status-progress')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await closeAll(tester);
      },
    );

    testWidgets(
      'selection toolbar and AppBar Ask AI open agent sheet across server, local, rootfs, and console terminals',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        Llm.running.value = true;
        addTearDown(() {
          Llm.running.value = false;
          Composer.draft.value = null;
          Composer.draftScope = null;
          AgentChats.reset();
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.hasStrings') {
                return <String, bool>{'value': true};
              }
              return null;
            });

        final srv = seedSshServer(
          id: 'srv-ask-ai',
          name: 'monitor-node',
          host: '10.7.0.2',
          user: 'ops',
        );

        // Use 600px width (< 800px bottom-sheet breakpoint) so Ahem test glyphs
        // do not fold the 4th toolbar item ("Ask AI") into Material's overflow menu.
        tester.view.physicalSize = const Size(600, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        Future<void> pumpTerminal(TerminalSource source) async {
          final session = TerminalSession(source: source);
          addTearDown(session.close);
          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                localizationsDelegates: appLocalizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                builder: ResponsivePoints.builder,
                home: Builder(
                  builder: (context) {
                    l10n = AppLocalizations.of(context)!;
                    context.setLibL10n();
                    context.setLlmL10n();
                    return SSHPage(
                      args: SshPageArgs(
                        source: source,
                        session: session,
                        notFromTab: true,
                      ),
                    );
                  },
                ),
              ),
            ),
          );
          await settleFrames(tester);
          final sshState = tester.state<SSHPageState>(find.byType(SSHPage));
          sshState.terminal.write('alpha beta gamma');
          await settleFrames(tester, 4);
        }

        Future<void> selectWordAndShowToolbar() async {
          final termFinder = find.byType(TerminalView);
          final termState = tester.state<TerminalViewState>(termFinder);
          final render = termState.renderTerminal;
          final cell = render.cellSize;
          final topLeft = render.localToGlobal(Offset.zero);
          final wordCenter =
              topLeft + Offset(cell.width * 7.5, cell.height * 0.5);

          final gesture = await tester.startGesture(
            wordCenter,
            kind: PointerDeviceKind.touch,
          );
          await tester.pump(kLongPressTimeout + const Duration(milliseconds: 1));
          await gesture.up();
          await settleFrames(tester, 6);
          expect(termState.renderTerminal.selectedText?.trim(), 'beta');
          expect(find.byType(TextSelectionToolbar), findsOneWidget);
        }

        Future<void> closeAgentSheet() async {
          final fieldFinder = find.descendant(
            of: find.byType(Composer),
            matching: find.byType(TextField),
          );
          if (fieldFinder.evaluate().isNotEmpty) {
            // Clear draft so Composer.dispose() removes the static ComposerDraft entry.
            await tester.enterText(fieldFinder, '');
            await settleFrames(tester, 2);
          }
          final closeFinder = find.descendant(
            of: find.byType(ResizableSheet),
            matching: find.byIcon(Icons.close),
          );
          if (closeFinder.evaluate().isNotEmpty) {
            await tester.tap(closeFinder);
            await settleFrames(tester, 10);
          }
        }

        Future<void> verifyAgentSupported(TerminalSource source) async {
          await pumpTerminal(source);
          try {
            // AppBar Ask AI button opens the agent sheet.
            final appBarAskAi = find.byIcon(Icons.auto_awesome);
            expect(appBarAskAi, findsOneWidget);
            await tester.tap(appBarAskAi);
            await settleFrames(tester, 10);
            expect(find.byType(ResizableSheet), findsOneWidget);
            expect(find.byType(AgentConversationView), findsOneWidget);
            await closeAgentSheet();
            expect(find.byType(ResizableSheet), findsNothing);

            // Selection toolbar Ask AI opens the agent sheet with pre-filled text.
            await selectWordAndShowToolbar();
            expect(find.text(l10n.askAi), findsOneWidget);
            await tester.tap(find.text(l10n.askAi));
            await settleFrames(tester, 10);

            expect(find.byType(TextSelectionToolbar), findsNothing);
            expect(find.byType(ResizableSheet), findsOneWidget);
            expect(find.byType(AgentConversationView), findsOneWidget);
            expect(find.byType(Composer), findsOneWidget);
            final fieldFinder = find.descendant(
              of: find.byType(Composer),
              matching: find.byType(TextField),
            );
            final field = tester.widget<TextField>(fieldFinder);
            expect(field.controller?.text, '```\nbeta\n```\n\n');
            expect(tester.takeException(), isNull);
          } finally {
            await closeAgentSheet();
            await closeAll(tester);
          }
        }

        await verifyAgentSupported(ServerSource(srv));
        await verifyAgentSupported(const LocalSource(rootfs: true));
        await verifyAgentSupported(
          const LocalSource(rootfs: true, profileId: 'alpine'),
        );
        await verifyAgentSupported(const LocalSource());
        await verifyAgentSupported(
          ConsoleSource(
            id: '${ConsoleSource.idPrefix}srv:100',
            label: 'vm-100',
            connect: () => throw UnimplementedError(),
          ),
        );
      },
    );

    testWidgets(
      'narrow floating island fills full height in shell, shrinks below island on AltBuffer, and pulls top lines down',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final srv = seedSshServer(
          id: 'srv-alt-1',
          name: 'pve',
          host: '10.8.0.1',
          user: 'sbm',
        );
        final shell = FakeShellSession();
        final session = TerminalSession(source: ServerSource(srv))
          ..bindForeground(shell);

        await pump(tester, size: const Size(390, 800));
        // Simulate a phone status bar so we also cover transparent status-bar
        // bleed and full statusBar + island reveal/shrink distances.
        tester.view.padding = const FakeViewPadding(top: 44);
        addTearDown(tester.view.resetPadding);
        await settleFrames(tester, 4);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        container.read(terminalRequestsProvider.notifier).add(
              srv,
              session: session,
            );
        await settleFrames(tester);

        final term = session.terminal;

        double terminalTop() => tester.getTopLeft(find.byType(TerminalView)).dy;
        double terminalHeight() => tester.getSize(find.byType(TerminalView)).height;

        // Fill scrollback so the terminal releases initial short-shell reveal
        // and extends full-height behind both the transparent status bar and
        // the frosted floating islands.
        for (var i = 0; i < 60; i++) {
          term.write('line $i\r\n');
        }
        await settleFrames(tester, 12);
        final normalHeight = terminalHeight();
        expect(terminalTop(), lessThan(16));

        // Enter fullscreen TUI (`htop` / `vim` via CSI ? 1049 h): viewport
        // shrinks cleanly below the status bar + top floating island.
        term.write('\x1b[?1049h');
        await settleFrames(tester, 12);
        expect(term.isUsingAltBuffer, isTrue);
        final altTop = terminalTop();
        final altHeight = terminalHeight();
        expect(altTop, greaterThanOrEqualTo(44 + 46));
        expect(altHeight, lessThan(normalHeight - 80));

        // Exit fullscreen TUI (CSI ? 1049 l): terminal expands back behind glass.
        term.write('\x1b[?1049l');
        await settleFrames(tester, 12);
        expect(term.isUsingAltBuffer, isFalse);
        expect(terminalHeight(), closeTo(normalHeight, 2));

        // Scroll all the way to the top of scrollback, then pull down manually
        // to reveal line 1 cleanly below the status bar + floating island
        // without resizing the PTY.
        final center = tester.getCenter(find.byType(TerminalView));
        for (var i = 0; i < 6; i++) {
          await tester.dragFrom(center, const Offset(0, 260));
          await settleFrames(tester, 4);
        }
        expect(terminalTop(), greaterThanOrEqualTo(44 + 46));
        expect(terminalHeight(), closeTo(normalHeight, 2));

        // Pushing back up returns the terminal cleanly behind the glass island.
        await tester.dragFrom(center, const Offset(0, -160));
        await settleFrames(tester, 10);
        expect(terminalTop(), lessThan(16));

        await closeAll(tester);
      },
    );

    testWidgets(
      'virtual key metrics and terminal style track terminal font size updates',
      (tester) async {
        final small = VirtKeyMetrics.fromFontSize(10.0);
        final medium = VirtKeyMetrics.fromFontSize(13.0);
        final large = VirtKeyMetrics.fromFontSize(18.0);
        final tiny = VirtKeyMetrics.fromFontSize(6.0);
        final huge = VirtKeyMetrics.fromFontSize(64.0);

        expect(small.fontSize, closeTo(10.0, 0.01));
        expect(medium.fontSize, closeTo(13.0, 0.01));
        expect(large.fontSize, closeTo(18.0, 0.01));
        expect(tiny.fontSize, closeTo(8.5, 0.01));
        expect(huge.fontSize, closeTo(22.0, 0.01));

        expect(large.rowHeight, greaterThan(medium.rowHeight));
        expect(medium.rowHeight, greaterThan(small.rowHeight));
        expect(large.iconSize, greaterThan(small.iconSize));
        expect(
          large.outerPadding.vertical,
          greaterThan(small.outerPadding.vertical),
        );
        expect(
          large.outerPadding.horizontal,
          greaterThan(small.outerPadding.horizontal),
        );
        expect(
          large.totalHeight(visibleRows: 2, pageCount: 2),
          greaterThan(small.totalHeight(visibleRows: 2, pageCount: 2)),
        );

        Stores.setting.sshTermHelpShown.put(true);
        Stores.setting.termFontSize.put(10.0);
        addTearDown(() => Stores.setting.termFontSize.put(13.0));

        final srv = seedSshServer(
          id: 'srv-vkey-scale',
          name: 'pve',
          host: '10.9.0.1',
          user: 'sbm',
        );
        final shell = FakeShellSession();
        final session = TerminalSession(source: ServerSource(srv))
          ..bindForeground(shell);

        await pump(tester, size: const Size(390, 800));
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        container.read(terminalRequestsProvider.notifier).add(
              srv,
              session: session,
            );
        await settleFrames(tester);

        TerminalView termView() =>
            tester.widget<TerminalView>(find.byType(TerminalView));
        expect(termView().textStyle.fontSize, closeTo(10.0, 0.01));

        Stores.setting.termFontSize.put(18.0);
        await settleFrames(tester, 8);
        expect(termView().textStyle.fontSize, closeTo(18.0, 0.01));
        expect(tester.takeException(), isNull);

        await closeAll(tester);
      },
    );

    testWidgets(
      'narrow active-rich bar shows multiple sessions, +N overflow indicator with hidden alert dot, direct sibling switch, and OSC sub-pill',
      (tester) async {
        Stores.setting.sshTermHelpShown.put(true);
        final servers = [
          seedSshServer(id: 'ms-1', name: 'pve', host: '10.10.0.1', user: 'ops'),
          seedSshServer(id: 'ms-2', name: 'gpu01', host: '10.10.0.2', user: 'ops'),
          seedSshServer(id: 'ms-3', name: 'router', host: '10.10.0.3', user: 'ops'),
          seedSshServer(id: 'ms-4', name: 'lkd', host: '10.10.0.4', user: 'ops'),
        ];
        final sessions = [
          for (final s in servers)
            TerminalSession(source: ServerSource(s))
              ..bindForeground(FakeShellSession()),
        ];

        await pump(tester, size: const Size(390, 800));
        final container = ProviderScope.containerOf(
          tester.element(find.byType(SSHTabPage)),
        );
        for (var i = 0; i < servers.length; i++) {
          container.read(terminalRequestsProvider.notifier).add(
                servers[i],
                session: sessions[i],
              );
        }
        await settleFrames(tester);

        // At 390px with 4 sessions, active `lkd` + 1 sibling (`pve`) are shown
        // directly alongside the `+2` downward indicator.
        final indicator = find.byKey(const ValueKey('phone-sessions-indicator'));
        expect(indicator, findsOneWidget);
        expect(
          find.descendant(of: indicator, matching: find.text('+2')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('lkd'),
          ),
          findsOneWidget,
        );

        String b64(String v) => base64.encode(utf8.encode(v));

        // A hidden session (`router`) entering OSC 7501 blocked state surfaces
        // an alert dot on the `+2 ▾` overflow indicator.
        expect(
          find.byKey(const ValueKey('phone-hidden-alert-dot')),
          findsNothing,
        );
        sessions[2].status.shell.apply(
          ProgramStatusReport.parse([
            'state=blocked:id=sudo:app=sudo:msg=${b64('Waiting for password')}',
          ])!,
        );
        await settleFrames(tester, 6);
        expect(
          find.byKey(const ValueKey('phone-hidden-alert-dot')),
          findsOneWidget,
        );

        // Tapping the visible sibling chip (`pve`) switches straight to it.
        await tester.tap(find.text('pve').first);
        await settleFrames(tester, 8);
        expect(
          find.descendant(
            of: find.byType(TerminalHeaderTitle),
            matching: find.text('pve'),
          ),
          findsOneWidget,
        );

        // Active session emitting OSC 7501 working renders the frosted sub-pill
        // below the top bar with progress bar and opens status sheet on tap.
        expect(
          find.byKey(const ValueKey('terminal-status-sub-pill')),
          findsNothing,
        );
        sessions[0].status.shell.apply(
          ProgramStatusReport.parse([
            'state=working:id=build:app=cargo:progress=68:msg=${b64('Compiling sbm-core')}',
          ])!,
        );
        await settleFrames(tester, 8);
        expect(
          find.byKey(const ValueKey('terminal-status-sub-pill')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('terminal-status-progress')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await closeAll(tester);
      },
    );
  });
}
