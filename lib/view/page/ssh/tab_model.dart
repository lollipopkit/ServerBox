part of 'tab.dart';

/// Maximum number of split panes hosted inside a single terminal tab.
const kMaxTerminalPanesPerTab = 4;

/// A [ValueNotifier] that ignores late writes once closed and disposes as soon
/// as the last listener (such as an exiting bottom sheet) detaches.
final class _SafeValueNotifier<T> extends ValueNotifier<T> {
  _SafeValueNotifier(super.value);

  bool _closed = false;
  bool _disposed = false;

  void updateIfOpen(T next) {
    if (!_closed) value = next;
  }

  void closeWhenIdle() {
    _closed = true;
    if (!_disposed && !hasListeners) {
      _disposed = true;
      dispose();
    }
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (_closed && !_disposed && !hasListeners) {
      _disposed = true;
      dispose();
    }
  }
}

/// Extracts the last [maxLines] non-empty screen lines for compact previews
/// inside the narrow Live Session Deck sheet.
String? terminalTailPreview(TerminalSession? session, {int maxLines = 5}) {
  if (session == null || session.isClosed) return null;
  final raw = session.screenText;
  if (raw.isEmpty) return null;
  final lines = <String>[];
  for (final line in raw.split('\n')) {
    final trimmed = line.trimRight();
    if (trimmed.trim().isNotEmpty) lines.add(trimmed);
  }
  if (lines.isEmpty) return null;
  final start = lines.length > maxLines ? lines.length - maxLines : 0;
  return lines.sublist(start).join('\n');
}

/// One live terminal pane hosted inside a [_SshTabGroup].
///
/// The [page] is constructed once and kept mounted in a keyed slot so splitting,
/// maximizing, or resizing across breakpoints never drops the shell state.
final class _SshPane {
  _SshPane({
    required this.id,
    required this.name,
    required this.page,
    required this.pageKey,
    required this.session,
    required this.lifecycle,
    required this.focusNode,
    required this.visible,
  });

  final String id;
  final String name;
  final SSHPage page;
  final GlobalKey<SSHPageState> pageKey;
  final _SafeValueNotifier<TerminalSession?> session;
  final _SafeValueNotifier<TermSessionLifecycle> lifecycle;
  final FocusNode focusNode;
  final ValueNotifier<bool> visible;

  /// Whether this pane receives mirrored keystrokes when its parent tab has
  /// broadcast input enabled.
  bool broadcastIncluded = true;

  void disposeResources() {
    session.closeWhenIdle();
    lifecycle.closeWhenIdle();
    focusNode.dispose();
    visible.dispose();
  }

  /// The page's own first: [session] is filled in after the first frame.
  TerminalSession? get held => pageKey.currentState?.session ?? session.value;

  TerminalSource get source => page.args.source;

  Spi? get spi => page.args.spi;

  bool get isLive => lifecycle.value.status != TermSessionStatus.disconnected;

  bool get isReadyForHandOff =>
      pageKey.currentState?.isReadyForHandOff ?? false;

  String get protocolLabel =>
      resolveTerminalProtocolLabel(session: held, source: source, spi: spi);

  String? get fallbackShellPath =>
      resolveTerminalFallbackShellPath(source, session: held);

  String? get fallbackUser => resolveTerminalFallbackUser(spi);

  TerminalTitleSignals get titleSignals => resolveTerminalTitleSignals(
    held,
    fallbackUser: fallbackUser,
    fallbackShellPath: fallbackShellPath,
  );

  Color? protocolColor(ColorScheme scheme) =>
      _protocolColor(protocolLabel, scheme);

  String get _localShellPath => switch (held?.backend) {
    final LocalShellBackend local when !local.inRootfs => local.activeShellPath,
    _ => LocalShellBackend.shellPath,
  };

  String? get addressLabel => switch (source) {
    ServerSource(:final spi) => SpiRouteQuery.displayAddrOf(spi),
    LocalSource(rootfs: true, :final profileId) => () {
      final profile = profileId == null
          ? Rootfs.selected
          : Rootfs.profiles.firstWhereOrNull((e) => e.id == profileId);
      final label = profile?.distro.label ?? Rootfs.nextDistro.label;
      return '$label · rootfs';
    }(),
    LocalSource() => _localShellPath,
    ConsoleSource() => null,
  };

  String? get shortAddressLabel => switch (source) {
    ServerSource(:final spi) => _shortServerAddr(spi),
    LocalSource(rootfs: false) => _shortShellLabel(_localShellPath),
    _ => addressLabel,
  };

  bool get isAddressPrivate =>
      source is ServerSource &&
      !(spi != null && SpiRouteQuery.isLocalServer(spi!));

  String? get publicDetail {
    final headline = held?.status.headline;
    if (headline != null) return headline.describe();
    return isAddressPrivate ? null : addressLabel;
  }

