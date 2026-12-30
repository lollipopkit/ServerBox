import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/sync/backup_common.dart';
import 'package:server_box/core/sync/backup_remappers.dart';
import 'package:server_box/data/model/app/bak/backup.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/store/migrations/all.dart';
import 'package:server_box/data/store/store_invalidation.dart';
import 'package:server_box/data/store/stores.dart';

/// Restoring a legacy [BackupV1] into this device's stores.
///
/// TODO: remove with [BackupV1] once no supported install can still hold a v1
/// backup.
extension BackupV1Restore on BackupV1 {
  Future<void> merge({bool force = false}) async {
    final curTime = Stores.lastModTime;
    final bakTime = lastModTime ?? 0;
    final shouldRestore = force || curTime < bakTime;
    if (!shouldRestore) {
      backupV1Logger.info('No need to restore, local is newer');
      return;
    }
    final keysBefore = [for (final k in Stores.key.fetch()) k.key];

    final settings_ = settings;
    final restoredSpis = _withRestoredKeyIds(spis);

    SqliteStore.transact(() {
      Stores.key.replaceAll(keys, notify: false);
      final serverIdMap = <String, String>{};
      final finalServerIds = <String>[];
      Stores.server.replaceAllLegacy(
        restoredSpis,
        notify: false,
        outIdMap: serverIdMap,
        outFinalIds: finalServerIds,
      );
      final restoredSnippets = [
        for (final snippet in snippets)
          if (snippet.autoRunOn case final targets?
              when targets.any(serverIdMap.containsKey))
            snippet.copyWith(
              autoRunOn: [
                for (final id in targets) serverIdMap[id] ?? id,
              ],
            )
          else
            snippet,
      ];
      Stores.snippet.replaceAll(restoredSnippets, notify: false);
      Stores.container.restoreLegacyMap(
        container,
        notify: false,
        serverIdMap: serverIdMap,
      );
      for (final finalId in finalServerIds) {
        Stores.pve.restoreOne(finalId, null, notify: false);
      }
      _restoreInto(
        Stores.history,
        historyWithRestoredServerIds(history, serverIdMap),
      );

      if (settings_ != null) {
        _restoreInto(
          Stores.setting,
          settingsWithRestoredServerIds(settings_, serverIdMap),
        );
        if (settings_.isNotEmpty) {
          for (final step in kRestoreSettingsMigrations) {
            step.applySync();
          }
          Stores.setting.migrateLegacyServerSort();
        }
      }
    });

    StoreInvalidation.after(
      const {
        InvalidatedStore.servers,
        InvalidatedStore.keys,
        InvalidatedStore.snippets,
        InvalidatedStore.containers,
      },
      before: StoreBeforeSnapshot(keys: keysBefore),
      fromSync: !force,
    );
    await Provider.reload();
    await RNodes.app.notify();

    backupV1Logger.info('Restore success');
  }

  List<LegacySpiData> _withRestoredKeyIds(List<LegacySpiData> spis) {
    final restored = <String, String>{};
    for (final key in keys) {
      if (Stores.key.fetchOneRaw(key.id) != null) continue;
      final local = Stores.key.fetchByName(key.name)?.id;
      if (local != null && local != key.id) restored[key.id] = local;
    }
    if (restored.isEmpty) return spis;

    return [
      for (final data in spis)
        if (data.ssh case final ssh?
            when ssh.resolvedKeyIds.any(restored.containsKey))
          data.copyWith(
            ssh: () => ssh.copyWith(
              keyIds: () => [
                for (final id in ssh.resolvedKeyIds) restored[id] ?? id,
              ],
            ),
          )
        else
          data,
    ];
  }
}

void _restoreInto(SqliteStore store, Map<String, Object?> incoming) {
  for (final key in store.keys().difference(incoming.keys.toSet())) {
    if (store.isDeviceLocalKey(key)) continue;
    store.remove(key, updateLastUpdateTsOnRemove: false);
  }
  for (final entry in incoming.entries) {
    if (store.isDeviceLocalKey(entry.key)) continue;
    final value = entry.value;
    if (value == null) {
      store.remove(entry.key, updateLastUpdateTsOnRemove: false);
      continue;
    }
    store.set(entry.key, value, updateLastUpdateTsOnSet: false);
  }
}
