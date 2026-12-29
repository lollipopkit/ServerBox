import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm/fl_pi_llm.dart'
    show LlmPermissionMode, LlmPermissions, LlmPermissionsView;
import 'package:meta/meta.dart';
import 'package:server_box/core/monitor/http_transport.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/monitor/monitor_agent.dart';

/// Agent mode endpoints (`/api/v1/agent*`) and SSE event stream on a Monitor
/// agent.
///
/// Kept in its own non-re-exported library so `fl_pi_llm` does not leak into
/// core `lib/core/monitor/http.dart`.
extension MonitorAgentHttp on MonitorHttpTransport {
  /// The account's tasks, newest change first: [limit] of them after the
  /// cursor [before] (a page's `next`), only those whose title or last line
  /// has [query]; every one without a [limit]. An agent from before paging
  /// ignores the three and answers them all, with no `next`.
  Future<MonitorAgentFlows> agentFlows({
    int? limit,
    String? before,
    String? query,
  }) async => MonitorAgentFlows.fromJson(
    await getObject(
      '/api/v1/agent/flows',
      query: {
        'limit': ?limit,
        'before': ?before,
        if (query != null && query.isNotEmpty) 'q': query,
      },
    ),
  );

  /// Task [id] with its conversation.
  Future<MonitorAgentDetail> agentFlow(String id) async =>
      MonitorAgentDetail.fromJson(
        await getObject('/api/v1/agent/flows/${Uri.encodeComponent(id)}'),
      );

  /// Starts a task; [mode] null is the admin's default, [model] and
  /// [thinkingLevel] null the machine's. [files] are upload ids
  /// ([agentUpload]).
  Future<MonitorAgentFlow> agentStart(
    String prompt, {
    LlmPermissionMode? mode,
    List<String> files = const [],
    MonitorAgentModel? model,
    String? thinkingLevel,
  }) async => MonitorAgentFlow.fromJson(
    await postObject(
      '/api/v1/agent/flows',
      data: {
        'prompt': prompt,
        'mode': ?mode?.name,
        if (files.isNotEmpty) 'files': files,
        'model': ?model?.toJson(),
        'thinkingLevel': ?thinkingLevel,
      },
    ),
  );

  /// Says [text] to task [id]: the next turn while it runs, an edit or an
  /// answer while it waits, a new run once it is done. [files] are upload ids
  /// ([agentUpload]); [model] and [thinkingLevel] hold from then on.
  Future<MonitorAgentFlow> agentReply(
    String id,
    String text, {
    List<String> files = const [],
    MonitorAgentModel? model,
    String? thinkingLevel,
  }) async => MonitorAgentFlow.fromJson(
    await postObject(
      '/api/v1/agent/flows/${Uri.encodeComponent(id)}/reply',
      data: {
        'text': text,
        if (files.isNotEmpty) 'files': files,
        'model': ?model?.toJson(),
        'thinkingLevel': ?thinkingLevel,
      },
    ),
  );

  /// What a task may run with: the models and thinking levels there are.
  Future<MonitorAgentChoices> agentChoices() async =>
      MonitorAgentChoices.fromJson(await getObject('/api/v1/agent/choices'));

  /// How the server's Agent tasks have their commands approved.
  Future<LlmPermissionsView> agentPermissions() async =>
      LlmPermissionsView.fromJson(await getObject('/api/v1/agent/permissions'));

  /// Replaces [agentPermissions] with [p]; answers what the agent kept.
  Future<LlmPermissionsView> saveAgentPermissions(LlmPermissions p) async =>
      LlmPermissionsView.fromJson(
        await putObject('/api/v1/agent/permissions', data: p.toJson()),
      );

  /// The most one attachment may be, as the agent takes it.
  static const agentUploadMax = 20 << 20;

