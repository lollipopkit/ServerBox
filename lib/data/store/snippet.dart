import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/pending_ref.dart';

/// Snippets, as rows in `snippet` plus its two child tables.
///
/// `tags` and `autoRunOn` were JSON arrays inside the record, so "which
/// snippets run on this server" meant decoding every snippet, and deleting a
/// server left it named in the ones that did. Both are rows that cascade now.
class SnippetStore extends EntityStore<Snippet> {
  SnippetStore();

  @override
  String get table => 'snippet';

  @override
  String idOf(Snippet item) => item.id;

  @override
  String? nameOf(Snippet item) => item.name;

  @override
  List<Snippet> readAll() {
    final rows = db.select('SELECT id, name, script, note FROM snippet;');
    if (rows.isEmpty) return const [];

    final tags = _group('SELECT snippet_id, tag FROM snippet_tag;', 'tag');
    final autoRun = _group(
      'SELECT snippet_id, server_id FROM snippet_auto_run_on;',
      'server_id',
    );

    return [
      for (final row in rows)
        Snippet(
          id: row['id'] as String,
          name: row['name'] as String,
          script: row['script'] as String,
          note: row['note'] as String?,
          tags: tags[row['id']],
          autoRunOn: autoRun[row['id']],
        ),
    ];
  }

  Map<String, List<String>> _group(String sql, String column) {
    final out = <String, List<String>>{};
    for (final row in db.select(sql)) {
      (out[row['snippet_id'] as String] ??= []).add(row[column] as String);
    }
    return out;
  }

  @override
  void write(Snippet item) {
    upsert(
      const ['id', 'name', 'script', 'note'],
      [item.id, item.name, item.script, item.note],
    );

    // Replaced wholesale rather than diffed: the record arrives as one object,
    // so what it does not carry is what was removed.
    db.execute('DELETE FROM snippet_tag WHERE snippet_id = ?;', [item.id]);

    for (final tag in item.tags ?? const <String>[]) {
      db.execute('INSERT OR IGNORE INTO snippet_tag VALUES (?, ?);', [
        item.id,
        tag,
      ]);
    }
  }

  @override
  void writeLinks(Snippet item, {bool strict = false}) {
    final named = item.autoRunOn ?? const <String>[];
    PendingRefs.keepLinks(
      db,
      table,
      item.id,
      'autoRunOn',
      named,
      target: 'server',
      local: strict,
    );
    linkServers(item.id, [
      for (final serverId in named)
        // A server that is not there is left out rather than written as a
        // dangling reference — the foreign key would refuse it anyway, and
        // refusing would fail the whole save over a server deleted long ago.
        if (PendingRefs.isHere(db, 'server', serverId)) serverId,
    ]);
  }

  /// The servers [snippetId] runs on when they connect: [serverIds].
  void linkServers(String snippetId, List<String> serverIds) {
    db.execute('DELETE FROM snippet_auto_run_on WHERE snippet_id = ?;', [
      snippetId,
    ]);
    for (final serverId in serverIds) {
      db.execute('INSERT OR IGNORE INTO snippet_auto_run_on VALUES (?, ?);', [
        snippetId,
        serverId,
      ]);
    }
  }

  @override
  Map<String, dynamic> toJson(Snippet item) => {
    ...item.toJson(),
    ...PendingRefs.linksOf(
      db,
      table,
      item.id,
      targets: const {'autoRunOn': 'server'},
    ),
  };

  @override
  Map<String, dynamic> toValueJson(Snippet item) => item.toJson();

  @override
  Snippet decodeJson(Map<String, dynamic> json) => Snippet.fromJson(json);

  /// A snippet from a backup written before ids existed gets a fresh one from
  /// `Snippet.fromJson` on every decode, so the name is what identifies it.
  @override
  Snippet reconcile(Snippet incoming) {
    if (fetchOneRaw(incoming.id) != null) return incoming;
    final existing = fetchByName(incoming.name);
    return existing == null ? incoming : incoming.copyWith(id: existing.id);
  }

  /// Every tag in use, for the filter bar.
  List<String> allTags() => db
      .select('SELECT DISTINCT tag FROM snippet_tag ORDER BY tag;')
      .map((r) => r['tag'] as String)
      .toList();

  /// Renames a tag across every snippet carrying it, in one statement.
  ///
  /// The parents are stamped so the change is one the sync can see.
  void renameTag(String from, String to) {
    if (from == to) return;
    SqliteStore.transact(() {
      final owners = db
          .select('SELECT snippet_id FROM snippet_tag WHERE tag = ?;', [from])
          .map((r) => r['snippet_id'] as String)
          .toList();
      if (owners.isEmpty) return;
      // `OR REPLACE`, since a snippet may already carry the target tag and
      // (snippet_id, tag) is the primary key.
      db.execute('UPDATE OR REPLACE snippet_tag SET tag = ? WHERE tag = ?;', [
        to,
        from,
      ]);
      for (final id in owners) {
        synced.stamp(id);
      }
    });
    invalidate();
  }

  /// Removes a tag from every snippet carrying it, stamping affected rows.
  void removeTag(String tag) {
    SqliteStore.transact(() {
      final owners = db
          .select('SELECT snippet_id FROM snippet_tag WHERE tag = ?;', [tag])
          .map((r) => r['snippet_id'] as String)
          .toList();
      if (owners.isEmpty) return;
      db.execute('DELETE FROM snippet_tag WHERE tag = ?;', [tag]);
      for (final id in owners) {
        synced.stamp(id);
      }
    });
    invalidate();
  }
}