  String? get tailPreview => terminalTailPreview(held);

  ({String text, Color? color, bool mono, bool isPrivate})? subtitleOf(
    ColorScheme scheme, {
    bool compact = false,
  }) {
    final headline = held?.status.headline;
    if (headline != null) {
      return (
        text: headline.describe(),
        color: headline.colorIn(scheme),
        mono: false,
        isPrivate: false,
      );
    }
    final addr = compact ? shortAddressLabel : addressLabel;
    if (addr == null || addr.isEmpty) return null;
    return (text: addr, color: null, mono: true, isPrivate: isAddressPrivate);
  }
}

/// A terminal tab holding 1..[kMaxTerminalPanesPerTab] split panes arranged in
/// a [WsNode] binary split tree.
final class _SshTabGroup {
  _SshTabGroup({
    required _SshPane initialPane,
    required this.tabVisible,
  }) : layout = WsLeaf(initialPane.id),
       panes = {initialPane.id: initialPane},
       focusedPaneId = initialPane.id {
    tabVisible.addListener(_onTabVisibilityChanged);
    _syncPaneVisibilities();
  }

  WsNode<String> layout;
  final Map<String, _SshPane> panes;
  String focusedPaneId;
  String? maximizedPaneId;
  bool broadcast = false;
  bool _lastNarrow = false;
  bool _visibilityDetached = false;

  /// Tab-level visibility reported by [SessionTabsController].
  final ValueListenable<bool> tabVisible;

  /// Bumped whenever layout, focus, maximize, or broadcast toggles change.
  final revision = ValueNotifier<int>(0);

  /// Cached pane rects so offstage panes retain their last layout geometry
  /// instead of triggering spurious PTY resizes.
  final lastPaneRects = <String, Rect>{};

  void _bump() => revision.value++;

  void _onTabVisibilityChanged() => _syncPaneVisibilities();

  /// Detaches from [tabVisible] before [SessionTabsController] disposes it.
  void detachVisibility() {
    if (_visibilityDetached) return;
    _visibilityDetached = true;
    tabVisible.removeListener(_onTabVisibilityChanged);
  }

  List<_SshPane> get orderedPanes => [
    for (final id in layout.leaves) ?panes[id],
  ];

  _SshPane get focusedPane => panes[focusedPaneId] ?? orderedPanes.first;

  int get paneCount => panes.length;

  bool get isMultiPane => panes.length > 1;

  bool get isLive => panes.values.any((p) => p.isLive);

  String get displayTitle {
    final ordered = orderedPanes;
    if (ordered.length <= 1) return focusedPane.name;
    final head = '${ordered[0].name} · ${ordered[1].name}';
    return ordered.length > 2 ? '$head +${ordered.length - 2}' : head;
  }

  /// Updates each pane's visibility flag based on tab visibility, narrow mode,
  /// and maximized state.
  void syncPaneVisibility({required bool narrow}) {
    _lastNarrow = narrow;
    _syncPaneVisibilities();
  }

  void _syncPaneVisibilities() {
    if (_visibilityDetached) return;
    final tabOn = tabVisible.value;
    for (final pane in panes.values) {
      final shown = _lastNarrow
          ? pane.id == focusedPaneId
          : (maximizedPaneId == null || pane.id == maximizedPaneId);
      if (pane.visible.value != (tabOn && shown)) {
        pane.visible.value = tabOn && shown;
      }
    }
  }

  void focusPane(String paneId) {
    if (!panes.containsKey(paneId) || focusedPaneId == paneId) return;
    focusedPaneId = paneId;
    if (maximizedPaneId != null && maximizedPaneId != paneId) {
      maximizedPaneId = null;
    }
    _syncPaneVisibilities();
    _bump();
  }

  void cycleFocusedPane() {
    final ordered = orderedPanes;
    if (ordered.length <= 1) return;
    final idx = ordered.indexWhere((p) => p.id == focusedPaneId);
    final next = ordered[(idx + 1) % ordered.length];
    focusPane(next.id);
  }

  bool splitFocused(_SshPane added, WsAxis axis) {
    if (panes.length >= kMaxTerminalPanesPerTab) return false;
    panes[added.id] = added;
    layout = layout.splitLeaf(focusedPaneId, axis, added.id);
    focusedPaneId = added.id;
    maximizedPaneId = null;
    _syncPaneVisibilities();
    _bump();
    return true;
  }

  /// Removes [paneId] from the split tree and returns the removed pane, or null
  /// if it was not present. Caller closes the session after the unmount frame.
  _SshPane? removePane(String paneId) {
    final removed = panes.remove(paneId);
    if (removed == null) return null;
    lastPaneRects.remove(paneId);
    final nextLayout = layout.removeLeaf(paneId);
    if (nextLayout == null) {
      _bump();
      return removed;
    }
    layout = nextLayout;
    if (focusedPaneId == paneId) {
      focusedPaneId = layout.leaves.first;
    }
    if (maximizedPaneId == paneId || panes.length <= 1) {
      maximizedPaneId = null;
    }
    if (panes.length <= 1) {
      broadcast = false;
    }
    _syncPaneVisibilities();
    _bump();
    return removed;
  }

