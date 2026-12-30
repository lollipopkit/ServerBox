import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:sqlite3/sqlite3.dart';

/// Result of reading a single key from `sync_state`, distinguishing an absent
/// row from a storage or decode failure.
sealed class SyncStateRead<T> {
  const SyncStateRead();
}

/// The row was found and decoded to [value].
final class SyncStateFound<T> extends SyncStateRead<T> {
  const SyncStateFound(this.value);

  final T value;
}

/// The key does not exist (or the `sync_state` table is absent in a historical
/// pre-`sync_state` fixture).
final class SyncStateMissing<T> extends SyncStateRead<T> {
  const SyncStateMissing();
}

/// Reading or decoding failed due to a storage error or corrupt payload.
final class SyncStateError<T> extends SyncStateRead<T> {
  const SyncStateError();
}

/// Typed persistence helper for the local-only `sync_state(k, v)` table.
///
/// Isolates historical missing-table [SqliteException] handling at the SQLite
/// boundary, catches and logs corrupt JSON ([FormatException]) and unexpected
/// shapes ([TypeError]) via [Loggers.app.warning], and distinguishes storage
/// failures (`null` / `false`) from empty state.
abstract final class LocalSyncState {
  static Database? _resolveDb(Database? db, String op, String key) {
    if (db != null) return db;
    if (SqliteDb.isOpen) return SqliteDb.instance;
    Loggers.app.warning('sync_state $op skipped for "$key": database not open');
    return null;
  }

  /// Returns whether `sync_state` is absent in [db] (e.g. historical migration
  /// fixtures created before `sync_state` existed). Any error while probing
  /// `sqlite_master` returns `false` so real storage errors are never hidden.
  static bool _isMissingTable(Database db) {
    try {
      return db
          .select(
            'SELECT 1 FROM sqlite_master '
            "WHERE type = 'table' AND name = 'sync_state' LIMIT 1;",
          )
          .isEmpty;
    } catch (_) {
      return false;
    }
  }

  static ({bool ok, String? value}) _selectOne(Database? db, String key) {
    final handle = _resolveDb(db, 'read', key);
    if (handle == null) return (ok: false, value: null);
    try {
      final row = handle
          .select('SELECT v FROM sync_state WHERE k = ? LIMIT 1;', [key])
          .firstOrNull;
      return (ok: true, value: row?['v'] as String?);
    } on SqliteException catch (e, s) {
      if (_isMissingTable(handle)) return (ok: true, value: null);
      Loggers.app.warning('Failed to read sync_state["$key"]', e, s);
      return (ok: false, value: null);
    } catch (e, s) {
      Loggers.app.warning('Failed to read sync_state["$key"]', e, s);
      return (ok: false, value: null);
    }
  }

  static ({bool ok, List<({String suffix, String raw})> rows}) _selectPrefix(
    Database? db,
    String prefix,
  ) {
    final handle = _resolveDb(db, 'prefix read', prefix);
    if (handle == null) return (ok: false, rows: const []);
    try {
      final result = handle.select(
        'SELECT k, v FROM sync_state WHERE substr(k, 1, ?) = ?;',
        [prefix.length, prefix],
      );
      return (
        ok: true,
        rows: [
          for (final row in result)
            (
              suffix: (row['k'] as String).substring(prefix.length),
              raw: row['v'] as String,
            ),
        ],
      );
    } on SqliteException catch (e, s) {
      if (_isMissingTable(handle)) return (ok: true, rows: const []);
      Loggers.app.warning('Failed to scan sync_state["$prefix*"]', e, s);
      return (ok: false, rows: const []);
    } catch (e, s) {
      Loggers.app.warning('Failed to scan sync_state["$prefix*"]', e, s);
      return (ok: false, rows: const []);
    }
  }

  /// Reads raw string value for [key], distinguishing missing vs storage error.
  static SyncStateRead<String> readStringEntry(String key, {Database? db}) {
    final res = _selectOne(db, key);
    if (!res.ok) return const SyncStateError();
    final value = res.value;
    if (value == null) return const SyncStateMissing();
    return SyncStateFound(value);
  }

