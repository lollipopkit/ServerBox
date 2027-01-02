import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/fl_tty.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, ValueListenable, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/inset.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/extension/context/route.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/app/feature.dart';
import 'package:server_box/data/model/app/tab.dart';
import 'package:server_box/data/model/app/tag_entry.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/model/workspace/tree.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/app/terminal_shell.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart'
    show kTabularFigures;
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/data/provider/tag_registry.dart';
import 'package:server_box/data/provider/workspace.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/session_manager.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/view/agent/screen.dart';
import 'package:server_box/view/page/server/edit/edit.dart';
import 'package:server_box/view/page/setting/app_page.dart';
import 'package:server_box/view/page/ssh/page/page.dart';
import 'package:server_box/view/page/ssh/present_server.dart';
import 'package:server_box/view/page/ssh/widget/terminal_header.dart';
import 'package:server_box/view/page/ssh/widget/terminal_overlay_scope.dart';
import 'package:server_box/view/page/ssh/widget/terminal_status_dot.dart';
import 'package:server_box/view/widget/dist_icon.dart';
import 'package:server_box/view/widget/group_title.dart';
import 'package:server_box/view/widget/pane_settings.dart';
import 'package:server_box/view/widget/rootfs_install.dart';
import 'package:server_box/view/widget/search_pill.dart';
import 'package:server_box/view/widget/server_picker.dart';
import 'package:server_box/view/widget/server_picker_sort.dart';
import 'package:server_box/view/widget/snippet_picker.dart';
import 'package:server_box/view/widget/status/server_side_tile.dart';
import 'package:server_box/view/widget/tag_manager_sheet.dart';
import 'package:server_box/view/widget/terminal_look_scope.dart';
import 'package:xterm_plus/core.dart' show ProgramState, Terminal;

part 'tab_model.dart';
part 'tab_split_area.dart';
part 'tab_strip.dart';
part 'tab_sheets.dart';
part 'tab_add.dart';

/// Every open terminal workspace tab (1..4 split panes per tab), plus a
/// launchpad at index 0.
class SSHTabPage extends ConsumerStatefulWidget {
  const SSHTabPage({super.key});

  @override
  ConsumerState<SSHTabPage> createState() => _SSHTabPageState();
}

