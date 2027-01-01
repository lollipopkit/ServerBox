import 'package:collection/collection.dart';
import 'package:fl_pi_llm/fl_pi_llm.dart' show LlmEntry, LlmPermissionMode;

/// A task of a monitor agent's Agent mode, as `GET /api/v1/agent/flows`
/// lists it.
///
/// Hand-written rather than generated: the agent's JSON is camelCase and
/// read-only here; nothing is sent back in this shape.
final class MonitorAgentFlow {
  const MonitorAgentFlow({
    required this.id,
    required this.title,
    required this.status,
    required this.line,
    required this.mode,
    required this.createdAt,
    required this.updatedAt,
    this.finishedAt,
    this.waiting,
    this.model,
    this.thinkingLevel,
  });

  factory MonitorAgentFlow.fromJson(Map<String, dynamic> j) {
    final id = j['id'];
    if (id is! String) {
      throw const FormatException('MonitorAgentFlow.id must be a String');
    }
    return MonitorAgentFlow(
      id: id,
      title: switch (j['title']) {
        final String s => s,
        _ => '',
      },
      status: MonitorAgentStatus.of(j['status']),
      line: switch (j['line']) {
        final String s => s,
        _ => '',
      },
      mode: LlmPermissionMode.of(j['mode']),
      createdAt: _time(j['createdAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
      updatedAt: _time(j['updatedAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
      finishedAt: _time(j['finishedAt']),
      waiting: switch (j['waiting']) {
        final String s => MonitorAgentAsk.of(s),
        _ => null,
      },
      model: MonitorAgentModel.maybe(j['model']),
      thinkingLevel: switch (j['thinkingLevel']) {
        final String s => s,
        _ => null,
      },
    );
  }

  final String id;
  final String title;
  final MonitorAgentStatus status;

  /// The model's latest first line, or why the task failed.
  final String line;

  /// `manual`, `auto` or `bypass`.
  final LlmPermissionMode mode;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? finishedAt;

  /// What it waits on while [status] is waiting.
  final MonitorAgentAsk? waiting;

  /// What its account picked; null is the machine's.
  final MonitorAgentModel? model;
  final String? thinkingLevel;

  static DateTime? _time(Object? v) => v is String ? DateTime.tryParse(v)?.toLocal() : null;
}

/// A model on a monitor agent, as pi names it: its provider and id there.
final class MonitorAgentModel {
  const MonitorAgentModel(this.provider, this.id, {this.name, this.reasoning = false});

  static MonitorAgentModel? maybe(Object? j) => switch (j) {
    final Map<Object?, Object?> m
        when m['provider'] is String && m['id'] is String =>
      MonitorAgentModel(
        m['provider']! as String,
        m['id']! as String,
        name: switch (m['name']) {
          final String s => s,
          _ => null,
        },
        reasoning: m['reasoning'] == true,
      ),
    _ => null,
  };

  final String provider;
  final String id;

  /// How its provider names it; null for a reference that carries no name.
  final String? name;

  /// Whether it thinks, so a thinking level means something to it.
  final bool reasoning;

  String get label => name ?? id;

  Map<String, String> toJson() => {'provider': provider, 'id': id};

  bool same(MonitorAgentModel? o) => o != null && o.provider == provider && o.id == id;
}

/// What a task may be started or replied to with (`GET /agent/choices`).
final class MonitorAgentChoices {
  const MonitorAgentChoices({required this.models, required this.thinkingLevels, this.model, required this.thinkingLevel});

  factory MonitorAgentChoices.fromJson(Map<String, dynamic> j) => MonitorAgentChoices(
    models: [
      if (j['models'] case final List<Object?> list)
        for (final m in list) ?MonitorAgentModel.maybe(m),
    ],
    thinkingLevels: [
      if (j['thinkingLevels'] case final List<Object?> list)
        for (final l in list)
          if (l is String) l,
    ],
    model: MonitorAgentModel.maybe(j['model']),
    thinkingLevel: switch (j['thinkingLevel']) {
      final String s => s,
      _ => 'off',
    },
  );

  final List<MonitorAgentModel> models;
  final List<String> thinkingLevels;

  /// The machine's, for a task that picks none.
  final MonitorAgentModel? model;
  final String thinkingLevel;

  /// [ref] as the list knows it, with its name and whether it thinks.
  MonitorAgentModel? find(MonitorAgentModel? ref) => ref == null ? null : models.firstWhereOrNull((m) => m.same(ref)) ?? ref;
}

enum MonitorAgentStatus {
  queued,
  running,
  waiting,
  done,
  failed,
  cancelled;

  static MonitorAgentStatus of(Object? s) => switch (s) {
    'queued' => queued,
    'running' => running,
    'waiting' => waiting,
    'failed' => failed,
    'cancelled' => cancelled,
    _ => done,
  };

  bool get active => this == queued || this == running || this == waiting;
}

/// `GET /api/v1/agent/flows`: the account's tasks, newest first, and whether
/// the agent has a model to run them with.
final class MonitorAgentFlows {
  const MonitorAgentFlows({
    required this.flows,
    required this.configured,
    required this.defaultMode,
    required this.bypassAllowed,
    this.next,
  });

  factory MonitorAgentFlows.fromJson(Map<String, dynamic> j) => MonitorAgentFlows(
    flows: [
      if (j['flows'] case final List<Object?> list)
        for (final f in list)
          if (f is Map<String, dynamic> && f['id'] is String)
            MonitorAgentFlow.fromJson(f),
    ],
    configured: j['configured'] == true,
    defaultMode: LlmPermissionMode.of(j['defaultMode']),
    bypassAllowed: j['bypassAllowed'] == true,
    next: switch (j['next']) {
      final String s => s,
      _ => null,
    },
  );

  final List<MonitorAgentFlow> flows;

  /// The cursor of the next page; null on the last one, and from an agent
  /// that does not page.
  final String? next;
  final bool configured;
  final LlmPermissionMode defaultMode;
  final bool bypassAllowed;
}

/// `GET /api/v1/agent/flows/{id}`: a task with its conversation, in pi's
/// entry shape (`LlmEntry`), what it waits on, and the running command's
/// output.
final class MonitorAgentDetail {
  const MonitorAgentDetail({required this.flow, required this.entries, this.pending, this.output});

  factory MonitorAgentDetail.fromJson(Map<String, dynamic> j) {
    final flowRaw = j['flow'];
    if (flowRaw is! Map<String, dynamic>) {
      throw const FormatException('MonitorAgentDetail missing flow object');
    }
    final rawEntries = j['entries'];
    return MonitorAgentDetail(
      flow: MonitorAgentFlow.fromJson(flowRaw),
      entries: [
        if (rawEntries is List)
          for (final e in rawEntries)
            if (e is Map<String, dynamic> && e['id'] is String) LlmEntry(e),
      ],
      pending: switch (j['pending']) {
        final Map<String, dynamic> p when p['id'] is String =>
          MonitorAgentPending.fromJson(p),
        _ => null,
      },
      output: switch (j['output']) {
        final Map<String, dynamic> o => MonitorAgentOutput.fromJson(o),
        _ => null,
      },
    );
  }

  final MonitorAgentFlow flow;
  final List<LlmEntry> entries;
  final MonitorAgentPending? pending;
  final MonitorAgentOutput? output;
}

/// What a waiting agent task asks the account for.
enum MonitorAgentAsk {
  confirm,
  danger,
  sudo,
  clarify,
  unknown;

  static MonitorAgentAsk of(Object? raw) => switch (raw) {
    'confirm' => confirm,
    'danger' => danger,
    'sudo' => sudo,
    'clarify' => clarify,
    _ => unknown,
  };
}

/// What a task waits on the account for.
final class MonitorAgentPending {
  const MonitorAgentPending({
    required this.id,
    required this.kind,
    this.toolCallId = '',
    this.title = '',
    this.summary,
    this.command,
    this.steps = const [],
    this.options = const [],
    this.alternatives = const [],
    this.confirmText,
    this.user,
    this.allowRule,
    this.error,
  });

  factory MonitorAgentPending.fromJson(Map<String, dynamic> j) {
    final id = j['id'];
    if (id is! String) {
      throw const FormatException('MonitorAgentPending missing id');
    }
    return MonitorAgentPending(
      id: id,
      kind: MonitorAgentAsk.of(j['kind']),
      toolCallId: _strOr(j['toolCallId']),
      title: _strOr(j['title']),
      summary: _optStr(j['summary']),
      command: _optStr(j['command']),
      steps: switch (j['steps']) {
        final List<Object?> raw => List.unmodifiable([
          for (final s in raw)
            if (s is Map) (text: _strOr(s['text']), command: _optStr(s['command'])),
        ]),
        _ => const [],
      },
      options: switch (j['options']) {
        final List<Object?> raw => List.unmodifiable([
          for (final o in raw)
            if (o is Map) (label: _strOr(o['label']), hint: _optStr(o['hint'])),
        ]),
        _ => const [],
      },
      alternatives: switch (j['alternatives']) {
        final List<Object?> raw => List.unmodifiable([
          for (final a in raw)
            if (a is String) a,
        ]),
        _ => const [],
      },
      confirmText: _optStr(j['confirmText']),
      user: _optStr(j['user']),
      allowRule: _optStr(j['allowRule']),
      error: _optStr(j['error']),
    );
  }

  static String _strOr(Object? raw) => raw is String ? raw : '';
  static String? _optStr(Object? raw) => raw is String ? raw : null;

  final String id;

  /// `confirm` (a command, or a plan when [command] is null), `danger`,
  /// `sudo`, `clarify`, or `unknown`.
  final MonitorAgentAsk kind;
  final String toolCallId;
  final String title;
  final String? summary;
  final String? command;

  /// A plan's steps: `text`, and the command when it has one.
  final List<({String text, String? command})> steps;

  /// `clarify`'s choices.
  final List<({String label, String? hint})> options;

  /// `danger`'s safer commands.
  final List<String> alternatives;

  /// What `danger` asks to be typed: the machine's name.
  final String? confirmText;

  /// `sudo`'s system account.
  final String? user;

  /// The rule "always allow" would add; absent behind an ask rule.
  final String? allowRule;

  /// `wrongPassword` after a refused sudo password.
  final String? error;
}

/// An answer to a [MonitorAgentPending] prompt
/// (`POST /api/v1/agent/flows/{id}/answer`).
sealed class MonitorAgentAnswer {
  const MonitorAgentAnswer();

  /// Encodes this answer for [pendingId].
  Map<String, Object?> toJson(String pendingId);
}

final class MonitorAgentRunAnswer extends MonitorAgentAnswer {
  const MonitorAgentRunAnswer({this.confirm});

  /// Typed confirmation text for [MonitorAgentAsk.danger].
  final String? confirm;

  @override
  Map<String, Object?> toJson(String pendingId) => {
    'id': pendingId,
    'action': 'run',
    'confirm': ?confirm,
  };
}

final class MonitorAgentAlwaysAnswer extends MonitorAgentAnswer {
  const MonitorAgentAlwaysAnswer();

  @override
  Map<String, Object?> toJson(String pendingId) => {
    'id': pendingId,
    'action': 'always',
  };
}

final class MonitorAgentCancelAnswer extends MonitorAgentAnswer {
  const MonitorAgentCancelAnswer();

  @override
  Map<String, Object?> toJson(String pendingId) => {
    'id': pendingId,
    'action': 'cancel',
  };
}

final class MonitorAgentAlternativeAnswer extends MonitorAgentAnswer {
  const MonitorAgentAlternativeAnswer(this.index);

  final int index;

  @override
  Map<String, Object?> toJson(String pendingId) => {
    'id': pendingId,
    'action': 'alternative',
    'index': index,
  };
}

final class MonitorAgentPickAnswer extends MonitorAgentAnswer {
  const MonitorAgentPickAnswer(this.index);

  final int index;

  @override
  Map<String, Object?> toJson(String pendingId) => {
    'id': pendingId,
    'action': 'pick',
    'index': index,
  };
}

final class MonitorAgentPasswordAnswer extends MonitorAgentAnswer {
  const MonitorAgentPasswordAnswer(this.password, {this.remember = false});

  final String password;
  final bool remember;

  @override
  Map<String, Object?> toJson(String pendingId) => {
    'id': pendingId,
    'action': 'password',
    'password': password,
    'remember': remember,
  };
}

/// The running command's output: lines tagged 1 (stdout) or 2 (stderr).
final class MonitorAgentOutput {
  const MonitorAgentOutput({
    required this.toolCallId,
    this.attempt,
    required this.lines,
    required this.omitted,
  });

  factory MonitorAgentOutput.fromJson(Map<String, dynamic> j) => MonitorAgentOutput(
    toolCallId: switch (j['toolCallId']) {
      final String s => s,
      _ => '',
    },
    attempt: switch (j['attempt']) {
      final num n when n.isFinite => n.toInt(),
      _ => null,
    },
    lines: linesOf(j['lines']),
    omitted: switch (j['omitted']) {
      final num n when n.isFinite => n.toInt(),
      _ => 0,
    },
  );

  final String toolCallId;

  /// Monotonic per-flow attempt counter distinguishing retries that reuse
  /// [toolCallId] (e.g. sudo password retries). Null on older Monitor versions.
  final int? attempt;
  final List<String> lines;
  final int omitted;

  /// The text of `[[stream, text], …]`, as `output` events carry it too.
  static List<String> linesOf(Object? raw) => [
    if (raw case final List<Object?> list)
      for (final l in list)
        if (l case [_, final String text]) text,
  ];
}

/// Decoded SSE event from `GET /api/v1/agent/events`.
sealed class MonitorAgentEvent {
  const MonitorAgentEvent();

  /// Decodes a raw SSE JSON object into a typed event, or returns null for
  /// unrecognized or malformed frames.
  static MonitorAgentEvent? fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'flow' => _decodeFlow(j['flow']),
    'removed' when j['id'] is String => MonitorAgentRemovedEvent(j['id'] as String),
    'pending' when j['id'] is String => MonitorAgentPendingEvent(
      id: j['id'] as String,
      pending: switch (j['pending']) {
        final Map<String, dynamic> p when p['id'] is String =>
          MonitorAgentPending.fromJson(p),
        _ => null,
      },
    ),
    'output' when j['id'] is String => MonitorAgentOutputEvent(
      id: j['id'] as String,
      toolCallId: switch (j['toolCallId']) {
        final String s => s,
        _ => '',
      },
      attempt: switch (j['attempt']) {
        final num n when n.isFinite => n.toInt(),
        _ => null,
      },
      offset: switch (j['offset']) {
        final num n when n.isFinite => n.toInt(),
        _ => null,
      },
      lines: MonitorAgentOutput.linesOf(j['lines']),
    ),
    'event' when j['id'] is String => MonitorAgentPiEvent(
      id: j['id'] as String,
      event: switch (j['event']) {
        final Map<String, dynamic> ev => ev,
        _ => const {},
      },
    ),
    'resync' => const MonitorAgentResyncEvent(),
    _ => null,
  };

  static MonitorAgentFlowEvent? _decodeFlow(Object? raw) {
    if (raw is! Map<String, dynamic> || raw['id'] is! String) return null;
    return MonitorAgentFlowEvent(MonitorAgentFlow.fromJson(raw));
  }
}

final class MonitorAgentFlowEvent extends MonitorAgentEvent {
  const MonitorAgentFlowEvent(this.flow);
  final MonitorAgentFlow flow;
}

final class MonitorAgentRemovedEvent extends MonitorAgentEvent {
  const MonitorAgentRemovedEvent(this.id);
  final String id;
}

final class MonitorAgentPendingEvent extends MonitorAgentEvent {
  const MonitorAgentPendingEvent({required this.id, required this.pending});
  final String id;
  final MonitorAgentPending? pending;
}

final class MonitorAgentOutputEvent extends MonitorAgentEvent {
  const MonitorAgentOutputEvent({
    required this.id,
    this.toolCallId = '',
    this.attempt,
    this.offset,
    required this.lines,
  });
  final String id;
  final String toolCallId;

  /// Monotonic per-flow attempt counter matching [MonitorAgentOutput.attempt].
  /// Null on older Monitor versions.
  final int? attempt;

  /// Stream-position index of [lines.first] within [toolCallId]'s output,
  /// matching `MonitorAgentOutput.omitted + index` on the snapshot. Null on
  /// older Monitor versions that do not emit offsets.
  final int? offset;
  final List<String> lines;
}

final class MonitorAgentPiEvent extends MonitorAgentEvent {
  const MonitorAgentPiEvent({required this.id, required this.event});
  final String id;
  final Map<String, dynamic> event;
}

final class MonitorAgentResyncEvent extends MonitorAgentEvent {
  const MonitorAgentResyncEvent();
}
