import 'dart:convert';

import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/theme.dart' show ThemeBackup, ThemeBlobStore;
import 'package:server_box/core/sync/backup_common.dart';
import 'package:server_box/core/sync/category.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/sync_recorder.dart';

Map<String, Object?> mergeDataForKvStore(
  SqliteStore store,
  Map<String, Object?> rows,
) {
  final result = Map<String, Object?>.from(rows)
    ..removeWhere((key, _) => _isLocalOnly(store, key));
  // An older build's stamp on a device-local key would make the merge rewrite
  // this device's own value and take that stamp.
  // TODO: rm once no build that stamps device-local keys is around.
  final ts = result[store.lastUpdateTsKey];
  if (ts != null) {
    result[store.lastUpdateTsKey] = {
      for (final MapEntry(:key, :value) in kvTimestamps(
        ts,
        result.keys.where((key) => key != store.lastUpdateTsKey),
      ).entries)
        if (!store.isDeviceLocalKey(key)) key: value,
    };
  }

  // Mergeable treats an absent key as a deletion. Keep local-only state in
  // the input until fl_lib can expose an internal-key exclusion policy.
  for (final entry
      in store
          .getAllMap(includeInternalKeys: true)
          .entries
          .where((entry) => _isLocalOnly(store, entry.key))) {
    result[entry.key] = entry.value;
  }
  return result;
}

/// Synchronous equivalent of `Mergeable.mergeStore` for the shared SQLite
/// database. The caller owns the outer transaction and delivers [Set] as
/// notifications only after commit.
Set<String> mergeSqliteStore(
  SqliteStore store,
  Map<String, Object?> backupData, {
  required bool force,
}) {
  final incomingTimestamps = kvTimestamps(
    backupData[store.lastUpdateTsKey],
    backupData.keys.where((key) => key != store.lastUpdateTsKey),
  );
  final timestamps = Map<String, int>.from(store.lastUpdateTs ?? const {});
  final current = store.getAllMap(includeInternalKeys: true);
  final currentKeys = current.keys
      .where((key) => key != store.lastUpdateTsKey)
      .toSet();
  final backupKeys = backupData.keys
      .where((key) => key != store.lastUpdateTsKey)
      .toSet();
  final notifications = <String>{};
  var timestampDirty = false;
  var wroteAny = false;

  try {
    for (final key in {...backupKeys, ...currentKeys}) {
      final incomingAt = incomingTimestamps[key];
      final backupTimestamp = incomingAt ?? 0;
      // A restore the user started is their edit now, stamped by the clock as
      // its log op is: the backup's older time would let the snapshot sync put
      // back what it replaced. A non-forced key with no backup timestamp also
      // passes `null` so `_writeKv` stamps it with the clock rather than `0`.
      final at = force ? null : incomingAt;
      final currentTimestamp = timestamps[key] ?? 0;
      final backupHasKey = backupKeys.contains(key);
      final currentHasKey = currentKeys.contains(key);

      if (backupHasKey && !currentHasKey) {
        // Nothing here to protect. A key this device does not hold and has no
        // timestamp for was never written and never deleted, so the backup's
        // copy is the only copy — `0 <= 0` used to drop it, which is every entry
        // of every envelope that carries no timestamps.
        if (!force &&
            currentTimestamp > 0 &&
            backupTimestamp <= currentTimestamp) {
          continue;
        }
        final value = backupData[key];
        if (value == null) continue;
        wroteAny = true;
        final stamped = _writeKv(store, key, value, at: at);
        notifications.add(key);
        if (!store.isInternalKey(key)) {
          timestamps[key] = stamped;
          timestampDirty = true;
        }
        continue;
      }

      if (!backupHasKey && currentHasKey) {
        if (!force && backupTimestamp <= currentTimestamp) continue;
        wroteAny = true;
        final stamped = _deleteKv(store, key, at: at);
        notifications.add(key);
        if (!store.isInternalKey(key)) {
          // Preserve the existing merge contract: a deletion keeps the local
          // timestamp entry unless the backup supplied a newer tombstone.
          timestamps[key] =
              stamped > currentTimestamp ? stamped : currentTimestamp;
          timestampDirty = true;
        }
        continue;
      }

      if (!force && backupTimestamp <= currentTimestamp) continue;
      final value = backupData[key];
      if (const DeepCollectionEquality().equals(value, current[key])) {
        // The same, edited later there: the later stamp, or the two devices'
        // stamps differ for good and so does every backup they write. On a force
        // restore, stamp as an edit now too so a newer remote edit does not
        // overwrite the restored value on the next sync.
        if (!store.isInternalKey(key)) {
          if (force) {
            timestamps[key] = _recordKv(store, key, null);
            timestampDirty = true;
          } else if (backupTimestamp > currentTimestamp) {
            timestamps[key] = backupTimestamp;
            timestampDirty = true;
          }
        }
        continue;
      }
      wroteAny = true;
      final stamped = value == null
          ? _deleteKv(store, key, at: at)
          : _writeKv(store, key, value, at: at);
      notifications.add(key);
      if (!store.isInternalKey(key)) {
        timestamps[key] = value == null && currentTimestamp > stamped
            ? currentTimestamp
            : stamped;
        timestampDirty = true;
      }
    }

    if (timestampDirty) {
      // The map itself, as `KvStore` writes it: a string holding it read the
      // same but made the next backup differ in shape from the other device's.
      wroteAny = true;
      _writeKv(store, store.lastUpdateTsKey, timestamps);
      notifications.add(store.lastUpdateTsKey);
    }
  } finally {
    // Once for the store, even if a later write throws partway through.
    if (wroteAny) SqliteStore.invalidateAllCaches();
  }
  return notifications;
}

