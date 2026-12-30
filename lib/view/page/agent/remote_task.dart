import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart'
    show LlmEntry, LlmUi, StreamingReply, StreamingView, ThreadBlock, ThreadBlockView, ReplyBlock, SummaryBlock, UserBlock, threadBlocks;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/monitor/http_agent.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/monitor/monitor_agent.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/ai/remote_agent.dart';
import 'package:server_box/view/page/agent/remote_composer.dart';

const _unset = Object();

final _remoteTaskProvider = NotifierProvider.autoDispose
    .family<_RemoteTaskNotifier, _RemoteTaskState, RemoteTaskRef>(
      _RemoteTaskNotifier.new,
    );

final class _RemoteTaskState {
  const _RemoteTaskState({
    this.flow,
    this.entries = const [],
    this.pending,
    this.streaming,
    this.output = const [],
    this.error,
    this.loading = true,
    this.agentEndpoints,
  });

  final MonitorAgentFlow? flow;
  final List<LlmEntry> entries;
  final MonitorAgentPending? pending;
  final StreamingReply? streaming;

  /// The running command's last lines.
  final List<String> output;
  final Object? error;
  final bool loading;

  /// Normalized endpoint identities of the Monitor agent that supplied this
  /// task, used to prevent replies or control actions from going to a
  /// replacement agent after an in-place route edit.
  final Set<String>? agentEndpoints;

  _RemoteTaskState copyWith({
    Object? flow = _unset,
    List<LlmEntry>? entries,
    Object? pending = _unset,
    Object? streaming = _unset,
    List<String>? output,
    Object? error = _unset,
    bool? loading,
    Object? agentEndpoints = _unset,
  }) => _RemoteTaskState(
    flow: identical(flow, _unset) ? this.flow : flow as MonitorAgentFlow?,
    entries: entries ?? this.entries,
    pending: identical(pending, _unset)
        ? this.pending
        : pending as MonitorAgentPending?,
    streaming: identical(streaming, _unset)
        ? this.streaming
        : streaming as StreamingReply?,
    output: output ?? this.output,
    error: identical(error, _unset) ? this.error : error,
    loading: loading ?? this.loading,
    agentEndpoints: identical(agentEndpoints, _unset)
        ? this.agentEndpoints
        : agentEndpoints as Set<String>?,
  );
}

final class _RemoteTaskNotifier extends Notifier<_RemoteTaskState> {
  _RemoteTaskNotifier(this.task);

  final RemoteTaskRef task;
  StreamSubscription<MonitorAgentEvent>? _events;
  int _loadSeq = 0;
  int _inFlightLoadSeq = 0;
  int _flowSeq = 0;
  int _pendingSeq = 0;
  int _outputSeq = 0;
  int _streamingSeq = 0;
  bool _liveOutputReset = false;
  String? _liveOutputToolCallId;
  int? _liveOutputAttempt;
  List<({int? offset, String line})> _liveOutput = const [];
  String? _stateOutputToolCallId;
  int? _stateOutputAttempt;
  Map<String, LlmEntry> _liveEntries = const {};

  static const _outputLines = 40;

  static List<String> _trimOutput(List<String> lines) => lines.length > _outputLines
      ? lines.sublist(lines.length - _outputLines)
      : lines;

  static List<({int? offset, String line})> _trimLiveOutput(
    List<({int? offset, String line})> lines,
  ) => lines.length > _outputLines
      ? lines.sublist(lines.length - _outputLines)
      : lines;

  /// Tail-prefix fallback for older Monitor agents that do not emit stream
  /// offsets on SSE `output` frames.
  static List<String> _mergeLegacyOverlap(List<String> base, List<String> added) {
    if (added.isEmpty) return _trimOutput(base);
    if (base.isEmpty) return _trimOutput(added);
    final maxOverlap = base.length < added.length ? base.length : added.length;
    var overlap = 0;
    for (var k = maxOverlap; k > 0; k--) {
      var match = true;
      for (var i = 0; i < k; i++) {
        if (base[base.length - k + i] != added[i]) {
          match = false;
          break;
        }
      }
      if (match) {
        overlap = k;
        break;
      }
    }
    return _trimOutput([...base, ...added.sublist(overlap)]);
  }

  static String? _nonEmpty(String? s) => s != null && s.isNotEmpty ? s : null;

