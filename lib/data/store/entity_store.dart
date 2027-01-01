import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show protected;
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/store_tx.dart';
import 'package:sqlite3/sqlite3.dart';

export 'package:server_box/data/store/store_tx.dart'
    show SyncedTable, afterStoreCommit, onStoreRollback, runStoreTransaction;

/// Raised when a write would collide with a `UNIQUE` column.
///
/// Names are unique in the schema rather than in the two pages that can create
/// a record, so this is where a duplicate is found. The pages turn it into a
/// message; without it the failure is a raw `SqliteException` on the way out of
/// a button handler.
class DuplicateNameException implements Exception {
  const DuplicateNameException(this.name);

  final String name;

  @override
  String toString() => 'DuplicateNameException: $name';
}

/// Raised when deleting a shared object (credential, node, or Tailscale
/// account) that is still referenced by active servers or nodes (#2107).
class SharedObjectInUseException implements Exception {
  const SharedObjectInUseException({
    required this.objectId,
    this.affectedServerIds = const {},
    this.referencingNodeIds = const {},
  });

  final String objectId;
  final Set<String> affectedServerIds;
  final Set<String> referencingNodeIds;

  @override
  String toString() =>
      'SharedObjectInUseException($objectId, '
      'servers: ${affectedServerIds.length}, '
      'nodes: ${referencingNodeIds.length})';
}

/// Raised when deleting a server discovers surviving servers whose routes
/// would be removed beyond the set the user confirmed (#2107).
class DeleteImpactChangedException implements Exception {
  const DeleteImpactChangedException(
    this.affectedServerIds, {
    this.serversLeftWithoutEnabledRoute = const {},
  });

  final Set<String> affectedServerIds;
  final Set<String> serversLeftWithoutEnabledRoute;

  @override
  String toString() =>
      'DeleteImpactChangedException(affected: ${affectedServerIds.length}, '
      'leftEmpty: ${serversLeftWithoutEnabledRoute.length})';
}

/// A store whose records are rows in a table of their own.
///
/// Not a [KvStore]: there is no key-addressed `get`/`set` here, because the
/// point of the move was that these records have columns, relations and
/// constraints. What it keeps is the shape the app already talks to —
/// [fetch], [fetchOneRaw], [put], [delete] — so a caller passing a model
/// around never learns which of the two backs it.
///
/// Change notification replaces what `box.watch()` and `SqliteStore.watch()`
/// gave: SQLite has no change feed, so writes announce themselves.
abstract class EntityStore<T extends Object> {
  /// The table this store owns, one of `the synchronized root tables`.
  ///
  /// A getter rather than a constructor argument: the name is fixed by the
  /// schema Drift owns, so there is nothing for a caller to choose.
  String get table;

  /// The column a row is addressed by.
  String get idColumn => 'id';

  /// Whether [table] carries a local `held` column for tombstoned rows kept
  /// around while still referenced by another record (#2107).
  bool get hasHeldColumn => false;

  late final SyncedTable synced = SyncedTable(table, idColumn: idColumn);

  Database get db => SqliteDb.instance;

  final _changes = StreamController<void>.broadcast();
  final _edits = StreamController<void>.broadcast();
  List<T>? _cache;

  /// Fires after any write through this store.
  Stream<void> watch() => _changes.stream;

  /// Fires after a local edit through this store (not an incoming sync).
  Stream<void> watchEdits() => _edits.stream;

  /// The id of [item], which is never something the user typed.
  String idOf(T item);

  /// The user-typed name of [item], used only to describe a collision.
  String? nameOf(T item) => null;

  /// [item] as a backup carries it.
  Map<String, dynamic> toJson(T item);

  /// Serializes an unpersisted candidate value without overlaying DB side-state
  /// keyed by [idOf] (such as pending reference links). Defaults to [toJson].
  Map<String, dynamic> toValueJson(T item) => toJson(item);