  /// Reads raw string value for [key], returning `null` when absent or failed.
  static String? readString(String key, {Database? db}) =>
      switch (readStringEntry(key, db: db)) {
        SyncStateFound(:final value) => value,
        SyncStateMissing() || SyncStateError() => null,
      };

  /// Reads and decodes JSON at [key], returning [ifMissing] when the key (or
  /// `sync_state` table) is absent and `null` on storage or decode failures.
  static T? readJson<T>(
    String key, {
    Database? db,
    required T? Function(Object? decoded) parse,
    T? ifMissing,
  }) {
    final res = _selectOne(db, key);
    if (!res.ok) return null;
    final raw = res.value;
    if (raw == null) return ifMissing;
    try {
      return parse(jsonDecode(raw));
    } on FormatException catch (e, s) {
      Loggers.app.warning('Corrupt JSON in sync_state["$key"]', e, s);
      return null;
    } on TypeError catch (e, s) {
      Loggers.app.warning('Unexpected JSON type in sync_state["$key"]', e, s);
      return null;
    }
  }

  /// Reads a JSON object at [key]. Returns an empty map when absent, or `null`
  /// on storage failure, corrupt JSON, or non-map payload.
  static Map<String, dynamic>? readJsonMap(String key, {Database? db}) =>
      readJson<Map<String, dynamic>>(
        key,
        db: db,
        ifMissing: const {},
        parse: (decoded) => Map<String, dynamic>.from(decoded as Map),
      );

  /// Reads a JSON array at [key]. Returns an empty list when absent, or `null`
  /// on storage failure, corrupt JSON, or non-list payload.
  static List<Object?>? readJsonList(String key, {Database? db}) =>
      readJson<List<Object?>>(
        key,
        db: db,
        ifMissing: const [],
        parse: (decoded) => List<Object?>.from(decoded as List),
      );

  /// Scans all keys starting with [prefix] and decodes each row's JSON.
  ///
  /// Returns `null` on storage failure and an empty map when no keys match (or
  /// when `sync_state` does not exist). Corrupt individual rows are logged via
  /// [Loggers.app.warning] and skipped so healthy sibling rows survive.
  static Map<String, T>? readPrefixJson<T>(
    String prefix, {
    Database? db,
    required T? Function(String suffix, Object? decoded) parse,
  }) {
    final res = _selectPrefix(db, prefix);
    if (!res.ok) return null;
    if (res.rows.isEmpty) return const {};
    final out = <String, T>{};
    for (final (:suffix, :raw) in res.rows) {
      try {
        final parsed = parse(suffix, jsonDecode(raw));
        if (parsed != null) out[suffix] = parsed;
      } on FormatException catch (e, s) {
        Loggers.app.warning(
          'Corrupt JSON in sync_state["$prefix$suffix"]',
          e,
          s,
        );
      } on TypeError catch (e, s) {
        Loggers.app.warning(
          'Unexpected JSON type in sync_state["$prefix$suffix"]',
          e,
          s,
        );
      }
    }
    return out;
  }

  /// Whether [key] exists in `sync_state`. Returns `null` on storage failure.
  static bool? hasKey(String key, {Database? db}) =>
      hasAnyKey([key], db: db);

  /// Whether any of [keys] exists in `sync_state`. Returns `null` on storage
  /// failure.
  static bool? hasAnyKey(Iterable<String> keys, {Database? db}) {
    final keyList = keys.toList();
    if (keyList.isEmpty) return false;
    final handle = _resolveDb(db, 'exists', keyList.first);
    if (handle == null) return null;
    try {
      final placeholders = List.filled(keyList.length, '?').join(', ');
      return handle
          .select(
            'SELECT 1 FROM sync_state WHERE k IN ($placeholders) LIMIT 1;',
            keyList,
          )
          .isNotEmpty;
    } on SqliteException catch (e, s) {
      if (_isMissingTable(handle)) return false;
      Loggers.app.warning('Failed to probe sync_state keys $keyList', e, s);
      return null;
    } catch (e, s) {
      Loggers.app.warning('Failed to probe sync_state keys $keyList', e, s);
      return null;
    }
  }