  /// Merges [snap] with in-flight SSE output lines using stream-position
  /// offsets (`MonitorAgentOutputEvent.offset`), monotonic `attempt`, and
  /// `toolCallId` rather than text matching, so repeated lines such as `"ok"`
  /// or `"."` are never dropped when they are genuinely new occurrences. Falls
  /// back to tail-prefix overlap deduplication only for legacy Monitor agents
  /// whose SSE events omit `offset`.
  static ({List<String> lines, String? toolCallId, int? attempt})
  _mergeOutputWithSnapshot(
    MonitorAgentOutput? snap,
    String? liveToolCallId,
    int? liveAttempt,
    List<({int? offset, String line})> live, {
    required bool flowActive,
    required List<LlmEntry> entries,
  }) {
    if (!flowActive) {
      return (lines: const [], toolCallId: null, attempt: null);
    }
    final normLiveTool = _nonEmpty(liveToolCallId);
    final liveLines = [for (final item in live) item.line];
    if (snap == null) {
      if (normLiveTool != null) {
        final finished = entries.any(
          (e) =>
              e.message?.role == 'toolResult' &&
              e.message?.json['toolCallId'] == normLiveTool,
        );
        if (finished) {
          return (lines: const [], toolCallId: null, attempt: null);
        }
      }
      return (
        lines: _trimOutput(liveLines),
        toolCallId: normLiveTool,
        attempt: liveAttempt,
      );
    }
    final normSnapTool = _nonEmpty(snap.toolCallId);
    final snapAttempt = snap.attempt;
    if (live.isEmpty) {
      return (
        lines: _trimOutput(snap.lines),
        toolCallId: normSnapTool,
        attempt: snapAttempt,
      );
    }
    // Per-flow monotonic attempt takes precedence over toolCallId so a newer
    // snapshot for tc2 (attempt=2) is never overwritten by stale SSE for tc1 (attempt=1).
    if (snapAttempt != null &&
        liveAttempt != null &&
        liveAttempt != snapAttempt) {
      return liveAttempt > snapAttempt
          ? (
              lines: _trimOutput(liveLines),
              toolCallId: normLiveTool,
              attempt: liveAttempt,
            )
          : (
              lines: _trimOutput(snap.lines),
              toolCallId: normSnapTool,
              attempt: snapAttempt,
            );
    }
    if (normLiveTool != null &&
        normSnapTool != null &&
        normLiveTool != normSnapTool) {
      return (
        lines: _trimOutput(liveLines),
        toolCallId: normLiveTool,
        attempt: liveAttempt,
      );
    }
    final hasLegacy = live.any((item) => item.offset == null);
    final List<String> lines;
    if (hasLegacy) {
      lines = _mergeLegacyOverlap(snap.lines, liveLines);
    } else {
      final snapEnd = snap.omitted + snap.lines.length;
      final appended = <String>[
        for (final item in live)
          if (item.offset! >= snapEnd) item.line,
      ];
      lines = _trimOutput([...snap.lines, ...appended]);
    }
    return (
      lines: lines,
      toolCallId: normLiveTool ?? normSnapTool,
      attempt: liveAttempt ?? snapAttempt,
    );
  }

  @override
  _RemoteTaskState build() {
    ref.listen(remoteAgentTasksProvider, (_, _) {});
    final remote = ref.read(remoteAgentTasksProvider.notifier);
    _events = remote.events(task.serverId).listen(_onEvent);
    ref.onDispose(() {
      unawaited(_events?.cancel());
      _events = null;
    });
    final initialAgentEndpoints =
        remote.selectedAgentEndpointsFor(task) ??
        remote.agentEndpointsOf(task.serverId);
    Future.microtask(load);
    return _RemoteTaskState(agentEndpoints: initialAgentEndpoints);
  }

  void retry() {
    state = state.copyWith(error: null, loading: state.entries.isEmpty);
    unawaited(load());
  }