  /// Reads the record for [id] serialized to JSON without exposing `T` to
  /// heterogeneous sync callers.
  Map<String, dynamic>? readJsonById(String id) {
    final item = fetchOneRaw(id);
    return item == null ? null : toJson(item);
  }

  /// Whether the stored record [id] equals [json] (re-keyed to [id]) in every
  /// value field.
  bool matchesValueJson(String id, Map<String, dynamic> json) {
    final item = fetchOneRaw(id);
    final incoming = fromJson({...json, 'id': id});
    if (item == null || incoming == null) return false;
    return jsonEncode(toJson(item)) == jsonEncode(toValueJson(incoming));
  }

  /// Decodes one record from backup/sync JSON. May throw on malformed input;
  /// callers go through [fromJson] so failures are logged and skipped cleanly.
  T decodeJson(Map<String, dynamic> json);

  /// Decodes one record from incoming sync JSON and returns bound write and
  /// link callbacks so heterogeneous sync code never dispatches covariantly on
  /// an erased `Object`.
  ({void Function() write, void Function() writeLinks})? decodeForSync(
    Map<String, dynamic> json,
  ) {
    final item = fromJson(json);
    if (item == null) return null;
    return (
      write: () => writeForSync(item),
      writeLinks: () => writeLinks(item),
    );
  }

  /// Rebuilds one record from what a backup carried.
  ///
  /// Returns null for anything unreadable — a restore skips that record rather
  /// than failing over it, and logs a warning in both debug and release builds.
  T? fromJson(Map<String, dynamic> json) {
    try {
      return decodeJson(json);
    } catch (e, s) {
      Loggers.app.warning('Failed to parse $table record from JSON', e, s);
      return null;
    }
  }

  /// The incoming record, given the id it should be written under.
  ///
  /// The default is the id it arrived with. A store whose records were keyed by
  /// name before ids existed overrides this: a backup from then carries no id,
  /// `fromJson` generates a fresh one on every decode, and without matching the
  /// name to what is already here, restoring the same file twice would try to
  /// insert the record again — which the unique name refuses.
  T reconcile(T incoming) => incoming;

  /// Reads every record. Implementations do this in as few statements as they
  /// can: a query per row is what the key-value layout forced and this exists
  /// to stop.
  List<T> readAll();

  /// Every record, cached until the next write.
  ///
  /// A copy, so a caller sorting or filtering the result cannot reorder the
  /// cache everyone else reads. The cache is dropped by the write methods
  /// rather than by watching the database, because nothing can reach these
  /// tables except through here.
  List<T> fetch() => List<T>.from(_cache ??= readAll());

  T? fetchOne(String? id) => id == null ? null : fetchOneRaw(id);

  T? fetchOneRaw(String id) {
    final all = _cache ??= readAll();
    // By id, built once per cached list: a restore looks up each record it
    // writes, which scanning made quadratic.
    if (!identical(_indexed, all)) {
      _byId = {for (final item in all) idOf(item): item};
      _indexed = all;
    }
    return _byId[id];
  }

  List<T>? _indexed;
  Map<String, T> _byId = const {};

  /// The record called [name], for stores where names are unique.
  ///
  /// Used by `reconcile` and by imports keyed by name. Linear scan over the
  /// cached list, which is also what every previous per-store `fetchByName`
  /// did — the tables are at most a few hundred rows.
  T? fetchByName(String name) {
    for (final item in _cache ??= readAll()) {
      if (nameOf(item) == name) return item;
    }
    return null;
  }

  List<String> keys() => (_cache ??= readAll()).map(idOf).toList();

  /// Whether any row with [id] exists directly in [table] (including `held = 1`
  /// rows hidden from [fetch] and bypassing the in-memory cache).
  bool hasRawId(String id) => db
      .select('SELECT 1 FROM $table WHERE $idColumn = ? LIMIT 1;', [id])
      .isNotEmpty;