class _SSHTabPageState extends ConsumerState<SSHTabPage>
    with AutomaticKeepAliveClientMixin {
  // Named for what the page is, a list to pick from: "Add" with a plus read
  // as a button that did nothing (#1808).
  late final _sessions = SessionTabsController<_SshTabGroup>(
    leadingName: libL10n.select,
  );

  late final VoidCallback _hideFromAgent;
  late final Listenable _sortListenable = ServerPickerSortPref.ssh.listenable();
  late final ValueListenable<bool> _railCollapsedListenable =
      Stores.setting.paneListCollapsed.listenable();
  final _search = InlineSearchController();
  late final _pickerVersion = Listenable.merge([_sortListenable, _search]);
  final _tag = ValueNotifier<String>(TagSwitcher.kDefaultTag);
  final _broadcastMirror = _TermBroadcastMirror();

  late final ValueNotifier<TerminalSession?> _floating;

  int _paneSeq = 0;
  bool _allowTabViewAutoFocus = true;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _hideFromAgent = AgentScreen.terminal(
      () => switch (_sessions.current) {
        final tab? => tab.data.focusedPane.source,
        null => null,
      },
    );
    _floating = ValueNotifier(ref.read(terminalShellProvider)?.session);
    _sessions.addListener(_syncBroadcastMirror);
    Rootfs.removed.addListener(_onRootfsRemoved);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _drainCloseAll();
      _drainRequests();
    });
  }

  @override
  void dispose() {
    _broadcastMirror.dispose();
    _sessions.removeListener(_syncBroadcastMirror);
    final held = [
      for (final tab in _sessions.tabs) ...tab.data.allHeldSessions,
    ];
    final groups = [for (final tab in _sessions.tabs) tab.data];
    // Detach tabVisible listeners before `_sessions.dispose()` disposes every
    // `SessionTab.visible` ValueNotifier.
    for (final group in groups) {
      group.detachVisibility();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final session in held) {
        session.close();
      }
      for (final group in groups) {
        group.disposeResources();
      }
    });
    Rootfs.removed.removeListener(_onRootfsRemoved);
    _hideFromAgent();
    _sessions.dispose();
    _search.dispose();
    _tag.dispose();
    _floating.dispose();
    super.dispose();
  }

  void _syncBroadcastMirror() {
    if (!mounted) return;
    final home = ref.read(currentHomeTabProvider);
    final onScreen = home == null || home == AppTab.ssh;
    _broadcastMirror.sync(
      _sessions.current?.data,
      excluded: _floating.value,
      onScreen: onScreen,
    );
  }

  /// Whether keyboard focus currently resides in a text input (such as the
  /// rail search box), where terminal split/broadcast chords should not steal
  /// input.
  bool get _isEditingText =>
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<EditableText>() !=
      null;

  void _focusActivePane({String? expectTabId, String? expectPaneId}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final current = _sessions.current;
      if (current == null) return;
      if (expectTabId != null && current.id != expectTabId) return;
      if (expectPaneId != null && current.data.focusedPaneId != expectPaneId) {
        return;
      }
      current.data.focusedPane.pageKey.currentState?.focusTerminal(
        keyboard: false,
      );
    });
  }

  /// Switches to tab [index]:
  /// - Moving to Launchpad (`index == 0`) drops terminal focus immediately so
  ///   hidden terminals never keep the mobile soft keyboard open or capture keys.
  /// - Moving between live sessions preserves the user's current focus/IME
  ///   state (handing focus directly to the incoming terminal in the same frame
  ///   without bouncing through `tab.focus`, or keeping the keyboard hidden if
  ///   the user had dismissed it).
  void _selectSessionTab(int index, {bool forceFocus = false}) {
    final prevIndex = _sessions.index;
    final hadFocus =
        _sessions.current?.data.focusedPane.focusNode.hasFocus ?? false;
    if (index <= 0) {
      _allowTabViewAutoFocus = false;
      _sessions.select(index);
      _sessions.syncVisibility();
      FocusManager.instance.primaryFocus?.unfocus();
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _sessions.index == 0) {
          FocusManager.instance.primaryFocus?.unfocus();
          unawaited(
            SystemChannels.textInput.invokeMethod<void>('TextInput.hide'),
          );
        }
      });
      return;
    }

    final fromLaunchpad = prevIndex <= 0;
    _allowTabViewAutoFocus = forceFocus || fromLaunchpad;
    _sessions.select(index);
    if (!hadFocus) return;
    _sessions.syncVisibility();
    final target = _sessions.current?.data.focusedPane;
    if (target != null && target.focusNode.context != null) {
      target.focusNode.requestFocus();
    }
  }

  /// Closes any terminal panes running in a Linux rootfs that has been deleted.
  void _onRootfsRemoved() {
    final id = Rootfs.removed.value;
    if (id == null || !mounted) return;
    for (final tab in [..._sessions.tabs]) {
      for (final pane in [...tab.data.panes.values]) {
        final source = pane.source;
        if (source is! LocalSource || !source.rootfs) continue;
        if (source.profileId == id) _closePaneImmediately(tab.id, pane.id);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    ref.listen(terminalRequestsProvider, (_, _) => _drainRequests());
    ref.listen(terminalCloseAllRequestProvider, (_, _) => _drainCloseAll());
    ref.listen(
      terminalShellProvider.select((shell) => shell?.session),
      (_, session) {
        _floating.value = session;
        _syncBroadcastMirror();
      },
    );
    ref.listen(currentHomeTabProvider, (_, _) => _syncBroadcastMirror());
    ref.listen(tagRegistryProvider(TagScope.server), (prev, next) {
      final resolved = next.followFilter(prev, _tag.value, strict: false);
      if (resolved != _tag.value) _tag.value = resolved;
    });

    final useMeta =
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS;
    final shortcuts = <ShortcutActivator, VoidCallback>{
      SingleActivator(
        LogicalKeyboardKey.keyK,
        meta: useMeta,
        control: !useMeta,
        shift: !useMeta,
      ): _openQuickSwitcher,
      SingleActivator(
        LogicalKeyboardKey.keyD,
        meta: useMeta,
        control: !useMeta,
        shift: !useMeta,
      ): () {
        if (!_isEditingText) _splitCurrent(WsAxis.row);
      },
      // Apple platforms pair Cmd+D (right) with Cmd+Shift+D (down).
      // Non-Apple platforms use Ctrl+Shift+D (right) and Ctrl+Shift+E (down)
      // so the two split axes never collide on the same chord.
      SingleActivator(
        useMeta ? LogicalKeyboardKey.keyD : LogicalKeyboardKey.keyE,
        meta: useMeta,
        control: !useMeta,
        shift: true,
      ): () {
        if (!_isEditingText) _splitCurrent(WsAxis.col);
      },
      SingleActivator(
        LogicalKeyboardKey.keyI,
        meta: useMeta,
        control: !useMeta,
        shift: true,
      ): () {
        if (!_isEditingText) _toggleBroadcast();
      },
    };

    return CallbackShortcuts(
      bindings: shortcuts,
      child: ListenBuilder(
        listenable: _sessions,
        builder: () => _buildTerminals(context),
      ),
    );
  }

  Widget _buildTerminals(BuildContext context) {
    final reader = MediaQuery.accessibleNavigationOf(context);
    return LayoutBuilder(
      builder: (_, cons) {
        final wide = cons.maxWidth >= AdaptivePanes.kSplitWidth;
        final hasLiveTab = _sessions.tabs.isNotEmpty && _sessions.index > 0;
        final showSide = wide && hasLiveTab;

        final launchpad = _Launchpad(
          compact: !wide,
          sessions: _sessions,
          sortVersion: _pickerVersion,
          search: _search,
          tag: _tag,
          onOpen: _openServer,
          onLocal: () => _open(const LocalSource()),
          onRootfsOpen: _openRootfs,
          onRootfsAdd: _addRootfs,
          onRootfsRemove: _removeRootfs,
          onEdit: (spi) =>
              ServerEditPage.route.go(context, args: ServerEditArgs(spi)),
          onSelectSession: _selectSessionTab,
          onJumpToServer: _jumpToServer,
          onCloseSessionId: _confirmCloseById,
        );

        final tabsView = SessionTabsView<_SshTabGroup>(
          controller: _sessions,
          // Keep page transition single-frame so focus hands off directly
          // between terminals without a multi-frame gap that collapses the
          // mobile soft keyboard (must stay > Duration.zero for animateToPage).
          duration: const Duration(milliseconds: 1),
          mayFocus: () =>
              mounted &&
              context.isOnScreen &&
              _allowTabViewAutoFocus &&
              !(_sessions.current?.data.focusedPane.focusNode.hasFocus ??
                  false),
          leading: launchpad,
          builder: (_, tab) => ExcludeFocus(
            excluding: _sessions.index == 0,
            child: _TermSplitArea(
              group: tab.data,
              tabFocus: tab.focus,
              wide: wide,
              onFocusPane: (paneId) {
                tab.data.focusPane(paneId);
                _syncBroadcastMirror();
              },
              onClosePane: (paneId) => _confirmClosePane(tab.id, paneId),
              onToggleMaximize: (paneId) {
                tab.data.toggleMaximize(paneId);
                _syncBroadcastMirror();
                _focusActivePane();
              },
              onSetRatio: tab.data.setRatio,
              onToggleBroadcast: _toggleBroadcast,
              onTogglePaneBroadcast: (paneId) {
                tab.data.togglePaneBroadcast(paneId);
                _syncBroadcastMirror();
              },
            ),
          ),
        );

        final PreferredSizeWidget appBar;
        if (wide) {
          appBar = _DeskTabStrip(
            sessions: _sessions,
            search: _search,
            sortVersion: _sortListenable,
            railCollapsed: _railCollapsedListenable,
            onToggleRail: () =>
                PaneSettings.saveCollapsed(!_railCollapsedListenable.value),
            onSelectTab: _selectSessionTab,
            onOpenLaunchpad: () => _selectSessionTab(0),
            onCloseTabId: _confirmCloseById,
            onQuickSwitch: _openQuickSwitcher,
            onSplitRight: () => _pickAndSplit(WsAxis.row),
            onSplitDown: () => _pickAndSplit(WsAxis.col),
            onToggleBroadcast: _toggleBroadcast,
            onToggleMetrics: _toggleMetricsBar,
            onOpenSnippets: _pickAndRunSnippet,
            onOpenAi: () => _sessions.current?.data.focusedPane.pageKey
                .currentState
                ?.openAgent(),
            sortAction: _sortAction,
            settingsAction: _settingsAction,
            overflowActions: (tab, {required compactTools}) =>
                _sessionOverflowMenu(
                  tab,
                  wide: true,
                  compactTools: compactTools,
                  includeTextView: true,
                ),
          );
        } else if (_sessions.index > 0) {
          appBar = _PhoneSessionHeader(
            sessions: _sessions,
            onSelectTab: _selectSessionTab,
            onTapPill: _showLiveSessionDeck,
            onSwipePrev: () {
              final idx = _sessions.index;
              if (idx > 1) _selectSessionTab(idx - 1);
            },
            onSwipeNext: () {
              final idx = _sessions.index;
              if (idx < _sessions.tabs.length) _selectSessionTab(idx + 1);
            },
            onCyclePane: () {
              _sessions.current?.data.cycleFocusedPane();
              _syncBroadcastMirror();
              _focusActivePane();
            },
            onOpenSnippets: _pickAndRunSnippet,
            onOpenAi: () => _sessions.current?.data.focusedPane.pageKey
                .currentState
                ?.openAgent(),
            onOpenTextView: reader
                ? () => _sessions.current?.data.focusedPane.pageKey.currentState
                      ?.openTextView()
                : null,
            overflowActions: (tab) => _sessionOverflowMenu(
              tab,
              wide: false,
              compactTools: false,
              includeTextView: !reader,
            ),
          );
        } else {
          appBar = _narrowLaunchpadBar;
        }

        final narrowLive = !wide && _sessions.index > 0;
        final topSafe = MediaQuery.paddingOf(context).top;
        final topBarLayoutInset = narrowLive
            ? 0.0
            : topSafe + appBar.preferredSize.height;

        // Place the header in a fixed `Stack` overlay instead of toggling
        // `Scaffold.extendBodyBehindAppBar` (which swaps `Scaffold`'s internal
        // `MediaQuery.removePadding` wrapper and would unmount live `SSHPage`
        // instances across wide/narrow breakpoint transitions).
        return Scaffold(
          body: Stack(
            fit: StackFit.expand,
            children: [
              Padding(
                padding: EdgeInsets.only(top: topBarLayoutInset),
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: !narrowLive,
                  child: _NarrowOverlayScopeBridge(
                    active: narrowLive,
                    statusBarInset: topSafe,
                    group: _sessions.current?.data,
                    child: PaneSettings.listenAll(
                      (width, collapsed) => _TerminalSideLayout(
                        showSide: showSide,
                        collapsed: collapsed,
                        listWidth: width,
                        onListWidthChanged: PaneSettings.saveWidth,
                        onCollapsedChanged: PaneSettings.saveCollapsed,
                        sideBuilder: (_) => _SideBar(
                          sessions: _sessions,
                          sortVersion: _pickerVersion,
                          search: _search,
                          tag: _tag,
                          sortAction: _sortAction,
                          onOpen: _openServer,
                          onSplitServer: (spi) =>
                              _splitWithSource(ServerSource(spi), WsAxis.row),
                          onSplitServerDown: (spi) =>
                              _splitWithSource(ServerSource(spi), WsAxis.col),
                          onSplitTab: (tabId, spi) => _splitWithSource(
                            ServerSource(spi),
                            WsAxis.row,
                            targetTabId: tabId,
                          ),
                          onLocal: () => _open(const LocalSource()),
                          onSplitLocal: () =>
                              _splitWithSource(const LocalSource(), WsAxis.row),
                          onRootfsOpen: _openRootfs,
                          onRootfsAdd: _addRootfs,
                          onRootfsRemove: _removeRootfs,
                          onEdit: (spi) => ServerEditPage.route.go(
                            context,
                            args: ServerEditArgs(spi),
                          ),
                          onSelect: _selectSessionTab,
                          onJumpToServer: _jumpToServer,
                          onCloseId: _confirmCloseById,
                          onDuplicate: (spi) =>
                              _openServer(spi, skipAutoTmux: true),
                          isFloating: _isTabFloating,
                          onFloatTab: _toggleFloatTab,
                          onMoveTab: _moveTabToWorkspace,
                        ),
                        child: tabsView,
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: appBar,
              ),
            ],
          ),
        );
      },
    );
  }

  PreferredSizeWidget get _narrowLaunchpadBar => _PhoneLaunchpadBar(
    sessions: _sessions,
    sortVersion: _sortListenable,
    search: _search,
    onOpenDeck: _showLiveSessionDeck,
    sortAction: _sortAction,
    searchAction: _searchAction,
    settingsAction: _settingsAction,
  );

  Future<void> _showLiveSessionDeck() async {
    if (_sessions.tabs.isEmpty) return;
    final state = ref.read(serversProvider);
    final orderedIds = ServerPickerSortPref.ssh.read().apply(
      state.serverOrder,
      state.servers,
    );
    final servers = [for (final id in orderedIds) ?state.servers[id]];

    final result = await _showLiveSessionDeckSheet(
      context,
      sessions: _sessions,
      recentServers: servers,
    );
    if (result == null || !mounted) return;
    if (result.openLaunchpad) {
      _selectSessionTab(0);
    } else if (result.openLocal) {
      _open(const LocalSource());
    } else if (result.openServer case final spi?) {
      _openServer(spi);
    } else if (result.tabId case final id?) {
      if (result.close) {
        await _confirmCloseById(id);
      } else {
        _reveal(id);
      }
    }
  }

  Future<void> _openQuickSwitcher() async {
    final state = ref.read(serversProvider);
    final orderedIds = ServerPickerSortPref.ssh.read().apply(
      state.serverOrder,
      state.servers,
    );
    final servers = [for (final id in orderedIds) ?state.servers[id]];
    final snippets = ref.read(snippetProvider).snippets;
    final current = _sessions.current;
    final originTabId = current?.id;
    final originPaneId = current?.data.focusedPaneId;
    final canSplit =
        current != null && current.data.paneCount < kMaxTerminalPanesPerTab;

    final action = await _showTerminalQuickSwitcherSheet(
      context,
      sessions: _sessions,
      servers: servers,
      snippets: snippets,
      canSplit: canSplit,
    );
    if (action == null || !mounted) return;
    switch (action) {
      case _QuickSelectTab(:final tabId):
        _reveal(tabId);
      case _QuickOpenServer(:final spi, :final split):
        if (split) {
          _splitWithSource(ServerSource(spi), WsAxis.row);
        } else {
          _openServer(spi);
        }
      case _QuickOpenLocal(:final split):
        if (split) {
          _splitWithSource(const LocalSource(), WsAxis.row);
        } else {
          _open(const LocalSource());
        }
      case _QuickRunSnippet(:final snippet):
        if (originTabId != null && originPaneId != null) {
          unawaited(
            _runSnippetInTab(
              snippet,
              originTabId: originTabId,
              originPaneId: originPaneId,
            ),
          );
        }
    }
  }
}

/// Opening, splitting, and closing terminals.
extension _Sessions on _SSHTabPageState {
  _SshPane _createPane({
    required TerminalSource source,
    required String Function() tabIdOf,
    Snippet? snippet,
    TerminalSession? session,
    bool skipAutoTmux = false,
  }) {
    final paneId = 'pane-${++_paneSeq}';
    final key = GlobalKey<SSHPageState>(debugLabel: '${source.label}-$paneId');
    final live = _SafeValueNotifier<TerminalSession?>(session);
    final lifecycle = _SafeValueNotifier<TermSessionLifecycle>((
      status: session != null
          ? TermSessionStatus.connected
          : TermSessionStatus.connecting,
      handOffReady: session?.foreground != null,
    ));
    final focusNode = FocusNode(debugLabel: 'term-pane-$paneId');
    final visible = ValueNotifier<bool>(true);

    return _SshPane(
      id: paneId,
      name: source.label,
      pageKey: key,
      session: live,
      lifecycle: lifecycle,
      focusNode: focusNode,
      visible: visible,
      page: SSHPage(
        key: key,
        args: SshPageArgs(
          source: source,
          initSnippet: snippet,
          session: session,
          skipAutoTmux: skipAutoTmux,
          onSession: (s) {
            live.updateIfOpen(s);
            _syncBroadcastMirror();
          },
          onLifecycleChanged: (next) {
            lifecycle.updateIfOpen(next);
            _syncBroadcastMirror();
          },
          onReveal: () {
            final id = tabIdOf();
            _reveal(id);
            final tab = _sessions.byId(id);
            tab?.data.focusPane(paneId);
            _focusActivePane();
          },
          notFromTab: false,
          onSessionEnd: () => _closePaneImmediately(tabIdOf(), paneId),
          focusNode: focusNode,
          visibleListenable: visible,
        ),
      ),
    );
  }

  /// Opens a shell on [spi] in a new terminal tab.
  void _openServer(
    Spi spi, {
    Snippet? snippet,
    TerminalSession? session,
    bool skipAutoTmux = false,
  }) => _open(
    ServerSource(spi),
    snippet: snippet,
    session: session,
    skipAutoTmux: skipAutoTmux,
  );

  /// Opens a shell wherever [source] says in a new tab.
  void _open(
    TerminalSource source, {
    Snippet? snippet,
    TerminalSession? session,
    bool skipAutoTmux = false,
  }) {
    late final String tabId;
    final tab = _sessions.add(
      preferred: source.label,
      build: (name, focus, visible) {
        final pane = _createPane(
          source: source,
          tabIdOf: () => tabId,
          snippet: snippet,
          session: session,
          skipAutoTmux: skipAutoTmux,
        );
        return _SshTabGroup(initialPane: pane, tabVisible: visible);
      },
    );
    tabId = tab.id;
    _reveal(tabId, forceFocus: true);
    _syncBroadcastMirror();
    _focusActivePane();
  }

  /// Splits the active tab's focused pane with a duplicate shell of the same
  /// source, or opens the first server if on Launchpad.
  void _splitCurrent(WsAxis axis) {
    final current = _sessions.current;
    if (current == null) {
      final state = ref.read(serversProvider);
      final firstId = state.serverOrder.firstOrNull;
      final firstSpi = firstId == null ? null : state.servers[firstId];
      if (firstSpi != null) {
        _openServer(firstSpi);
      } else if (LocalShellBackend.isSupported) {
        _open(const LocalSource());
      }
      return;
    }
    _splitWithSource(
      current.data.focusedPane.source,
      axis,
      skipAutoTmux: true,
    );
  }

  /// Opens the global server picker sheet (plus local/Linux targets) so the
  /// user can split any server or local shell along [axis].
  Future<void> _pickAndSplit(WsAxis axis) async {
    final current = _sessions.current;
    if (current != null && current.data.paneCount >= kMaxTerminalPanesPerTab) {
      Toast.show(l10n.workspacePaneCount(kMaxTerminalPanesPerTab));
      return;
    }
    final currentSource = current?.data.focusedPane.source;
    final currentServerId = currentSource is ServerSource
        ? currentSource.spi.id
        : null;
    final extras = <ServerPickerExtra<TerminalSource>>[
      if (LocalShellBackend.isSupported)
        ServerPickerExtra<TerminalSource>(
          icon: Icons.terminal,
          title: libL10n.device,
          subtitle: _shortShellLabel(LocalShellBackend.shellPath),
          value: const LocalSource(),
          selected: currentSource is LocalSource && !currentSource.rootfs,
        ),
      if (Rootfs.isAvailable)
        for (final profile in Rootfs.profiles)
          ServerPickerExtra<TerminalSource>(
            icon: Icons.memory,
            title: profile.label,
            subtitle: _describeRootfs(profile),
            value: LocalSource(rootfs: true, profileId: profile.id),
            selected:
                currentSource is LocalSource &&
                currentSource.rootfs &&
                currentSource.profileId == profile.id,
          ),
    ];

    final pick = await pickServerOr<TerminalSource>(
      context,
      title: axis == WsAxis.row
          ? l10n.workspaceSplitRight
          : l10n.workspaceSplitDown,
      selectedId: currentServerId,
      initialTag: _tag.value,
      extras: extras,
    );
    if (pick == null || !mounted) return;
    final TerminalSource source = switch (pick) {
      PickedServer(:final spi) => ServerSource(spi),
      PickedExtra(:final value) => value,
    };
    _splitWithSource(
      source,
      axis,
      skipAutoTmux: source == currentSource,
    );
  }

  /// Splits [source] into [targetTabId] (or the active tab) along [axis], or
  /// opens a new tab when no target tab is available.
  void _splitWithSource(
    TerminalSource source,
    WsAxis axis, {
    String? targetTabId,
    bool skipAutoTmux = false,
  }) {
    final target = targetTabId != null
        ? _sessions.byId(targetTabId)
        : _sessions.current;
    if (target == null) {
      _open(source, skipAutoTmux: skipAutoTmux);
      return;
    }
    if (target.data.paneCount >= kMaxTerminalPanesPerTab) {
      Toast.show(l10n.workspacePaneCount(kMaxTerminalPanesPerTab));
      return;
    }
    // Avoid attaching two split panes of the same host to the exact same tmux
    // session when auto-tmux is enabled.
    final serverId = source is ServerSource ? source.spi.id : null;
    final alreadyOpenOnHost =
        serverId != null &&
        _sessions.tabs.any(
          (t) => t.data.panes.values.any(
            (p) => p.spi?.id == serverId && p.isLive,
          ),
        );
    final pane = _createPane(
      source: source,
      tabIdOf: () => target.id,
      skipAutoTmux: skipAutoTmux || alreadyOpenOnHost,
    );
    target.data.splitFocused(pane, axis);
    _reveal(target.id);
    _syncBroadcastMirror();
    _focusActivePane();
  }

  void _jumpToServer(String serverId) {
    final loc = _sessions.firstLocationForServer(serverId);
    if (loc == null) return;
    final hadFocus =
        _sessions.current?.data.focusedPane.focusNode.hasFocus ?? false;
    final tab = _sessions.tabs.elementAtOrNull(loc.index - 1);
    tab?.data.focusPane(loc.paneId);
    _selectSessionTab(loc.index);
    if (hadFocus) {
      final target = _sessions.current?.data.focusedPane;
      if (target != null &&
          target.focusNode.context != null &&
          !target.focusNode.hasFocus) {
        target.focusNode.requestFocus();
      }
    }
    _syncBroadcastMirror();
  }

  void _openRootfs(String profileId) =>
      _open(LocalSource(rootfs: true, profileId: profileId));

  void _addRootfs() {
    SettingsSectionPage.route.go(
      context,
      SettingsSection.linux,
      target: NavTarget.root,
    );
  }

  Future<void> _removeRootfs(LinuxProfile target) async {
    await removeRootfs(context, profile: target);
  }

  Future<void> _confirmCloseById(String id) async {
    final tab = _sessions.byId(id);
    if (tab == null) return;

    final confirm = await contextSafe?.showSheet(
      title: libL10n.attention,
      child: Text(
        '${libL10n.close} ${libL10n.terminal}(${tab.data.displayTitle}) ?',
      ),
      actions: Btnx.okReds,
    );
    if (confirm != true || !mounted) return;
    FocusScope.of(context).unfocus();
    _closeTab(id);
  }

  Future<void> _confirmClosePane(String tabId, String paneId) async {
    final tab = _sessions.byId(tabId);
    if (tab == null || !tab.data.panes.containsKey(paneId)) return;
    if (tab.data.paneCount <= 1) {
      await _confirmCloseById(tabId);
      return;
    }
    final pane = tab.data.panes[paneId]!;
    final confirm = await contextSafe?.showSheet(
      title: libL10n.attention,
      child: Text('${libL10n.close} ${libL10n.terminal}(${pane.name}) ?'),
      actions: Btnx.okReds,
    );
    if (confirm != true || !mounted) return;
    _closePaneImmediately(tabId, paneId);
  }

  void _closePaneImmediately(String tabId, String paneId) {
    final tab = _sessions.byId(tabId);
    // Verify `paneId` is still present before deciding whether to close the
    // whole tab, so a stale confirmation for a pane that already exited never
    // closes a surviving sibling pane.
    if (tab == null || !tab.data.panes.containsKey(paneId)) return;
    if (tab.data.paneCount <= 1) {
      _closeTab(tabId);
      return;
    }
    final removed = tab.data.removePane(paneId);
    if (removed == null) return;
    final held = removed.held;
    _syncBroadcastMirror();
    _focusActivePane();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      held?.close();
      removed.disposeResources();
    });
  }

  void _drainRequests() {
    final pending = ref.read(terminalRequestsProvider);
    if (pending.isEmpty) return;
    ref.read(terminalRequestsProvider.notifier).clear();
    for (final request in pending) {
      _openServer(
        request.spi,
        snippet: request.snippet,
        session: request.session,
      );
    }
  }

  void _reveal(String id, {bool forceFocus = false}) {
    if (!mounted) return;
    final at = _sessions.tabs.indexWhere((tab) => tab.id == id);
    if (at >= 0) _selectSessionTab(at + 1, forceFocus: forceFocus);
  }

  void _closeTab(String id) {
    final tab = _sessions.byId(id);
    if (tab == null) return;
    final held = tab.data.allHeldSessions;
    tab.data.detachVisibility();
    _sessions.remove(id);
    _syncBroadcastMirror();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final session in held) {
        session.close();
      }
      tab.data.disposeResources();
    });
  }
}

