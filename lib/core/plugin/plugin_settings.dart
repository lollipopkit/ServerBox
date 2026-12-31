import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';

/// What was set of each plugin's settings (`settings` in its manifest): the
/// values with the app's own, synced and backed up as the plugins are, and the
/// secrets in the platform's keychain, which are neither.
abstract final class PluginSettings {
  /// Per-plugin serialization chain so concurrent `put` / `scrubMismatched` /
  /// `remove` read-modify-write cycles on `pluginSecrets.<id>` never clobber
  /// each other across keychain awaits.
  static final _ops = <String, Future<void>>{};

  /// Runs [fn] inside [pluginId]'s per-plugin serialization chain so manifest
  /// schema checks and storage writes execute atomically without races.
  static Future<T> runSerialized<T>(
    String pluginId,
    Future<T> Function() fn,
  ) => _serialized(pluginId, fn);

  static Future<T> _serialized<T>(
    String pluginId,
    Future<T> Function() fn,
  ) {
    final prev = _ops[pluginId] ?? Future<void>.value();
    final completer = Completer<void>();
    final next = completer.future;
    _ops[pluginId] = next;
    return prev.catchError((_) {}).then((_) async {
      try {
        return await fn();
      } finally {
        if (identical(_ops[pluginId], next)) {
          unawaited(_ops.remove(pluginId));
        }
        completer.complete();
      }
    });
  }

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
    try {
      return {
        if (jsonDecode(raw) case final Map<String, Object?> secrets)
          for (final MapEntry(:key, :value) in secrets.entries)
            if (value is String) key: value,
      };
    } on FormatException catch (_, s) {
      // Never log the FormatException itself: its source text can hold secret JSON.
      Loggers.app.warning(
        'Corrupt plugin secrets for $pluginId (invalid JSON)',
        null,
        s,
      );
      return {};
    }
  }

  /// Keeps [values] and [secrets], a null taking one away; returns the keys
  /// that changed and whether persisted non-secret values were modified (so
  /// secret-only edits do not trigger backup/sync writes). The keychain goes
  /// first: refusing, it keeps the rest as it was. Any key written to one store
  /// is scrubbed from the other so a setting changing between secret and
  /// non-secret across versions never leaves stale values behind.
  static Future<({List<String> changed, bool plainChanged})> put(
    String pluginId, {
    required Map<String, Object?> values,
    Map<String, String?> secrets = const {},
  }) => _serialized(
    pluginId,
    () => putUnlocked(pluginId, values: values, secrets: secrets),
  );

  /// Same as [put], for callers already holding [runSerialized] for [pluginId].
  static Future<({List<String> changed, bool plainChanged})> putUnlocked(
    String pluginId, {
    required Map<String, Object?> values,
    Map<String, String?> secrets = const {},
  }) async {
    final changed = <String>[];
    final scrubFromSecrets = <String>{
      for (final key in values.keys)
        if (!secrets.containsKey(key)) key,
    };
    if (secrets.isNotEmpty) {
      final kept = await secretsOf(pluginId);
      final changedSecrets = _merge(kept, secrets);
      var scrubbed = false;
      for (final key in scrubFromSecrets) {
        if (kept.remove(key) != null) scrubbed = true;
      }
      changed.addAll(changedSecrets);
      if (changedSecrets.isNotEmpty || scrubbed) {
        if (kept.isEmpty) {
          await SecureStore.storage.delete(key: _vault(pluginId));
        } else {
          await SecureStore.storage.write(
            key: _vault(pluginId),
            value: jsonEncode(kept),
          );
        }
      }
    } else if (scrubFromSecrets.isNotEmpty) {
      // Best-effort cleanup when only non-secret settings are saved: never
      // block plain settings on devices without a working keychain.
      await scrubMismatchedUnlocked(
        pluginId,
        secretKeys: const {},
        valueKeys: scrubFromSecrets,
      );
    }
    final prop = Stores.setting.pluginSettings;
    final all = prop.fetch();
    final kept = {...?all[pluginId]};
    final changedValues = _merge(kept, values);
    var scrubbedValues = false;
    for (final key in secrets.keys) {
      if (kept.remove(key) != null) scrubbedValues = true;
    }
    final plainChanged = changedValues.isNotEmpty || scrubbedValues;
    if (plainChanged) {
      prop.put({
        for (final e in all.entries)
          if (e.key != pluginId) e.key: e.value,
        if (kept.isNotEmpty) pluginId: kept,
      });
    }
    return (changed: changed..addAll(changedValues), plainChanged: plainChanged);
  }

  /// Removes stored entries whose store no longer matches the manifest's
  /// `secret` classification (e.g. after an upgrade flips a field between
  /// `string` and `secret`), so stale plaintext values never linger in backups.
  /// Returns whether persisted non-secret settings were modified.
  static Future<bool> scrubMismatched(
    String pluginId, {
    required Set<String> secretKeys,
    required Set<String> valueKeys,
  }) => _serialized(
    pluginId,
    () => scrubMismatchedUnlocked(
      pluginId,
      secretKeys: secretKeys,
      valueKeys: valueKeys,
    ),
  );

  /// Same as [scrubMismatched], for callers already holding [runSerialized].
  static Future<bool> scrubMismatchedUnlocked(
    String pluginId, {
    required Set<String> secretKeys,
    required Set<String> valueKeys,
  }) async {
    var removedValues = false;
    if (secretKeys.isNotEmpty && getIt.isRegistered<SettingStore>()) {
      final prop = Stores.setting.pluginSettings;
      final all = prop.fetch();
      final kept = {...?all[pluginId]};
      for (final key in secretKeys) {
        if (kept.remove(key) != null) removedValues = true;
      }
      if (removedValues) {
        prop.put({
          for (final e in all.entries)
            if (e.key != pluginId) e.key: e.value,
          if (kept.isNotEmpty) pluginId: kept,
        });
      }
    }
    if (valueKeys.isNotEmpty) {
      try {
        final kept = await secretsOf(pluginId);
        var removed = false;
        for (final key in valueKeys) {
          if (kept.remove(key) != null) removed = true;
        }
        if (removed) {
          if (kept.isEmpty) {
            await SecureStore.storage.delete(key: _vault(pluginId));
          } else {
            await SecureStore.storage.write(
              key: _vault(pluginId),
              value: jsonEncode(kept),
            );
          }
        }
      } catch (e, s) {
        Loggers.app.warning('Scrubbing mismatched secrets of $pluginId', e, s);
      }
    }
    return removedValues;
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
  /// Returns whether persisted non-secret settings were removed.
  static Future<bool> remove(String pluginId) => _serialized(pluginId, () async {
    var removedValues = false;
    if (getIt.isRegistered<SettingStore>()) {
      final prop = Stores.setting.pluginSettings;
      final all = prop.fetch();
      if (all.containsKey(pluginId)) {
        removedValues = true;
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
    return removedValues;
  });
}
