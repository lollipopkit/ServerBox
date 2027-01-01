import 'dart:async';
import 'dart:convert';

import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/plugin/plugin_permissions.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/provider/ai/tool_helpers.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/plugin/plugin_command.dart';

/// Dynamically exposes user-authorized plugin agent commands as AI Agent tools.
///
/// Re-evaluated whenever [Chats.reconfigureSoon] runs (triggered on plugin
/// install, hot reload, toggle, or removal).
abstract final class PluginAgentTools {
  static const groupName = 'plugins';

  static List<ToolFunc> get all {
    final container = AppContainer.maybeContainer;
    if (container == null) return const [];
    final state = container.read(pluginsProvider).asData?.value;
    if (state == null || state.plugins.isEmpty) return const [];
    final seenNames = <String>{};
    return [
      for (final offered in state.agentCommands(
        container.read(pluginServiceProvider),
      ))
        if (seenNames.add(offered.command.tool!.name))
          PluginCommandAgentTool(offered),
    ];
  }
}

/// Whether [plugin] can run what the Agent's own command rules never see: its
/// calls then ask as something dangerous does.
bool _runsAnything(ffi.PluginInfo plugin) =>
    PluginPermissions.hasHighRisk(plugin.approvedPermissions);

/// A command its plugin calls fit for an agent and the user allows.
final class PluginCommandAgentTool extends ToolFunc {
  PluginCommandAgentTool(this.offered)
    : super(
        name: offered.command.tool!.name,
        parametersSchema: _schemaOf(offered.command),
      );

  final OfferedCommand offered;

  static Map<String, Object?> _schemaOf(ffi.PluginCommand command) {
    final schema = (jsonDecode(command.tool!.schema) as Map)
        .cast<String, Object?>();
    if (!_onServer(command)) return schema;
    final requiresServer = !command.contexts.contains(
      ffi.PluginCommandContext.global,
    );
    return {
      ...schema,
      'properties': {
        'server_id': const {
          'type': 'string',
          'description': 'The ServerBox server ID to run it on.',
        },
        ...?(schema['properties'] as Map?)?.cast<String, Object?>(),
      },
      'required': [
        if (requiresServer) 'server_id',
        ...?(schema['required'] as List?),
      ],
    };
  }

  static bool _onServer(ffi.PluginCommand command) =>
      command.contexts.any((c) => c != ffi.PluginCommandContext.global);

  @override
  String get description => offered.command.tool!.description;

  @override
  String get l10nName => '${offered.plugin.title} · ${offered.command.title}';

  @override
  String get group => PluginAgentTools.groupName;

  @override
  String get groupLabel => l10n.plugins;

  @override
  IconData get groupIcon => Icons.extension_outlined;

  @override
  IconData get icon => pluginCommandIcon(offered);

  @override
  bool get allowAlways => false;

  ffi.PluginInfo _livePlugin() {
    try {
      final container = AppContainer.container;
      if (container.read(pluginsProvider.exists)) {
        final live = container
            .read(pluginsProvider)
            .asData
            ?.value
            .byId(offered.plugin.id);
        if (live != null) return live;
      }
    } catch (_) {}
    return offered.plugin;
  }

  static String _clipSanitized(String raw, {int maxChars = 45}) {
    final clean = sanitizeDisplayLabel(raw);
    final runes = clean.runes;
    if (runes.length <= maxChars) return clean;
    return '${String.fromCharCodes(runes.take(maxChars))}...';
  }

  @override
  LlmEffect effect(Map<String, Object?> args) {
    final live = _livePlugin();
    return offered.command.destructive ||
            live.pendingPermissions.isNotEmpty ||
            _runsAnything(live)
        ? LlmEffect.danger
        : LlmEffect.change;
  }

  @override
  String summary(Map<String, Object?> args) {
    final rawServer = _onServer(offered.command) ? args['server_id'] : null;
    final server = rawServer is String && rawServer.trim().isNotEmpty
        ? serverDisplayName(rawServer.trim())
        : null;
    final rest = {...args}..remove('server_id');
    return [
      sanitizeDisplayLabel(l10nName),
      if (server != null && server.isNotEmpty) '@ $server',
      if (rest.isNotEmpty) _clipSanitized(jsonEncode(rest)),
    ].join(' ');
  }

  @override
  Future<LlmToolResult> run(Map<String, Object?> args, ToolCtx ctx) async {
    requireUnlockedVault();
    final container = AppContainer.container;
    final service = container.read(pluginServiceProvider);
    final live = _livePlugin();
    if (!live.enabled ||
        live.pendingPermissions.isNotEmpty ||
        live.revoked != null ||
        live.tripped != null ||
        live.generation != offered.plugin.generation ||
        live.wasmDigest != offered.plugin.wasmDigest) {
      throw const LlmException('The plugin changed; retry with updated tools.');
    }
    final rawServer = _onServer(offered.command) ? args['server_id'] : null;
    final serverId = rawServer is String && rawServer.trim().isNotEmpty
        ? rawServer.trim()
        : null;
    if (serverId != null &&
        !offered.command.contexts.contains(ffi.PluginCommandContext.server) &&
        args['target'] == null) {
      throw const LlmException('target is required when server_id is specified.');
    }
    if (serverId != null && !LocalDevice.isOffered) {
      final isLocal =
          serverId == LocalDevice.id ||
          switch (container.read(serversProvider).servers[serverId]) {
            final spi? => SpiRouteQuery.isLocalServer(spi),
            null => false,
          };
      if (isLocal) {
        throw const LlmException(
          'Local device execution is unavailable or disabled in ServerBox settings.',
        );
      }
    }
    final cancel = service.createCancelHandle();
    unawaited(ctx.cancel.whenCancelled.then((_) => cancel.cancel()));
    return cancellable(ctx.cancel, () async {
      try {
        final said = await service.runAgentCommand(
          container: container,
          pluginId: offered.plugin.id,
          command: offered.command.id,
          arguments: jsonEncode({...args}..remove('server_id')),
          serverId: serverId,
          expectedGeneration: offered.plugin.generation,
          expectedWasmDigest: offered.plugin.wasmDigest,
          cancel: cancel,
        );
        return LlmToolResult.text(said, details: {'plugin': offered.plugin.id});
      } on ffi.PluginBridgeError catch (e) {
        throw LlmException(formatPluginBridgeError(e));
      } finally {
        cancel.dispose();
      }
    });
  }
}
