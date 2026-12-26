import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:server_box/core/plugin/plugin_objection.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

final _log = Logger('PluginGuards');

/// The plugins that do not let [action] be done to [serverId]
/// (`sbm:app/guards`). Asked before the app does it, whoever asked for it: a
/// person, or an MCP client. What a command line does is not asked about.
Future<List<ffi.PluginObjection>> pluginObjections(
  ProviderContainer container,
  String serverId,
  ffi.PluginGuardedAction action,
) async {
  // Loaded once the home page is up: nothing is asked of plugins before.
  if (!container.read(pluginsProvider.exists)) return const [];
  final List<ffi.PluginInfo> plugins;
  try {
    plugins = (await container.read(pluginsProvider.future)).plugins;
  } catch (e, s) {
    _log.warning('no plugins to ask', e, s);
    return const [];
  }
  final guards = [
    for (final p in plugins)
      if (p.enabled && p.approvedPermissions.contains('guard')) p,
  ];
  if (guards.isEmpty) return const [];
  try {
    return await container
        .read(pluginServiceProvider)
        .guard(container: container, serverId: serverId, action: action);
  } catch (e, s) {
    _log.warning('guards could not be asked', e, s);
    return [
      for (final p in guards)
        ffi.PluginObjection(id: p.id, title: p.title, reason: null),
    ];
  }
}

/// Why the plugins do not let [action] be done to [serverId], a line for each;
/// null when they do.
Future<String?> guardRefusal(
  ProviderContainer container,
  String serverId,
  ffi.PluginGuardedAction action,
) async {
  final objections = await pluginObjections(container, serverId, action);
  if (objections.isEmpty) return null;
  return objections.map((o) => objectionText(o.title, o.reason)).join('\n');
}