  Future<void> load() async {
    final remote = ref.read(remoteAgentTasksProvider.notifier);
    if (!remote.hasServer(task.serverId)) return;
    final loadSeq = ++_loadSeq;
    _inFlightLoadSeq = loadSeq;
    final flowSeq = _flowSeq;
    final pendingSeq = _pendingSeq;
    final outputSeq = _outputSeq;
    final streamingSeq = _streamingSeq;
    _liveOutputReset = false;
    _liveOutputToolCallId = null;
    _liveOutputAttempt = null;
    _liveOutput = const [];
    _liveEntries = const {};
    final expectedEndpoints = state.agentEndpoints;
    Set<String>? answeredEndpoints;
    try {
      final result = await remote.run(
        task.serverId,
        (client) => client.agentFlow(task.flowId),
        expectedAgentEndpoints: expectedEndpoints,
        onAgentEndpoints: (eps) => answeredEndpoints = eps,
      );
      if (result is! RemoteAgentRan<MonitorAgentDetail> ||
          !ref.mounted ||
          loadSeq != _loadSeq) {
        return;
      }
      final d = result.value;
      final effectiveFlow = _flowSeq == flowSeq ? d.flow : (state.flow ?? d.flow);
      final List<LlmEntry> mergedEntries;
      if (_liveEntries.isEmpty) {
        mergedEntries = d.entries;
      } else {
        final byId = <String, LlmEntry>{
          for (final e in d.entries) e.id: e,
          ..._liveEntries,
        };
        mergedEntries = byId.values.toList()..sort((a, b) => a.seq.compareTo(b.seq));
      }
      final List<String> mergedOutput;
      if (_outputSeq == outputSeq) {
        mergedOutput = _trimOutput(d.output?.lines ?? const <String>[]);
        _stateOutputToolCallId = _nonEmpty(d.output?.toolCallId);
        _stateOutputAttempt = d.output?.attempt;
      } else if (_liveOutputReset) {
        if (!effectiveFlow.status.active) {
          mergedOutput = const [];
          _stateOutputToolCallId = null;
          _stateOutputAttempt = null;
        } else {
          mergedOutput = _trimOutput([for (final item in _liveOutput) item.line]);
          _stateOutputToolCallId = _nonEmpty(_liveOutputToolCallId);
          _stateOutputAttempt = _liveOutputAttempt;
        }
      } else {
        final merged = _mergeOutputWithSnapshot(
          d.output,
          _liveOutputToolCallId,
          _liveOutputAttempt,
          _liveOutput,
          flowActive: effectiveFlow.status.active,
          entries: mergedEntries,
        );
        mergedOutput = merged.lines;
        _stateOutputToolCallId = merged.toolCallId;
        _stateOutputAttempt = merged.attempt;
      }
      state = state.copyWith(
        flow: effectiveFlow,
        entries: mergedEntries,
        pending: _pendingSeq == pendingSeq ? d.pending : _unset,
        streaming: _streamingSeq == streamingSeq || !effectiveFlow.status.active
            ? null
            : _unset,
        output: mergedOutput,
        error: null,
        loading: false,
        agentEndpoints: state.agentEndpoints ?? answeredEndpoints,
      );
    } on RemoteAgentSwitchedException catch (e) {
      if (!ref.mounted || loadSeq != _loadSeq || expectedEndpoints == null) {
        return;
      }
      state = state.copyWith(error: e, loading: false);
    } catch (e) {
      if (!ref.mounted || loadSeq != _loadSeq) return;
      state = state.copyWith(error: e, loading: false);
    } finally {
      if (_inFlightLoadSeq == loadSeq) {
        _inFlightLoadSeq = 0;
        _liveOutputReset = false;
        _liveOutputToolCallId = null;
        _liveOutputAttempt = null;
        _liveOutput = const [];
        _liveEntries = const {};
      }
    }
  }

  /// [id] was answered. What the task waits on by now may be another question,
  /// asked before this answer's own request came back.
  void clearPending(String id) {
    if (state.pending?.id != id) return;
    _pendingSeq++;
    state = state.copyWith(pending: null);
  }

  void _clearLiveOutputState() {
    _outputSeq++;
    _stateOutputToolCallId = null;
    _stateOutputAttempt = null;
    if (_inFlightLoadSeq != 0) {
      _liveOutputReset = true;
      _liveOutputToolCallId = null;
      _liveOutputAttempt = null;
      _liveOutput = const [];
    }
  }

  void setFlow(MonitorAgentFlow flow) {
    _flowSeq++;
    if (!flow.status.active) _clearLiveOutputState();
    state = state.copyWith(
      flow: flow,
      streaming: !flow.status.active ? null : _unset,
      output: !flow.status.active ? const [] : null,
    );
  }

