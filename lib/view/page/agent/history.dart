import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show Chats, ChatMeta, Llm, LlmStores;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/monitor/http_agent.dart';
import 'package:server_box/data/model/server/monitor/monitor_agent.dart';
import 'package:server_box/data/provider/ai/agent_chat_archive.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/ai/remote_agent.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/view/page/agent/activity.dart';
import 'package:server_box/view/page/setting/app_page.dart';

/// Opens [scope]'s chat list as a sheet, for the layouts too narrow to give it
/// a column of its own.
Future<void> showAgentHistorySheet(BuildContext context, {String? scope}) {
  return showResizableSheet<void>(
    context,
    sheetAnimationStyle: agentSheetAnimation,
    builder: (_) => AgentHistoryPanel(inSheet: true, scope: scope),
  );
}

/// How the Agent's sheets arrive and leave.
///
/// Material's default for a modal sheet is one curve used in both directions,
/// which on the way out reads as the sheet being dropped. The rest of the
/// Agent's motion — the floating shell's reveal, its expand — is
/// `easeOutCubic` opening and `easeIn` closing, on the reasoning that opening
/// presents something and closing acknowledges it.
const agentSheetAnimation = AnimationStyle(
  curve: Curves.easeOutCubic,
  duration: Durations.medium2,
  reverseCurve: Curves.easeIn,
  reverseDuration: Durations.short4,
);

/// The Agent's settings, from the history list and from a one-column bar.
BarAction agentSettingsAction(BuildContext context) => BarAction(
  key: const ValueKey('agent-settings'),
  icon: Icons.settings_outlined,
  label: libL10n.setting,
  onTap: () => SettingsSectionPage.route.go(
    context,
    SettingsSection.ai,
    target: NavTarget.root,
  ),
);

const _unset = Object();

final _agentHistorySearchProvider = NotifierProvider.autoDispose
    .family<_AgentHistorySearchNotifier, _AgentHistorySearchState, Object>(
      _AgentHistorySearchNotifier.new,
    );

final class _AgentHistorySearchState {
  const _AgentHistorySearchState({
    this.found,
    this.remoteFound,
    this.searching = false,
  });

  /// The chats whose conversation mentions what was typed, as the search
  /// last answered; null while nothing is typed.
  final Set<String>? found;

  /// Per server, its tasks that match what was typed paired with the answering
  /// agent's endpoint identities, as the agents last answered; null while
  /// nothing is typed or before they have.
  final Map<String, RemoteTaskHits>? remoteFound;

  /// The servers are being searched for what was typed.
  final bool searching;

  _AgentHistorySearchState copyWith({
    Object? found = _unset,
    Object? remoteFound = _unset,
    bool? searching,
  }) => _AgentHistorySearchState(
    found: identical(found, _unset) ? this.found : found as Set<String>?,
    remoteFound: identical(remoteFound, _unset)
        ? this.remoteFound
        : remoteFound as Map<String, RemoteTaskHits>?,
    searching: searching ?? this.searching,
  );
}

final class _AgentHistorySearchNotifier
    extends Notifier<_AgentHistorySearchState> {
  _AgentHistorySearchNotifier(this.key);

  final Object key;
  var _query = 0;

  static const _typingPause = Duration(milliseconds: 300);

  @override
  _AgentHistorySearchState build() => const _AgentHistorySearchState();

  /// Asks the chats themselves, not only their titles: what a conversation was
  /// about is usually in it rather than in its name.
  Future<void> search({required String needle, required String? scope}) async {
    final query = ++_query;
    if (needle.isEmpty) {
      state = const _AgentHistorySearchState();
      return;
    }
    bool current() => ref.mounted && query == _query;
    // Until a server answers, its tasks are matched by their titles.
    state = state.copyWith(remoteFound: null, searching: scope == null);
    if (scope == null) unawaited(_searchRemote(needle, current));
    try {
      final hits = await _searchLocal(needle, scope);
      if (current()) state = state.copyWith(found: {for (final m in hits) m.id});
    } catch (e, s) {
      Loggers.app.warning('Search Agent chats', e, s);
    }
  }

  /// Asks each server once the typing has paused, and shows what each finds as
  /// it answers: one that is off takes as long as its connection may.
  Future<void> _searchRemote(String needle, bool Function() current) async {
    await Future<void>.delayed(_typingPause);
    if (!current()) return;
    await ref.read(remoteAgentTasksProvider.notifier).search(
      needle,
      onAnswer: (serverId, hits) {
        if (current()) state = state.copyWith(remoteFound: {...?state.remoteFound, serverId: hits});
      },
    );
    if (current()) state = state.copyWith(searching: false);
  }

  /// Every local scope the list is showing, with one session scan across all
  /// scopes when viewing the app-wide Agent.
  static Future<List<ChatMeta>> _searchLocal(
    String needle,
    String? scope,
  ) async {
    if (scope != null) return Chats.search(needle, scope: scope);
    final q = needle.toLowerCase();
    final hits = await Llm.sessionsContaining(needle);
    return [
      for (final m in LlmStores.chat.all(anyScope: true))
        if ((m.title?.toLowerCase().contains(q) ?? false) ||
            hits.contains(m.id))
          m,
    ];
  }
}

