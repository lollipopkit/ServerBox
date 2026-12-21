import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/schema.dart';

/// Adds `server.created_at` (epoch ms) and backfills existing `ShortId`-based
/// server rows from their embedded creation timestamp without bumping sync
/// timestamps (`updated_at` / `rev`) (#2261).
///
/// Written by hand: Drift creates tables only for a new database.
/// `m056_server_created_at_test.dart` checks the two agree.
class ServerCreatedAtMigration extends SchemaMigration {
  const ServerCreatedAtMigration();

  @override
  int get from => 56;

  @override
  bool get olderBuildsRead => true;

  @override
  Future<void> apply() async {
    final db = SqliteDb.instance;
    final columns = db
        .select('PRAGMA table_info(server);')
        .map((row) => row['name'] as String)
        .toSet();
    if (!columns.contains('created_at')) {
      db.execute('ALTER TABLE server ADD COLUMN created_at INTEGER;');
    }

    final rows = db.select('SELECT id FROM server WHERE created_at IS NULL;');
    if (rows.isEmpty) return;

    runStoreTransaction(() {
      for (final row in rows) {
        final id = row['id'] as String;
        final ts = Spi.tryDecodeShortIdCreatedAtMs(id);
        if (ts != null) {
          db.execute(
            'UPDATE server SET created_at = ? WHERE id = ? AND created_at IS NULL;',
            [ts, id],
          );
        }
      }
    });
  }
}
