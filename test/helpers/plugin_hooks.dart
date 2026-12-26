import 'dart:async';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// An enabled plugin subscribed to [kinds], approved to guard actions if it
/// [guards].
ffi.PluginInfo hookedPlugin(
  List<ffi.PluginHookKind> kinds, {
  String version = '1.0.0',
  bool enabled = true,
  bool guards = false,
  List<ffi.PluginCommand> commands = const [],
  List<String> pendingPermissions = const [],
}) => ffi.PluginInfo(
  id: 'example.hooked',
  version: version,
  title: 'Hooked',
  description: null,
  glyph: 'code',
  tone: 'teal',
  permissions: ['status', if (guards) 'guard'],
  execAllow: const [],
  httpAllow: const [],
  os: const [],
  approvedPermissions: ['status', if (guards) 'guard'],
  pendingPermissions: pendingPermissions,
  signer: null,
  wasmDigest: 'd',
  generation: BigInt.one,
  enabled: enabled,
  isDev: false,
  hasNativeUi: false,
  hasServerCard: false,
  hasProbes: false,
  hasHooks: true,
  subscribedHooks: kinds,
  hasWebUi: false,
  hasSettings: false,
  commands: commands,
  methods: const [],
  sourcePath: '/tmp/h',
);

/// The one [hookedPlugin] loaded, and what the app told it.
class RecordingHooks implements PluginFfiAdapter {
  RecordingHooks(this.kinds, {this.onGuard});

  final List<ffi.PluginHookKind> kinds;

  /// Why the plugin objects to an action, null when it does not. One without
  /// guards nothing.
  final String? Function(ffi.PluginGuardedAction action)? onGuard;

  /// What it was asked about, and on which server.
  final guarded = <(String, ffi.PluginGuardedAction)>[];

  /// What the plugin offers to run.
  List<ffi.PluginCommand> get commands => const [];

  final events = <ffi.PluginHookEvent>[];

  /// The plugins each event was kept from.
  final excluded = <List<String>>[];

  /// The plugin each event is its own affair of, and the server it runs on.
  final only = <String?>[];
  final targets = <String?>[];

  /// Called by every hook, and what the host answered.
  ffi.PluginHostCall? probe;
  ffi.PluginHostReply? reply;

  /// What every hook waits for.
  Future<void>? hold;

  late final service = PluginService(ffiAdapter: this);

  List<Override> get overrides => [
    pluginServiceProvider.overrideWithValue(service),
    pluginsProvider.overrideWith(
      () => _Loaded(
        hookedPlugin(kinds, commands: commands, guards: onGuard != null),
      ),
    ),
  ];

  /// What was told since this was last asked.
  List<ffi.PluginHookEvent> take() {
    final taken = [...events];
    events.clear();
    excluded.clear();
    only.clear();
    targets.clear();
    return taken;
  }

  @override
  Future<List<String>> dispatchHook(
    ffi.PluginHookEvent event,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    String? only,
    String? targetId,
    List<String>? excludedPlugins,
    String? locale,
  }) async {
    events.add(event);
    excluded.add(excludedPlugins ?? const []);
    this.only.add(only);
    targets.add(targetId);
    if (probe case final probe?) reply = await hostCall('example.hooked', probe);
    await hold;
    return const [];
  }

  /// The servers whose metrics it was to be told the changes of.
  final metricsOf = <String>[];

  @override
  Future<List<String>> tellMetricChanges(
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    required String targetId,
    required String locale,
    List<String>? excludedPlugins,
  }) async {
    metricsOf.add(targetId);
    await hold;
    return const [];
  }

  @override
  Future<List<ffi.PluginObjection>> guard(
    ffi.PluginGuardedAction action,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    required String targetId,
    required String locale,
    List<String>? excludedPlugins,
  }) async {
    guarded.add((targetId, action));
    excluded.add(excludedPlugins ?? const []);
    if (probe case final probe?) reply = await hostCall('example.hooked', probe);
    final reason = onGuard!(action);
    return [
      if (reason != null)
        ffi.PluginObjection(
          id: 'example.hooked',
          title: 'Hooked',
          reason: reason,
        ),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Loaded extends PluginsNotifier {
  _Loaded(this.plugin);

  final ffi.PluginInfo plugin;

  @override
  Future<PluginsState> build() async => PluginsState(plugins: [plugin]);
}
