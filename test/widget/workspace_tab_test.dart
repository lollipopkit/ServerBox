import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/workspace/tree.dart';
import 'package:server_box/data/model/workspace/workspace.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/workspace/tab.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

/// p1 | (p2 / p3), every tab a terminal on `srv-1`.
Workspace _three() => Workspace(
  id: 'w1',
  name: 'Release',
  root: const WsSplit(
    WsAxis.row,
    0.5,
    WsLeaf('p1'),
    WsSplit(WsAxis.col, 0.5, WsLeaf('p2'), WsLeaf('p3')),
  ),
  panes: {
    for (final id in ['p1', 'p2', 'p3'])
      id: WsPane(
        id: id,
        tabs: [
          WsTab(id: 't$id', view: WorkspaceView.term, serverId: 'srv-1'),
        ],
        activeId: 't$id',
      ),
  },
  focusId: 'p1',
  prevId: 'p2',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await openTestDb();
    // Not connected at launch: its tabs come back asleep, which is what these
    // tests look at, and nothing here opens a real connection.
    seedSshServer(
      id: 'srv-1',
      name: 'web',
      host: 'h',
      user: 'u',
      autoConnect: false,
    );
  });

  tearDown(() async {
    await getIt.reset();
    await closeTestDb();
  });

  void save(List<Workspace> all) {
    Stores.history.workspaces.put(
      jsonEncode([for (final ws in all) ws.toJson()]),
    );
  }

  List<Workspace> saved() => [
    for (final e in jsonDecode(Stores.history.workspaces.fetch()) as List)
      Workspace.fromJson(e, keep: (_) => true)!,
  ];

  Future<void> pump(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return const Scaffold(body: WorkspaceTabPage());
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  // The home's tabs are a `PageView`; a workspace first built while it slides
  // past to another tab used to scroll it back to the workspace, through the
  // strip revealing its selected tab with `Scrollable.ensureVisible`.
  testWidgets('a workspace built in passing leaves the home pages alone', (
    tester,
  ) async {
    save([_three()]);
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final pages = PageController();
    addTearDown(pages.dispose);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: PageView(
            controller: pages,
            physics: const NeverScrollableScrollPhysics(),
            children: const [
              Text('before'),
              Scaffold(body: WorkspaceTabPage()),
              Text('after'),
            ],
          ),
        ),
      ),
    );
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    unawaited(
      pages.animateToPage(2, duration: const Duration(milliseconds: 677), curve: Curves.fastLinearToSlowEaseIn),
    );
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 500));
    expect(pages.page, 2);
    expect(find.text('after'), findsOneWidget);
  });

  testWidgets('a fresh start is one empty workspace', (tester) async {
    await pump(tester, const Size(1200, 800));
    expect(find.text(l10n.workspaceEmpty), findsOneWidget);
    expect(find.text(l10n.workspaceNewTab), findsOneWidget);
  });

  testWidgets('restored tabs wait to be asked to connect', (tester) async {
    save([_three()]);
    await pump(tester, const Size(1200, 800));
    // One per pane, every one asleep.
    expect(find.text(l10n.connect), findsNWidgets(3));
    expect(find.text('Release'), findsOneWidget);
  });

  testWidgets('a tab is selected on the tap, not a double-tap later', (
    tester,
  ) async {
    final ws = _three().addTab(
      'p1',
      const WsTab(id: 'x', view: WorkspaceView.status, serverId: 'srv-1'),
      newPaneId: 'n',
    );
    save([ws.selectTab('p1', 'tp1')]);
    await pump(tester, const Size(1200, 800));

    await tester.tap(find.text(l10n.status));
    // One frame, well inside the double-tap timeout: the strip waited that
    // out before letting a tab's own tap through.
    await tester.pump();
    expect(saved().single.panes['p1']!.activeId, 'x');
  });

  testWidgets('a phone shows the focused pane and the one before it', (
    tester,
  ) async {
    save([_three().focus('p3')]);
    await pump(tester, const Size(390, 800));
    expect(find.text(l10n.connect), findsNWidgets(2));
    expect(find.byTooltip(l10n.workspacePanes), findsOneWidget);
  });

  testWidgets('the keyboard maximizes, and closes with undo', (tester) async {
    save([_three()]);
    await pump(tester, const Size(1200, 800));

    Future<void> chord(LogicalKeyboardKey key, {bool shift = false}) async {
      // The host's keyboard, which is what the app asks — see
      // `KbPlatform.current`.
      final apple = Platform.isMacOS;
      final mods = [
        LogicalKeyboardKey.controlLeft,
        apple ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.altLeft,
        if (shift) LogicalKeyboardKey.shiftLeft,
      ];
      for (final m in mods) {
        await tester.sendKeyDownEvent(m);
      }
      await tester.sendKeyEvent(key);
      for (final m in mods.reversed) {
        await tester.sendKeyUpEvent(m);
      }
      await tester.pump(const Duration(milliseconds: 600));
    }

    await chord(LogicalKeyboardKey.keyM);
    expect(saved().single.maxId, 'p1');
    expect(find.text(l10n.connect), findsOneWidget);
    await chord(LogicalKeyboardKey.keyM);
    expect(saved().single.maxId, isNull);

    await chord(LogicalKeyboardKey.keyW);
    expect(saved().single.order, ['p2', 'p3']);
    await chord(LogicalKeyboardKey.keyT, shift: true);
    expect(saved().single.order, ['p1', 'p2', 'p3']);
    // The toast's timer.
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('enabling sync with asleep terminals asks before waking them', (
    tester,
  ) async {
    save([_three()]);
    await pump(tester, const Size(1200, 800));

    // All three restored terminals are asleep.
    expect(find.text(l10n.connect), findsNWidgets(3));

    await tester.tap(find.byIcon(Icons.sync).first);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.text(l10n.workspaceSyncWakeTitle), findsOneWidget);
    expect(find.text(l10n.workspaceSyncWakeSummary(0, 3, 3)), findsOneWidget);
    expect(find.text(l10n.workspaceSyncWakeAll(3)), findsOneWidget);
    // No connected terminals yet, so "sync connected only" is omitted.
    expect(find.text(l10n.workspaceSyncReadyOnly(0)), findsNothing);

    // Dismissing keeps sync off and terminals asleep.
    await tester.tap(find.text(libL10n.cancel));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(saved().single.sync, isFalse);
    expect(find.text(l10n.connect), findsNWidgets(3));
  });

  test('WsSyncScope preserves per-workspace selections across switches', () {
    final wsA = _three().copyWith(sync: true);
    final wsB = Workspace(
      id: 'ws-b',
      name: 'Other',
      root: const WsLeaf('pb1'),
      panes: const {
        'pb1': WsPane(
          id: 'pb1',
          tabs: [WsTab(id: 'tb1', view: WorkspaceView.term, serverId: 'srv-1')],
          activeId: 'tb1',
        ),
      },
      focusId: 'pb1',
      sync: true,
    );
    final scope = WsSyncScope();

    // Workspace A pins only tp1 ("Sync connected only").
    scope.pin(wsA.id, const ['tp1']);
    expect(scope.isSynced(wsA, 'tp1'), isTrue);
    expect(scope.isSynced(wsA, 'tp2'), isFalse);

    // Workspace B is unaffected by A's pin.
    expect(scope.isSynced(wsB, 'tb1'), isTrue);

    // Pruning while both workspaces exist and stay synced preserves A's pin.
    scope.prune([wsA, wsB]);
    expect(scope.isSynced(wsA, 'tp1'), isTrue);
    expect(scope.isSynced(wsA, 'tp2'), isFalse);

    // Explicitly including tp2 admits it into A without unpinning tp3.
    expect(scope.include(wsA.id, 'tp2'), isTrue);
    expect(scope.isSynced(wsA, 'tp2'), isTrue);
    expect(scope.isSynced(wsA, 'tp3'), isFalse);

    // Disabling sync on A clears A's stored pin.
    final wsAOff = wsA.copyWith(sync: false);
    scope.prune([wsAOff, wsB]);
    expect(scope.pinnedFor(wsAOff), isNull);
    expect(scope.isSynced(wsA, 'tp3'), isTrue);
  });
}
