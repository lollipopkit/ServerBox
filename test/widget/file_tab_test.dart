import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/server/server_picker_sort.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/file/file_browser.dart';
import 'package:server_box/view/page/file/file_workspace_scope.dart';
import 'package:server_box/view/page/file/local.dart';
import 'package:server_box/view/page/file/send_to.dart';
import 'package:server_box/view/page/file/tab.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

/// What the file tab opens with on a cold start, plus multi-pane workspace
/// splitting and cross-pane right-click / drag-and-drop operations.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('server-box-filetab-');
    Paths.file = tempDir.path;
  });

  tearDownAll(() async {
    await tempDir.delete(recursive: true);
  });

  setUp(() async {
    await openTestDb();
  });

  tearDown(() async {
    await closeTestDb();
  });

  Future<void> pump(
    WidgetTester tester, {
    Size size = const Size(1200, 900),
    ProviderContainer? container,
    double textScale = 1.0,
    TextDirection textDirection = TextDirection.ltr,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final app = MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => Directionality(
        textDirection: textDirection,
        child: MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        ),
      ),
      home: Builder(
        builder: (context) {
          l10n = AppLocalizations.of(context)!;
          context.setLibL10n();
          return const Scaffold(body: FileTabPage());
        },
      ),
    );
    await tester.pumpWidget(
      container == null
          ? ProviderScope(child: app)
          : UncontrolledProviderScope(container: container, child: app),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  void seedSortableServers({List<String>? tags}) {
    final z = seedSshServer(
      id: 'srv-z',
      name: 'Zulu',
      host: 'h1',
      user: 'u',
      tags: tags,
    );
    final m = seedSshServer(id: 'srv-m', name: 'Mike', host: 'h2', user: 'u');
    final a = seedSshServer(id: 'srv-a', name: 'Alpha', host: 'h3', user: 'u');
    Stores.server.put(z.copyWith(createdAt: 2000));
    Stores.server.put(m.copyWith(createdAt: 3000));
    Stores.server.put(a.copyWith(createdAt: 1000));
    Stores.setting.serverOrder.put(['srv-z', 'srv-m', 'srv-a']);
  }

  IconData sortButtonIcon(WidgetTester tester) {
    final icon = tester.widget<Icon>(
      find.descendant(
        of: find.byKey(const ValueKey('file-server-sort')),
        matching: find.byType(Icon),
      ),
    );
    return icon.icon!;
  }

  Future<void> openNarrowPicker(WidgetTester tester) async {
    await tester.tap(
      find.descendant(
        of: find.byType(SessionSwitcherLabel),
        matching: find.text(libL10n.device),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.tap(find.text(libL10n.select));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  testWidgets('a cold start opens on this device', (tester) async {
    await pump(tester);

    expect(find.byType(LocalFilePage), findsOneWidget);
  });

  testWidgets(
    'narrow file picker sort defaults to sequence, persists, and reacts to store updates',
    (tester) async {
      seedSortableServers();

      await pump(tester, size: const Size(400, 800));
      await openNarrowPicker(tester);

      double yOf(String name) => tester.getTopLeft(find.text(name).first).dy;

      // Default order follows `serverOrder` (Sequence): Device -> Zulu -> Mike -> Alpha.
      expect(
        Stores.setting.filePageSortBy.fetch(),
        ServerPickerSortField.manual,
      );
      expect(sortButtonIcon(tester), Icons.format_list_numbered);
      expect(yOf(libL10n.device), lessThan(yOf('Zulu')));
      expect(yOf('Zulu'), lessThan(yOf('Mike')));
      expect(yOf('Mike'), lessThan(yOf('Alpha')));

      // Open sort sheet and verify all 5 shared options.
      await tester.tap(
        find.byKey(const ValueKey('file-server-sort')).hitTestable().first,
      );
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

      // Select By name (A-Z); file tab setting updates independently of SSH tab.
      await tester.tap(find.text('${libL10n.sortByName} (A-Z)'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(Stores.setting.filePageSortBy.fetch(), ServerPickerSortField.name);
      expect(Stores.setting.filePageSortAsc.fetch(), isTrue);
      expect(Stores.setting.sshPageSortBy.fetch(), ServerPickerSortField.manual);
      expect(sortButtonIcon(tester), Icons.sort_by_alpha);
      expect(yOf(libL10n.device), lessThan(yOf('Alpha')));
      expect(yOf('Alpha'), lessThan(yOf('Mike')));
      expect(yOf('Mike'), lessThan(yOf('Zulu')));

      // Re-mounting the tab remembers the chosen sort order.
      await tester.pumpWidget(const SizedBox.shrink());
      await pump(tester, size: const Size(400, 800));
      await openNarrowPicker(tester);
      expect(sortButtonIcon(tester), Icons.sort_by_alpha);
      expect(yOf('Alpha'), lessThan(yOf('Mike')));
      expect(yOf('Mike'), lessThan(yOf('Zulu')));

      // External store update (e.g. sync restore / MCP) updates the list and icon live.
      // Join times: Alpha(1000) < Zulu(2000) < Mike(3000) -> desc: Mike, Zulu, Alpha.
      Stores.setting.filePageSortBy.put(ServerPickerSortField.added);
      Stores.setting.filePageSortAsc.put(false);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(sortButtonIcon(tester), Icons.arrow_downward);
      expect(yOf('Mike'), lessThan(yOf('Zulu')));
      expect(yOf('Zulu'), lessThan(yOf('Alpha')));

      // Switching back to manual restores `serverOrder` and icon.
      Stores.setting.filePageSortBy.put(ServerPickerSortField.manual);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(sortButtonIcon(tester), Icons.format_list_numbered);
      expect(yOf('Zulu'), lessThan(yOf('Mike')));
      expect(yOf('Mike'), lessThan(yOf('Alpha')));
    },
  );

  testWidgets(
    'wide file rail and split menu follow file sort order without overflowing at min rail width',
    (tester) async {
      seedSortableServers();

      final container = ProviderContainer();
      final gate = Completer<FileEntry?>();
      final queue = container.read(fileTransferProvider.notifier);
      addTearDown(() {
        queue.dispose();
        if (!gate.isCompleted) gate.complete(null);
        container.dispose();
      });

      // Use an in-memory pending backend so all 12 transfers stay genuinely
      // active without touching the host filesystem.
      final pendingBackend = _PendingTransferBackend(gate.future);
      Stores.setting.paneListWidth.put(220.0);
      for (var i = 0; i < 12; i++) {
        queue.add(
          FileTransfer(
            from: LocalFileRef('/mem/src-$i.txt'),
            to: LocalFileRef('/mem/dst-$i.txt'),
            isDir: false,
          ),
          backendFactory: (_) => pendingBackend,
        );
      }

      await pump(
        tester,
        size: const Size(1200, 900),
        container: container,
        textScale: 2.0,
      );
      expect(tester.takeException(), isNull);
      // Sort button sits in the rail's top AppBar, matching the SSH tab.
      expect(
        find.descendant(
          of: find.byType(AppBar).first,
          matching: find.byKey(const ValueKey('file-server-sort')),
        ),
        findsOneWidget,
      );
      expect(find.text('12'), findsOneWidget);
      // Verify the active transfer count sits completely inside the 220px rail
      // without clipping against the right rail edge.
      final countRect = tester.getRect(find.text('12'));
      expect(countRect.right, lessThanOrEqualTo(220.0));

      // Typing into the rail SearchPill reveals its clear button; verify zero
      // overflow at 220px rail width and 2.0x textScale.
      await tester.enterText(find.byType(TextField).first, 'a');
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('srv-srv-a')), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, '');
      await tester.pump();
      expect(tester.takeException(), isNull);

      // Without tags, `tagManage` sits once beside the Servers header.
      expect(find.byTooltip(l10n.tagManage), findsOneWidget);

      double railYOf(String id) =>
          tester.getTopLeft(find.byKey(ValueKey('srv-$id'))).dy;

      // Default manual order: Zulu -> Mike -> Alpha.
      expect(sortButtonIcon(tester), Icons.format_list_numbered);
      expect(railYOf('srv-z'), lessThan(railYOf('srv-m')));
      expect(railYOf('srv-m'), lessThan(railYOf('srv-a')));

      // Switch to By name (A-Z) via the top rail sort button.
      await tester.tap(
        find.byKey(const ValueKey('file-server-sort')).hitTestable().first,
      );
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      await tester.tap(find.text('${libL10n.sortByName} (A-Z)'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }

      expect(sortButtonIcon(tester), Icons.sort_by_alpha);
      expect(railYOf('srv-a'), lessThan(railYOf('srv-m')));
      expect(railYOf('srv-m'), lessThan(railYOf('srv-z')));

      // Pane header split menu lists servers in the same sorted order.
      await tester.tap(find.byIcon(Icons.vertical_split_outlined).last);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      double menuYOf(String name) => tester.getTopLeft(find.text(name).last).dy;
      expect(menuYOf('Alpha'), lessThan(menuYOf('Mike')));
      expect(menuYOf('Mike'), lessThan(menuYOf('Zulu')));

      // Dismiss split menu, then verify external store update (sync/MCP)
      // updates rail list, sort icon, and split menu live.
      await tester.tapAt(const Offset(10, 10));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      Stores.setting.filePageSortBy.put(ServerPickerSortField.added);
      Stores.setting.filePageSortAsc.put(false);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(sortButtonIcon(tester), Icons.arrow_downward);
      expect(railYOf('srv-m'), lessThan(railYOf('srv-z')));
      expect(railYOf('srv-z'), lessThan(railYOf('srv-a')));

      await tester.tap(find.byIcon(Icons.vertical_split_outlined).last);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(menuYOf('Mike'), lessThan(menuYOf('Zulu')));
      expect(menuYOf('Zulu'), lessThan(menuYOf('Alpha')));
      await tester.tapAt(const Offset(10, 10));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }

      // RTL layout + tagged servers (showTagStrip == true): tagManage appears
      // once (in the tag strip), '99+' stays unclipped at 196px threshold @ 2.0x
      // with non-empty search text, and tapping tagManage opens the sheet.
      for (var i = 12; i < 105; i++) {
        queue.add(
          FileTransfer(
            from: LocalFileRef('/mem/src-$i.txt'),
            to: LocalFileRef('/mem/dst-$i.txt'),
            isDir: false,
          ),
          backendFactory: (_) => pendingBackend,
        );
      }
      Stores.setting.paneListWidth.put(196.0);
      await tester.pumpWidget(const SizedBox.shrink());
      seedSortableServers(tags: const ['prod']);
      Stores.setting.ensureServerTagsRegistered(const ['prod']);
      await container
          .read(serversProvider.notifier)
          .reload(refreshConnections: false);
      await pump(
        tester,
        size: const Size(1200, 900),
        container: container,
        textScale: 2.0,
        textDirection: TextDirection.rtl,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('prod'), findsOneWidget);
      expect(find.text('99+'), findsOneWidget);
      // In RTL the rail is on the right edge ([1004, 1200]); verify '99+' stays
      // completely inside the rail bounds.
      final badge99Rect = tester.getRect(find.text('99+'));
      expect(badge99Rect.left, greaterThanOrEqualTo(1004.0));
      expect(badge99Rect.right, lessThanOrEqualTo(1200.0));

      await tester.enterText(find.byType(TextField).first, 'a');
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.enterText(find.byType(TextField).first, '');
      await tester.pump();
      expect(tester.takeException(), isNull);

      // Dragged down to 160px min rail width: transfers button collapses its
      // inline count to a compact indicator + count tooltip while keeping both
      // sort and search pill in the top AppBar with zero overflow at 2.0x.
      Stores.setting.paneListWidth.put(160.0);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('99+'), findsNothing);
      expect(find.byTooltip('${libL10n.mission} (99+)'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AppBar).first,
          matching: find.byKey(const ValueKey('file-server-sort')),
        ),
        findsOneWidget,
      );
      await tester.enterText(find.byType(TextField).first, 'a');
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.enterText(find.byType(TextField).first, '');
      await tester.pump();
      expect(tester.takeException(), isNull);

      expect(find.byTooltip(l10n.tagManage), findsOneWidget);
      await tester.ensureVisible(find.byTooltip(l10n.tagManage));
      await tester.pump();
      await tester.tap(find.byTooltip(l10n.tagManage).hitTestable().first);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('splitting opens a second pane side-by-side and closing restores', (
    tester,
  ) async {
    await pump(tester);
    expect(find.byType(LocalFilePage), findsOneWidget);

    // Open split menu in the pane header and pick This Device.
    await tester.tap(find.byIcon(Icons.vertical_split_outlined).last);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.tap(find.text(libL10n.device).last);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.byType(LocalFilePage), findsNWidgets(2));
    // Shown in both the left rail `Browsing` row and the pane header.
    expect(find.text('#1'), findsNWidgets(2));
    expect(find.text('#2'), findsNWidgets(2));
    // Global Transfers button appears once (left rail), not repeated per pane.
    expect(find.byIcon(Icons.downloading), findsOneWidget);
    // Split button appears once on the rightmost pane header (not duplicated on
    // the left rail bar or left pane).
    expect(find.byIcon(Icons.vertical_split_outlined), findsOneWidget);

    // Dragging the split seam resizes the two adjacent panes.
    final beforeLeft = tester.getSize(find.byType(LocalFilePage).first).width;
    final beforeRight = tester.getSize(find.byType(LocalFilePage).last).width;
    final divider = find.byKey(const ValueKey('file-pane-divider-0'));
    expect(divider, findsOneWidget);
    await tester.drag(divider, const Offset(120, 0));
    await tester.pump();
    final afterLeft = tester.getSize(find.byType(LocalFilePage).first).width;
    final afterRight = tester.getSize(find.byType(LocalFilePage).last).width;
    expect(afterLeft, greaterThan(beforeLeft + 60));
    expect(afterRight, lessThan(beforeRight - 60));

    // Close the second pane from its header button: removes it from both the
    // workspace and the left rail `Browsing` list.
    await tester.tap(find.byTooltip(l10n.workspaceClosePane).last);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(LocalFilePage), findsOneWidget);
    expect(find.text('#1'), findsNothing);
    expect(find.text('#2'), findsNothing);
    // Only 1 open session remains in the rail (plus 1 in the Device section).
    expect(find.byTooltip(libL10n.close), findsOneWidget);
  });

  testWidgets('empty directory displays quick create actions', (tester) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _InMemoryBackend({'/empty': const []});

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return Scaffold(
                body: FileBrowserPage(
                  args: FileBrowserArgs(
                    backend: backend,
                    root: '/empty',
                    refOf: LocalFileRef.new,
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.text(libL10n.folder), findsOneWidget);
    expect(find.text(libL10n.file), findsOneWidget);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  });

  testWidgets('cross-pane right-click menu copies/moves and opens folder in new pane', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _InMemoryBackend({
      '/a': [
        const FileEntry(name: 'notes.txt', kind: FileKind.file, size: 12),
        const FileEntry(name: 'sub', kind: FileKind.dir),
      ],
      '/b': [],
    });

    String? openedFolder;
    var targetRefreshed = false;

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return Scaffold(
                body: Row(
                  children: [
                    Expanded(
                      child: FileWorkspaceScope(
                        paneId: 'pane-1',
                        paneLabel: 'Left',
                        isActive: true,
                        peers: [
                          FileWorkspacePeer(
                            paneId: 'pane-2',
                            slot: 2,
                            label: 'Right',
                            currentPath: '/b',
                            backend: backend,
                            refOf: LocalFileRef.new,
                            refresh: () => targetRefreshed = true,
                          ),
                        ],
                        onActivate: () {},
                        onRegister: (_) {},
                        onOpenFolderInNewPane: (dir) => openedFolder = dir,
                        child: FileBrowserPage(
                          args: FileBrowserArgs(
                            backend: backend,
                            root: '/',
                            initialPath: '/a',
                            refOf: LocalFileRef.new,
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: FileWorkspaceScope(
                        paneId: 'pane-2',
                        paneLabel: 'Right',
                        isActive: false,
                        peers: const [],
                        onActivate: () {},
                        onRegister: (_) {},
                        child: FileBrowserPage(
                          args: FileBrowserArgs(
                            backend: backend,
                            root: '/',
                            initialPath: '/b',
                            refOf: LocalFileRef.new,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // Right-click folder -> Open in new pane.
    final subCenter = tester.getCenter(find.text('sub'));
    await tester.tapAt(subCenter, buttons: kSecondaryMouseButton);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text(l10n.workspaceNewPane), findsOneWidget);
    await tester.tap(find.text(l10n.workspaceNewPane));
    await tester.pump();
    expect(openedFolder, '/a/sub');

    // Right-click file -> Move -> #2 Right (same filesystem atomic rename).
    final fileCenter = tester.getCenter(find.text('notes.txt'));
    await tester.tapAt(fileCenter, buttons: kSecondaryMouseButton);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('${libL10n.copy} → #2 Right'), findsOneWidget);
    expect(find.text('${l10n.move} → #2 Right'), findsOneWidget);
    await tester.tap(find.text('${l10n.move} → #2 Right'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(backend.renamed, [('/a/notes.txt', '/b/notes.txt')]);
    expect(targetRefreshed, isTrue);

    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  });

  testWidgets('dragging a file drops onto a subfolder and across panes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final backend = _InMemoryBackend({
      '/a': [
        const FileEntry(name: 'notes.txt', kind: FileKind.file, size: 12),
        const FileEntry(name: 'sub', kind: FileKind.dir),
      ],
      '/b': [
        const FileEntry(name: 'dest', kind: FileKind.dir),
      ],
      '/b/dest': [
        const FileEntry(name: 'notes.txt', kind: FileKind.file, size: 3),
        const FileEntry(name: 'sub', kind: FileKind.dir),
      ],
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return Scaffold(
                body: Row(
                  children: [
                    Expanded(
                      child: FileWorkspaceScope(
                        paneId: 'pane-1',
                        paneLabel: 'Left',
                        isActive: true,
                        peers: const [],
                        onActivate: () {},
                        onRegister: (_) {},
                        child: FileBrowserPage(
                          args: FileBrowserArgs(
                            backend: backend,
                            root: '/',
                            initialPath: '/a',
                            refOf: LocalFileRef.new,
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: FileWorkspaceScope(
                        paneId: 'pane-2',
                        paneLabel: 'Right',
                        isActive: false,
                        peers: const [],
                        onActivate: () {},
                        onRegister: (_) {},
                        child: FileBrowserPage(
                          args: FileBrowserArgs(
                            backend: backend,
                            root: '/',
                            initialPath: '/b',
                            refOf: LocalFileRef.new,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // Drag `notes.txt` onto `sub` in the same pane (defaults to Move).
    final from = tester.getCenter(find.text('notes.txt'));
    final intoSub = tester.getCenter(find.text('sub'));
    final g1 = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
    await g1.moveTo(intoSub);
    await tester.pump(const Duration(milliseconds: 50));
    await g1.up();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(backend.renamed, [('/a/notes.txt', '/a/sub/notes.txt')]);

    // Drag `notes.txt` across panes onto `dest` in pane-2 (defaults to Copy -> queues FileTransfer).
    // `dest` already holds a `notes.txt`: nothing is queued until replacing
    // it is confirmed.
    final intoRight = tester.getCenter(find.text('dest'));
    Future<void> dragAcross() async {
      final g = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
      await g.moveTo(intoRight);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('notes.txt'), findsNWidgets(2));
      await g.up();
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text(l10n.nameAlreadyExistsFmt('notes.txt')), findsOneWidget);
    }

    await dragAcross();
    await tester.tap(find.text(libL10n.cancel));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(container.read(fileTransferProvider).transfers, isEmpty);

    await dragAcross();
    await tester.tap(find.text(libL10n.ok));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final transfers = container.read(fileTransferProvider).transfers;
    expect(transfers, hasLength(1));
    expect(transfers.first.job.from.path, '/a/notes.txt');
    expect(transfers.first.job.to.path, '/b/dest/notes.txt');

    // A click that jitters a few pixels starts no drag.
    final click = await tester.startGesture(
      tester.getCenter(find.text('dest')),
      kind: PointerDeviceKind.mouse,
    );
    await click.moveBy(const Offset(3, 2));
    await tester.pump();
    // The drag feedback repeats the name; a click leaves it single.
    expect(find.text('dest'), findsOneWidget);
    await click.up();
    await tester.pump(const Duration(milliseconds: 50));
    expect(backend.renamed, hasLength(1));
    expect(container.read(fileTransferProvider).transfers, hasLength(1));

    // Replacing a directory removes nothing up front: the transfer stages its
    // copy and swaps it in, keeping the old tree until then.
    // The click above opened `dest` in pane-2, which now lists its own `sub`.
    final dirDrag = await tester.startGesture(
      tester.getCenter(find.text('sub').first),
      kind: PointerDeviceKind.mouse,
    );
    // Below its rows, so the drop lands in `/b/dest` itself.
    await dirDrag.moveTo(
      tester.getCenter(find.text('sub').last) + const Offset(0, 300),
    );
    await tester.pump(const Duration(milliseconds: 50));
    await dirDrag.up();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.tap(find.text(libL10n.ok));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(backend.removed, isEmpty);
    final queued = container.read(fileTransferProvider).transfers;
    expect(queued, hasLength(2));
    expect(queued.last.job.to.path, '/b/dest/sub');
    expect(queued.last.job.replace, isTrue);
    expect(transfers.first.job.replace, isTrue);

    // Drain `announceQueued`'s 500ms timer before teardown.
    await tester.pump(const Duration(seconds: 1));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  });

  test('canTransferEntry allows cross-host identical paths and blocks self/descendant', () {
    expect(
      canTransferEntry(
        const LocalFileRef('/a/sub'),
        const LocalFileRef('/a/sub'),
        isDir: true,
      ),
      isFalse,
    );
    expect(
      canTransferEntry(
        const LocalFileRef('/a/sub'),
        const LocalFileRef('/a/sub/nested/sub'),
        isDir: true,
      ),
      isFalse,
    );
    expect(
      canTransferEntry(
        const LocalFileRef('/a/notes.txt'),
        const LocalFileRef('/b/notes.txt'),
        isDir: false,
      ),
      isTrue,
    );
  });
}

final class _InMemoryBackend extends FileBackend {
  _InMemoryBackend(this.tree);

  final Map<String, List<FileEntry>> tree;
  final renamed = <(String, String)>[];
  final removed = <String>[];

  @override
  FileBackendTraits get traits => const FileBackendTraits();

  @override
  Future<List<FileEntry>> list(String path) async => tree[path] ?? const [];

  @override
  Future<void> rename(String from, String to, {bool replace = true}) async => renamed.add((from, to));

  @override
  Future<void> chmod(String path, int mode) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> mkdir(String path) async {}

  @override
  Future<List<String>> reachableRoots() async => const [];

  @override
  Stream<List<int>> read(String path, {int offset = 0}) => const Stream.empty();

  @override
  Future<void> remove(String path, {bool recursive = false}) async =>
      removed.add(path);

  @override
  Future<String> resolvePath(String path) async => path;

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async {
    final slash = path.lastIndexOf('/');
    final parent = slash <= 0 ? '/' : path.substring(0, slash);
    final name = path.substring(slash + 1);
    return tree[parent]?.where((e) => e.name == name).firstOrNull;
  }

  @override
  FileBackend withoutEscalation() => this;

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) async {}
}

final class _PendingTransferBackend extends _InMemoryBackend {
  _PendingTransferBackend(this._gate) : super(const {});

  final Future<FileEntry?> _gate;

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) => _gate;
}
