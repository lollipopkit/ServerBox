import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/service/widget_sync.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart';

import '../../helpers/plugin_hooks.dart';
import '../../helpers/route_fixture.dart';

/// Servers added, removed and edited, as the plugins hear of them.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late RecordingHooks hooks;
  late ProviderContainer container;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('sbm-server-hooks-');
    Paths.doc = tempDir.path;
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(() async {
    SqliteDb.openInMemory();
    await Stores.init();
    hooks = RecordingHooks(const [
      PluginHookKind.serverAdded,
      PluginHookKind.serverRemoved,
      PluginHookKind.serverDisconnected,
    ]);
    container = ProviderContainer(overrides: hooks.overrides);
  });

  tearDown(() async {
    await WidgetSync.instance.editsSettledForTest;
    await pumpEventQueue();
    container.dispose();
    await getIt.reset();
    await SqliteDb.close();
  });

  /// The servers and the plugin loaded, as once the app has started.
  Future<void> start() async {
    container.read(serversProvider);
    await container.read(pluginsProvider.future);
  }

  test('the servers there at the start are not added ones', () async {
    seedSshServer(id: 'a', name: 'a', host: '10.0.0.1');
    await start();
    await container.read(serversProvider.notifier).reload();
    expect(hooks.take(), isEmpty);
  });

  test('a sync that adds and removes servers tells of each', () async {
    seedSshServer(id: 'a', name: 'a', host: '10.0.0.1');
    await start();
    Stores.server.deleteById('a');
    seedSshServer(id: 'b', name: 'b', host: '10.0.0.2');
    await container.read(serversProvider.notifier).reload();
    expect(hooks.take(), const [
      PluginHookEvent.serverRemoved(serverId: 'a'),
      PluginHookEvent.serverAdded(serverId: 'b'),
    ]);
  });

  test('a server under a new id is the old one gone and another here', () async {
    final old = seedSshServer(id: 'a', name: 'a', host: '10.0.0.1');
    await start();
    hooks.service.setAllowedServers('example.hooked', [old.id]);

    await container
        .read(serversProvider.notifier)
        .updateServer(old, old.copyWith(id: 'b'));
    // The second is told once what plugins kept of the server is under its new
    // id, which are files.
    for (var i = 0; hooks.events.length < 2 && i < 500; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(hooks.events, const [
      PluginHookEvent.serverRemoved(serverId: 'a'),
      PluginHookEvent.serverAdded(serverId: 'b'),
    ]);
    expect(
      hooks.excluded,
      [isEmpty, isEmpty],
      reason: 'the plugin allowed the old id hears of both',
    );
  });

  test('a removed server is told to the plugins that had it', () async {
    final mine = seedSshServer(id: 'a', name: 'a', host: '10.0.0.1');
    final other = seedSshServer(id: 'b', name: 'b', host: '10.0.0.2');
    await start();
    hooks.service.setAllowedServers('example.hooked', [mine.id]);

    final servers = container.read(serversProvider.notifier);
    await servers.delServer(mine.id);
    expect(hooks.events, const [PluginHookEvent.serverRemoved(serverId: 'a')]);
    expect(hooks.excluded, [isEmpty]);
    hooks.take();

    await servers.delServer(other.id);
    expect(hooks.excluded, [
      ['example.hooked'],
    ]);
  });

  test('metric changes are looked for after a refresh, one at a time', () async {
    final watching = RecordingHooks(const [PluginHookKind.metricsChanged]);
    final container = ProviderContainer(overrides: watching.overrides);
    addTearDown(container.dispose);
    await container.read(pluginsProvider.future);
    Future<void> refreshed(String serverId) =>
        container.read(pluginHookDispatcherProvider).onServerRefreshed(
          container: container,
          serverId: serverId,
          justConnected: false,
          transport: 'ssh',
        );
    final gate = Completer<void>();
    watching.hold = gate.future;
    final first = refreshed('a');
    await refreshed('a');
    final other = refreshed('b');
    await pumpEventQueue();
    expect(watching.metricsOf, ['a', 'b']);
    gate.complete();
    await Future.wait([first, other]);
    await refreshed('a');
    expect(watching.metricsOf, ['a', 'b', 'a']);

  });

  test('an edit that reconnects says why the connection ended', () async {
    final spi = seedSshServer(id: 'a', name: 'a', host: '10.0.0.1');
    await start();
    final notifier = container.read(serverProvider(spi.id).notifier);
    await container.read(pluginHookDispatcherProvider).onServerRefreshed(
      container: container,
      serverId: spi.id,
      justConnected: true,
      transport: 'ssh',
    );

    notifier.updateSpi(spi.copyWith(name: 'renamed'));
    expect(hooks.take(), isEmpty);

    notifier.updateSpi(spi.copyWith(routes: const []));
    expect(hooks.take(), const [
      PluginHookEvent.serverDisconnected(
        serverId: 'a',
        reason: PluginDisconnectReason.edited,
      ),
    ]);
  });
}
