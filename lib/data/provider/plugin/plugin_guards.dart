import 'dart:io';

import 'package:fl_lib/fl_lib.dart' show Paths;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:server_box/core/plugin/plugin_objection.dart';
import 'package:server_box/core/plugin/plugin_permissions.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

final _log = Logger('PluginGuards');

final _lastGuardWarmRetry = Expando<DateTime>('guardWarmRetry');
const _guardWarmRetryCooldown = Duration(seconds: 5);

String _guardActionKind(ffi.PluginGuardedAction action) => switch (action) {
  ffi.PluginGuardedAction_Container() => 'container',
  ffi.PluginGuardedAction_Power() => 'power',
  ffi.PluginGuardedAction_FileDelete() => 'file-delete',
};

const _guardLoadFailureObjection = ffi.PluginObjection(
  id: 'serverbox.app',
  title: 'ServerBox',
  reason: null,
);

/// The plugins that do not let [action] be done to [serverId]
/// (`sbm:app/guards`). Asked before the app does it, whoever asked for it: a
/// person, or an MCP client. What a command line does is not asked about.
///
/// Pass [warm] = `true` from background entry points (such as App MCP) that may
/// handle requests before the home UI initializes [pluginsProvider].
///
/// Never throws: App MCP invokes this through a Rust FFI callback where an
/// uncaught Dart exception would panic the bridge. When the plugin registry
/// itself cannot be read (or the container was disposed), fail closed rather
/// than silently bypassing installed fail-closed guards.
Future<List<ffi.PluginObjection>> pluginObjections(
  ProviderContainer container,
  String serverId,
  ffi.PluginGuardedAction action, {
  bool warm = false,
}) async {
  try {
    final exists = container.read(pluginsProvider.exists);
    if (!exists && !warm) return const [];
    final kind = _guardActionKind(action);
    final PluginsState pluginsState;
    try {
      if (exists && container.read(pluginsProvider).hasError) {
        final now = DateTime.now();
        final last = _lastGuardWarmRetry[container];
        if (last != null && now.difference(last) < _guardWarmRetryCooldown) {
          return _fallbackOnLoadFailure(container, serverId, kind);
        }
        _lastGuardWarmRetry[container] = now;
        container.invalidate(pluginsProvider);
      }
      pluginsState = await container.read(pluginsProvider.future);
    } catch (e, s) {
      _log.warning('no plugins to ask', e, s);
      return _fallbackOnLoadFailure(container, serverId, kind);
    }
    final service = container.read(pluginServiceProvider);
    final guards = [
      for (final p in pluginsState.plugins)
        if (p.enabled &&
            p.revoked == null &&
            p.tripped == null &&
            p.approvedPermissions.contains(PluginPermissions.guard) &&
            service.isServerAllowed(p.id, serverId) &&
            p.guards != null &&
            p.guards!.actions.contains(kind))
          p,
    ];
    final unresolved = [
      for (final u in pluginsState.unresolvedGuards)
        if (service.isServerAllowed(u.id, serverId) && u.actions.contains(kind))
          u,
    ];
    if (guards.isEmpty && unresolved.isEmpty) return const [];
    final timeoutByPlugin = {
      for (final p in guards) p.id: p.guards!.timeoutMs,
    };
    try {
      return await service.guard(
        container: container,
        serverId: serverId,
        action: action,
        timeoutByPlugin: timeoutByPlugin,
      );
    } catch (e, s) {
      _log.warning('guards could not be asked', e, s);
      return [
        for (final u in unresolved)
          ffi.PluginObjection(id: u.id, title: u.title, reason: null),
        for (final p in guards)
          if (p.guards!.failClosed)
            ffi.PluginObjection(id: p.id, title: p.title, reason: null),
      ];
    }
  } catch (e, s) {
    _log.warning('guard check failed unexpectedly', e, s);
    return const [_guardLoadFailureObjection];
  }
}

List<ffi.PluginObjection> _fallbackOnLoadFailure(
  ProviderContainer container,
  String serverId,
  String kind,
) {
  try {
    final priorState = container.read(pluginsProvider).value;
    if (priorState != null) {
      final service = container.read(pluginServiceProvider);
      return [
        for (final u in priorState.unresolvedGuards)
          if (service.isServerAllowed(u.id, serverId) &&
              u.actions.contains(kind))
            ffi.PluginObjection(id: u.id, title: u.title, reason: null),
        for (final p in priorState.plugins)
          if (p.enabled &&
              p.revoked == null &&
              p.tripped == null &&
              p.approvedPermissions.contains(PluginPermissions.guard) &&
              service.isServerAllowed(p.id, serverId) &&
              p.guards != null &&
              p.guards!.actions.contains(kind) &&
              p.guards!.failClosed)
            ffi.PluginObjection(id: p.id, title: p.title, reason: null),
      ];
    }
  } catch (_) {
    // Fall through to fail-closed sentinel when even cached state is unreadable.
  }
  return const [_guardLoadFailureObjection];
}

bool _hasPersistedRegistry() {
  try {
    final doc = Paths.doc;
    if (doc.isEmpty) return false;
    return File('$doc/plugins/registry.json').existsSync();
  } catch (_) {
    return false;
  }
}

/// Why the plugins do not let [action] be done to [serverId], a line for each;
/// null when they do.
///
/// Warms [pluginsProvider] automatically whenever a persisted plugin registry
/// exists on disk so cold-start deep links or immediate actions before
/// `HomePage` mounts cannot bypass installed fail-closed guards.
Future<String?> guardRefusal(
  ProviderContainer container,
  String serverId,
  ffi.PluginGuardedAction action,
) async {
  final objections = await pluginObjections(
    container,
    serverId,
    action,
    warm: _hasPersistedRegistry(),
  );
  if (objections.isEmpty) return null;
  return objections.map((o) => objectionText(o.title, o.reason)).join('\n');
}