  /// Every primary-key ID currently present in [table] (including `held = 1`
  /// rows), read directly from SQLite.
  Set<String> allRawIds() => {
    for (final row in db.select('SELECT $idColumn AS id FROM $table;'))
      row['id'] as String,
  };

  /// Whether [id] is currently stored as a `held = 1` row in [table].
  bool isHeld(String id) {
    if (!hasHeldColumn) return false;
    return db
        .select(
          'SELECT 1 FROM $table WHERE $idColumn = ? AND held = 1 LIMIT 1;',
          [id],
        )
        .isNotEmpty;
  }

  /// All IDs in [table] currently marked `held = 1` (or inheriting held state
  /// from a held owner server).
  Set<String> heldIds() =>
      hasHeldColumn ? HeldRows.heldIds(db, table) : const {};

  /// Whether [id] currently has a deferred pending sync record in `sync_state`.
  bool hasPendingRecord(String id) => PendingRefs.hasPendingRecord(db, table, id);

  /// Generates a fresh ID that collides neither with [exclude], nor any raw
  /// row in [table] (including held rows), nor optionally any deferred pending
  /// record in `sync_state`.
  String generateFreshId({
    Set<String> exclude = const {},
    bool checkPending = false,
  }) {
    while (true) {
      final candidate = ShortId.generate();
      if (exclude.contains(candidate)) continue;
      if (checkPending && hasPendingRecord(candidate)) continue;
      if (!hasRawId(candidate)) return candidate;
    }
  }

  /// Deletes or marks `held` the row for [id] during a snapshot [merge]
  /// deletion.
  ///
  /// Subclasses with dependent tables or post-commit cleanup (`ServerStore`,
  /// `NodeStore`) override this hook instead of branching on [table] inside
  /// [merge]. Always runs inside [merge]'s open transaction; the caller still
  /// clears generic pending record/link state and writes the tombstone.
  void deleteRowForMerge(
    String id, {
    required int? at,
    required bool force,
  }) {
    if (hasHeldColumn && HeldRows.isReferenced(db, table, id)) {
      HeldRows.markHeld(db, table, id);
    } else {
      db.execute('DELETE FROM $table WHERE $idColumn = ?;', [id]);
    }
  }

  /// Sibling stores whose caches and listeners must be dropped/invalidated
  /// alongside this store whenever [put] commits.
  @protected
  Iterable<EntityStore<Object>?> get relatedStoresForPut => const [];

  /// Writes [item], as one transaction with its child rows.
  void put(T item) {
    try {
      runStoreTransaction(() {
        onStoreRollback(_clearCache);
        write(item);
        writeLinks(item, strict: true);
        PendingRefs.clearPending(db, table, idOf(item));
        synced.stamp(idOf(item));
      });
    } on SqliteException catch (e) {
      if (e.extendedResultCode == _uniqueViolation) {
        throw DuplicateNameException(nameOf(item) ?? idOf(item));
      }
      rethrow;
    }
    finishWrite(related: relatedStoresForPut);
  }

  static const _uniqueViolation = 2067; // SQLITE_CONSTRAINT_UNIQUE

  /// Inserts or replaces the row and its children. Called inside a
  /// transaction, with the timestamp applied afterwards.
  void write(T item);

  /// Writes [item] for an incoming sync operation. Subclasses that alter write
  /// side effects during sync (such as suppressing displaced-row stamps)
  /// override this instead of special-casing at the sync layer.
  void writeForSync(T item) => write(item);

  /// Links [item] to other records (same table or sibling entity tables).
  ///
  /// A second pass, because a foreign key pointing into this table or another
  /// synced entity table cannot be satisfied while a batch is still being
  /// written: a jump host is a server and a private key may arrive later in
  /// the same sync batch. Writing links inline dropped forward references.
  ///
  /// When [strict] is true (interactive [put] / rename), missing targets are
  /// not filtered out so foreign keys reject stale references instead of
  /// silently dropping them.
  /// Batch entry point for [writeLinks], called once all rows of [merge] or
  /// [replaceAll] have been written. Subclasses with inter-record dependencies
  /// (such as [ServerStore] lifting legacy jump chains) may override this to
  /// order [items] topologically before writing links.
  void writeLinksBatch(List<T> items, {bool strict = false}) {
    for (final item in items) {
      writeLinks(item, strict: strict);
    }
  }

