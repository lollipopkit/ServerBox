import 'package:flutter/foundation.dart' show listEquals;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/store/local_sync_state.dart';
import 'package:server_box/data/store/node_cleanup.dart';
import 'package:server_box/data/store/store_tx.dart';
import 'package:sqlite3/sqlite3.dart';

/// A single unresolved route entry kept in `sync_state` when its destination
/// `node` has not yet arrived locally (or is held).
final class PendingServerRoute {
  const PendingServerRoute({
    required this.ord,
    required this.nodeId,
    required this.enabled,
  });

  final int ord;
  final String nodeId;
  final bool enabled;

  Map<String, dynamic> toJson() => {
    'ord': ord,
    'nodeId': nodeId,
    'enabled': enabled,
  };

  factory PendingServerRoute.fromJson(Map<String, dynamic> json) =>
      PendingServerRoute(
        ord: (json['ord'] as num).toInt(),
        nodeId: json['nodeId'] as String,
        enabled: (json['enabled'] as bool?) ?? true,
      );
}

/// A deferred sync record whose required foreign-key parent (`server`,
/// `credential`, or `tailscale_account`) has not yet arrived locally.
final class PendingRecord {
  const PendingRecord({
    required this.id,
    required this.data,
    this.hlc,
  });

  final String id;
  final Map<String, dynamic> data;
  final String? hlc;
}

/// General out-of-order sync reference storage in `sync_state` (#2107).
///
/// Replaces the v52 per-column `pending_link:server_*` entries so any synced
/// insert naming an object not yet present locally never stalls on SQLite
/// foreign keys while remaining fail-closed during planning and dialing.
abstract final class PendingRefs {
  static const nodeViaPrefix = 'pending_ref:node_via:';
  static const nodeCredPrefix = 'pending_ref:node_cred:';
  static const serverRoutePrefix = 'pending_ref:server_route:';
  static const _linksPrefix = 'pending_ref:links:';
  static const _recordPrefix = 'pending_record:';
  static const pendingNodePrefix = '${_recordPrefix}node:';
  static const pendingCredPrefix = '${_recordPrefix}credential:';
  static const legacyJumpServerPrefix = 'pending_record:legacy_jump_server:';

  static void _put(Database db, String key, Object value) =>
      LocalSyncState.writeJson(key, value, db: db);

  static void _delete(Database db, String key) =>
      LocalSyncState.delete(key, db: db);

  static void _deletePrefix(Database db, String prefix) =>
      LocalSyncState.deletePrefix(prefix, db: db);

  static String? _parseTargetId(Object? decoded) {
    final map = decoded as Map;
    final target = map['targetId'] as String?;
    return (target != null && target.isNotEmpty) ? target : null;
  }

  static List<PendingServerRoute> _parseServerRoutes(Object? decoded) {
    final list = decoded as List;
    return [
      for (final item in list)
        PendingServerRoute.fromJson(Map<String, dynamic>.from(item as Map)),
    ];
  }

  // ---- Pre-v53 server ops waiting for their jump servers ----
  // TODO(#2107): remove with pre-v53 sync support.

  /// Keeps a pre-v53 server op none of whose jump servers is here yet, to be
  /// lifted again once one is: which nodes a jump route goes through is only
  /// known then.
  static void setLegacyJumpServer(
    Database db,
    String serverId,
    Map<String, Object?> op,
  ) => _put(db, '$legacyJumpServerPrefix$serverId', op);

  static void clearLegacyJumpServer(Database db, String serverId) =>
      _delete(db, '$legacyJumpServerPrefix$serverId');

  static Map<String, Map<String, dynamic>> allLegacyJumpServers(Database db) =>
      LocalSyncState.readPrefixJson<Map<String, dynamic>>(
        legacyJumpServerPrefix,
        db: db,
        parse: (_, decoded) => Map<String, dynamic>.from(decoded as Map),
      ) ??
      const {};

  // ---- Node.via pending references ----

  static void setNodeVia(Database db, String nodeId, String targetNodeId) =>
      _put(db, '$nodeViaPrefix$nodeId', {'targetId': targetNodeId});

  static void clearNodeVia(Database db, String nodeId) =>
      _delete(db, '$nodeViaPrefix$nodeId');

  static String? nodeViaOf(Database db, String nodeId) =>
      LocalSyncState.readJson<String>(
        '$nodeViaPrefix$nodeId',
        db: db,
        parse: _parseTargetId,
      );

