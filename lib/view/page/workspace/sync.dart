part of 'tab.dart';

/// Live sync readiness of a single terminal tab inside a workspace.
enum WsTermSyncState {
  /// Session is mounted and has a live foreground shell receiving input.
  connected,

  /// Session is mounted and dialing / opening a shell.
  connecting,

  /// Tab is live in the model, but its widget has never been built yet.
  unopened,

  /// Restored tab sleeping until woken by the user.
  asleep,

  /// Mounted terminal failed to connect or its shell disconnected.
  failed,

  /// View is unavailable on this server (e.g. missing capability/credential).
  unavailable,
}

final class WsSyncTarget {
  const WsSyncTarget({
    required this.paneId,
    required this.tab,
    required this.state,
    this.synced = true,
  });

  final String paneId;
  final WsTab tab;
  final WsTermSyncState state;

  /// Whether this terminal is included in the current sync scope.
  ///
  /// False when the user chose "Sync connected only" and this tab was not yet
  /// connected at that time (even if the user later opens/connects it).
  final bool synced;
}

final class WsSyncSnapshot {
  const WsSyncSnapshot({required this.targets});

  static const empty = WsSyncSnapshot(targets: []);

  final List<WsSyncTarget> targets;

  int get total => targets.length;

  /// Terminals that are currently connected (regardless of sync pin scope).
  int get connected =>
      targets.where((t) => t.state == WsTermSyncState.connected).length;

  /// Terminals that are both connected and included in the active sync scope.
  int get syncedConnected => targets
      .where((t) => t.synced && t.state == WsTermSyncState.connected)
      .length;

  int get connecting =>
      targets.where((t) => t.state == WsTermSyncState.connecting).length;

  int get unopened =>
      targets.where((t) => t.state == WsTermSyncState.unopened).length;

  int get asleep =>
      targets.where((t) => t.state == WsTermSyncState.asleep).length;

  int get failed => targets
      .where(
        (t) =>
            t.state == WsTermSyncState.failed ||
            t.state == WsTermSyncState.unavailable,
      )
      .length;

  int get wakeableFailed =>
      targets.where((t) => t.state == WsTermSyncState.failed).length;

  int get notReady => unopened + asleep + wakeableFailed;

  /// Terminals that can be woken or added to the current sync scope.
  int get wakeOrJoinCount => targets
      .where(
        (t) =>
            t.state == WsTermSyncState.unopened ||
            t.state == WsTermSyncState.asleep ||
            t.state == WsTermSyncState.failed ||
            (!t.synced && t.state == WsTermSyncState.connected),
      )
      .length;

  bool get allConnected => total > 0 && syncedConnected == total;

  WsSyncTarget? targetOf(String tabId) {
    for (final t in targets) {
      if (t.tab.id == tabId) return t;
    }
    return null;
  }

  WsTermSyncState? stateOf(String tabId) => targetOf(tabId)?.state;

  bool isSynced(String tabId) => targetOf(tabId)?.synced ?? false;

  bool sameAs(WsSyncSnapshot other) {
    if (targets.length != other.targets.length) return false;
    for (var i = 0; i < targets.length; i++) {
      final a = targets[i];
      final b = other.targets[i];
      if (a.paneId != b.paneId ||
          a.tab.id != b.tab.id ||
          a.tab.serverId != b.tab.serverId ||
          a.state != b.state ||
          a.synced != b.synced) {
        return false;
      }
    }
    return true;
  }
}

/// Synchronized input: what is typed in one terminal of the workspace on
/// screen goes to every other synced, connected terminal in it.
///
/// Mirrors keystrokes rather than commands, as tmux's `synchronize-panes`
/// does — so an editor, a pager, a half-typed line all stay in step, and
/// nothing is run that was not typed.
final class _Mirror {
  _Mirror(this.host);

  final _WorkspaceTabState host;

  /// Live readiness snapshot for the current workspace's terminal tabs.
  final status = ValueNotifier<WsSyncSnapshot>(WsSyncSnapshot.empty);

  /// The sessions mirrored now: what each listener forwards to, read when
  /// typed, so a session joining or leaving does not re-hook the rest.
  var _sessions = const <TerminalSession>[];

  /// The listener this mirror added to each session, the only one it takes
  /// back.
  final _hooked = <TerminalSession, void Function(String)>{};

  /// Tab runtimes currently watched for session & lifecycle changes.
  final _watchedRuntimes = <WsTabRuntime>{};

  /// Sessions currently watched for foreground bind/unbind transitions.
  final _watchedSessions = <TerminalSession>{};

  /// When non-null ("Sync connected only"), only tabs in this set participate
  /// in input mirroring so terminals that connect later do not silently start
  /// receiving keystrokes.
  Set<String>? _pinnedTabIds;

  Workspace? _ws;

  /// Restricts mirroring to the terminals currently connected in [ws].
  void pinConnectedOnly(Workspace ws) {
    final snap = inspect(ws);
    _pinnedTabIds = {
      for (final t in snap.targets)
        if (t.state == WsTermSyncState.connected) t.tab.id,
    };
    _apply();
  }

