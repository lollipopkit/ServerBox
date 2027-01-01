import 'package:server_box/data/model/bmc/bmc_target.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:sqlite3/sqlite3.dart';

/// Standalone or server-linked Redfish BMC endpoints, stored in `bmc_target`
/// with their tags in `bmc_target_tag`.
class BmcTargetStore extends EntityStore<BmcTarget> {
  BmcTargetStore();

  @override
  String get table => 'bmc_target';

  @override
  String idOf(BmcTarget item) => item.id;

  @override
  List<BmcTarget> readAll() {
    final rows = db.select(
      'SELECT id, name, addr, cred_id, cert_sha256, server_id FROM bmc_target ORDER BY name, id;',
    );
    if (rows.isEmpty) return const [];

    final tags = <String, List<String>>{};
    for (final row in db.select('SELECT target_id, tag FROM bmc_target_tag;')) {
      (tags[row['target_id'] as String] ??= []).add(row['tag'] as String);
    }

    return [
      for (final row in rows) _fromRow(row, tags[row['id']]),
    ];
  }

  static BmcTarget _fromRow(Row row, List<String>? tags) => BmcTarget(
    id: row['id'] as String,
    name: row['name'] as String,
    addr: row['addr'] as String,
    credId: row['cred_id'] as String?,
    certSha256: row['cert_sha256'] as String?,
    serverId: row['server_id'] as String?,
    tags: tags,
  );

  String? _validCredId(String? credId) {
    if (credId == null || credId.isEmpty) return null;
    return PendingRefs.isHere(db, 'bmc_credential', credId) ? credId : null;
  }

  String? _validServerId(String? serverId) {
    if (serverId == null || serverId.isEmpty) return null;
    return PendingRefs.isHere(db, 'server', serverId) ? serverId : null;
  }

  var _syncReceive = false;

  /// Runs [action] without re-stamping displaced targets under another
  /// record's incoming sync HLC.
  T withoutDisplacedStamp<T>(T Function() action) {
    final prev = _syncReceive;
    _syncReceive = true;
    try {
      return action();
    } finally {
      _syncReceive = prev;
    }
  }

  @override
  void writeForSync(BmcTarget item) => withoutDisplacedStamp(() => write(item));

  @override
  void write(BmcTarget item) {
    final serverId = _validServerId(item.serverId);
    if (serverId != null) {
      _unlinkOtherTargetsForServer(
        serverId,
        keepId: item.id,
        stamp: !_syncReceive,
      );
    }

    // Only write foreign keys whose parent exists right now; during batched
    // sync, `writeLinks` lands any parent arriving later in the same batch.
    upsert(
      const ['id', 'name', 'addr', 'cred_id', 'cert_sha256', 'server_id'],
      [
        item.id,
        item.name,
        item.addr,
        _validCredId(item.credId),
        item.certSha256,
        serverId,
      ],
    );

    db.execute('DELETE FROM bmc_target_tag WHERE target_id = ?;', [item.id]);
    for (final tag in item.tags ?? const <String>[]) {
      db.execute('INSERT OR IGNORE INTO bmc_target_tag VALUES (?, ?);', [
        item.id,
        tag,
      ]);
    }
  }

  /// Keeps at most one BMC target linked to [serverId]; any previously linked
  /// target becomes standalone rather than disappearing from both views.
  void _unlinkOtherTargetsForServer(
    String serverId, {
    required String keepId,
    bool stamp = true,
  }) {
    final displaced = db
        .select(
          'SELECT id FROM bmc_target WHERE server_id = ? AND id != ?;',
          [serverId, keepId],
        )
        .map((r) => r['id'] as String)
        .toList();
    if (displaced.isEmpty) return;
    db.execute(
      'UPDATE bmc_target SET server_id = NULL WHERE server_id = ? AND id != ?;',
      [serverId, keepId],
    );
    if (!stamp) return;
    for (final id in displaced) {
      synced.stamp(id);
    }
  }

  @override
  void writeLinks(BmcTarget item, {bool strict = false}) {
    for (final (field, id, target) in [
      ('credId', item.credId, 'bmc_credential'),
      ('serverId', item.serverId, 'server'),
    ]) {
      PendingRefs.keepLinks(
        db,
        table,
        item.id,
        field,
        [if (id != null && id.isNotEmpty) id],
        target: target,
        local: strict,
        one: true,
      );
    }
    link(
      item.id,
      credId: item.credId,
      serverId: item.serverId,
      stampDisplaced: strict,
    );
  }

  /// Links [targetId] to what is here of [credId] and [serverId], leaving a
  /// link that is not. Returns whether the row was updated.
  bool link(
    String targetId, {
    String? credId,
    String? serverId,
    bool stampDisplaced = true,
  }) {
    final cred = _validCredId(credId);
    final server = _validServerId(serverId);
    if (cred == null && server == null) return false;
    if (server != null) {
      _unlinkOtherTargetsForServer(
        server,
        keepId: targetId,
        stamp: stampDisplaced,
      );
    }
    db.execute(
      'UPDATE bmc_target SET cred_id = COALESCE(?, cred_id), server_id = COALESCE(?, server_id) '
      'WHERE id = ? AND ((? IS NOT NULL AND cred_id IS NOT ?) OR (? IS NOT NULL AND server_id IS NOT ?));',
      [cred, server, targetId, cred, cred, server, server],
    );
    return db.updatedRows > 0;
  }

  @override
  Map<String, dynamic> toJson(BmcTarget item) => {
    ...item.toJson(),
    for (final MapEntry(:key, :value) in PendingRefs.linksOf(
      db,
      table,
      item.id,
      targets: const {'credId': 'bmc_credential', 'serverId': 'server'},
    ).entries)
      if (value.isNotEmpty) key: value.first,
  };

  @override
  Map<String, dynamic> toValueJson(BmcTarget item) => item.toJson();

  @override
  BmcTarget decodeJson(Map<String, dynamic> json) => BmcTarget.fromJson(json);

  /// The BMC linked to [serverId], if any.
  BmcTarget? forServer(String serverId) {
    for (final target in fetch()) {
      if (target.serverId == serverId) return target;
    }
    return null;
  }

  /// Every tag currently used by any BMC target.
  List<String> allTags() => db
      .select('SELECT DISTINCT tag FROM bmc_target_tag ORDER BY tag;')
      .map((r) => r['tag'] as String)
      .toList();

  /// Renames a tag across every BMC target carrying it, stamping affected rows.
  void renameTag(String from, String to) {
    if (from == to) return;
    runStoreTransaction(() {
      onStoreRollback(dropCache);
      final owners = db
          .select('SELECT target_id FROM bmc_target_tag WHERE tag = ?;', [from])
          .map((r) => r['target_id'] as String)
          .toList();
      if (owners.isEmpty) return;
      db.execute(
        'UPDATE OR REPLACE bmc_target_tag SET tag = ? WHERE tag = ?;',
        [to, from],
      );
      for (final id in owners) {
        synced.stamp(id);
      }
    });
    finishWrite();
  }

  /// Removes a tag from every BMC target carrying it, stamping affected rows.
  void removeTag(String tag) {
    runStoreTransaction(() {
      onStoreRollback(dropCache);
      final owners = db
          .select('SELECT target_id FROM bmc_target_tag WHERE tag = ?;', [tag])
          .map((r) => r['target_id'] as String)
          .toList();
      if (owners.isEmpty) return;
      db.execute('DELETE FROM bmc_target_tag WHERE tag = ?;', [tag]);
      for (final id in owners) {
        synced.stamp(id);
      }
    });
    finishWrite();
  }
}
