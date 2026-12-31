import 'dart:io';

import 'package:fl_lib/fl_lib.dart' show Paths;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_objection.dart';
import 'package:server_box/data/provider/plugin/plugin_guards.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart';

import '../../helpers/plugin_hooks.dart';
import '../../helpers/test_db.dart';

const _reboot = PluginGuardedAction.power(action: PluginPowerAction.reboot);

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('sbm-plugin-guards-');
    Paths.doc = tempDir.path;
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(openTestDb);
  tearDown(closeTestDb);

  ProviderContainer containerOf(RecordingHooks hooks) {
    final container = ProviderContainer(overrides: hooks.overrides);
    addTearDown(container.dispose);
    return container;
  }

  test('only a loaded plugin approved to guard is asked', () async {
    final plain = RecordingHooks(const []);
    var container = containerOf(plain);
    await container.read(pluginsProvider.future);
    expect(await guardRefusal(container, 's', _reboot), isNull);
    expect(plain.guarded, isEmpty);

    final guard = RecordingHooks(const [], onGuard: (_) => '');
    container = containerOf(guard);
    // UI callers do not eagerly initialize plugins before the home page loads.
    expect(await guardRefusal(container, 's', _reboot), isNull);
    expect(guard.guarded, isEmpty);
    // Background callers (App MCP) pass warm: true so guards are never bypassed.
    expect(
      await pluginObjections(container, 's', _reboot, warm: true),
      [const PluginObjection(id: 'example.hooked', title: 'Hooked', reason: '')],
    );
    expect(guard.guarded, [('s', _reboot)]);

    // Cold-start UI callers warm automatically when a persisted registry exists.
    final reg = File('${tempDir.path}/plugins/registry.json');
    reg.createSync(recursive: true);
    addTearDown(() {
      if (reg.existsSync()) reg.deleteSync();
    });
    final coldGuard = RecordingHooks(const [], onGuard: (_) => 'blocked');
    final coldContainer = containerOf(coldGuard);
    expect(
      await guardRefusal(coldContainer, 's', _reboot),
      objectionText('Hooked', 'blocked'),
    );
    expect(coldGuard.guarded, [('s', _reboot)]);
  });

  test('one kept from a server or guarding another action is not asked', () async {
    Stores.setting.pluginAllowedServers.put({
      'example.hooked': ['other'],
    });
    final guard = RecordingHooks(
      const [],
      onGuard: (_) => null,
      guardActions: const ['power'],
    );
    final container = containerOf(guard);
    await container.read(pluginsProvider.future);
    // Disallowed server: skipped completely.
    expect(await guardRefusal(container, 's', _reboot), isNull);
    // Unrelated action kind: skipped completely.
    expect(
      await guardRefusal(
        container,
        'other',
        const PluginGuardedAction.fileDelete(paths: ['/tmp/a']),
      ),
      isNull,
    );
    // Allowed server + matching action: asked.
    expect(await guardRefusal(container, 'other', _reboot), isNull);
    expect(guard.guarded, [('other', _reboot)]);
  });

  test('catch fallback respects failClosed and never blocks fail-open guards', () async {
    final closed = RecordingHooks(
      const [],
      onGuard: (_) => throw const PluginBridgeError.notInitialized(),
      guardFailClosed: true,
    );
    var container = containerOf(closed);
    await container.read(pluginsProvider.future);
    expect(
      await guardRefusal(container, 's', _reboot),
      objectionText('Hooked', null),
    );

    final open = RecordingHooks(
      const [],
      onGuard: (_) => throw const PluginBridgeError.notInitialized(),
      guardFailClosed: false,
    );
    container = containerOf(open);
    await container.read(pluginsProvider.future);
    expect(await guardRefusal(container, 's', _reboot), isNull);
  });

  test('load failure and disposed container fail closed without throwing', () async {
    final failing = ProviderContainer(
      overrides: [
        pluginsProvider.overrideWith(() => _FailingPluginsNotifier()),
      ],
    );
    addTearDown(failing.dispose);
    final objections = await pluginObjections(failing, 's', _reboot, warm: true);
    expect(objections, hasLength(1));
    expect(objections.single.id, 'serverbox.app');
    expect(objections.single.reason, isNull);

    final disposed = ProviderContainer();
    disposed.dispose();
    final disposedObjections = await pluginObjections(
      disposed,
      's',
      _reboot,
      warm: true,
    );
    expect(disposedObjections, hasLength(1));
    expect(disposedObjections.single.id, 'serverbox.app');
  });

  test('refresh failure preserves prior loaded guards instead of failing generically', () async {
    Future<List<PluginObjection>> runWithPrior({required bool failClosed}) async {
      final hooks = RecordingHooks(
        const [],
        onGuard: (_) => null,
        guardFailClosed: failClosed,
      );
      final notifier = _FailAfterFirstLoadNotifier(
        hookedPlugin(
          const [],
          guards: true,
          guardFailClosed: failClosed,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          pluginServiceProvider.overrideWithValue(hooks.service),
          pluginsProvider.overrideWith(() => notifier),
        ],
      );
      addTearDown(container.dispose);

      // Keep provider alive so Riverpod retains prior value across invalidation.
      final sub = container.listen(pluginsProvider, (_, _) {});
      addTearDown(sub.close);
      await container.read(pluginsProvider.future);

      container.invalidate(pluginsProvider);
      await expectLater(
        container.read(pluginsProvider.future),
        throwsStateError,
      );
      expect(container.read(pluginsProvider).hasError, isTrue);
      expect(container.read(pluginsProvider).value, isNotNull);

      return pluginObjections(container, 's', _reboot, warm: true);
    }

    final closedObjections = await runWithPrior(failClosed: true);
    expect(closedObjections, const [
      PluginObjection(id: 'example.hooked', title: 'Hooked', reason: null),
    ]);

    final openObjections = await runWithPrior(failClosed: false);
    expect(openObjections, isEmpty);
  });

  test('unresolved fail-closed guards are never short-circuited and survive errors', () async {
    const unresolved = PluginUnresolvedGuard(
      id: 'acme.broken_guard',
      title: 'Broken Guard',
      actions: ['power'],
    );
    final hooks = RecordingHooks(
      const [],
      unresolvedGuards: const [unresolved],
    );
    final container = containerOf(hooks);
    await container.read(pluginsProvider.future);

    // Even with zero live guards, unresolved fail-closed guard still calls Rust guard().
    expect(
      await pluginObjections(container, 's', _reboot),
      const [PluginObjection(id: 'acme.broken_guard', title: 'Broken Guard', reason: null)],
    );
    expect(hooks.guarded, [('s', _reboot)]);

    // Unrelated action kind still short-circuits cleanly.
    hooks.guarded.clear();
    expect(
      await pluginObjections(
        container,
        's',
        const PluginGuardedAction.fileDelete(paths: ['/tmp/a']),
      ),
      isEmpty,
    );
    expect(hooks.guarded, isEmpty);

    // Server-scope exclusion still suppresses the unresolved guard.
    Stores.setting.pluginAllowedServers.put({
      'acme.broken_guard': ['other'],
    });
    expect(await pluginObjections(container, 's', _reboot), isEmpty);
    expect(hooks.guarded, isEmpty);

    // Bridge error fallback preserves unresolved fail-closed guard objection.
    Stores.setting.pluginAllowedServers.put({});
    final throwing = RecordingHooks(
      const [],
      onGuard: (_) => throw const PluginBridgeError.notInitialized(),
      guardFailClosed: false,
      unresolvedGuards: const [unresolved],
    );
    final throwingContainer = containerOf(throwing);
    await throwingContainer.read(pluginsProvider.future);
    expect(
      await pluginObjections(throwingContainer, 's', _reboot),
      const [PluginObjection(id: 'acme.broken_guard', title: 'Broken Guard', reason: null)],
    );
  });
}

class _FailingPluginsNotifier extends PluginsNotifier {
  @override
  Future<PluginsState> build() async => throw StateError('registry unavailable');
}

class _FailAfterFirstLoadNotifier extends PluginsNotifier {
  _FailAfterFirstLoadNotifier(this.plugin);

  final PluginInfo plugin;
  var _calls = 0;

  @override
  Future<PluginsState> build() async {
    _calls++;
    if (_calls > 1) throw StateError('refresh failed');
    await ref.read(pluginServiceProvider).init();
    return PluginsState(plugins: [plugin]);
  }
}