  void writeLinks(T item, {bool strict = false}) {}

  void upsert(
    List<String> columns,
    List<Object?> values, {
    List<String>? keyColumns,
    String? into,
  }) => synced.upsert(columns, values, keyColumns: keyColumns, into: into);

  void update(T old, T neu) {
    if (idOf(old) != idOf(neu)) {
      // An id is not something the user edits, so this is a bug rather than a
      // rename. Renaming what the user *did* type is an ordinary column write.
      throw ArgumentError('cannot change the id of a $T');
    }
    put(neu);
  }

  void delete(T item) => deleteById(idOf(item));

  void deleteById(String id, {bool notify = true}) {
    runStoreTransaction(() {
      onStoreRollback(_clearCache);
      // Children go with it: every child table declares ON DELETE CASCADE, so
      // this is one statement rather than the six the old code hand-wrote —
      // and the four it forgot.
      db.execute('DELETE FROM $table WHERE $idColumn = ?;', [id]);
      PendingRefs.clearForRecord(db, table, id);
      synced.tombstone(id);
    });
    finishWrite(notify: notify);
  }

  /// Hook run synchronously inside [clear]'s transaction right after rows are
  /// deleted, so subclasses can clean up auxiliary state atomically.
  void onClearedInTransaction() {}

  /// `Future<bool>` to match `SqliteStore.clear`, which callers guard on: a
  /// store is a store at the call site, whichever shape backs it. Failure is a
  /// throw, so this only ever answers true.
  Future<bool> clear() async {
    runStoreTransaction(() {
      onStoreRollback(_clearCache);
      for (final id in keys()) {
        synced.tombstone(id);
      }
      db.execute('DELETE FROM $table;');
      PendingRefs.clearForTable(db, table);
      onClearedInTransaction();
    });
    finishWrite();
    return true;
  }

  int get lastModTime => synced.lastModTime;

  /// SQL returning active live `(id, updated_at)` rows for snapshot exports and
  /// LWW merges. Subclasses whose rows inherit held state from an owning server
  /// (`NodeStore`, `CredentialStore`) override this to exclude rows owned by
  /// held servers so snapshot timestamps stay consistent with [readAll].
  String get liveTimestampsSql =>
      'SELECT $idColumn AS id, updated_at FROM $table'
      '${hasHeldColumn ? ' WHERE held = 0' : ''};';

  /// When each record last changed, deletions included.
  ///
  /// A tombstone's id is in here with the time it was deleted and *not* in
  /// [getAllMap], which is what tells a merging peer the record was removed
  /// rather than never seen.
  Map<String, int> get timestamps => {
    for (final row in db.select(liveTimestampsSql))
      row['id'] as String: row['updated_at'] as int? ?? 0,
    for (final row in db.select(
      'SELECT row_id, deleted_at FROM tombstone WHERE tbl = ?;',
      [table],
    ))
      row['row_id'] as String: row['deleted_at'] as int? ?? 0,
  };

  /// IDs currently recorded in `tombstone` for this table.
  Set<String> get tombstonedIds {
    try {
      return {
        for (final row in db.select(
          'SELECT row_id FROM tombstone WHERE tbl = ?;',
          [table],
        ))
          if (row['row_id'] case final String id when id.isNotEmpty) id,
      };
    } on SqliteException {
      return const {};
    }
  }

  /// Everything this store holds, in the shape a backup carries.
  ///
  /// The timestamps ride along under the same key a K-V store uses, so one
  /// envelope describes both kinds of store and [merge] can be the same
  /// last-write-wins rule on either side.
  Map<String, Object?> getAllMap() => {
    for (final item in fetch()) idOf(item): toJson(item),
    lastModKey: timestamps,
  };

