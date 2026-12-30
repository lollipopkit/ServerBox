import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/workspace/tree.dart';
import 'package:server_box/data/model/workspace/workspace.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/workspace.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

void main() {
  late ProviderContainer container;

  setUp(() async {
    await openTestDb();
    seedSshServer(id: 's1', name: 'web', host: 'h', user: 'u');
    container = ProviderContainer();
  });

  tearDown(() async {
    container.dispose();
    await getIt.reset();
    await closeTestDb();
  });

  Workspaces ops() => container.read(workspacesProvider.notifier);
  WorkspacesState state() => container.read(workspacesProvider);

  group('a shell handed over', () {
    TerminalSession shell() =>
        TerminalSession(source: ServerSource(Stores.server.fetch().single));

    test('is kept for its tab until the tab takes it', () {
      final s = shell();
      ops().adoptSession(null, 's1', s);
      final tab = state().current.tabs.single;
      expect(ops().takeSession(tab.id), same(s));
      expect(ops().takeSession(tab.id), isNull);
    });

    test('is let go of when its tab goes before it was shown', () {
      ops().adoptSession(null, 's1', shell());
      final ws = state().current;
      final tab = ws.tabs.single;
      ops().closeTab(ws.focusId!, tab.id);
      expect(ops().takeSession(tab.id), isNull);
    });

    test('is let go of when its workspace or server goes', () {
      ops().adoptSession(null, 's1', shell());
      final viaWorkspace = state().current.tabs.single.id;
      ops().close(state().index);
      expect(ops().takeSession(viaWorkspace), isNull);

      ops().adoptSession(null, 's1', shell());
      final viaServer = state().current.tabs.single.id;
      ops().removeServer('s1');
      expect(ops().takeSession(viaServer), isNull);
    });
  });

  test('a restore wakes the tabs of servers that connect at launch', () {
    seedSshServer(id: 's2', name: 'db', host: 'h2', user: 'u', autoConnect: false);
    Stores.history.workspaces.put(
      jsonEncode([
        {
          'id': 'w1',
          'name': 'w',
          'root': const WsSplit<String>(
            WsAxis.row,
            0.5,
            WsLeaf('p1'),
            WsLeaf('p2'),
          ).toJson((l) => l),
          'panes': [
            for (final (p, s) in [('p1', 's1'), ('p2', 's2')])
              {
                'id': p,
                'tabs': [
                  {'id': 't$p', 'view': 'term', 'server': s},
                ],
                'active': 't$p',
              },
          ],
        },
      ]),
    );
    final again = ProviderContainer();
    addTearDown(again.dispose);
    final tabs = {
      for (final t in again.read(workspacesProvider).current.tabs)
        t.serverId: t.live,
    };
    expect(tabs, {'s1': true, 's2': false});

    // Woken everywhere once asked, not only in the workspace on screen.
    again.read(workspacesProvider.notifier).create();
    again.read(workspacesProvider.notifier).wake('s2');
    expect(
      again.read(workspacesProvider).all.first.tabs.every((t) => t.live),
      isTrue,
    );
  });

  test('a shell that ends in a workspace off screen closes its tab there', () {
    final tab = ops().addTab(null, WorkspaceView.term, 's1');
    final other = ops().addTab(null, WorkspaceView.status, 's1');
    final away = state().current;
    ops().create();
    ops().addTab(null, WorkspaceView.term, 's1');
    final gone = ops().addTab(null, WorkspaceView.status, 's1');
    ops().closeTab(state().current.focusId!, gone.id);

    ops().closeTab(away.focusId!, tab.id);
    expect(state().all.first.tabs.map((t) => t.id), [other.id]);
    // What the user closed is still what undo brings back.
    expect(ops().reopen(), isTrue);
    expect(state().index, 1);
    expect(state().current.tabs.map((t) => t.id), contains(gone.id));
  });

  test('one that ended out of sight stays gone, wherever its tab was moved', () {
    ops().addTab(null, WorkspaceView.term, 's1');
    final ended = ops().addTab(null, WorkspaceView.term, 's1');
    final left = state().current.focusId!;
    ops().split(left, WsAxis.row);
    final right = state().current.focusId!;
    final closed = state().current.panes[right]!.active;
    ops().closePane(right);
    // Into a pane of its own, which the layout before the close has not.
    ops().dropTab(left, ended.id, left, WsDropZone.bottom);
    final own = state().current.order.firstWhere(
      (id) => state().current.panes[id]!.tabs.any((t) => t.id == ended.id),
    );
    expect(own, isNot(left));
    ops().create();
    ops().closeTab(own, ended.id);

    expect(ops().reopen(), isTrue);
    final ids = state().current.tabs.map((t) => t.id);
    expect(ids, contains(closed.id));
    expect(ids, isNot(contains(ended.id)));
  });

  test('a deleted server has nothing to reopen, its only tab closed before', () {
    seedSshServer(id: 's2', name: 'db', host: 'h2', user: 'u');
    ops().addTab(null, WorkspaceView.term, 's1');
    final only = ops().addTab(null, WorkspaceView.term, 's2');
    ops().closeTab(state().current.focusId!, only.id);
    ops().removeServer('s2');
    expect(ops().reopen(), isFalse);
    expect(state().current.tabs.map((t) => t.serverId), ['s1']);
  });

  group('reopening', () {
    test('keeps what was opened since, and sync as it is now', () {
      final a = ops().addTab(null, WorkspaceView.term, 's1');
      final closed = ops().addTab(null, WorkspaceView.status, 's1');
      ops().setSync(true);
      final pane = state().current.focusId!;
      ops().closeTab(pane, closed.id);

      final since = ops().addTab(null, WorkspaceView.term, 's1');
      ops().split(pane, WsAxis.col);
      final beside = state().current.focused!;
      ops().setSync(false);
      ops().rename(state().index, 'renamed');

      expect(ops().reopen(), isTrue);
      final ws = state().current;
      expect(ws.panes[pane]!.tabs.map((t) => t.id), [a.id, closed.id, since.id]);
      expect(ws.panes[beside.id]!.tabs.single.id, beside.active.id);
      expect(ws.order.toSet(), ws.panes.keys.toSet());
      expect(ws.panes[pane]!.active.id, closed.id);
      expect(ws.focusId, pane);
      expect(ws.sync, isFalse);
      expect(ws.name, 'renamed');
    });

    test('puts a closed pane back where it was', () {
      ops().addTab(null, WorkspaceView.term, 's1');
      ops().split(state().current.focusId!, WsAxis.row);
      final before = state().current;
      ops().closePane(before.focusId!);
      expect(ops().reopen(), isTrue);
      expect(state().current.order, before.order);
      expect(state().current.focusId, before.focusId);
    });

    test('knows the server by the id it has now', () {
      final tab = ops().addTab(null, WorkspaceView.status, 's1');
      ops().addTab(null, WorkspaceView.term, 's1');
      ops().closeTab(state().current.focusId!, tab.id);
      ops().renameServer('s1', 's9');
      expect(ops().reopen(), isTrue);
      expect(state().current.tabs.map((t) => t.serverId).toSet(), {'s9'});
    });
  });

  test('a workspace that cannot be restored holds no tab id', () {
    final pane = {
      'id': 'p1',
      'tabs': [
        {'id': 't1', 'view': 'term', 'server': 's1'},
      ],
      'active': 't1',
    };
    Stores.history.workspaces.put(
      jsonEncode([
        // No root: its pane is placed nowhere.
        {'id': 'w1', 'name': 'w', 'panes': [pane]},
        {
          'id': 'w2',
          'name': 'w2',
          'root': const WsLeaf<String>('p1').toJson((l) => l),
          'panes': [pane],
        },
      ]),
    );
    final all = ProviderContainer().read(workspacesProvider).all;
    expect(all.first.isEmpty, isTrue);
    expect(all[1].tabs.map((t) => t.id), ['t1']);
  });

  test('a snippet carried on goes to the pane it ran in, off screen too', () {
    ops().addTab(null, WorkspaceView.status, 's1');
    final origin = state().current;
    ops().create();
    ops().addTab(origin.focusId, WorkspaceView.term, 's1');
    expect(state().current.isEmpty, isTrue);
    expect(state().all.first.tabs, hasLength(2));
  });

  test('closing a tab that is already gone keeps what can be reopened', () {
    // A shell can end after its tab was closed; that late close must not
    // replace the one the user could still bring back.
    ops().addTab(null, WorkspaceView.status, 's1');
    ops().addTab(null, WorkspaceView.files, 's1');
    final ws = state().current;
    final gone = ws.tabs.first;
    ops().closeTab(ws.focusId!, gone.id);
    final closed = state().closed;
    expect(closed, isNotNull);

    ops().closeTab(ws.focusId!, gone.id);
    expect(state().closed, same(closed));
    expect(ops().reopen(), isTrue);
    expect(state().current.tabs.map((t) => t.id), contains(gone.id));
  });

  test('closing a workspace that is not there changes nothing', () {
    ops().create();
    final before = state();
    ops().close(-1);
    ops().close(before.all.length);
    expect(identical(state(), before), isTrue);
  });

  test('a restore keeps the first of a repeated pane, leaf or tab', () {
    final pane = {
      'id': 'p1',
      'tabs': [
        {'id': 't1', 'view': 'term', 'server': 's1'},
        {'id': 't1', 'view': 'status', 'server': 's1'},
      ],
      'active': 't1',
    };
    Stores.history.workspaces.put(
      jsonEncode([
        {
          'id': 'w1',
          'name': 'w',
          'root': const WsSplit<String>(
            WsAxis.row,
            0.5,
            WsLeaf('p1'),
            WsLeaf('p1'),
          ).toJson((l) => l),
          'panes': [pane, pane],
        },
        // Another workspace naming the same tab.
        {
          'id': 'w2',
          'name': 'w2',
          'root': const WsLeaf<String>('p2').toJson((l) => l),
          'panes': [
            {
              'id': 'p2',
              'tabs': [
                {'id': 't1', 'view': 'term', 'server': 's1'},
              ],
              'active': 't1',
            },
          ],
        },
      ]),
    );
    final all = ProviderContainer().read(workspacesProvider).all;
    expect(all.first.order, ['p1']);
    expect(all.first.panes['p1']!.tabs.map((t) => t.view), [
      WorkspaceView.term,
    ]);
    expect(all.first.tabs, hasLength(1));
    // Its only tab was the repeat, so it is empty rather than sharing it.
    expect(all[1].isEmpty, isTrue);
  });

  group('store and server lifecycle listeners', () {
    test('reloads live state on external history workspaces and workspaceIndex writes', () {
      seedSshServer(id: 's2', name: 'db', host: 'h2', user: 'u');
      // Initialize provider and verify local writes do not self-reload or drop undo state.
      ops().addTab(null, WorkspaceView.term, 's1');
      final extra = ops().addTab(null, WorkspaceView.status, 's1');
      ops().closeTab(state().current.focusId!, extra.id);
      expect(state().closed, isNotNull);

      // External update (e.g. restore / sync) replaces workspaces and clears stale undo.
      final synced = [
        const Workspace(id: 'sync-w1', name: 'Synced 1'),
        Workspace(
          id: 'sync-w2',
          name: 'Synced 2',
          root: const WsLeaf('p2'),
          panes: {
            'p2': WsPane(
              id: 'p2',
              tabs: [
                const WsTab(id: 't2', view: WorkspaceView.files, serverId: 's2'),
              ],
              activeId: 't2',
            ),
          },
          focusId: 'p2',
        ),
      ];
      Stores.history.workspaces.put(
        jsonEncode([for (final w in synced) w.toJson()]),
      );
      expect(state().all.map((w) => w.id), ['sync-w1', 'sync-w2']);
      expect(state().closed, isNull);

      // External index update switches the selected workspace without re-parsing workspaces.
      Stores.history.workspaceIndex.put(1);
      expect(state().index, 1);
      expect(state().current.id, 'sync-w2');
      expect(state().current.tabs.single.serverId, 's2');
    });

    test('prunes dangling tabs when ServersNotifier.reload emits removedIds', () async {
      seedSshServer(id: 's2', name: 'db', host: 'h2', user: 'u');
      // Prime both serversProvider and workspacesProvider.
      expect(container.read(serversProvider).servers.keys, containsAll(['s1', 's2']));
      ops().addTab(null, WorkspaceView.term, 's1');
      ops().addTab(null, WorkspaceView.status, 's2');
      expect(state().current.tabs.map((t) => t.serverId), ['s1', 's2']);

      // Simulate sync/restore deleting s2 directly from SQLite and reloading ServersNotifier.
      Stores.server.deleteById('s2', notify: false);
      await container
          .read(serversProvider.notifier)
          .reload(refreshConnections: false);

      expect(state().current.tabs.map((t) => t.serverId), ['s1']);
    });
  });
}
