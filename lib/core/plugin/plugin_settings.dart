import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';

/// What was set of each plugin's settings (`settings` in its manifest): the
/// values with the app's own, synced and backed up as the plugins are, and the
/// secrets in the platform's keychain, which are neither.
abstract final class PluginSettings {
  /// One entry a plugin, so that all of them go with it.
  static String _vault(String pluginId) => 'pluginSecrets.$pluginId';

  /// The values set for [pluginId], as its form took them.
  static Map<String, Object?> of(String pluginId) {
    if (!getIt.isRegistered<SettingStore>()) return const {};
    return Stores.setting.pluginSettings.fetch()[pluginId] ?? const {};
  }

  /// The secrets set for [pluginId].
  static Future<Map<String, String>> secretsOf(String pluginId) async {
    final raw = await SecureStore.storage.read(key: _vault(pluginId));
    if (raw == null) return {};
    return {
      if (jsonDecode(raw) case final Map<String, Object?> secrets)
        for (final MapEntry(:key, :value) in secrets.entries)
          if (value is String) key: value,
    };
  }

  /// Keeps [values] and [secrets], a null taking one away; the keys that are not
  /// what they were. The keychain first: refusing, it keeps the rest as it was.
  static Future<List<String>> put(
    String pluginId, {
    required Map<String, Object?> values,
    Map<String, String?> secrets = const {},
  }) async {
    final changed = <String>[];
    if (secrets.isNotEmpty) {
      final kept = await secretsOf(pluginId);
      changed.addAll(_merge(kept, secrets));
      if (changed.isNotEmpty) {
        await SecureStore.storage.write(
          key: _vault(pluginId),
          value: kept.isEmpty ? null : jsonEncode(kept),
        );
      }
    }
    final prop = Stores.setting.pluginSettings;
    final all = prop.fetch();
    final kept = {...?all[pluginId]};
    final changedValues = _merge(kept, values);
    if (changedValues.isNotEmpty) {
      prop.put({
        for (final e in all.entries)
          if (e.key != pluginId) e.key: e.value,
        if (kept.isNotEmpty) pluginId: kept,
      });
    }
    return changed..addAll(changedValues);
  }

  static List<String> _merge<T>(Map<String, T> kept, Map<String, T?> next) {
    final changed = <String>[];
    for (final MapEntry(:key, :value) in next.entries) {
      if (kept[key] == value) continue;
      changed.add(key);
      if (value == null) {
        kept.remove(key);
      } else {
        kept[key] = value;
      }
    }
    return changed;
  }

  /// Forgets everything set for [pluginId], which was removed.
  static Future<void> remove(String pluginId) async {
    if (getIt.isRegistered<SettingStore>()) {
      final prop = Stores.setting.pluginSettings;
      final all = prop.fetch();
      if (all.containsKey(pluginId)) {
        prop.put({
          for (final e in all.entries)
            if (e.key != pluginId) e.key: e.value,
        });
      }
    }
    try {
      await SecureStore.storage.delete(key: _vault(pluginId));
    } catch (e, s) {
      // No keychain to hold one either.
      Loggers.app.warning('Removing the secrets of $pluginId', e, s);
    }
  }
}