  void _onEvent(MonitorAgentEvent e) {
    if (!ref.mounted) return;
    if (e is MonitorAgentResyncEvent) {
      unawaited(load());
      return;
    }
    final id = switch (e) {
      MonitorAgentFlowEvent(:final flow) => flow.id,
      MonitorAgentRemovedEvent(:final id) => id,
      MonitorAgentPendingEvent(:final id) => id,
      MonitorAgentOutputEvent(:final id) => id,
      MonitorAgentPiEvent(:final id) => id,
      MonitorAgentResyncEvent() => null,
    };
    if (id != task.flowId) return;
    switch (e) {
      case MonitorAgentFlowEvent(:final flow):
        _flowSeq++;
        if (!flow.status.active) _clearLiveOutputState();
        state = state.copyWith(
          flow: flow,
          streaming: !flow.status.active ? null : _unset,
          output: !flow.status.active ? const [] : null,
        );
      case MonitorAgentPendingEvent(:final pending):
        _pendingSeq++;
        state = state.copyWith(pending: pending);
      case MonitorAgentOutputEvent(
        :final toolCallId,
        :final attempt,
        :final offset,
        :final lines,
      ):
        // Drop lagging SSE frames from an older attempt than already rendered.
        if (attempt != null &&
            ((_stateOutputAttempt != null && attempt < _stateOutputAttempt!) ||
                (_inFlightLoadSeq != 0 &&
                    _liveOutputAttempt != null &&
                    attempt < _liveOutputAttempt!))) {
          break;
        }
        _outputSeq++;
        if (_inFlightLoadSeq != 0) {
          final sameTool =
              _liveOutputToolCallId == null ||
              toolCallId.isEmpty ||
              _liveOutputToolCallId == toolCallId;
          final sameAttempt =
              _liveOutputAttempt == null ||
              attempt == null ||
              _liveOutputAttempt == attempt;
          final base = sameTool && sameAttempt
              ? _liveOutput
              : const <({int? offset, String line})>[];
          if (!sameTool || !sameAttempt) {
            _liveOutputToolCallId = _nonEmpty(toolCallId);
            _liveOutputAttempt = attempt;
          } else {
            if (toolCallId.isNotEmpty) _liveOutputToolCallId = toolCallId;
            if (attempt != null) _liveOutputAttempt = attempt;
          }
          _liveOutput = _trimLiveOutput([
            ...base,
            for (var i = 0; i < lines.length; i++)
              (offset: offset == null ? null : offset + i, line: lines[i]),
          ]);
        }
        final sameStateTool =
            _stateOutputToolCallId == null ||
            toolCallId.isEmpty ||
            _stateOutputToolCallId == toolCallId;
        final sameStateAttempt =
            _stateOutputAttempt == null ||
            attempt == null ||
            _stateOutputAttempt == attempt;
        final prevOut = sameStateTool && sameStateAttempt
            ? state.output
            : const <String>[];
        if (!sameStateTool || !sameStateAttempt) {
          _stateOutputToolCallId = _nonEmpty(toolCallId);
          _stateOutputAttempt = attempt;
        } else {
          if (toolCallId.isNotEmpty) _stateOutputToolCallId = toolCallId;
          if (attempt != null) _stateOutputAttempt = attempt;
        }
        state = state.copyWith(
          output: _trimOutput([...prevOut, ...lines]),
        );
      case MonitorAgentPiEvent(:final event):
        _onPiEvent(event);
      case MonitorAgentRemovedEvent() || MonitorAgentResyncEvent():
        break;
    }
  }

  static Object? _roleOf(Object? message) => message is Map ? message['role'] : null;

  /// The session's events, as `fl_pi_llm` reports them.
  void _onPiEvent(Map<String, dynamic> e) {
    switch (e['type']) {
      case 'message_start' when _roleOf(e['message']) == 'assistant':
        _streamingSeq++;
        state = state.copyWith(streaming: const StreamingReply());
      case 'message_update':
        _streamingSeq++;
        final rawUpdate = e['event'];
        final u = rawUpdate is Map ? rawUpdate : const <Object?, Object?>{};
        final rawDelta = u['delta'];
        final delta = rawDelta is String ? rawDelta : '';
        final s = state.streaming ?? const StreamingReply();
        final next = switch (u['type']) {
          'text_delta' => s.copyWith(text: s.text + delta),
          'thinking_delta' => s.copyWith(thinking: s.thinking + delta),
          _ => s,
        };
        state = state.copyWith(streaming: next);
      case 'message_end':
        _streamingSeq++;
        state = state.copyWith(streaming: null);
      case 'entry_added':
        if (e['entry'] case final Map<String, dynamic> raw when raw['id'] is String) {
          final entry = LlmEntry(raw);
          if (_inFlightLoadSeq != 0) {
            _liveEntries = {..._liveEntries, entry.id: entry};
          }
          final entries = [...state.entries.where((x) => x.id != entry.id), entry]
            ..sort((a, b) => a.seq.compareTo(b.seq));
          final clearOutput = entry.message?.role == 'toolResult';
          if (clearOutput) _clearLiveOutputState();
          // A command's result is in: its live output is done with.
          state = state.copyWith(
            entries: entries,
            output: clearOutput ? const [] : null,
          );
        }
    }
  }
}

/// A task of a server's monitor agent, opened in the Agent's pane: its
/// conversation as the agent keeps it, followed live, what it waits on, and a
/// line to say more. It runs on that server; nothing of it is kept here.
class RemoteTaskView extends ConsumerWidget {
  const RemoteTaskView({super.key, required this.task, this.header});