/// Toolbar, broadcast, and overflow actions.
extension _Actions on _SSHTabPageState {
  void _drainCloseAll() {
    if (!ref.read(terminalCloseAllRequestProvider)) return;
    ref.read(terminalCloseAllRequestProvider.notifier).done();

    final ids = [for (final tab in _sessions.tabs) tab.id];
    if (ids.isEmpty) return;
    if (mounted) FocusScope.of(context).unfocus();
    for (final id in ids) {
      _closeTab(id);
    }
  }

  void _toggleBroadcast() {
    final current = _sessions.current;
    if (current == null) return;
    if (!current.data.isMultiPane) {
      _splitCurrent(WsAxis.row);
      if (current.data.isMultiPane && !current.data.broadcast) {
        current.data.toggleBroadcast();
      }
    } else {
      current.data.toggleBroadcast();
    }
    _syncBroadcastMirror();
    Toast.show(
      current.data.broadcast
          ? l10n.workspaceSyncOnToast
          : l10n.workspaceSyncOffToast,
    );
  }

  void _toggleMetricsBar() {
    final prop = Stores.setting.termMetricsBar;
    prop.put(!prop.fetch());
  }

  Future<void> _pickAndRunSnippet() async {
    final current = _sessions.current;
    if (current == null) return;
    final originTabId = current.id;
    final originPaneId = current.data.focusedPaneId;
    final broadcasting = current.data.broadcast && current.data.isMultiPane;
    final allowServerMacros = broadcasting
        ? current.data.orderedPanes.any(
            (p) => p.broadcastIncluded && p.isLive && p.spi != null,
          )
        : current.data.focusedPane.spi != null;
    final hasEligible = ref
        .read(snippetProvider.select((p) => p.snippets))
        .any((e) => allowServerMacros || !e.needsServer);
    if (!hasEligible) {
      Toast.show(libL10n.empty);
      return;
    }
    final selected = await pickSnippet(
      context,
      allowServerMacros: allowServerMacros,
    );
    if (selected == null || !mounted) return;
    await _runSnippetInTab(
      selected,
      originTabId: originTabId,
      originPaneId: originPaneId,
    );
  }