  /// Clears any pinned subset so every terminal in the workspace participates.
  void unpinAll() {
    if (_pinnedTabIds == null) return;
    _pinnedTabIds = null;
    _apply();
  }

  /// Adds [tabId] into the pinned subset (no-op when syncing all terminals).
  void includeTab(String tabId) {
    final pinned = _pinnedTabIds;
    if (pinned == null) return;
    if (pinned.add(tabId)) _apply();
  }

  WsSyncSnapshot inspect(Workspace ws) {
    final pinned = ws.sync ? _pinnedTabIds : null;
    final targets = <WsSyncTarget>[];
    for (final paneId in ws.order) {
      final pane = ws.panes[paneId];
      if (pane == null) continue;
      for (final tab in pane.tabs) {
        if (tab.view != WorkspaceView.term) continue;
        targets.add(
          WsSyncTarget(
            paneId: paneId,
            tab: tab,
            state: _stateOf(tab),
            synced: pinned == null || pinned.contains(tab.id),
          ),
        );
      }
    }
    return WsSyncSnapshot(targets: targets);
  }

  WsTermSyncState _stateOf(WsTab tab) {
    if (!tab.live) return WsTermSyncState.asleep;
    final rt = host._runtimes[tab.id];
    if (rt == null || !rt.built) return WsTermSyncState.unopened;
    if (rt.unavailable.value) return WsTermSyncState.unavailable;
    final sess = rt.session.value;
    if (sess != null && !sess.isClosed && sess.foreground != null) {
      return WsTermSyncState.connected;
    }
    final lc = rt.lifecycle.value;
    if (lc?.status == TermSessionStatus.disconnected) {
      return WsTermSyncState.failed;
    }
    return WsTermSyncState.connecting;
  }

  void update(Workspace ws) {
    if (_ws?.id != ws.id || !ws.sync) {
      _pinnedTabIds = null;
    }
    _ws = ws;
    final now = <WsTabRuntime>{
      for (final t in ws.tabs)
        if (t.view == WorkspaceView.term) ?host._runtimes[t.id],
    };
    for (final rt in _watchedRuntimes.difference(now)) {
      if (!rt.isDisposed) {
        rt.session.removeListener(_apply);
        rt.lifecycle.removeListener(_apply);
        rt.unavailable.removeListener(_apply);
      }
    }
    for (final rt in now.difference(_watchedRuntimes)) {
      if (!rt.isDisposed) {
        rt.session.addListener(_apply);
        rt.lifecycle.addListener(_apply);
        rt.unavailable.addListener(_apply);
      }
    }
    _watchedRuntimes
      ..clear()
      ..addAll(now);
    _apply();
  }

  void _apply() {
    final ws = _ws;
    final liveSessions = <TerminalSession>{
      for (final rt in _watchedRuntimes)
        if (rt.session.value case final s? when !s.isClosed) s,
    };
    for (final s in _watchedSessions.difference(liveSessions)) {
      if (!s.isClosed) s.foregroundListenable.removeListener(_apply);
    }
    for (final s in liveSessions.difference(_watchedSessions)) {
      s.foregroundListenable.addListener(_apply);
    }
    _watchedSessions
      ..clear()
      ..addAll(liveSessions);

    final pinned = _pinnedTabIds;
    final syncedSessions = <TerminalSession>[];
    if (ws != null && ws.sync) {
      for (final tab in ws.tabs) {
        if (tab.view != WorkspaceView.term) continue;
        if (pinned != null && !pinned.contains(tab.id)) continue;
        final s = host._runtimes[tab.id]?.session.value;
        if (s != null && !s.isClosed && s.foreground != null) {
          syncedSessions.add(s);
        }
      }
    }
    _sessions = syncedSessions;
    for (final s in [..._hooked.keys]) {
      if (!_sessions.contains(s)) s.removeTypedListener(_hooked.remove(s)!);
    }
    for (final s in _sessions) {
      _hooked.putIfAbsent(s, () {
        void forward(String data) {
          for (final other in _sessions) {
            if (!identical(other, s)) other.sendTyped(data);
          }
        }

        s.addTypedListener(forward);
        return forward;
      });
    }

    final nextStatus = ws == null ? WsSyncSnapshot.empty : inspect(ws);
    if (!status.value.sameAs(nextStatus)) {
      status.value = nextStatus;
    }
  }

  void dispose() {
    for (final rt in _watchedRuntimes) {
      if (!rt.isDisposed) {
        rt.session.removeListener(_apply);
        rt.lifecycle.removeListener(_apply);
        rt.unavailable.removeListener(_apply);
      }
    }
    _watchedRuntimes.clear();
    for (final s in _watchedSessions) {
      if (!s.isClosed) s.foregroundListenable.removeListener(_apply);
    }
    _watchedSessions.clear();
    for (final e in _hooked.entries) {
      e.key.removeTypedListener(e.value);
    }
    _hooked.clear();
    status.dispose();
  }
}