  final RemoteTaskRef task;

  /// The pane's header for [title] with these actions; null for none.
  final Widget Function(String title, List<BarAction> actions)? header;

  static bool _isGone(Object e) => switch (e) {
    MonitorHttpErr(type: MonitorHttpErrType.notFound) || RemoteAgentSwitchedException() => true,
    _ => false,
  };

  String _say(BuildContext context, Object e) => _isGone(e) ? context.l10n.agentRemoteGone : '$e';

  Future<void> _guard(
    BuildContext context,
    WidgetRef ref,
    Future<void> Function() fn,
  ) async {
    try {
      await fn();
    } on MonitorHttpErr catch (e) {
      // Answered meanwhile, elsewhere: what it waits on now is the thing to show.
      if (e.type == MonitorHttpErrType.conflict && context.mounted) {
        unawaited(ref.read(_remoteTaskProvider(task).notifier).load());
      }
      if (context.mounted) Toast.show(_say(context, e));
    } catch (e) {
      if (context.mounted) Toast.show(_say(context, e));
    }
  }

  Future<void> _answer(
    BuildContext context,
    WidgetRef ref,
    MonitorAgentPending pending,
    MonitorAgentAnswer answer,
  ) async {
    final expectedAgent = ref.read(_remoteTaskProvider(task)).agentEndpoints;
    final remote = ref.read(remoteAgentTasksProvider.notifier);
    if (!remote.hasServer(task.serverId)) return;
    if (expectedAgent == null) {
      if (context.mounted) Toast.show(context.l10n.agentRemoteGone);
      return;
    }
    await _guard(context, ref, () async {
      final result = await remote.run(
        task.serverId,
        (client) => client.agentAnswer(task.flowId, pending.id, answer),
        expectedAgentEndpoints: expectedAgent,
      );
      if (result is RemoteAgentRan<void> && context.mounted) {
        ref.read(_remoteTaskProvider(task).notifier).clearPending(pending.id);
      }
    });
  }

  String _serverName(WidgetRef ref) => ref.watch(
    remoteAgentTasksProvider.select(
      (s) => s.servers.firstWhereOrNull((x) => x.id == task.serverId)?.name ?? '',
    ),
  );