/// The Agent's chats, as a sheet you opened or as the column that is always
/// beside the page — see [AgentChats].
///
/// A terminal's list ([scope] set) is only that server's. The app-wide Agent
/// (a null [scope]) lists every local chat, terminal ones included, and the
/// servers' remote tasks.
///
/// [inSheet] is the difference between the two: a sheet is done once you have
/// picked something from it, so picking closes it. The column stays.
class AgentHistoryPanel extends ConsumerStatefulWidget {
  const AgentHistoryPanel({super.key, required this.inSheet, this.scope});

  final bool inSheet;
  final String? scope;

  static final _windowsReservedFileName = RegExp(
    r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$',
    caseSensitive: false,
  );

  /// Sanitizes an exported conversation filename across platforms, including
  /// Windows reserved device names (checked against the first dot-separated
  /// segment).
  @visibleForTesting
  static String exportFileName(String name, String ext) {
    final cleaned = name
        .trim()
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
        .replaceAll(RegExp(r'^\.+'), '')
        .replaceAll(RegExp(r'[\s.]+$'), '')
        .trim();
    var stem = cleaned.isEmpty
        ? 'conversation'
        : String.fromCharCodes(cleaned.runes.take(60))
            .replaceAll(RegExp(r'[\s.]+$'), '');
    final firstSegment = stem.split('.').first.trimRight();
    if (stem.isEmpty || _windowsReservedFileName.hasMatch(firstSegment)) {
      stem = 'conversation';
    }
    return '$stem.$ext';
  }

  @override
  ConsumerState<AgentHistoryPanel> createState() => _AgentHistoryPanelState();
}

class _AgentHistoryPanelState extends ConsumerState<AgentHistoryPanel> {
  final _stateKey = Object();

  /// The rail's search: what is typed, and whether the row is a field at all.
  final _search = InlineSearchController();

  /// Rows the panel's list has held: one it had not arrives with a motion,
  /// unless it is part of what the panel opened with. Kept by what the list
  /// holds rather than what was drawn, so scrolling to a row is no arrival.
  final _known = <String>{};
  final _arriving = <String>{};
  bool _primed = false;
  bool _primeScheduled = false;
  bool _clearArrivingScheduled = false;
  bool _loadMoreCheckScheduled = false;
  int _generation = 0;

  late Listenable _listenable;
  late final ProviderSubscription<_AgentHistorySearchState> _searchSub;
  String? _untitledTitle;
  ScrollMetrics? _lastScrollMetrics;
  Map<String, String> _lastMore = const {};
  List<String> _lastUnread = const [];

  static const _loadMoreThreshold = 250.0;

  /// Shared across sidebar and sheet instances so concurrent imports or exports
  /// cannot overlap from two open history panels.
  static var _transferring = false;

  String? get _scope => widget.scope;

  /// Only the app-wide Agent lists the servers' tasks: a terminal's chats are
  /// about that terminal.
  bool get _withRemote => _scope == null;

  String _titleOf(ChatMeta chat) => switch (chat.title) {
    final t? when t.isNotEmpty => t,
    _ => context.l10n.askAiUntitledConversation,
  };

  /// The app-wide list includes every local scope; a terminal's is its own.
  List<ChatMeta> _localChats() => LlmStores.chat.all(scope: _scope, anyScope: _scope == null);

  /// Where a terminal chat lives when shown in the app-wide list.
  /// Null in a single-terminal panel (redundant there) and for app-wide chats.
  String? _sourceOf(ChatMeta chat) {
    if (_scope != null) return null;
    final id = AgentScope.terminalServerOf(chat);
    if (id == null) return null;
    return Stores.server.fetchOneRaw(id)?.name ??
        LocalSource.labelOfId(id) ??
        TerminalHosts.of(id)?.serverName ??
        context.l10n.agentSshTerminal;
  }

  bool _running(ChatMeta chat) => Chats.openOf(chat.id)?.running.value ?? false;

  Listenable _buildListenable() => Listenable.merge([
    LlmStores.chat.changes,
    AgentChats.of(_scope),
    _search,
    Chats.openChanges,
    Chats.runningChanges,
    if (_withRemote) AgentHistorySource.shown,
  ]);

  RemoteAgentTasksState? _currentRemote() =>
      _withRemote ? ref.read(remoteAgentTasksProvider) : null;

  @override
  void initState() {
    super.initState();
    _search.addListener(_searchChanged);
    final remote = _currentRemote();
    _lastMore = remote?.more ?? const {};
    _listenable = _buildListenable();
    _listenable.addListener(_onSourcesChanged);
    _searchSub = ref.listenManual(
      _agentHistorySearchProvider(_stateKey),
      (_, next) => _syncRows(next, remote: _currentRemote()),
    );
    _syncRows(const _AgentHistorySearchState(), remote: remote);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _untitledTitle = context.l10n.askAiUntitledConversation;
  }

