import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:sqlite3/sqlite3.dart';

/// Stack of deferred commit/rollback callbacks for nested savepoints started via
/// [runStoreTransaction]. Each nested frame merges into its parent on commit;
/// rollback runs the frame's rollback hooks and discards its commit hooks.
final _afterCommitStack = <List<void Function()>>[];
final _onRollbackStack = <List<void Function()>>[];
int _outerCommitNonceSeq = 0;

void _runPostCommitCallbacks(List<void Function()> callbacks) {
  for (final cb in callbacks) {
    try {
      cb();
    } catch (e, s) {
      Loggers.app.warning('Store post-commit callback failed', e, s);
    }
  }
}

void _flushOrDeferOuterCommit(
  List<void Function()> commitCallbacks, [
  List<void Function()> rollbackCallbacks = const [],
]) {
  if (commitCallbacks.isEmpty && rollbackCallbacks.isEmpty) return;
  Database? db;
  try {
    db = SqliteDb.instance;
  } catch (_) {
    _runPostCommitCallbacks(commitCallbacks);
    return;
  }
  if (db.autocommit) {
    _runPostCommitCallbacks(commitCallbacks);
    return;
  }
  // An outer `SqliteStore.transact` (e.g. from `fl_lib`'s `SyncRecords.write`)
  // is still open. Write a commit sentinel inside that open transaction so the
  // microtask running after the synchronous transaction exits can tell whether
  // SQLite committed or rolled back the outer transaction.
  final sentinelKey = 'local:tx_commit_${++_outerCommitNonceSeq}';
  var sentinelWritten = false;
  try {
    db.execute(
      'INSERT OR REPLACE INTO sync_state (k, v) VALUES (?, ?);',
      [sentinelKey, '1'],
    );
    sentinelWritten = true;
  } on SqliteException {
    // Historical test fixtures may not have `sync_state`.
  }
  final pendingCommit = List<void Function()>.of(commitCallbacks);
  final pendingRollback = List<void Function()>.of(rollbackCallbacks);
  final capturedDb = db;
  scheduleMicrotask(() {
    if (sentinelWritten) {
      try {
        final rows = capturedDb.select(
          'SELECT 1 FROM sync_state WHERE k = ? LIMIT 1;',
          [sentinelKey],
        );
        if (rows.isEmpty) {
          _runPostCommitCallbacks(pendingRollback);
          return;
        }
        capturedDb.execute(
          'DELETE FROM sync_state WHERE k = ?;',
          [sentinelKey],
        );
      } catch (_) {
        _runPostCommitCallbacks(pendingRollback);
        return;
      }
    }
    _runPostCommitCallbacks(pendingCommit);
  });
}

/// Runs [body] inside `SqliteStore.transact`, deferring callbacks registered
/// via [afterStoreCommit] until the outermost transaction commits and running
/// [onStoreRollback] callbacks if the transaction rolls back.
T runStoreTransaction<T>(T Function() body) {
  final commitFrame = <void Function()>[];
  final rollbackFrame = <void Function()>[];
  _afterCommitStack.add(commitFrame);
  _onRollbackStack.add(rollbackFrame);
  final T result;
  try {
    result = SqliteStore.transact(body);
  } catch (_) {
    _afterCommitStack.removeLast();
    _onRollbackStack.removeLast();
    _runPostCommitCallbacks(rollbackFrame);
    rethrow;
  }
  _afterCommitStack.removeLast();
  _onRollbackStack.removeLast();
  if (_afterCommitStack.isNotEmpty) {
    _afterCommitStack.last.addAll(commitFrame);
    _onRollbackStack.last.addAll(rollbackFrame);
  } else {
    _flushOrDeferOuterCommit(commitFrame, rollbackFrame);
  }
  return result;
}

/// Schedules [callback] to run once the outermost transaction commits, or
/// immediately if no transaction is active.
void afterStoreCommit(void Function() callback) {
  if (_afterCommitStack.isNotEmpty) {
    _afterCommitStack.last.add(callback);
  } else {
    _flushOrDeferOuterCommit([callback]);
  }
}

