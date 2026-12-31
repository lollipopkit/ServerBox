import 'dart:async';
import 'dart:convert';

import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/src/rust/api/plugin.dart';

import 'plugin_hooks.dart';

final class _Cancel implements PluginCancelHandle {
  final _cancelled = Completer<void>();

  @override
  bool get isCancelled => _cancelled.isCompleted;

  @override
  Future<void> get onCancel => _cancelled.future;

  @override
  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }

  @override
  void dispose() {}
}

/// The one [hookedPlugin] loaded, offering [commands]; keeps what is run, and
/// answers it as told.
class RecordingCommands extends RecordingHooks {
  RecordingCommands(this.commands) : super(const []);

  @override
  final List<PluginCommand> commands;

  /// Each command run: on what, with what, on which server.
  final ran = <(String, PluginCommandTarget, Map<String, Object?>, String?)>[];

  Future<PluginCommandAnswer> Function(PluginCancelHandle cancel) answer =
      (_) async => const PluginCommandAnswer.done(text: 'All of it');

  /// What is wrong with the arguments of a command for several servers.
  List<PluginSettingProblem> problems = const [];

  @override
  PluginCancelHandle createCancelHandle() => _Cancel();

  @override
  Future<List<PluginSettingProblem>> checkCommand(
    String id,
    String command,
    String args,
  ) async => problems;

  @override
  Future<PluginCommandAnswer> runCommand(
    String id,
    String command,
    PluginCommandTarget target,
    String args,
    PluginCancelHandle cancel,
    FutureOr<PluginHostReply> Function(PluginHostCall) hostCall, {
    String? scope,
    String? targetId,
    String? locale,
  }) {
    ran.add((command, target, (jsonDecode(args) as Map).cast(), targetId));
    return answer(cancel);
  }

  /// [arguments]' `args`, on the server.
  @override
  Future<PluginToolCall> toolCall(
    String id,
    String command,
    String arguments, {
    String? serverId,
  }) async => PluginToolCall(
    target: serverId == null
        ? const PluginCommandTarget.global()
        : const PluginCommandTarget.server(),
    args: jsonEncode((jsonDecode(arguments) as Map)['args'] ?? const {}),
  );

  @override
  Future<PluginCommandAnswer> runAgentCommand(
    String id,
    String command,
    String arguments,
    PluginCancelHandle cancel,
    FutureOr<PluginHostReply> Function(PluginHostCall) hostCall, {
    String? scope,
    String? serverId,
    String? locale,
    BigInt? expectedGeneration,
    String? expectedWasmDigest,
  }) async {
    final parsed = await toolCall(id, command, arguments, serverId: serverId);
    return runCommand(
      id,
      command,
      parsed.target,
      parsed.args,
      cancel,
      hostCall,
      scope: scope,
      targetId: serverId,
      locale: locale,
    );
  }
}