  void setRatio(WsPath path, double ratio) {
    layout = layout.withRatio(path, ratio);
    _bump();
  }

  void toggleMaximize(String paneId) {
    if (panes.length <= 1 || !panes.containsKey(paneId)) return;
    maximizedPaneId = maximizedPaneId == paneId ? null : paneId;
    focusedPaneId = paneId;
    _syncPaneVisibilities();
    _bump();
  }

  void toggleBroadcast() {
    if (panes.length <= 1) {
      broadcast = false;
    } else {
      broadcast = !broadcast;
    }
    _bump();
  }

  void togglePaneBroadcast(String paneId) {
    final pane = panes[paneId];
    if (pane == null) return;
    pane.broadcastIncluded = !pane.broadcastIncluded;
    _bump();
  }

  int get broadcastTargetCount =>
      panes.values.where((p) => p.broadcastIncluded).length;

  List<TerminalSession> get allHeldSessions => [
    for (final pane in panes.values) ?pane.held,
  ];

  void disposeResources() {
    detachVisibility();
    for (final pane in panes.values) {
      pane.disposeResources();
    }
    revision.dispose();
  }
}

/// Mirrors keystrokes typed into any broadcast-enabled pane of the active
/// [_SshTabGroup] into every other broadcast-enabled connected pane in the same
/// tab, using [TerminalSession.addTypedListener] (`keysOnly: true`) and
/// [TerminalSession.sendTyped] to prevent feedback loops.
final class _TermBroadcastMirror {
  final _hooked = <TerminalSession, void Function(String)>{};
  var _targets = const <TerminalSession>[];

  void sync(
    _SshTabGroup? tab, {
    TerminalSession? excluded,
    bool onScreen = true,
  }) {
    final desired =
        (onScreen && tab != null && tab.broadcast && tab.isMultiPane)
        ? [
            for (final pane in tab.orderedPanes)
              if (pane.broadcastIncluded &&
                  pane.held != null &&
                  !pane.held!.isClosed &&
                  !identical(pane.held, excluded))
                pane.held!,
          ]
        : const <TerminalSession>[];

    final desiredSet = desired.toSet();
    for (final session in _hooked.keys.toList()) {
      if (!desiredSet.contains(session)) {
        final listener = _hooked.remove(session);
        if (listener != null) session.removeTypedListener(listener);
      }
    }

    _targets = desired;
    for (final session in desired) {
      if (_hooked.containsKey(session)) continue;
      void forward(String data) {
        for (final peer in _targets) {
          if (identical(peer, session) || peer.isClosed) continue;
          peer.sendTyped(data);
        }
      }

      session.addTypedListener(forward, keysOnly: true);
      _hooked[session] = forward;
    }
  }

  void dispose() {
    for (final entry in _hooked.entries) {
      entry.key.removeTypedListener(entry.value);
    }
    _hooked.clear();
    _targets = const [];
  }
}

extension _SessionTabsGroupX on SessionTabsController<_SshTabGroup> {
  Map<String, int> liveCountsByServer() {
    final counts = <String, int>{};
    for (final tab in tabs) {
      for (final pane in tab.data.panes.values) {
        final serverId = pane.spi?.id;
        if (serverId != null && pane.isLive) {
          counts[serverId] = (counts[serverId] ?? 0) + 1;
        }
      }
    }
    return counts;
  }

  ({int index, String paneId})? firstLocationForServer(String serverId) {
    for (var i = 0; i < tabs.length; i++) {
      for (final pane in tabs[i].data.orderedPanes) {
        if (pane.spi?.id == serverId && pane.isLive) {
          return (index: i + 1, paneId: pane.id);
        }
      }
    }
    return null;
  }

  Widget listenSessions(Widget Function() builder) => ListenBuilder(
    listenable: this,
    builder: () => ListenBuilder(
      listenable: Listenable.merge([
        for (final tab in tabs) tab.data.revision,
      ]),
      builder: () => ListenBuilder(
        listenable: Listenable.merge([
          for (final tab in tabs)
            for (final pane in tab.data.panes.values) ...[
              pane.session,
              pane.lifecycle,
            ],
        ]),
        builder: builder,
      ),
    ),
  );
}

/// Rebuilds [builder] when [pane]'s program status or tmux state changes.
Widget _listenPane(
  _SshPane pane,
  Widget Function() builder, {
  Key? key,
}) {
  final session = pane.session.value;
  return ListenBuilder(
    key: key,
    listenable: Listenable.merge([?session?.status, ?session?.tmux]),
    builder: builder,
  );
}