  Future<void> _runSnippetInTab(
    Snippet snippet, {
    required String originTabId,
    required String originPaneId,
  }) async {
    final targetTab = _sessions.byId(originTabId);
    if (targetTab == null) return;
    final group = targetTab.data;
    final originPane = group.panes[originPaneId];
    if (originPane == null) return;
    final broadcasting = group.broadcast && group.isMultiPane;
    final targets = broadcasting
        ? [
            for (final p in group.orderedPanes)
              if (p.broadcastIncluded &&
                  p.isLive &&
                  (!snippet.needsServer || p.spi != null))
                p,
          ]
        : [
            if (!snippet.needsServer || originPane.spi != null) originPane,
          ];
    if (targets.isEmpty) return;

    await Future.wait([
      for (final pane in targets)
        if (pane.pageKey.currentState case final state?)
          state.runSnippet(
            snippet,
            isolateBroadcast: broadcasting,
            restoreFocus: false,
          ),
    ]);
    _focusActivePane(expectTabId: originTabId, expectPaneId: originPaneId);
  }

  List<ContextMenuAction> _sessionOverflowMenu(
    SessionTab<_SshTabGroup> tab, {
    required bool wide,
    required bool compactTools,
    required bool includeTextView,
  }) {
    final group = tab.data;
    final pane = group.focusedPane;
    final args = pane.page.args;
    final spi = args.spi;
    final pageState = pane.pageKey.currentState;
    final canMove = pane.isReadyForHandOff;
    final canTmux = pageState?.canTmux ?? false;
    final canSplit = group.paneCount < kMaxTerminalPanesPerTab;

    return [
      if (args.canReconnect)
        ContextMenuAction(
          icon: Icons.refresh,
          text: l10n.reconnect,
          onTap: () => pane.pageKey.currentState?.reconnect(),
        ),
      if (canTmux)
        ContextMenuAction(
          icon: Icons.window,
          text: 'tmux',
          onTap: () => pane.pageKey.currentState?.showTmuxSwitcher(),
        ),
      if (wide && compactTools) ...[
        if (canSplit)
          ContextMenuAction(
            icon: Icons.horizontal_split_outlined,
            text: l10n.workspaceSplitDown,
            onTap: () => _pickAndSplit(WsAxis.col),
          ),
        ContextMenuAction(
          icon: Icons.code,
          text: libL10n.snippet,
          onTap: _pickAndRunSnippet,
        ),
      ],
      if (!wide || compactTools)
        ContextMenuAction(
          icon: Icons.monitor_heart_outlined,
          text: l10n.termMetricsBar,
          onTap: _toggleMetricsBar,
        ),
      if (!wide && group.isMultiPane)
        ContextMenuAction(
          icon: Icons.podcasts,
          text: group.broadcast
              ? l10n.workspaceSyncOff
              : l10n.workspaceSyncOn,
          onTap: _toggleBroadcast,
        ),
      if (includeTextView) _textViewMenuItemFor(pane),
      ContextMenuAction(
        icon: _isTabFloating(tab)
            ? Icons.picture_in_picture_alt
            : Icons.picture_in_picture_alt_outlined,
        text: _isTabFloating(tab) ? l10n.floatReturnToTab : l10n.floatOverTabs,
        onTap: () => _toggleFloatTab(tab),
      ),
      if (spi != null)
        ContextMenuAction(
          icon: Icons.space_dashboard_outlined,
          text: l10n.workspaceMoveTo,
          enabled: canMove,
          onTap: () => _moveTabToWorkspace(tab),
        ),
      ContextMenuAction(
        icon: Icons.settings_outlined,
        text: libL10n.setting,
        onTap: () => SettingsSectionPage.route.go(
          context,
          SettingsSection.ssh,
          target: NavTarget.root,
        ),
      ),
      if (!wide && group.isMultiPane)
        ContextMenuAction(
          icon: Icons.close_fullscreen,
          text: l10n.workspaceClosePane,
          destructive: true,
          onTap: () => _confirmClosePane(tab.id, pane.id),
        ),
      ContextMenuAction(
        icon: Icons.close,
        text: libL10n.close,
        destructive: true,
        onTap: () => _confirmCloseById(tab.id),
      ),
    ];
  }