  /// Upserts a raw string [value] at [key]. Returns `false` on failure.
  static bool writeString(String key, String value, {Database? db}) {
    final handle = _resolveDb(db, 'write', key);
    if (handle == null) return false;
    try {
      handle.execute(
        'INSERT INTO sync_state (k, v) VALUES (?, ?) '
        'ON CONFLICT (k) DO UPDATE SET v = excluded.v;',
        [key, value],
      );
      return true;
    } on SqliteException catch (e, s) {
      if (_isMissingTable(handle)) return false;
      Loggers.app.warning('Failed to write sync_state["$key"]', e, s);
      return false;
    } catch (e, s) {
      Loggers.app.warning('Failed to write sync_state["$key"]', e, s);
      return false;
    }
  }

  /// Encodes [value] as JSON and upserts it at [key]. Returns `false` on
  /// failure.
  static bool writeJson(String key, Object? value, {Database? db}) {
    final String encoded;
    try {
      encoded = jsonEncode(value);
    } catch (e, s) {
      Loggers.app.warning('Failed to encode JSON for sync_state["$key"]', e, s);
      return false;
    }
    return writeString(key, encoded, db: db);
  }

  /// Atomically inserts [value] at [key] only if absent, returning the
  /// persisted value (existing or inserted), or `null` on storage failure.
  static String? putIfAbsent(String key, String value, {Database? db}) {
    final handle = _resolveDb(db, 'putIfAbsent', key);
    if (handle == null) return null;
    try {
      handle.execute(
        'INSERT INTO sync_state (k, v) VALUES (?, ?) '
        'ON CONFLICT (k) DO NOTHING;',
        [key, value],
      );
      return handle
              .select('SELECT v FROM sync_state WHERE k = ? LIMIT 1;', [key])
              .firstOrNull?['v']
          as String?;
    } on SqliteException catch (e, s) {
      if (_isMissingTable(handle)) return null;
      Loggers.app.warning('Failed to putIfAbsent sync_state["$key"]', e, s);
      return null;
    } catch (e, s) {
      Loggers.app.warning('Failed to putIfAbsent sync_state["$key"]', e, s);
      return null;
    }
  }

  /// Deletes [key] from `sync_state`. Returns `false` on storage failure.
  static bool delete(String key, {Database? db}) {
    final handle = _resolveDb(db, 'delete', key);
    if (handle == null) return false;
    try {
      handle.execute('DELETE FROM sync_state WHERE k = ?;', [key]);
      return true;
    } on SqliteException catch (e, s) {
      if (_isMissingTable(handle)) return false;
      Loggers.app.warning('Failed to delete sync_state["$key"]', e, s);
      return false;
    } catch (e, s) {
      Loggers.app.warning('Failed to delete sync_state["$key"]', e, s);
      return false;
    }
  }

  /// Deletes every key starting with [prefix] from `sync_state`. Returns
  /// `false` on storage failure.
  static bool deletePrefix(String prefix, {Database? db}) {
    final handle = _resolveDb(db, 'deletePrefix', prefix);
    if (handle == null) return false;
    try {
      handle.execute('DELETE FROM sync_state WHERE substr(k, 1, ?) = ?;', [
        prefix.length,
        prefix,
      ]);
      return true;
    } on SqliteException catch (e, s) {
      if (_isMissingTable(handle)) return false;
      Loggers.app.warning('Failed to delete sync_state["$prefix*"]', e, s);
      return false;
    } catch (e, s) {
      Loggers.app.warning('Failed to delete sync_state["$prefix*"]', e, s);
      return false;
    }
  }
}