  /// [getAllMap]'s ids and timestamps, without encoding a record: all a
  /// comparison of the two sides reads.
  Map<String, Object?> get stampsOnly => {
    for (final item in _cache ??= readAll()) idOf(item): null,
    lastModKey: timestamps,
  };

  /// Matches `KvStore.lastUpdateTsKey`, and starts with the internal prefix so
  /// nothing mistakes it for a record.
  static const lastModKey = StoreDefaults.defaultLastUpdateTsKey;

  /// Folds a backup's records into this store, newest write winning per record.
  ///
  /// [force] takes the backup's version of every record regardless of when
  /// either side changed. Otherwise a record moves only if the backup's
  /// timestamp is the later one — which is also how a delete travels: the id is
  /// in the backup's timestamps and not among its records.
  ///
  /// Returns whether anything changed, which is what tells a provider to
  /// reload. [appliedIds] collects the ids the backup won — the ones written or
  /// deleted here — for a caller that has to apply something of its own to the
  /// same records and must not apply it to the ones this device kept.
  ///
  /// Without [byName], no record is matched to this device's by name
  /// ([reconcile]): the caller decided each one's id already.
  bool merge(
    Map<String, Object?> backupData, {
    required bool force,
    bool notify = true,
    Set<String>? appliedIds,
    bool byName = true,
  }) {
    final incoming = parseTimestamps(backupData[lastModKey]);
    final current = timestamps;
    final records = backupData.keys
        .where((k) => !k.startsWith(StoreDefaults.prefixKey))
        .toSet();

    var changed = false;
    runStoreTransaction(() {
      onStoreRollback(_clearCache);
      final written = <T>[];
      for (final id in {...records, ...current.keys}) {
        final bakTs = incoming[id];
        final known = current.containsKey(id);
        // A record this device has never seen is an addition. Comparing
        // timestamps first made `0 <= 0` a tie and dropped every record from a
        // backup that carries none — which is every older envelope.
        if (!force && known && (bakTs ?? 0) <= (current[id] ?? 0)) continue;
        // And a record with no timestamp is stamped as now. Stamping 0 would
        // leave it looking older than anything, and the next sync would take
        // it straight back out.
        // A restore the user started is their edit now: stamped by the
        // clock, as its log op is, or the snapshot sync reads the backup's
        // older time and puts back what it replaced.
        final at = force ? null : bakTs ?? SyncClock.now();

        if (!records.contains(id)) {
          // Only a record the backup knew about and no longer holds is a
          // delete; one it never had a timestamp for says nothing.
          if (!known || bakTs == null) continue;
          deleteRowForMerge(id, at: at, force: force);
          PendingRefs.clearForRecord(db, table, id);
          synced.tombstone(id, at: at);
          appliedIds?.add(id);
          changed = true;
          continue;
        }

        final raw = backupData[id];
        if (raw is! Map) continue;
        final json = Map<String, dynamic>.from(raw);
        // A record written before ids existed carries none — the map key was
        // its name and that was the whole of its identity. Every `fromJson`
        // here requires an id, so such a record decoded to null and was
        // skipped, which took the entire store with it: the pass that re-points
        // a server at its key or its BMC account by name then had nothing to
        // point at, and the server lost the reference or was skipped outright.
        // `reconcile` is what turns the name back into this device's id.
        final idLess = json['id'] == null;
        if (idLess) json['id'] = id;
        final item = fromJson(json);
        if (item == null) continue;
        try {
          // By name only for a restore, or a record without an id: in a sync
          // another device's record of the same name is another record, as
          // the operation log has it (`SyncRecords`); taking it for this
          // one's overwrote it.
          final resolved = byName && (force || idLess) ? reconcile(item) : item;
          // Savepoint per record so a failure in a child-table write rolls
          // back the parent upsert and child DELETEs instead of leaving a
          // half-written row committed.
          runStoreTransaction(() {
            write(resolved);
            synced.stamp(idOf(resolved), at: at);
          });
          written.add(resolved);
          appliedIds?.add(idOf(resolved));
          changed = true;
        } on SqliteException catch (e) {
          // One record that cannot be written must not fail the restore: a
          // backup can name a server this device deleted, and refusing the
          // whole file over it would leave the user with neither copy.
          Loggers.app.warning('Restore skipped $table/$id', e);
        }
      }
      // Once every row exists, so a reference to one written later still lands.
      writeLinksBatch(written);
    });
    if (changed) {
      finishWrite(notify: notify, fromSync: !force);
    }
    return changed;
  }

