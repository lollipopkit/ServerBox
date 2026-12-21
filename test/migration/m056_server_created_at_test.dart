import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/migrations/all.dart';
import 'package:server_box/data/store/migrations/m056_server_created_at.dart';
import 'package:server_box/data/store/schema.dart';
import 'package:server_box/data/store/server.dart';
import 'package:server_box/data/store/tables.dart';

Map<String, (String, bool, Object?)> _serverColumns() => {
  for (final row in SqliteDb.instance.select('PRAGMA table_info(server);'))
    row['name'] as String: (
      row['type'] as String,
      (row['notnull'] as int) == 1,
      row['dflt_value'],
    ),
};

/// `server` as v56 created it: frozen DDL kept in
/// `test/fixtures/schema/server_v56.sql` and never regenerated.
Future<void> _createV56ServerTable() async {
  await createTables(SqliteDb.instance);
  final db = SqliteDb.instance;
  db.execute('PRAGMA foreign_keys = OFF;');
  db.execute('DROP TABLE IF EXISTS server;');
  db.execute(File('test/fixtures/schema/server_v56.sql').readAsStringSync());
  db.execute('PRAGMA foreign_keys = ON;');
}

void main() {
  setUp(() => SqliteDb.openInMemory());

  tearDown(() async {
    await closeTables();
    await SqliteDb.close();
  });

  test('is registered once at step 56 with olderBuildsRead enabled', () {
    expect(const ServerCreatedAtMigration().from, 56);
    expect(const ServerCreatedAtMigration().olderBuildsRead, isTrue);
    expect(
      kSchemaMigrations.whereType<ServerCreatedAtMigration>(),
      hasLength(1),
    );
    expect(kSchemaMigrations.last.from, SchemaVersion.current - 1);
    expect(
      SchemaVersion.minReader(kSchemaMigrations, SchemaVersion.current),
      56,
    );
  });

  test('adds the exact same created_at column a fresh database has', () async {
    await createTables(SqliteDb.instance);
    final fresh = _serverColumns();
    expect(fresh['created_at'], ('INTEGER', false, null));

    await closeTables();
    await SqliteDb.close();
    SqliteDb.openInMemory();
    await _createV56ServerTable();
    expect(_serverColumns().containsKey('created_at'), isFalse);

    await const ServerCreatedAtMigration().apply();
    expect(_serverColumns(), fresh);
    expect(_serverColumns().keys.toList(), fresh.keys.toList());

    // Idempotent re-run.
    await const ServerCreatedAtMigration().apply();
    expect(_serverColumns(), fresh);
  });

  test(
    'backfills ShortId servers without bumping updated_at or rev and leaves legacy/slug IDs null',
    () async {
      await _createV56ServerTable();
      final db = SqliteDb.instance;

      final shortId = ShortId.generate();
      final expectedMs = Spi.tryDecodeShortIdCreatedAtMs(shortId)!;
      db.execute(
        "INSERT INTO server (id, name, updated_at, rev) VALUES (?, 'short', 42, 3);",
        [shortId],
      );
      db.execute(
        "INSERT INTO server (id, name, updated_at, rev) VALUES ('root@10.0.0.1:22', 'legacy', 99, 5);",
      );
      db.execute(
        "INSERT INTO server (id, name, updated_at, rev) VALUES ('server-01', 'slug', 77, 2);",
      );

      await const ServerCreatedAtMigration().apply();

      final store = ServerStore();
      expect(store.fetchOneRaw(shortId)!.createdAt, expectedMs);
      expect(store.fetchOneRaw('root@10.0.0.1:22')!.createdAt, isNull);
      expect(store.fetchOneRaw('server-01')!.createdAt, isNull);

      final shortMeta = db.select(
        'SELECT updated_at, rev FROM server WHERE id = ?;',
        [shortId],
      ).single;
      expect(shortMeta['updated_at'], 42);
      expect(shortMeta['rev'], 3);
    },
  );

  test(
    'Spi.createdAt survives SQLite/JSON round trips and is not wiped by null updates or reconcile',
    () async {
      await createTables(SqliteDb.instance);
      final store = ServerStore();
      const spi = Spi(id: 'srv-ts', name: 'web', createdAt: 1700000123456);
      store.write(spi);

      final loaded = store.fetchOneRaw('srv-ts')!;
      expect(loaded.createdAt, 1700000123456);
      expect(Spi.fromJson(loaded.toJson()), loaded);

      // Simulate an update from a pre-v57 sync peer or backup without createdAt.
      store.put(const Spi(id: 'srv-ts', name: 'web-renamed'));
      final afterNullUpdate = store.fetchOneRaw('srv-ts')!;
      expect(afterNullUpdate.name, 'web-renamed');
      expect(afterNullUpdate.createdAt, 1700000123456);

      // Reconcile by name carries forward existing createdAt.
      final reconciled = store.reconcile(
        const Spi(id: 'other-id', name: 'web-renamed'),
      );
      expect(reconciled.id, 'srv-ts');
      expect(reconciled.createdAt, 1700000123456);

      // Legacy V1 replaceAllLegacy preserves existing createdAt when backup
      // omits it, and respects an explicit backup createdAt when provided.
      store.replaceAllLegacy(const [
        LegacySpiData(base: Spi(id: 'srv-ts', name: 'web-v1')),
        LegacySpiData(
          base: Spi(id: 'srv-new', name: 'fresh-v1', createdAt: 1700000999999),
        ),
      ]);
      expect(store.fetchOneRaw('srv-ts')!.createdAt, 1700000123456);
      expect(store.fetchOneRaw('srv-new')!.createdAt, 1700000999999);
    },
  );
}