  static Map<String, String> allNodeVias(Database db) =>
      LocalSyncState.readPrefixJson<String>(
        nodeViaPrefix,
        db: db,
        parse: (_, decoded) => _parseTargetId(decoded),
      ) ??
      const {};

  // ---- Optional Node.credentialId pending references (proxy, cloudflare) ----

  static void setNodeCred(Database db, String nodeId, String credId) =>
      _put(db, '$nodeCredPrefix$nodeId', {'targetId': credId});

  static void clearNodeCred(Database db, String nodeId) =>
      _delete(db, '$nodeCredPrefix$nodeId');

  static String? nodeCredOf(Database db, String nodeId) =>
      LocalSyncState.readJson<String>(
        '$nodeCredPrefix$nodeId',
        db: db,
        parse: _parseTargetId,
      );

  /// Whether [nodeId] currently holds any pending link (`via` or optional
  /// `credential_id`) in `sync_state`.
  static bool hasNodeLinkRef(Database db, String nodeId) =>
      LocalSyncState.hasAnyKey(
        ['$nodeViaPrefix$nodeId', '$nodeCredPrefix$nodeId'],
        db: db,
      ) ??
      false;

  static Map<String, String> allNodeCreds(Database db) =>
      LocalSyncState.readPrefixJson<String>(
        nodeCredPrefix,
        db: db,
        parse: (_, decoded) => _parseTargetId(decoded),
      ) ??
      const {};

  // ---- ServerRoute pending references ----

  static void setServerRoutes(
    Database db,
    String serverId,
    List<PendingServerRoute> routes,
  ) {
    if (routes.isEmpty) {
      clearServerRoutes(db, serverId);
      return;
    }
    _put(db, '$serverRoutePrefix$serverId', [
      for (final r in routes) r.toJson(),
    ]);
  }

  static void clearServerRoutes(Database db, String serverId) =>
      _delete(db, '$serverRoutePrefix$serverId');

  static List<PendingServerRoute> serverRoutesOf(
    Database db,
    String serverId,
  ) =>
      LocalSyncState.readJson<List<PendingServerRoute>>(
        '$serverRoutePrefix$serverId',
        db: db,
        ifMissing: const [],
        parse: _parseServerRoutes,
      ) ??
      const [];

  static Map<String, List<PendingServerRoute>> allServerRoutes(Database db) =>
      LocalSyncState.readPrefixJson<List<PendingServerRoute>>(
        serverRoutePrefix,
        db: db,
        parse: (_, decoded) {
          final list = _parseServerRoutes(decoded);
          return list.isEmpty ? null : list;
        },
      ) ??
      const {};

  // ---- Links of a record's own fields to records not here yet ----

  /// Keeps what [field] of record [id] in [table] names in [target] when some
  /// of it has not arrived: all of it, in its order, so that the record is read
  /// as it was sent ([linksOf]) and linked once the rest is here
  /// (`EntityRecords.resolvePendingRefs`).
  ///
  /// What was deleted here is not waited for. [local]: an edit made here, whose
  /// form showed only what is here; the rest is kept with it, unless the field
  /// holds [one] and another was picked.
  static void keepLinks(
    Database db,
    String table,
    String id,
    String field,
    List<String> named, {
    required String target,
    required bool local,
    bool one = false,
  }) {
    final links = linksOf(db, table, id);
    final kept = links[field] ?? const <String>[];
    var all = named;
    if (local && kept.isNotEmpty && !(one && named.isNotEmpty)) {
      final shown = [for (final k in kept) if (isHere(db, target, k)) k];
      all = listEquals(shown, named)
          ? kept
          : [
              ...named,
              for (final k in kept)
                if (!shown.contains(k) && !named.contains(k)) k,
            ];
    }
    all = [for (final n in all) if (isHere(db, target, n) || !isDeleted(db, target, n)) n];
    setLinks(db, table, id, {
      ...Map.of(links)..remove(field),
      if (!all.every((n) => isHere(db, target, n))) field: all,
    });
  }

  static bool isHere(Database db, String table, String id) => db.select(
    'SELECT 1 FROM $table WHERE id = ?${HeldRows.supportsHeld(table) ? ' AND held = 0' : ''};',
    [id],
  ).isNotEmpty;

  static bool isDeleted(Database db, String table, String id) {
    try {
      return db.select(
        'SELECT 1 FROM tombstone WHERE tbl = ? AND row_id = ?;',
        [table, id],
      ).isNotEmpty;
    } on SqliteException {
      // As `sync_state` above.
      return false;
    }
  }