  // -------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The title alone: the rest watches what it draws, and the thread changes
    // with every token.
    final named = ref.watch(_remoteTaskProvider(task).select((st) => st.flow?.title));
    final actions = [
      BarAction(
        icon: Icons.add,
        label: context.l10n.askAiNewConversation,
        onTap: () => AgentChats.startNew(null),
      ),
    ];
    final title = switch (named) {
      final t? when t.isNotEmpty => t,
      _ => context.l10n.askAiUntitledConversation,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ?header?.call(title, actions),
        Expanded(
          child: Consumer(
            builder: (context, ref, _) => _buildBody(context, ref, ref.watch(_remoteTaskProvider(task))),
          ),
        ),
        Consumer(
          builder: (context, ref, _) {
            ref.watch(_remoteTaskProvider(task).select((st) => (st.flow, st.pending, st.agentEndpoints)));
            return _buildReply(context, ref, ref.read(_remoteTaskProvider(task)));
          },
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, WidgetRef ref, _RemoteTaskState st) {
    if (st.loading) return const Center(child: SizedLoading(25, padding: 3, builder: SizedLoading.circularBuilder));
    final failed = switch (st.error) {
      final e? => Padding(
        padding: const EdgeInsets.all(13),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_say(context, e), textAlign: TextAlign.center, style: UIs.textGrey),
            if (!_isGone(e))
              Btn.text(
                text: libL10n.retry,
                onTap: ref.read(_remoteTaskProvider(task).notifier).retry,
              ),
          ],
        ),
      ),
      null => null,
    };
    if (failed != null && st.entries.isEmpty) return Center(child: failed);
    // What was read stays, with the failure above it.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ?failed,
        Expanded(child: _buildThread(context, ref, st)),
      ],
    );
  }

  Widget _buildThread(BuildContext context, WidgetRef ref, _RemoteTaskState st) {
    final flow = st.flow;
    final blocks = threadBlocks(st.entries);
    final active = flow?.status.active ?? false;
    final lastIsReply = blocks.lastOrNull is ReplyBlock;
    Widget view(int i, ThreadBlock b, [StreamingReply? s]) => ThreadBlockView(
      key: ValueKey(switch (b) {
        UserBlock(:final entry) || SummaryBlock(:final entry) => entry.id,
        ReplyBlock(:final entries) => entries.first.id,
      }),
      chat: null,
      block: b,
      streaming: s,
      live: active && i == blocks.length - 1,
    );
    final streaming = st.streaming ?? (active && st.pending == null ? const StreamingReply() : null);
    final trailingCount =
        (streaming != null && !lastIsReply ? 1 : 0) +
        (st.output.isNotEmpty ? 1 : 0) +
        (st.pending != null ? 1 : 0) +
        (flow?.status == MonitorAgentStatus.failed && flow!.line.isNotEmpty ? 1 : 0);
    final totalCount = 1 + blocks.length + trailingCount;

    final serverName = _serverName(ref);

    Widget buildItem(int index) {
      if (index == 0) return _RunsOn(server: serverName, flow: flow);
      final blockIdx = index - 1;
      if (blockIdx < blocks.length) {
        return view(
          blockIdx,
          blocks[blockIdx],
          blockIdx == blocks.length - 1 && lastIsReply ? streaming : null,
        );
      }
      var tailIdx = blockIdx - blocks.length;
      if (streaming != null && !lastIsReply) {
        if (tailIdx == 0) return StreamingView(reply: streaming);
        tailIdx--;
      }
      if (st.output.isNotEmpty) {
        if (tailIdx == 0) return _Output(lines: st.output);
        tailIdx--;
      }
      if (st.pending case final p?) {
        if (tailIdx == 0) {
          return _PendingCard(
            key: ValueKey(p.id),
            pending: p,
            onAnswer: (a) => _answer(context, ref, p, a),
          );
        }
        tailIdx--;
      }
      return Text(flow!.line, style: TextStyle(color: Theme.of(context).colorScheme.error));
    }

    return _FollowedThread(
      key: ValueKey(task),
      state: st,
      builder: (context, cons, scroll) {
        final side = (cons.maxWidth * 0.04).clamp(13.0, 26.0);
        return ListView.separated(
          controller: scroll,
          padding: EdgeInsets.fromLTRB(side, 17, side, 26),
          itemCount: totalCount,
          separatorBuilder: (_, _) => const SizedBox(height: 20),
          itemBuilder: (_, i) => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: SizedBox(width: double.infinity, child: buildItem(i)),
            ),
          ),
        );
      },
    );
  }

  Widget _buildReply(BuildContext context, WidgetRef ref, _RemoteTaskState st) {
    final flow = st.flow;
    // A sudo password is answered in its card, never as a reply. Also keep the
    // composer blocked until the task's owning agent identity is verified.
    final blocked =
        st.pending?.kind == MonitorAgentAsk.sudo ||
        flow == null ||
        st.agentEndpoints == null;
    // Running, and not waiting on the person: an empty box stops it.
    final running = (flow?.status.active ?? false) && st.pending == null;
    // Inset and as wide as the messages above it, as a chat's composer is.
    return LayoutBuilder(
      builder: (context, cons) {
        final side = (cons.maxWidth * 0.03).clamp(9.0, 20.0);
        return SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(side, 0, side, 13),
            child: Center(
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: RemoteComposer(
                  draft: 'task:${task.serverId}/${task.flowId}',
                  serverId: task.serverId,
                  flow: flow,
                  blocked: blocked,
                  hint: context.l10n.agentRemoteReplyHint(_serverName(ref)),
                  expectedAgentEndpoints: st.agentEndpoints,
                  onStop: running && st.agentEndpoints != null
                      ? () => _guard(
                          context,
                          ref,
                          () => ref.read(remoteAgentTasksProvider.notifier).run(
                            task.serverId,
                            (client) => client.agentStop(task.flowId),
                            expectedAgentEndpoints: st.agentEndpoints,
                          ),
                        )
                      : null,
                  onSend: (m) => _reply(context, ref, m),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Future<bool> _reply(
    BuildContext context,
    WidgetRef ref,
    RemoteMessage m,
  ) async {
    final expectedAgent = ref.read(_remoteTaskProvider(task)).agentEndpoints;
    final remote = ref.read(remoteAgentTasksProvider.notifier);
    if (!remote.hasServer(task.serverId)) return false;
    if (expectedAgent == null) {
      if (context.mounted) Toast.show(context.l10n.agentRemoteGone);
      return false;
    }
    var sent = false;
    await _guard(context, ref, () async {
      final result = await remote.run(
        task.serverId,
        (client) => client.agentReply(
          task.flowId,
          m.text,
          files: m.files,
          model: m.model,
          thinkingLevel: m.thinkingLevel,
        ),
        expectedAgentEndpoints: expectedAgent,
      );
      if (result is! RemoteAgentRan<MonitorAgentFlow>) return;
      sent = true;
      if (context.mounted) {
        ref.read(_remoteTaskProvider(task).notifier).setFlow(result.value);
      }
    });
    return sent;
  }
}

/// Keeps the thread at its end as a chat of this device's is kept
/// (`Conversation`): opened there, and moved along by what is added while it is
/// there, or by a message of the person's from anywhere.
class _FollowedThread extends StatefulWidget {
  const _FollowedThread({super.key, required this.state, required this.builder});

  final _RemoteTaskState state;
  final Widget Function(BuildContext context, BoxConstraints constraints, ScrollController scroll) builder;

  @override
  State<_FollowedThread> createState() => _FollowedThreadState();
}

class _FollowedThreadState extends State<_FollowedThread> {
  final _scroll = ScrollController();
  var _follows = true;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_syncFollows);
    if (LlmUi.scrollAfterSwitch() || widget.state.pending != null) {
      _jumpToEnd(force: true);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncFollows());
    }
  }

  void _syncFollows() {
    if (!mounted || !_scroll.hasClients) return;
    final p = _scroll.position;
    _follows = p.pixels >= p.maxScrollExtent - 8;
  }

  @override
  void didUpdateWidget(_FollowedThread old) {
    super.didUpdateWidget(old);
    if (identical(old.state, widget.state)) return;
    final last = widget.state.entries.lastOrNull;
    if (last != null && last.id != old.state.entries.lastOrNull?.id && last.message?.role == 'user') {
      _jumpToEnd(force: true);
    } else if (_follows && LlmUi.scrollBottom()) {
      _jumpToEnd();
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_syncFollows);
    _scroll.dispose();
    super.dispose();
  }

  /// Unless [force], not while the list moves: a jump would end a drag.
  void _jumpToEnd({bool force = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final p = _scroll.position;
      if (!force && (!_follows || p.isScrollingNotifier.value)) return;
      p.jumpTo(p.maxScrollExtent);
      // Rows not built yet are guessed at: the end may be further once they are.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients) return;
        final p2 = _scroll.position;
        if (!force && (!_follows || p2.isScrollingNotifier.value)) return;
        p2.jumpTo(p2.maxScrollExtent);
      });
    });
  }

  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, cons) => widget.builder(context, cons, _scroll));
}