  @override
  void didUpdateWidget(covariant AgentHistoryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scope == widget.scope) return;
    _listenable.removeListener(_onSourcesChanged);
    _listenable = _buildListenable();
    _listenable.addListener(_onSourcesChanged);
    _generation++;
    _known.clear();
    _arriving.clear();
    _primed = false;
    _primeScheduled = false;
    _clearArrivingScheduled = false;
    _loadMoreCheckScheduled = false;
    _lastScrollMetrics = null;
    final remote = _currentRemote();
    _lastMore = remote?.more ?? const {};
    _lastUnread = const [];
    if (_search.needle.isNotEmpty) {
      final gen = _generation;
      scheduleMicrotask(() {
        if (!mounted || _generation != gen) return;
        _searchChanged();
      });
      _syncRows(const _AgentHistorySearchState(), remote: remote);
    } else {
      _syncRows(ref.read(_agentHistorySearchProvider(_stateKey)), remote: remote);
    }
  }

  @override
  void dispose() {
    _generation++;
    _searchSub.close();
    _listenable.removeListener(_onSourcesChanged);
    _search.removeListener(_searchChanged);
    _search.dispose();
    super.dispose();
  }

  void _onSourcesChanged() {
    if (!mounted) return;
    _syncRows(
      ref.read(_agentHistorySearchProvider(_stateKey)),
      remote: _currentRemote(),
    );
  }

  void _syncRows(
    _AgentHistorySearchState searchState, {
    required RemoteAgentTasksState? remote,
  }) {
    final view = _computeVisibleRows(
      searchState,
      remote: remote,
      untitledTitle: _untitledTitle,
    );
    var arrived = false;
    for (final row in view.rows) {
      if (_known.add(row.key) && _primed) {
        _arriving.add(row.key);
        arrived = true;
      }
    }
    // Only what arrives on screen moves: one below the fold is simply
    // there when it is scrolled to.
    if (arrived && !_clearArrivingScheduled) {
      _clearArrivingScheduled = true;
      final gen = _generation;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _generation != gen) return;
        _clearArrivingScheduled = false;
        _arriving.clear();
      });
    }
    // What the panel opened with is there: from now on a row is new.
    if (!_primed && view.rows.isNotEmpty && !_primeScheduled) {
      _primeScheduled = true;
      final gen = _generation;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _generation != gen) return;
        _primeScheduled = false;
        _primed = true;
      });
    }
    if (remote != null) {
      final moreNow = remote.more;
      final moreChanged = !identical(_lastMore, moreNow);
      final unreadChanged = !listEquals(_lastUnread, view.unread);
      _lastMore = moreNow;
      _lastUnread = view.unread;
      if ((moreChanged || unreadChanged) && view.unread.isNotEmpty) {
        _scheduleLoadMoreCheck();
      }
    }
  }

  void _scheduleLoadMoreCheck() {
    if (_loadMoreCheckScheduled) return;
    _loadMoreCheckScheduled = true;
    final gen = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _generation != gen) return;
      scheduleMicrotask(() {
        if (!mounted || _generation != gen) return;
        _loadMoreCheckScheduled = false;
        _maybeLoadMore();
      });
    });
  }

  bool _onScrollNotification(Notification notification) {
    final ScrollMetrics? metrics = switch (notification) {
      ScrollNotification(:final metrics, :final depth) when depth == 0 => metrics,
      ScrollMetricsNotification(:final metrics, :final depth) when depth == 0 => metrics,
      _ => null,
    };
    if (metrics == null || metrics.axis != Axis.vertical) return false;
    _lastScrollMetrics = metrics;
    _maybeLoadMore(metrics);
    return false;
  }

  void _maybeLoadMore([ScrollMetrics? metrics]) {
    if (!_withRemote || _search.needle.isNotEmpty) return;
    final remote = ref.read(remoteAgentTasksProvider);
    if (remote.more.isEmpty) return;
    final current = metrics ?? _lastScrollMetrics;
    if (current == null || current.extentAfter > _loadMoreThreshold) return;
    final remoteServers = remote.servers;
    final source = _activeSource(_localChats(), remoteServers);
    final notifier = ref.read(remoteAgentTasksProvider.notifier);
    for (final id in _unreadRemoteServers(remoteServers, source, remote)) {
      unawaited(notifier.loadMore(id));
    }
  }

  void _searchChanged() {
    unawaited(
      ref
          .read(_agentHistorySearchProvider(_stateKey).notifier)
          .search(needle: _search.needle, scope: _scope),
    );
  }

  // ------------------------------------------------------------------ actions

  void _closeIfSheet() {
    if (widget.inSheet && mounted) Navigator.pop(context);
  }

  Future<void> _rename(ChatMeta chat) async {
    final title = chat.title ?? '';
    final controller = TextEditingController(text: title)
      ..selection = TextSelection(baseOffset: 0, extentOffset: title.length);
    // Disposed with the field, not when the dialog answers. See [DisposeWith].
    final next = await context.showSheet<String>(
      title: context.l10n.askAiRenameConversation,
      childBuilder: (dialogContext) => DisposeWith(
        notifiers: [controller],
        child: Input(
          controller: controller,
          autoFocus: true,
          onSubmitted: (value) => dialogContext.pop(value.trim()),
        ),
      ),
      actionsBuilder: (dialogContext) => [
        Btn.text(text: libL10n.cancel),
        Btn.text(
          text: libL10n.ok,
          onTap: () => dialogContext.pop(controller.text.trim()),
        ),
      ],
    );
    if (next == null || next.isEmpty || !mounted) return;
    Chats.rename(chat.id, next);
  }

  Future<void> _delete(ChatMeta chat) async {
    final confirmed = await context.showSheet<bool>(
      title: context.l10n.askAiDeleteConversationTitle,
      child: Text(context.l10n.askAiDeleteConversationTip),
      actionsBuilder: (dialogContext) => [
        Btn.cancel(),
        Btn.text(
          text: libL10n.delete,
          textStyle: UIs.textRed,
          onTap: () => dialogContext.pop(true),
        ),
      ],
    );
    if (confirmed != true || !mounted || _running(chat)) return;
    try {
      await AgentChats.delete(_scope, chat.id);
    } catch (e, s) {
      if (mounted) context.showErrSheet(e, s);
    }
  }

  Future<void> _deleteRemote(
    RemoteTaskRef taskRef,
    String title,
    String server, {
    required Set<String>? expectedAgent,
  }) async {
    if (expectedAgent == null) {
      if (mounted) Toast.show(context.l10n.agentRemoteGone);
      return;
    }
    final confirmed = await context.showSheet<bool>(
      title: context.l10n.askAiDeleteConversationTitle,
      child: Text(context.l10n.agentDeleteRemoteTip(server)),
      actionsBuilder: (dialogContext) => [
        Btn.cancel(),
        Btn.text(
          text: libL10n.delete,
          textStyle: UIs.textRed,
          onTap: () => dialogContext.pop(true),
        ),
      ],
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(remoteAgentTasksProvider.notifier).run(
        taskRef.serverId,
        (c) => c.agentDelete(taskRef.flowId),
        expectedAgentEndpoints: expectedAgent,
      );
    } on RemoteAgentSwitchedException {
      if (mounted) Toast.show(context.l10n.agentRemoteGone);
    } catch (e) {
      Toast.show('$e');
    }
  }

  Future<void> _stopRemote(
    RemoteTaskRef taskRef, {
    required Set<String>? expectedAgent,
  }) async {
    if (expectedAgent == null) {
      if (mounted) Toast.show(context.l10n.agentRemoteGone);
      return;
    }
    try {
      await ref.read(remoteAgentTasksProvider.notifier).run(
        taskRef.serverId,
        (c) => c.agentStop(taskRef.flowId),
        expectedAgentEndpoints: expectedAgent,
      );
    } on RemoteAgentSwitchedException {
      if (mounted) Toast.show(context.l10n.agentRemoteGone);
    } catch (e) {
      Toast.show('$e');
    }
  }

  List<ContextMenuAction> _sources(
    List<({String id, String name})> servers,
    String? activeSource,
  ) {
    ContextMenuAction item(String text, String? value) => ContextMenuAction(
      text: text,
      icon: activeSource == value ? Icons.check : null,
      onTap: () => AgentHistorySource.shown.value = value,
    );
    return [
      item(libL10n.all, null),
      item(context.l10n.agentThisDevice, AgentHistorySource.device),
      for (final s in servers) item(s.name, s.id),
    ];
  }

  Future<void> _clear() async {
    final all = _scope == null;
    final confirmed = await context.showSheet<bool>(
      title: all
          ? context.l10n.agentClearAllHistoryTitle
          : context.l10n.agentClearTerminalHistoryTitle,
      child: Text(
        all
            ? context.l10n.agentClearAllHistoryTip
            : context.l10n.agentClearTerminalHistoryTip,
      ),
      actionsBuilder: (dialogContext) => [
        Btn.cancel(),
        Btn.text(
          text: libL10n.clearHistory,
          textStyle: UIs.textRed,
          onTap: () => dialogContext.pop(true),
        ),
      ],
    );
    if (confirmed != true || !mounted) return;
    // Skip any chat that started running while the confirmation sheet was open,
    // and update selections once at the end to avoid opening intermediate chats.
    final ids = [
      for (final chat in _localChats())
        if (!_running(chat)) chat.id,
    ];
    try {
      await AgentChats.deleteMany(_scope, ids);
    } catch (e, s) {
      if (mounted) context.showErrSheet(e, s);
    }
  }

  // ---------------------------------------------------------- import / export

  String _fileName(String name, String ext) =>
      AgentHistoryPanel.exportFileName(name, ext);

  /// Writes [text] and shares it the way a server share does: the sheet on
  /// a phone, the file revealed on a desktop.
  Future<void> _shareFile(String name, String text) async {
    final dir = await Directory.systemTemp.createTemp('sbx-agent-');
    final file = File(dir.path.joinPath(name));
    var shared = false;
    try {
      await file.writeAsString(text);
      if (!mounted) return;
      await Pfs.sharePaths(paths: [file.path], title: name);
      shared = true;
    } catch (e, s) {
      Loggers.app.warning('Export Agent chat', e, s);
      if (mounted) context.showErrSheet(e, s, libL10n.share);
    } finally {
      if (isMobile || !shared) {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<void> _exportOne(ChatMeta chat, {required bool markdown}) async {
    if (_transferring) return;
    _transferring = true;
    final title = _titleOf(chat);
    try {
      if (markdown) {
        await _shareFile(
          _fileName(title, 'md'),
          '# $title\n\n${await AgentChatArchive.markdownOf(chat.id)}\n',
        );
      } else {
        final dumped = await AgentChatArchive.dump([chat]);
        await _shareFile(_fileName(title, 'json'), AgentChatArchive.encodePretty(dumped));
      }
    } catch (e, s) {
      Loggers.app.warning('Export Agent chat', e, s);
      if (mounted) context.showErrSheet(e, s, libL10n.share);
    } finally {
      _transferring = false;
    }
  }

  Future<void> _exportList(List<ChatMeta> chats, {required bool markdown}) async {
    if (chats.isEmpty || _transferring) return;
    _transferring = true;
    final items = [
      for (final chat in chats)
        (chat: chat, title: _titleOf(chat), source: _sourceOf(chat)),
    ];
    try {
      if (markdown) {
        final buf = StringBuffer();
        for (final item in items) {
          buf.writeln('# ${item.title}');
          if (item.source != null) buf.writeln(item.source);
          buf.writeln();
          buf.writeln(await AgentChatArchive.markdownOf(item.chat.id));
          buf.writeln();
        }
        await _shareFile(_fileName('agent-chats', 'md'), buf.toString());
      } else {
        final dumped = await AgentChatArchive.dump(chats);
        await _shareFile(_fileName('agent-chats', 'json'), AgentChatArchive.encodePretty(dumped));
      }
    } catch (e, s) {
      Loggers.app.warning('Export Agent chats', e, s);
      if (mounted) context.showErrSheet(e, s, libL10n.share);
    } finally {
      _transferring = false;
    }
  }

  Future<void> _exportAll() async {
    if (_transferring) return;
    final chats = LlmStores.chat.all(anyScope: true);
    if (chats.isEmpty) return;
    _transferring = true;
    try {
      final dumped = await AgentChatArchive.dump(chats);
      await _shareFile(_fileName('serverbox-agent-chats', 'json'), AgentChatArchive.encodePretty(dumped));
    } catch (e, s) {
      Loggers.app.warning('Export all Agent chats', e, s);
      if (mounted) context.showErrSheet(e, s, libL10n.share);
    } finally {
      _transferring = false;
    }
  }

  Future<void> _import() async {
    if (_transferring) return;
    _transferring = true;
    try {
      String? text;
      try {
        text = await Pfs.pickFileString();
      } catch (e, s) {
        Loggers.app.warning('Pick an Agent chat file', e, s);
        if (mounted) Toast.show(context.l10n.agentImportInvalid);
        return;
      }
      if (text == null || !mounted) return;
      if (text.trim().isEmpty) {
        Toast.show(context.l10n.agentImportInvalid);
        return;
      }
      late final List<AgentChatDump> chats;
      try {
        chats = AgentChatArchive.decode(text);
      } on FormatException {
        Toast.show(context.l10n.agentImportInvalid);
        return;
      }
      try {
        final result = await AgentChatArchive.import(chats);
        if (!mounted) return;
        final message = result.imported == 0
            ? context.l10n.agentImportNone
            : context.l10n.agentImportResult(result.imported, result.skipped);
        await context.showSheet(
          title: context.l10n.agentImport,
          child: Text(message),
          actions: [Btn.ok()],
        );
      } on AgentChatImportPartial catch (e) {
        // What landed before the failure stays written — each chat's rollback
        // is its own — so the error says how far the import got rather than
        // leaving the counts to be re-derived by importing again (which skips
        // what landed).
        Loggers.app.warning('Import Agent chats', e.cause, e.stackTrace);
        if (!mounted) return;
        final summary = context.l10n.agentImportResult(e.imported, e.skipped);
        await context.showSheet(
          title: context.l10n.agentImport,
          child: SelectableText('$summary\n${e.cause}'),
          actions: [
            Btn.text(
              text: libL10n.copy,
              onTap: () => Pfs.copy('$summary\n${e.cause}\n${e.stackTrace}'),
            ),
            Btn.ok(),
          ],
        );
      } catch (e, s) {
        Loggers.app.warning('Import Agent chats', e, s);
        if (mounted) context.showErrSheet(e, s, context.l10n.agentImport);
      }
    } finally {
      _transferring = false;
    }
  }

  /// When [source] is a server, its own terminal chats belong with its tasks.
  bool _localVisible(ChatMeta chat, String? source) {
    if (source == null || source == AgentHistorySource.device) return true;
    return AgentScope.terminalServerOf(chat) == source;
  }

  /// Active source filter, falling back to All when a previously selected
  /// server is no longer present in the list. Context-free so [initState] and
  /// lifecycle listeners share the same logic as [build].
  String? _activeSource(
    List<ChatMeta> chats,
    List<({String id, String name})> remoteServers,
  ) {
    final shown = AgentHistorySource.shown.value;
    if (shown == null || shown == AgentHistorySource.device) return shown;
    if (!_withRemote) return null;
    if (remoteServers.any((s) => s.id == shown)) return shown;
    if (chats.any((chat) => AgentScope.terminalServerOf(chat) == shown)) {
      return shown;
    }
    return null;
  }

  static bool _chatTitleMatches(
    ChatMeta chat,
    String needle,
    String? untitledTitle,
  ) {
    final title = switch (chat.title) {
      final t? when t.isNotEmpty => t,
      _ => untitledTitle,
    };
    return title != null && title.toLowerCase().contains(needle);
  }

  List<String> _unreadRemoteServers(
    List<({String id, String name})> remoteServers,
    String? source,
    RemoteAgentTasksState? remote,
  ) {
    if (remote == null || _search.needle.isNotEmpty) return const [];
    return [
      for (final server in remoteServers)
        if ((source == null || source == server.id) &&
            remote.more.containsKey(server.id))
          server.id,
    ];
  }

  /// Computes visible rows and unread remote server ids without touching
  /// [BuildContext], so [initState], listeners, and [build] stay consistent.
  ({
    List<ChatMeta> chats,
    List<({String id, String name})> remoteServers,
    String? source,
    List<_Row> rows,
    List<String> unread,
  })
  _computeVisibleRows(
    _AgentHistorySearchState searchState, {
    required RemoteAgentTasksState? remote,
    String? untitledTitle,
  }) {
    final chats = _localChats();
    final needle = _search.needle;
    final found = searchState.found;
    final remoteFound = searchState.remoteFound;
    final remoteServers = remote?.servers ?? const <({String id, String name})>[];
    final remoteNotifier = remote != null
        ? ref.read(remoteAgentTasksProvider.notifier)
        : null;
    final source = _activeSource(chats, remoteServers);
    final rows = <_Row>[
      for (final chat in chats)
        if (_localVisible(chat, source) &&
            (needle.isEmpty ||
                _chatTitleMatches(chat, needle, untitledTitle) ||
                (found?.contains(chat.id) ?? false)))
          _LocalRow(chat),
      for (final server in remoteServers)
        if (source == null || source == server.id)
          // Typed: what the agent found in all its tasks, once it has
          // answered; the pages read until then.
          ...switch (remoteFound?[server.id]) {
            final found? when needle.isNotEmpty => [
              for (final flow in found.flows)
                _RemoteRow(
                  server.id,
                  server.name,
                  flow,
                  found.agentEndpoints,
                ),
            ],
            _ => [
              for (final f in remote?.tasks[server.id] ??
                  const <MonitorAgentFlow>[])
                if (needle.isEmpty || f.title.toLowerCase().contains(needle))
                  _RemoteRow(
                    server.id,
                    server.name,
                    f,
                    remoteNotifier?.agentEndpointsOf(server.id),
                  ),
            ],
          },
    ]..sort((a, b) => b.at.compareTo(a.at));
    // A server with pages not read yet may have tasks between the rows
    // shown: nothing older than its oldest read is shown until they are.
    final unread = _unreadRemoteServers(remoteServers, source, remote);
    DateTime? horizon;
    for (final id in unread) {
      final oldest = remote?.tasks[id]?.lastOrNull?.updatedAt;
      if (oldest != null && (horizon == null || oldest.isAfter(horizon))) {
        horizon = oldest;
      }
    }
    // Only remote rows: a local chat must not disappear behind a server
    // that still has pages unread.
    if (horizon != null) {
      rows.removeWhere((r) => r is _RemoteRow && r.at.isBefore(horizon!));
    }
    return (
      chats: chats,
      remoteServers: remoteServers,
      source: source,
      rows: rows,
      unread: unread,
    );
  }

  List<({String id, String name})> _filterServers(
    BuildContext context,
    List<ChatMeta> chats,
    List<({String id, String name})> remoteServers,
  ) {
    final servers = <({String id, String name})>[...remoteServers];
    if (!_withRemote) return servers;
    final seenIds = {for (final s in servers) s.id};
    final unknownIds = <String>[];
    for (final chat in chats) {
      final id = AgentScope.terminalServerOf(chat);
      if (id == null || !seenIds.add(id)) continue;
      final knownName =
          Stores.server.fetchOneRaw(id)?.name ??
          LocalSource.labelOfId(id) ??
          TerminalHosts.of(id)?.serverName;
      if (knownName != null) {
        servers.add((id: id, name: knownName));
      } else {
        unknownIds.add(id);
      }
    }
    for (final id in unknownIds) {
      final label = unknownIds.length == 1
          ? context.l10n.agentSshTerminal
          : '${context.l10n.agentSshTerminal} ($id)';
      servers.add((id: id, name: label));
    }
    return servers;
  }

  // -------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = AgentChats.of(_scope);
    final searchState = ref.watch(_agentHistorySearchProvider(_stateKey));
    final RemoteAgentTasksState? remote;
    if (_withRemote) {
      remote = ref.watch(remoteAgentTasksProvider);
      ref.listen(remoteAgentTasksProvider, (_, next) {
        _syncRows(
          ref.read(_agentHistorySearchProvider(_stateKey)),
          remote: next,
        );
      });
    } else {
      remote = null;
    }
    final untitledTitle = context.l10n.askAiUntitledConversation;
    // The same rail as the terminal and file tabs: a right-aligned row of
    // actions, a heading with a rule running to the edge, and one line per
    // entry. Transparent, so it shows the `Scaffold`'s background in a column
    // and the sheet's in a sheet — both slots an AMOLED theme overrides.
    return ListenableBuilder(
      listenable: _listenable,
      builder: (context, _) {
        final view = _computeVisibleRows(
          searchState,
          remote: remote,
          untitledTitle: untitledTitle,
        );
        final chats = view.chats;
        final needle = _search.needle;
        final searching = searchState.searching;
        final remoteServers = view.remoteServers;
        final servers = _filterServers(context, chats, remoteServers);
        final source = view.source;
        final rows = view.rows;
        final unread = view.unread;
        final visibleLocal = [for (final r in rows) if (r is _LocalRow) r.chat];
        final busy = chats.any(_running);
        final remoteLoadingSet = remote?.loading ?? const <String>{};
        final remoteLoading = remoteServers.any(
          (s) => (source == null || source == s.id) && remoteLoadingSet.contains(s.id),
        );

        final actions = [
          if (chats.isNotEmpty)
            BarAction(
              icon: Icons.delete_sweep_outlined,
              label: libL10n.clearHistory,
              onTap: busy ? null : _clear,
            ),
          BarAction(
            icon: Icons.search,
            label: libL10n.search,
            onTap: _search.start,
          ),
          if (servers.isNotEmpty)
            BarAction.menu(
              icon: source == null ? Icons.filter_alt_outlined : Icons.filter_alt,
              label: context.l10n.agentSource,
              color: source == null ? null : theme.colorScheme.primary,
              menu: () => _sources(servers, source),
            ),
          if (visibleLocal.isNotEmpty || _scope == null)
            BarAction.menu(
              icon: Icons.import_export,
              label: context.l10n.agentTransfer,
              menu: () => [
                if (visibleLocal.isNotEmpty) ...[
                  ContextMenuAction(
                    text: context.l10n.agentExportListMarkdown,
                    icon: Icons.description_outlined,
                    onTap: () => _exportList(visibleLocal, markdown: true),
                  ),
                  ContextMenuAction(
                    text: context.l10n.agentExportListJson,
                    icon: Icons.data_object_outlined,
                    onTap: () => _exportList(visibleLocal, markdown: false),
                  ),
                ],
                if (_scope == null) ...[
                  if (chats.isNotEmpty)
                    ContextMenuAction(
                      text: context.l10n.agentExportAll,
                      icon: Icons.folder_outlined,
                      onTap: _exportAll,
                    ),
                  ContextMenuAction(
                    text: context.l10n.agentImport,
                    icon: Icons.file_open_outlined,
                    onTap: _import,
                  ),
                ],
              ],
            ),
          BarAction(
            icon: Icons.add,
            label: context.l10n.askAiNewConversation,
            onTap: () {
              AgentChats.startNew(_scope);
              _closeIfSheet();
            },
          ),
          // Over the sheet rather than in place of it: back returns
          // to the list it was opened from.
          agentSettingsAction(context),
        ];
        final head = <Widget>[
              SideBarSection(context.l10n.askAiHistory),
              // A server's first page, or a search of them, on its way: the
              // rows it brings are not there yet.
              if (searching || remoteLoading)
                const Padding(
                  padding: EdgeInsets.fromLTRB(13, 0, 13, 7),
                  child: LinearProgressIndicator(minHeight: 2),
                ),
              // Two different nothings: no chats at all, and none that match
              // what was typed. The second says what was typed, since that is
              // the thing to change.
              if (rows.isEmpty && unread.isEmpty && !remoteLoading && !searching)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
                  child: Text(
                    needle.isEmpty ? context.l10n.agentNoConversations : needle,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
        ];
        final loader = unread.isNotEmpty;
        return Material(
          type: MaterialType.transparency,
          // Built as it scrolls: a server keeps hundreds of tasks.
          child: NotificationListener<Notification>(
            onNotification: _onScrollNotification,
            child: SideBarList.builder(
              actions: actions,
              search: _search,
              itemCount: head.length + rows.length + (loader ? 1 : 0),
              itemBuilder: (context, i) {
                if (i < head.length) return head[i];
                final r = i - head.length;
                if (r < rows.length) {
                  final row = rows[r];
                  return _Arrive(
                    key: ValueKey(row.key),
                    animate: _arriving.contains(row.key),
                    child: _tile(row, current.value, remote?.selected, theme),
                  );
                }
                return const Padding(
                  padding: EdgeInsets.all(13),
                  child: Center(child: SizedLoading(20, padding: 2, builder: SizedLoading.circularBuilder)),
                );
              },
            ),
          ),
        );
      },
    );
  }

  Widget _tile(_Row row, String? current, RemoteTaskRef? selectedRemote, ThemeData theme) {
    return switch (row) {
      _LocalRow(:final chat) => SideBarTile(
        title: _titleOf(chat),
        // A reply being written here, whichever chat is shown.
        leading: switch (AgentActivity.of(chat.id)) {
          AgentActivity.idle => null,
          final activity => AgentActivityMark(activity, size: 13),
        },
        // Show the terminal's server label beside the row's menu button in the
        // app-wide list; null in single-terminal lists and app-wide chats so
        // `SideBarTile` draws its built-in menu button directly.
        trailing: switch (_sourceOf(chat)) {
          final name? => _SourceMenuTrailing(
            label: name,
            onMenu: (at) => _showRowMenu(chat, at),
          ),
          null => null,
        },
        selected: selectedRemote == null && chat.id == current,
        onTap: () {
          // Opened here, even when the chat's scope is a terminal: the
          // app-wide Agent is the place that lists them all.
          AgentChats.select(_scope, chat.id);
          _closeIfSheet();
        },
        onMenu: (at) => _showRowMenu(chat, at),
      ),
      _RemoteRow(:final serverId, :final server, :final flow, :final agentEndpoints) => SideBarTile(
        title: flow.title.isEmpty ? context.l10n.askAiUntitledConversation : flow.title,
        leading: switch (flow.status) {
          MonitorAgentStatus.waiting => const AgentActivityMark(AgentActivity.waiting, size: 13),
          MonitorAgentStatus.running || MonitorAgentStatus.queued =>
            const AgentActivityMark(AgentActivity.running, size: 13),
          _ => null,
        },
        // Where it lives: it runs there, not on this device.
        trailing: Text(
          server,
          style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
        selected: selectedRemote == (serverId: serverId, flowId: flow.id),
        onTap: () {
          // Off this device's chat first: picking that clears a task.
          AgentChats.startNew(_scope);
          ref.read(remoteAgentTasksProvider.notifier).select(
            (serverId: serverId, flowId: flow.id),
            agentEndpoints: agentEndpoints,
          );
          _closeIfSheet();
        },
        onMenu: (at) => _showRemoteMenu(
          serverId,
          server,
          flow,
          agentEndpoints,
          at,
        ),
      ),
    };
  }

  void _showRemoteMenu(
    String serverId,
    String server,
    MonitorAgentFlow flow,
    Set<String>? agentEndpoints,
    Offset? at,
  ) {
    final ref = (serverId: serverId, flowId: flow.id);
    showContextMenu(
      context,
      [
        if (flow.status.active)
          ContextMenuAction(
            text: libL10n.stop,
            icon: Icons.stop_circle_outlined,
            onTap: () => _stopRemote(ref, expectedAgent: agentEndpoints),
          )
        else
          ContextMenuAction(
            text: libL10n.delete,
            icon: Icons.delete_outline,
            destructive: true,
            onTap: () => _deleteRemote(
              ref,
              flow.title,
              server,
              expectedAgent: agentEndpoints,
            ),
          ),
      ],
      title: flow.title,
      at: at,
    );
  }

  void _showRowMenu(ChatMeta chat, Offset? at) {
    // A chat writing a reply is not deleted from under it.
    final running = _running(chat);
    showContextMenu(
      context,
      [
        ContextMenuAction(
          text: context.l10n.askAiRenameConversation,
          icon: Icons.drive_file_rename_outline,
          onTap: () => _rename(chat),
        ),
        ContextMenuAction(
          text: context.l10n.agentExportMarkdown,
          icon: Icons.description_outlined,
          onTap: () => _exportOne(chat, markdown: true),
        ),
        ContextMenuAction(
          text: context.l10n.agentExportJson,
          icon: Icons.data_object_outlined,
          onTap: () => _exportOne(chat, markdown: false),
        ),
        if (!running)
          ContextMenuAction(
            text: libL10n.delete,
            icon: Icons.delete_outline,
            destructive: true,
            onTap: () => _delete(chat),
          ),
      ],
      title: _titleOf(chat),
      at: at,
    );
  }
}

/// Source label + compact menu trigger used when an app-wide history row
/// belongs to a server's SSH terminal, so the row keeps both its server label
/// and a visible menu button.
class _SourceMenuTrailing extends StatelessWidget {
  const _SourceMenuTrailing({required this.label, required this.onMenu});

  final String label;
  final ContextMenuOpener onMenu;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 96),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 2),
        Builder(
          builder: (btnContext) => InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              final box = btnContext.findRenderObject() as RenderBox?;
              final at = box?.localToGlobal(box.size.center(Offset.zero));
              onMenu(at);
            },
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(
                Icons.more_vert,
                size: 16,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Which chats the Agent's history shows: everything (null), this device's
/// ([device]), or one server's tasks (its id). Kept while the app runs, so the
/// sheet opens as it was left.
abstract final class AgentHistorySource {
  static const device = '';
  static final shown = ValueNotifier<String?>(null);
}

/// One line of the history: a chat of this device or a task of a server.
sealed class _Row {
  const _Row();
  DateTime get at;

  /// Which row this is, across rebuilds.
  String get key;
}

final class _LocalRow extends _Row {
  const _LocalRow(this.chat);
  final ChatMeta chat;
  @override
  DateTime get at => chat.updatedAt;
  @override
  String get key => 'local:${chat.id}';
}

final class _RemoteRow extends _Row {
  const _RemoteRow(this.serverId, this.server, this.flow, this.agentEndpoints);
  final String serverId;
  final String server;
  final MonitorAgentFlow flow;
  final Set<String>? agentEndpoints;
  @override
  DateTime get at => flow.updatedAt;
  @override
  String get key => 'remote:$serverId:${flow.id}';
}

/// A row that comes in: it opens to its height, pushing what is below aside
/// rather than putting it somewhere else between two frames, and fades in.
/// One that was already there is drawn as it is.
class _Arrive extends StatefulWidget {
  const _Arrive({super.key, required this.animate, required this.child});

  final bool animate;
  final Widget child;

  @override
  State<_Arrive> createState() => _ArriveState();
}

class _ArriveState extends State<_Arrive> with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this, duration: Durations.medium1, value: widget.animate ? 0 : 1);
  late final _curve = CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic);

  @override
  void initState() {
    super.initState();
    if (widget.animate) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // Reduced motion: there at once.
        if (MediaQuery.of(context).disableAnimations) {
          _controller.value = 1;
        } else {
          _controller.forward();
        }
      });
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizeTransition(
      sizeFactor: _curve,
      alignment: Alignment.topCenter,
      child: FadeTransition(opacity: _curve, child: widget.child),
    );
  }
}