  static void setLinks(
    Database db,
    String table,
    String id,
    Map<String, List<String>> links,
  ) => links.isEmpty
      ? _delete(db, '$_linksPrefix$table:$id')
      : _put(db, '$_linksPrefix$table:$id', links);

  static Map<String, List<String>> linksOf(
    Database db,
    String table,
    String id, {
    Map<String, String> targets = const {},
  }) {
    final parsed =
        LocalSyncState.readJson<Map<String, List<String>>>(
          '$_linksPrefix$table:$id',
          db: db,
          ifMissing: const {},
          parse: _parseLinksDecoded,
        ) ??
        const {};
    if (parsed.isEmpty) return const {};
    if (targets.isEmpty) return parsed;
    final filtered = <String, List<String>>{};
    for (final MapEntry(:key, :value) in parsed.entries) {
      final target = targets[key];
      if (target == null) {
        filtered[key] = value;
        continue;
      }
      final live = [
        for (final n in value)
          if (isHere(db, target, n) || !isDeleted(db, target, n)) n,
      ];
      if (live.isNotEmpty) filtered[key] = live;
    }
    return filtered;
  }

  /// The links kept for the records of [table], by record.
  static Map<String, Map<String, List<String>>> allLinks(
    Database db,
    String table,
  ) =>
      LocalSyncState.readPrefixJson<Map<String, List<String>>>(
        '$_linksPrefix$table:',
        db: db,
        parse: (_, decoded) {
          final parsed = _parseLinksDecoded(decoded);
          return parsed.isEmpty ? null : parsed;
        },
      ) ??
      const {};

  static Map<String, List<String>> _parseLinksDecoded(Object? decoded) {
    final map = decoded as Map;
    return {
      for (final entry in map.entries)
        if (entry.key is String && entry.value is List)
          entry.key as String: (entry.value as List)
              .whereType<String>()
              .toList(),
    };
  }

  // ---- Pending whole records (missing NOT NULL parent FK) ----

  /// Whether [id] in [table] currently has a deferred pending record in
  /// `sync_state`.
  static bool hasPendingRecord(Database db, String table, String id) =>
      LocalSyncState.hasKey('$_recordPrefix$table:$id', db: db) ?? false;

  /// A record of [table] whose parent has not arrived.
  static void setPending(
    Database db,
    String table,
    String id,
    Map<String, dynamic> data, {
    String? hlc,
  }) => _put(db, '$_recordPrefix$table:$id', {
    'h': ?hlc,
    'data': data,
  });

  static void clearPending(Database db, String table, String id) =>
      _delete(db, '$_recordPrefix$table:$id');

  static Map<String, PendingRecord> allPending(Database db, String table) =>
      _allPendingRecords(db, '$_recordPrefix$table:');

  static void setPendingNode(
    Database db,
    String nodeId,
    Map<String, dynamic> data, {
    String? hlc,
  }) => setPending(db, 'node', nodeId, data, hlc: hlc);

  static void clearPendingNode(Database db, String nodeId) =>
      clearPending(db, 'node', nodeId);

  static Map<String, PendingRecord> allPendingNodes(Database db) =>
      allPending(db, 'node');

  static void setPendingCredential(
    Database db,
    String credId,
    Map<String, dynamic> data, {
    String? hlc,
  }) => setPending(db, 'credential', credId, data, hlc: hlc);

  static void clearPendingCredential(Database db, String credId) =>
      clearPending(db, 'credential', credId);

  static Map<String, PendingRecord> allPendingCredentials(Database db) =>
      allPending(db, 'credential');

  static Map<String, PendingRecord> _allPendingRecords(
    Database db,
    String prefix,
  ) =>
      LocalSyncState.readPrefixJson<PendingRecord>(
        prefix,
        db: db,
        parse: (id, decoded) {
          final map = decoded as Map;
          final data = map['data'] as Map;
          return PendingRecord(
            id: id,
            data: Map<String, dynamic>.from(data),
            hlc: map['h'] as String?,
          );
        },
      ) ??
      const {};

  /// Extracts a mapping of `tailscaleNodeId -> accountId` for every pending
  /// Tailscale node currently buffered in `sync_state`.
  static Map<String, String> pendingTailscaleAccountsByNodeId(Database db) {
    final pending = allPendingNodes(db);
    if (pending.isEmpty) return const {};
    final out = <String, String>{};
    for (final entry in pending.entries) {
      if (NodeKind.tryFromName(entry.value.data['kind']) ==
          NodeKind.tailscale) {
        final accId = entry.value.data['accountId'];
        if (accId is String && accId.isNotEmpty) {
          out[entry.key] = accId;
        }
      }
    }
    return out;
  }