/// Writes [key] as the merge decided; when it is a key that syncs, stamps it
/// too ([at]: the backup's time for it, the clock's when null), as
/// `KvStore.onEdit` would. Answers the stamp's time.
int _writeKv(SqliteStore store, String key, Object value, {int? at}) {
  final encoded = json.encode(BackupV2.toJsonValue(value));
  SqliteDb.instance.execute(
    'INSERT INTO kv (store, key, value, updated_at) VALUES (?, ?, ?, ?) '
    'ON CONFLICT (store, key) DO UPDATE SET '
    'value = excluded.value, updated_at = excluded.updated_at;',
    [store.name, key, encoded, SyncClock.now()],
  );
  return _recordKv(store, key, at);
}

int _deleteKv(SqliteStore store, String key, {int? at}) {
  SqliteDb.instance.execute('DELETE FROM kv WHERE store = ? AND key = ?;', [
    store.name,
    key,
  ]);
  return _recordKv(store, key, at);
}

int _recordKv(SqliteStore store, String key, int? at) {
  final fallback = at ?? SyncClock.now();
  if (!SyncedStores.byName.containsKey(store.name)) return fallback;
  if (store.isInternalKey(key) || store.isDeviceLocalKey(key)) return fallback;
  final h = SyncRecorder.record('kv:${store.name}', key, at: at);
  return h == null ? fallback : SyncRecorder.msOf(h);
}

/// [SyncedStores.byName] excluding settings, which have their own section.
Map<String, SqliteStore> get syncedKvStores => {
  for (final MapEntry(:key, :value) in SyncedStores.byName.entries)
    if (key != Stores.setting.name) key: value,
};

bool syncCategoryCoversKvStore(Set<SyncCategory> categories, String name) =>
    switch (SyncCategory.of('kv:$name')) {
      null => true,
      final c => categories.contains(c),
    };

bool kvBackupLacks(Map<String, Object?> local, Map<String, Object?> remote) {
  const tsKey = StoreDefaults.defaultLastUpdateTsKey;
  Map<String, int> stamps(Map<String, Object?> rows) =>
      kvTimestamps(rows[tsKey], rows.keys.where((key) => key != tsKey));
  final localStamps = stamps(local);
  final remoteStamps = stamps(remote);

  for (final key in local.keys) {
    if (isInternalStoreKey(key)) continue;
    final localAt = localStamps[key] ?? 0;
    final remoteAt = remoteStamps[key];
    if (remote.containsKey(key)) {
      if (localAt > (remoteAt ?? 0)) return true;
    } else if (remoteAt == null || localAt > remoteAt) {
      return true;
    }
  }

  // A local tombstone only means `remote` lacks the delete when `remote` still
  // holds the live record with an older stamp; lone tombstones absent on both
  // sides are not adopted by peers and must not trigger ping-pong uploads.
  for (final MapEntry(:key, value: localAt) in localStamps.entries) {
    if (isInternalStoreKey(key) || local.containsKey(key)) continue;
    if (!remote.containsKey(key)) continue;
    if (localAt > (remoteStamps[key] ?? 0)) return true;
  }

  return false;
}

Future<Map<String, Object?>> exportBackupThemes(ThemeBlobStore? blobs) async {
  final export = await ThemeBackup.export(blobs: blobs);
  if (export.skipped.isNotEmpty) {
    backupV2Logger.warning(
      'Themes without a package to carry: ${export.skipped}',
    );
  }
  return export.entries;
}

Map<String, Object?> snapshotBackupStore(SqliteStore store) {
  final rows = store.getAllMap(includeInternalKeys: true);
  rows.removeWhere((key, _) => _isLocalOnly(store, key));
  if (store.lastUpdateTs case final stamps?) {
    final filtered = {
      for (final MapEntry(:key, :value) in stamps.entries)
        if (!store.isInternalKey(key) && !store.isDeviceLocalKey(key))
          key: value,
    };
    if (filtered.isNotEmpty) {
      rows[store.lastUpdateTsKey] = filtered;
    } else {
      rows.remove(store.lastUpdateTsKey);
    }
  }
  return rows;
}

bool _isLocalOnly(SqliteStore store, String key) =>
    (store.isInternalKey(key) && key != store.lastUpdateTsKey) ||
    store.isDeviceLocalKey(key);