  /// Sends [file] for a task the next message names; answers its id. Read
  /// as it is sent, not held whole.
  Future<String> agentUpload(File file, {String? mime}) async {
    final size = await file.length();
    if (size > agentUploadMax) {
      throw const MonitorHttpErr(
        type: MonitorHttpErrType.badRequest,
        message: 'tooLarge',
      );
    }
    final name = file.uri.pathSegments.lastOrNull ?? 'file';
    // An image goes to the model as one only under its own type.
    final type = mime ?? await file.mimeType ?? 'application/octet-stream';
    final answer = await uploadStream(
      'POST',
      '/api/v1/agent/files',
      file.openRead,
      query: {'name': name},
      size: size,
      type: type,
    );
    final id = answer is Map ? answer['id'] : null;
    if (id is! String) {
      throw const MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message: 'No id in /api/v1/agent/files response',
      );
    }
    return id;
  }

  /// Answers [pendingId] that task [id] waits on.
  Future<void> agentAnswer(
    String id,
    String pendingId,
    MonitorAgentAnswer answer,
  ) => postVoid(
    '/api/v1/agent/flows/${Uri.encodeComponent(id)}/answer',
    data: answer.toJson(pendingId),
  );

  Future<void> agentStop(String id) =>
      postVoid('/api/v1/agent/flows/${Uri.encodeComponent(id)}/stop');

  Future<void> agentDelete(String id) =>
      delete('/api/v1/agent/flows/${Uri.encodeComponent(id)}');

  /// The account's Agent mode events (`flow`, `removed`, `pending`, `output`,
  /// `event`, `resync`), until the agent ends the stream or the
  /// subscription is cancelled. The agent pings every 25 s, so a stream
  /// silent for longer than [_eventsSilence] is gone.
  Stream<MonitorAgentEvent> agentEvents() {
    // Cancelling the stream ends the request at once. An `async*` body would
    // reach its `finally` only at its next `yield`, which an idle agent,
    // sending only `: ping`, never gives it.
    final cancel = CancelToken();
    StreamSubscription<String>? frames;
    late final StreamController<MonitorAgentEvent> out;
    out = StreamController(
      onListen: () async {
        try {
          final stream = await openByteStream(
            '/api/v1/agent/events',
            cancelToken: cancel,
            receiveTimeout: _eventsSilence,
          );
          if (cancel.isCancelled) {
            unawaited(stream.listen(null).cancel());
            return unawaited(out.close());
          }
          var pending = '';
          frames = stream.transform(utf8.decoder).listen(
            (chunk) {
              pending += chunk.replaceAll('\r\n', '\n');
              for (
                var end = pending.indexOf('\n\n');
                end >= 0;
                end = pending.indexOf('\n\n')
              ) {
                final frame = pending.substring(0, end);
                pending = pending.substring(end + 2);
                if (sseData(frame) case final raw?) {
                  if (MonitorAgentEvent.fromJson(raw) case final event?) {
                    out.add(event);
                  }
                }
              }
              if (pending.length > _maxSsePendingChars) {
                if (!cancel.isCancelled) {
                  out.addError(
                    const MonitorHttpErr(
                      type: MonitorHttpErrType.invalidResponse,
                      message: 'SSE event frame exceeded size limit',
                    ),
                  );
                }
                cancel.cancel('SSE frame overflow');
                try {
                  final f = frames?.cancel();
                  if (f != null) unawaited(f.catchError((_) {}));
                } catch (_) {}
                unawaited(out.close());
              }
            },
            // `cancelOnError` skips `onDone`: the error ends the stream too.
            onError: (Object e, StackTrace s) {
              if (!cancel.isCancelled) out.addError(e, s);
              unawaited(out.close());
            },
            onDone: out.close,
            cancelOnError: true,
          );
        } catch (e, s) {
          // After a cancel nothing listens, and the cancel is the reason.
          if (!cancel.isCancelled) out.addError(e, s);
          unawaited(out.close());
        }
      },
      onCancel: () async {
        cancel.cancel();
        try {
          await frames?.cancel();
        } catch (_) {
          // The connection the cancel closed.
        }
      },
    );
    return out.stream;
  }

  static const _eventsSilence = Duration(seconds: 75);
  static const _maxSsePendingChars = 2 * 1024 * 1024;

  /// The JSON object an event-stream frame carries in its `data:` lines; null
  /// for a comment (`: ping`) or anything else.
  @visibleForTesting
  static Map<String, dynamic>? sseData(String frame) {
    final data = [
      for (final line in const LineSplitter().convert(frame))
        if (line.startsWith('data:')) line.substring(5).trimLeft(),
    ].join('\n');
    if (data.isEmpty) return null;
    try {
      final v = json.decode(data);
      return v is Map<String, dynamic> ? v : null;
    } on FormatException {
      return null;
    }
  }
}