  static void clearForRecord(Database db, String table, String id) {
    clearPending(db, table, id);
    setLinks(db, table, id, const {});
  }

  static void clearForTable(Database db, String table) {
    _deletePrefix(db, '$_linksPrefix$table:');
    _deletePrefix(db, '$_recordPrefix$table:');
  }

  static void clearForNode(Database db, String nodeId) {
    clearNodeVia(db, nodeId);
    clearNodeCred(db, nodeId);
    clearPendingNode(db, nodeId);
  }

  static void clearForServer(Database db, String serverId) {
    clearServerRoutes(db, serverId);
    clearLegacyJumpServer(db, serverId);
  }

  static void clearAll(Database db) {
    for (final prefix in const [
      nodeViaPrefix,
      nodeCredPrefix,
      serverRoutePrefix,
      _linksPrefix,
      _recordPrefix,
    ]) {
      _deletePrefix(db, prefix);
    }
  }
}

/// Manages local `held` state on `server`, `node`, `credential`, and
/// `tailscale_account` rows when a synced tombstone arrives for an object that
/// is still referenced locally (#2107).
abstract final class HeldRows {
  static const tables = <String>{
    'server',
    'node',
    'credential',
    'tailscale_account',
  };

  static bool supportsHeld(String table) => tables.contains(table);

  static Set<String> heldIds(Database db, String table) {
    if (!supportsHeld(table)) return const {};
    try {
      final sql = switch (table) {
        'node' =>
          'SELECT n.id FROM node n '
              'LEFT JOIN server s ON s.id = n.owner_server_id '
              'WHERE n.held = 1 OR (s.id IS NOT NULL AND s.held = 1);',
        'credential' =>
          'SELECT c.id FROM credential c '
              'LEFT JOIN server s ON s.id = c.owner_server_id '
              'WHERE c.held = 1 OR (s.id IS NOT NULL AND s.held = 1);',
        _ => 'SELECT id FROM $table WHERE held = 1;',
      };
      return {for (final row in db.select(sql)) row['id'] as String};
    } on SqliteException {
      return const {};
    }
  }

  /// Whether [id] in [table] is still referenced by another row in the
  /// database, preventing immediate `DELETE` on tombstone arrival.
  static bool isReferenced(Database db, String table, String id) {
    switch (table) {
      case 'credential':
        return db.select(
          'SELECT 1 FROM node WHERE credential_id = ? LIMIT 1;',
          [id],
        ).isNotEmpty;
      case 'tailscale_account':
        return db.select(
          'SELECT 1 FROM node WHERE account_id = ? LIMIT 1;',
          [id],
        ).isNotEmpty;
      case 'node':
        if (db.select(
          'SELECT 1 FROM node WHERE via = ? LIMIT 1;',
          [id],
        ).isNotEmpty) {
          return true;
        }
        return db.select(
          'SELECT 1 FROM server_route WHERE node_id = ? LIMIT 1;',
          [id],
        ).isNotEmpty;
      case 'server':
        // Deleting a server cascades its owned nodes and credentials; block if
        // any other server or shared node still points at one of them.
        if (db.select(
          'SELECT 1 FROM node other '
          'JOIN node owned ON other.via = owned.id '
          'WHERE owned.owner_server_id = ? '
          '  AND (other.owner_server_id IS NULL OR other.owner_server_id != ?) '
          'LIMIT 1;',
          [id, id],
        ).isNotEmpty) {
          return true;
        }
        if (db.select(
          'SELECT 1 FROM server_route sr '
          'JOIN node owned ON sr.node_id = owned.id '
          'WHERE owned.owner_server_id = ? AND sr.server_id != ? '
          'LIMIT 1;',
          [id, id],
        ).isNotEmpty) {
          return true;
        }
        if (db.select(
          'SELECT 1 FROM node other '
          'JOIN credential owned ON other.credential_id = owned.id '
          'WHERE owned.owner_server_id = ? '
          '  AND (other.owner_server_id IS NULL OR other.owner_server_id != ?) '
          'LIMIT 1;',
          [id, id],
        ).isNotEmpty) {
          return true;
        }
        return false;
      default:
        return false;
    }
  }

