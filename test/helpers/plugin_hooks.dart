import 'dart:async';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// An enabled plugin subscribed to [kinds], approved to guard actions if it
/// [guards].
ffi.PluginInfo hookedPlugin(
  List<ffi.PluginHookKind> kinds, {
  String version = '1.0.0',
  bool enabled = true,
  bool guards = false,
  List<String> guardActions = const [
    'container',
    'power',
    'file-delete',
    'stack',
  ],
  bool guardFailClosed = true,
  int guardTimeoutMs = 3000,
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
  guards: guards
      ? ffi.PluginGuardInfo(
          actions: guardActions,
          failClosed: guardFailClosed,
          timeoutMs: guardTimeoutMs,
        )
      : null,
  hasDependencies: false,
  methods: const [],
  sourcePath: '/tmp/h',
);

class _TestCancel implements PluginCancelHandle {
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

/// The one [hookedPlugin] loaded, and what the app told it.
class RecordingHooks implements PluginFfiAdapter {
  RecordingHooks(
    this.kinds, {
    this.onGuard,
    this.guardActions = const ['container', 'power', 'file-delete', 'stack'],
    this.guardFailClosed = true,
    this.unresolvedGuards = const [],
  });

  final List<ffi.PluginHookKind> kinds;
  final List<String> guardActions;
  final bool guardFailClosed;
  final List<ffi.PluginUnresolvedGuard> unresolvedGuards;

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
        hookedPlugin(
          kinds,
          commands: commands,
          guards: onGuard != null,
          guardActions: guardActions,
          guardFailClosed: guardFailClosed,
        ),
        unresolvedGuards: unresolvedGuards,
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
  Future<void> init(String rootDir) async {}

  @override
  Future<List<ffi.PluginUnresolvedGuard>> unresolvedFailClosedGuards(
    String locale,
  ) async => unresolvedGuards;

  @override
  PluginCancelHandle createCancelHandle() => _TestCancel();

  @override
  Future<List<String>> dispatchHook(
    ffi.PluginHookEvent event,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    String? only,
    String? scope,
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
    String? scope,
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
    String? scope,
    required String locale,
    List<String>? excludedPlugins,
  }) async {
    guarded.add((targetId, action));
    excluded.add(excludedPlugins ?? const []);
    if (probe case final probe?) reply = await hostCall('example.hooked', probe);
    await hold;
    final reason = onGuard?.call(action);
    return [
      for (final u in unresolvedGuards)
        if (!(excludedPlugins?.contains(u.id) ?? false))
          ffi.PluginObjection(id: u.id, title: u.title, reason: null),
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
  _Loaded(this.plugin, {this.unresolvedGuards = const []});

  final ffi.PluginInfo plugin;
  final List<ffi.PluginUnresolvedGuard> unresolvedGuards;

  @override
  Future<PluginsState> build() async {
    await ref.read(pluginServiceProvider).init();
    return PluginsState(
      plugins: [plugin],
      unresolvedGuards: unresolvedGuards,
    );
  }
}