/// Schedules [callback] to run if the enclosing transaction rolls back.
/// No-op when no transaction is active.
void onStoreRollback(void Function() callback) {
  if (_onRollbackStack.isNotEmpty) {
    _onRollbackStack.last.add(callback);
  } else {
    _flushOrDeferOuterCommit(const [], [callback]);
  }
}

/// One table that carries `updated_at` and `rev`, and the writes that keep
/// them true.
///
/// Separate from `EntityStore` because a store is not always one table: the
/// container settings are two, keyed differently, and both have to be stamped
/// and tombstoned the same way.
class SyncedTable {
  const SyncedTable(this.table, {this.idColumn = 'id'});

  /// One of `the synchronized root tables`.
  final String table;

  /// The column a row is addressed by, and what a tombstone records.
  final String idColumn;

  Database get db => SqliteDb.instance;

  /// Writes one row, leaving columns it does not name alone.
  ///
  /// Not `INSERT OR REPLACE`: that deletes the row and inserts a new one, so
  /// every column absent from the statement goes back to its default. Here
  /// that silently reset `rev` to 0 on every write, which is the one thing
  /// `rev` exists to prevent — two edits in the same millisecond became
  /// indistinguishable again. It would also fire every `ON DELETE CASCADE`
  /// pointing at the row, taking the children with it.
  void upsert(
    List<String> columns,
    List<Object?> values, {
    List<String>? keyColumns,
    String? into,
  }) {
    final keys = keyColumns ?? [idColumn];
    final placeholders = List.filled(columns.length, '?').join(', ');
    final assignments = [
      for (final c in columns)
        if (!keys.contains(c)) '$c = excluded.$c',
    ].join(', ');
    db.execute(
      'INSERT INTO ${into ?? table} (${columns.join(', ')}) '
      'VALUES ($placeholders) '
      'ON CONFLICT (${keys.join(', ')}) DO UPDATE SET $assignments;',
      values,
    );
  }

  /// Marks the record changed, for the incremental sync to select on.
  ///
  /// `rev` moves too: two edits inside one millisecond are indistinguishable
  /// by the clock alone.
  void stamp(String id, {int? at}) {
    final h = SyncRecorder.record(table, id, at: at);
    // The stamp's own time: the snapshot sync compares `updated_at`, and a
    // device given this record by the log stores the stamp's, so both agree
    // and neither takes the other's copy back as newer.
    db.execute(
      'UPDATE $table SET updated_at = ?, rev = rev + 1 WHERE $idColumn = ?;',
      [at ?? (h == null ? SyncClock.now() : SyncRecorder.msOf(h)), id],
    );
    db.execute('DELETE FROM tombstone WHERE tbl = ? AND row_id = ?;', [
      table,
      id,
    ]);
  }

  /// Records that this record existed and no longer does.
  ///
  /// A peer that still holds the row would otherwise read its absence as an
  /// addition and put it back on the next sync.
  void tombstone(String id, {int? at}) {
    final h = SyncRecorder.record(table, id, at: at);
    db.execute(
      'INSERT OR REPLACE INTO tombstone (tbl, row_id, deleted_at) '
      'VALUES (?, ?, ?);',
      [table, id, at ?? (h == null ? SyncClock.now() : SyncRecorder.msOf(h))],
    );
  }

  /// The newest change this table holds, including deletions.
  ///
  /// What `SqliteStore.lastUpdateTs` was for a K-V store, and read for the same
  /// reason: sync compares it against the backup's to decide which side wins. A
  /// delete counts — otherwise a device whose only change was removing a server
  /// looks unchanged and gets the server pushed back to it.
  int get lastModTime {
    final rows = db.select(
      'SELECT MAX(t) AS t FROM ('
      '  SELECT MAX(updated_at) AS t FROM $table'
      '  UNION ALL'
      '  SELECT MAX(deleted_at) FROM tombstone WHERE tbl = ?'
      ');',
      [table],
    );
    return (rows.singleOrNull?['t'] as int?) ?? 0;
  }
}