  /// Marks an existing row as locally held instead of deleting it.
  ///
  /// For a held `server`, non-route children (snippets, port forwards, PVE,
  /// BMC links, tags, envs, disabled commands, and the server's own routes)
  /// are cleared immediately so deleted server metadata does not linger while
  /// the shell row stays behind to protect cross-server route foreign keys.
  static void markHeld(Database db, String table, String id) {
    db.execute('UPDATE $table SET held = 1 WHERE id = ?;', [id]);
    if (table == 'server') {
      for (final child in const [
        'server_route',
        'server_tag',
        'server_env',
        'server_disabled_cmd',
        'snippet_auto_run_on',
        'port_forward',
        'remote_desktop_profile',
        'server_pve',
      ]) {
        db.execute('DELETE FROM $child WHERE server_id = ?;', [id]);
      }
      db.execute(
        'UPDATE bmc_target SET server_id = NULL WHERE server_id = ?;',
        [id],
      );
      PendingRefs.clearForServer(db, id);
    }
  }

  /// Purges every `held = 1` row across all four tables that is no longer
  /// referenced, repeating until a fixed point is reached.
  ///
  /// Returns the set of table names from which at least one held row was
  /// purged.
  static Set<String> purgeUnreferenced(Database db) {
    final purgedTables = <String>{};
    final cleanup = NodeCleanupTargets();
    var progress = true;
    while (progress) {
      progress = false;
      // Order: servers (clearing their own routes/owned objects) -> nodes ->
      // credentials & tailscale accounts.
      for (final table in const [
        'server',
        'node',
        'credential',
        'tailscale_account',
      ]) {
        final ids = {
          for (final row in db.select('SELECT id FROM $table WHERE held = 1;'))
            row['id'] as String,
        };
        for (final id in ids) {
          if (isReferenced(db, table, id)) continue;
          if (table == 'server') {
            final serverDeletedAt =
                db
                        .select(
                          "SELECT deleted_at FROM tombstone WHERE tbl = 'server' AND row_id = ? LIMIT 1;",
                          [id],
                        )
                        .firstOrNull?['deleted_at']
                    as int?;
            int? tombstoneAt(int childUpdatedAt) {
              if (serverDeletedAt == null) return null;
              return serverDeletedAt > childUpdatedAt
                  ? serverDeletedAt
                  : childUpdatedAt + 1;
            }
            const nodeSync = SyncedTable('node');
            for (final row in db.select(
              'SELECT id, kind, url, updated_at FROM node WHERE owner_server_id = ?;',
              [id],
            )) {
              final nid = row['id'] as String;
              final childUpdatedAt = (row['updated_at'] as int?) ?? 0;
              cleanup.add(
                id: nid,
                kind: NodeKind.tryFromName(row['kind']),
                url: row['url'] as String?,
              );
              PendingRefs.clearForNode(db, nid);
              final hasTombstone = db
                  .select(
                    "SELECT 1 FROM tombstone WHERE tbl = 'node' AND row_id = ? LIMIT 1;",
                    [nid],
                  )
                  .isNotEmpty;
              if (!hasTombstone) {
                nodeSync.tombstone(nid, at: tombstoneAt(childUpdatedAt));
              }
            }
            const credSync = SyncedTable('credential');
            for (final row in db.select(
              'SELECT id, updated_at FROM credential WHERE owner_server_id = ?;',
              [id],
            )) {
              final cid = row['id'] as String;
              final childUpdatedAt = (row['updated_at'] as int?) ?? 0;
              final hasTombstone = db
                  .select(
                    "SELECT 1 FROM tombstone WHERE tbl = 'credential' AND row_id = ? LIMIT 1;",
                    [cid],
                  )
                  .isNotEmpty;
              if (!hasTombstone) {
                credSync.tombstone(cid, at: tombstoneAt(childUpdatedAt));
              }
            }
            db.execute('DELETE FROM server WHERE id = ? AND held = 1;', [id]);
            PendingRefs.clearForServer(db, id);
          } else {
            cleanup.addAll(
              deleteRowWithNodeCleanup(
                db,
                table: table,
                id: id,
                heldOnly: true,
              ),
            );
            if (table == 'node') {
              PendingRefs.clearForNode(db, id);
            }
          }
          purgedTables.add(table);
          progress = true;
        }
      }
    }
    // `stampHostKeys: false`: each device independently purges its own held
    // rows once its last local reference disappears, so host-key cleanup
    // converges across peers without emitting a synthetic settings sync op.
    cleanup.scheduleAfterCommit(stampHostKeys: false);
    return purgedTables;
  }
}