  bool _isTabFloating(SessionTab<_SshTabGroup> tab) {
    final session = tab.data.focusedPane.held;
    return session != null && identical(_floating.value, session);
  }

  void _toggleFloatTab(SessionTab<_SshTabGroup> tab) {
    final pane = tab.data.focusedPane;
    final state = pane.pageKey.currentState;
    if (state == null) return;

    final shell = ref.read(terminalShellProvider.notifier);
    if (shell.isFloating(state.session)) {
      shell.hide();
      _reveal(tab.id);
      return;
    }
    shell.float(state.session, title: pane.name);
  }

  Future<void> _moveTabToWorkspace(SessionTab<_SshTabGroup> tab) async {
    final pane = tab.data.focusedPane;
    final state = pane.pageKey.currentState;
    final spi = pane.spi;
    if (state == null || spi == null || !state.isReadyForHandOff) return;
    final workspaces = ref.read(workspacesProvider).all;
    final target = await showRowsSheet<String>(
      context,
      title: l10n.workspaceMoveTo,
      rows: (ctx) => [
        for (final ws in workspaces)
          SheetChoiceTile(
            icon: Icons.space_dashboard_outlined,
            title: ws.name,
            subtitle: l10n.workspaceIntoFocused,
            selected: false,
            onTap: () => ctx.popSheet(ws.id),
          ),
        SheetChoiceTile(
          icon: Icons.add,
          title: l10n.workspaceNew,
          selected: false,
          onTap: () => ctx.popSheet(''),
        ),
      ],
    );
    if (target == null || !mounted) return;
    final liveState = pane.pageKey.currentState;
    if (_sessions.byId(tab.id) == null ||
        liveState == null ||
        !liveState.mounted ||
        !liveState.isReadyForHandOff) {
      return;
    }
    final session = liveState.handOff();
    final notifier = ref.read(workspacesProvider.notifier);
    notifier.adoptSession(target.isEmpty ? null : target, spi.id, session);
    if (tab.data.paneCount <= 1) {
      tab.data.detachVisibility();
      _sessions.remove(tab.id);
      _syncBroadcastMirror();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        tab.data.disposeResources();
      });
    } else {
      final removed = tab.data.removePane(pane.id);
      _syncBroadcastMirror();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        removed?.disposeResources();
      });
    }
    ref.read(homeTabRequestProvider.notifier).go(AppTab.workspace);
    Toast.show(
      l10n.workspaceMoved(spi.name, ref.read(workspacesProvider).current.name),
    );
  }

  ContextMenuAction _textViewMenuItemFor(_SshPane pane) => ContextMenuAction(
    icon: Icons.article_outlined,
    text: l10n.termTextView,
    onTap: () => pane.pageKey.currentState?.openTextView(),
  );

  BarAction get _sortAction =>
      ServerPickerSortPref.ssh.barAction(listenable: _sortListenable);

  BarAction get _searchAction => BarAction(
    icon: Icons.search,
    label: libL10n.search,
    onTap: _search.start,
  );

  BarAction get _settingsAction => BarAction(
    key: const ValueKey('terminal-settings'),
    icon: Icons.settings_outlined,
    label: libL10n.setting,
    onTap: () => SettingsSectionPage.route.go(
      context,
      SettingsSection.ssh,
      target: NavTarget.root,
    ),
  );
}