  /// Replaces everything with [items], for the v1 backup format, which carries
  /// no per-record timestamps and so can only be taken or left whole.
  ///
  /// Whole means whole: a write that fails takes the transaction with it. This
  /// used to log the record and carry on, but it had already deleted
  /// everything — so a backup whose records this schema cannot accept left the
  /// user with the rows gone and only some of the replacements written, and a
  /// warning in a log as the only sign. [merge] can afford to skip a record
  /// because it never removes what it is not replacing; this cannot.
  bool replaceAll(
    Iterable<T> items, {
    bool notify = true,
    bool fromSync = false,
  }) {
    runStoreTransaction(() {
      onStoreRollback(_clearCache);
      for (final id in keys()) {
        synced.tombstone(id);
      }
      db.execute('DELETE FROM $table;');
      PendingRefs.clearForTable(db, table);
      onClearedInTransaction();
      final written = <T>[];
      for (final item in items) {
        final resolved = reconcile(item);
        write(resolved);
        written.add(resolved);
        synced.stamp(idOf(resolved));
      }
      // Once every row exists — see [writeLinks].
      writeLinksBatch(written);
    });
    finishWrite(notify: notify, fromSync: fromSync);
    return true;
  }

  /// Parses a store's `lastModKey` map using the exact integer-only rule
  /// applied by [merge], so backup planners and merges always agree on winners.
  static Map<String, int> parseTimestamps(Object? raw) {
    final decoded = raw is String ? _tryDecode(raw) : raw;
    if (decoded is! Map) return const {};
    return {
      for (final entry in decoded.entries)
        if (entry.value is int) '${entry.key}': entry.value as int,
    };
  }

  static Object? _tryDecode(String raw) {
    try {
      return json.decode(raw);
    } catch (_) {
      return null;
    }
  }

  /// The currently cached items, or `null` if the store has not been fetched
  /// since the last invalidation/drop.
  List<T>? get cached => _cache;

  void _clearCache() {
    _cache = null;
    _indexed = null;
    _byId = const {};
  }

  /// Drops the cache without announcing anything.
  ///
  /// For a reader that wants to re-read — a provider reloading after a
  /// restore. [invalidate] is for a writer, and telling every listener to
  /// re-read because one of them chose to would be a loop.
  void dropCache() => _clearCache();

  /// Completes a mutating write: drops this store's cache (and each non-null
  /// store in [related]), registers rollback cache drops in case an outer
  /// transaction aborts, and schedules post-commit invalidation when [notify]
  /// is true.
  @protected
  void finishWrite({
    bool notify = true,
    bool fromSync = false,
    Iterable<EntityStore<Object>?> related = const [],
  }) {
    final stores = <EntityStore<Object>>[
      for (final store in related) ?store,
    ];
    void dropAll() {
      _clearCache();
      for (final store in stores) {
        store._clearCache();
      }
    }

    dropAll();
    onStoreRollback(dropAll);
    if (notify) {
      afterStoreCommit(() {
        for (final store in stores) {
          store.invalidate(fromSync: fromSync);
        }
        invalidate(fromSync: fromSync);
      });
    }
  }

  void invalidate({bool fromSync = false}) {
    _clearCache();
    if (!_changes.isClosed) _changes.add(null);
    if (!fromSync && !_edits.isClosed) _edits.add(null);
  }
}