/// Where the task runs and how it stands.
class _RunsOn extends StatelessWidget {
  const _RunsOn({required this.server, required this.flow});

  final String server;
  final MonitorAgentFlow? flow;

  @override
  Widget build(BuildContext context) {
    final status = flow?.status.name ?? '';
    return Text(
      context.l10n.agentRemoteStatus(server, status),
      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    );
  }
}

/// The running command's last lines.
class _Output extends StatelessWidget {
  const _Output({required this.lines});

  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(9)),
      child: SelectableText(
        lines.join('\n'),
        style: const TextStyle(fontFamily: 'monospace', fontSize: 12, height: 1.35),
      ),
    );
  }
}

final _pendingCardProvider = NotifierProvider.autoDispose
    .family<_PendingCardNotifier, _PendingCardStateData, Object>(
      _PendingCardNotifier.new,
    );

final class _PendingCardStateData {
  const _PendingCardStateData({
    this.remember = false,
    this.busy = false,
    this.typed = '',
  });

  final bool remember;
  final bool busy;
  final String typed;

  _PendingCardStateData copyWith({
    bool? remember,
    bool? busy,
    String? typed,
  }) => _PendingCardStateData(
    remember: remember ?? this.remember,
    busy: busy ?? this.busy,
    typed: typed ?? this.typed,
  );
}

final class _PendingCardNotifier extends Notifier<_PendingCardStateData> {
  _PendingCardNotifier(this.key);

  final Object key;

  @override
  _PendingCardStateData build() => const _PendingCardStateData();

  void setRemember(bool value) => state = state.copyWith(remember: value);
  void setBusy(bool value) => state = state.copyWith(busy: value);
  void setTyped(String value) => state = state.copyWith(typed: value);
}

/// What the task waits on, and the answers it takes (`answer` bodies of
/// `/agent/flows/{id}/answer`).
class _PendingCard extends ConsumerStatefulWidget {
  const _PendingCard({super.key, required this.pending, required this.onAnswer});

  final MonitorAgentPending pending;
  final Future<void> Function(MonitorAgentAnswer answer) onAnswer;

  @override
  ConsumerState<_PendingCard> createState() => _PendingCardState();
}

class _PendingCardState extends ConsumerState<_PendingCard> {
  final _stateKey = Object();
  final _typed = TextEditingController();

