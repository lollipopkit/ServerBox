import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_guards.dart';
import 'package:server_box/core/plugin/plugin_objection.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart';

import '../../helpers/plugin_hooks.dart';
import '../../helpers/test_db.dart';

const _reboot = PluginGuardedAction.power(action: PluginPowerAction.reboot);

void main() {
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
    // Nothing loads the plugins to ask them.
    expect(await guardRefusal(container, 's', _reboot), isNull);
    expect(guard.guarded, isEmpty);
    container.read(pluginsProvider);
    expect(
      await guardRefusal(container, 's', _reboot),
      objectionText('Hooked', ''),
    );
    expect(guard.guarded, [('s', _reboot)]);
  });

  test('one kept from a server is not asked about it', () async {
    Stores.setting.pluginAllowedServers.put({
      'example.hooked': ['other'],
    });
    final guard = RecordingHooks(const [], onGuard: (_) => null);
    final container = containerOf(guard);
    await container.read(pluginsProvider.future);
    await guardRefusal(container, 's', _reboot);
    await guardRefusal(container, 'other', _reboot);
    expect(guard.excluded, [
      ['example.hooked'],
      isEmpty,
    ]);
  });

  test('guards that cannot be asked are not taken to agree', () async {
    final guard = RecordingHooks(
      const [],
      onGuard: (_) => throw const PluginBridgeError.notInitialized(),
    );
    final container = containerOf(guard);
    await container.read(pluginsProvider.future);
    expect(
      await guardRefusal(container, 's', _reboot),
      objectionText('Hooked', null),
    );
  });
}