  @override
  void dispose() {
    _typed.dispose();
    super.dispose();
  }

  Future<void> _go(MonitorAgentAnswer answer) async {
    if (ref.read(_pendingCardProvider(_stateKey)).busy) return;
    ref.read(_pendingCardProvider(_stateKey).notifier).setBusy(true);
    await widget.onAnswer(answer);
    if (mounted) {
      ref.read(_pendingCardProvider(_stateKey).notifier).setBusy(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(_pendingCardProvider(_stateKey));
    final notifier = ref.read(_pendingCardProvider(_stateKey).notifier);
    final p = widget.pending;
    final scheme = Theme.of(context).colorScheme;
    final mono = TextStyle(fontFamily: 'monospace', fontSize: 13, color: scheme.onSurface);
    final cancel = Btn.text(
      onTap: st.busy ? null : () => _go(const MonitorAgentCancelAnswer()),
      text: libL10n.cancel,
    );
    final children = <Widget>[
      Text(p.title, style: const TextStyle(fontWeight: FontWeight.w600)),
      if (p.summary case final s? when s.isNotEmpty) Text(s),
    ];
    switch (p.kind) {
      case MonitorAgentAsk.confirm:
        children.addAll([
          if (p.command case final c?)
            SelectableText(c, style: mono)
          else
            for (final s in p.steps)
              Text('• ${s.text}${s.command == null ? '' : '\n  ${s.command}'}', style: mono),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              FilledButton(onPressed: st.busy ? null : () => _go(const MonitorAgentRunAnswer()), child: Text(libL10n.run)),
              if (p.allowRule != null)
                FilledButton.tonal(
                  onPressed: st.busy ? null : () => _go(const MonitorAgentAlwaysAnswer()),
                  child: Text(context.l10n.agentRemoteAlways(p.allowRule!)),
                ),
              cancel,
            ],
          ),
        ]);
      case MonitorAgentAsk.danger:
        final confirm = p.confirmText?.trim() ?? '';
        children.addAll([
          if (p.command case final c?) SelectableText(c, style: mono),
          for (final (i, a) in p.alternatives.indexed)
            FilledButton.tonal(
              onPressed: st.busy ? null : () => _go(MonitorAgentAlternativeAnswer(i)),
              child: Text(
                a,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
              ),
            ),
          if (confirm.isNotEmpty)
            Input(
              controller: _typed,
              label: context.l10n.agentRemoteTypeToRun(confirm),
              onChanged: notifier.setTyped,
            ),
          Wrap(
            spacing: 7,
            children: [
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
                onPressed: st.busy || confirm.isEmpty || st.typed.trim() != confirm
                    ? null
                    : () => _go(MonitorAgentRunAnswer(confirm: st.typed.trim())),
                child: Text(context.l10n.agentRemoteRunAnyway),
              ),
              cancel,
            ],
          ),
        ]);
      case MonitorAgentAsk.sudo:
        children.addAll([
          if (p.command case final c?) SelectableText(c, style: mono),
          Input(
            controller: _typed,
            obscureText: true,
            suggestion: false,
            autoCorrect: false,
            label: context.l10n.agentRemoteSudoFor(p.user ?? 'root'),
            errorText: p.error == 'wrongPassword' ? context.l10n.agentRemoteSudoWrong : null,
            onSubmitted: (v) => v.isEmpty ? null : _go(MonitorAgentPasswordAnswer(v, remember: st.remember)),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: st.remember,
            onChanged: (v) => notifier.setRemember(v ?? false),
            title: Text(context.l10n.agentRemoteSudoRemember),
          ),
          Wrap(
            spacing: 7,
            children: [
              FilledButton(
                onPressed: st.busy
                    ? null
                    : () => _typed.text.isEmpty ? null : _go(MonitorAgentPasswordAnswer(_typed.text, remember: st.remember)),
                child: Text(libL10n.ok),
              ),
              cancel,
            ],
          ),
        ]);
      case MonitorAgentAsk.clarify:
        children.addAll([
          for (final (i, o) in p.options.indexed)
            FilledButton.tonal(
              onPressed: st.busy ? null : () => _go(MonitorAgentPickAnswer(i)),
              child: Text(o.hint == null ? o.label : '${o.label} — ${o.hint}'),
            ),
          // Anything else is a reply, typed below.
          cancel,
        ]);
      case MonitorAgentAsk.unknown:
        children.add(cancel);
    }
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        border: Border.all(color: p.kind == MonitorAgentAsk.danger ? scheme.error : scheme.primary),
        borderRadius: BorderRadius.circular(11),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 9,
        children: children,
      ),
    );
  }
}
