import 'dart:async';

import 'package:fl_lib/fl_lib.dart' show SqliteDb;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/store/locator.dart';
import 'package:server_box/data/store/store_hooks.dart';
import 'package:server_box/data/store/store_tx.dart';
import 'package:sqlite3/sqlite3.dart';

/// Post-commit SSH host-key and Monitor device cleanup targets collected before
/// deleting `node` or owning `server` rows.
final class NodeCleanupTargets {
  final Set<String> sshNodeIds = {};
  final Map<String, String?> monitorNodes = {};

  bool get isEmpty => sshNodeIds.isEmpty && monitorNodes.isEmpty;
  bool get isNotEmpty => !isEmpty;

  /// Records [id] for post-commit cleanup when [kind] is [NodeKind.ssh] or
  /// [NodeKind.monitor].
  void add({required String id, required NodeKind? kind, String? url}) {
    switch (kind) {
      case NodeKind.ssh:
        sshNodeIds.add(id);
      case NodeKind.monitor:
        monitorNodes[id] = url;
      case NodeKind.proxy ||
          NodeKind.tailscale ||
          NodeKind.tailcat ||
          NodeKind.command ||
          NodeKind.cloudflare ||
          NodeKind.local ||
          null:
        break;
    }
  }

  /// Reads [nodeId] from `node` before deletion and records any cleanup needed.
  void collectNode(Database db, String nodeId) {
    final row = db
        .select('SELECT kind, url FROM node WHERE id = ? LIMIT 1;', [nodeId])
        .firstOrNull;
    if (row == null) return;
    add(
      id: nodeId,
      kind: NodeKind.tryFromName(row['kind']),
      url: row['url'] as String?,
    );
  }

  /// Reads owned SSH/Monitor nodes of [serverId] before cascade deletion and
  /// records any cleanup needed.
  void collectOwnedByServer(Database db, String serverId) {
    for (final row in db.select(
      'SELECT id, kind, url FROM node '
      'WHERE owner_server_id = ? AND kind IN (?, ?);',
      [serverId, NodeKind.ssh.name, NodeKind.monitor.name],
    )) {
      add(
        id: row['id'] as String,
        kind: NodeKind.tryFromName(row['kind']),
        url: row['url'] as String?,
      );
    }
  }

  /// Collects cleanup targets for a row about to be deleted from [table]
  /// (`'node'` or `'server'`; no-op for other tables).
  void collectRow(Database db, String table, String id) {
    if (table == 'node') {
      collectNode(db, id);
    } else if (table == 'server') {
      collectOwnedByServer(db, id);
    }
  }

  /// Merges all targets from [other] into this batch.
  void addAll(NodeCleanupTargets other) {
    sshNodeIds.addAll(other.sshNodeIds);
    monitorNodes.addAll(other.monitorNodes);
  }

  /// Schedules post-commit host-key and Monitor-device cleanup for all
  /// collected targets via [afterStoreCommit].
  void scheduleAfterCommit({bool stampHostKeys = true}) => scheduleNodeCleanup(
    sshNodeIds: sshNodeIds,
    monitorNodes: monitorNodes,
    stampHostKeys: stampHostKeys,
  );
}

/// Collects any SSH/Monitor post-commit cleanup targets for [id] in [table],
/// deletes the row from [table], and returns the collected targets.
NodeCleanupTargets deleteRowWithNodeCleanup(
  Database db, {
  required String table,
  required String id,
  String idColumn = 'id',
  bool heldOnly = false,
}) {
  final targets = NodeCleanupTargets()..collectRow(db, table, id);
  db.execute(
    'DELETE FROM $table WHERE $idColumn = ?${heldOnly ? ' AND held = 1' : ''};',
    [id],
  );
  return targets;
}

/// Schedules post-commit SSH host-key and Monitor device cleanup for deleted
/// nodes via [afterStoreCommit].
void scheduleNodeCleanup({
  Iterable<String> sshNodeIds = const {},
  Map<String, String?> monitorNodes = const {},
  bool stampHostKeys = true,
}) {
  final sshSnapshot = Set<String>.of(sshNodeIds);
  final monitorSnapshot = Map<String, String?>.of(monitorNodes);
  if (sshSnapshot.isEmpty && monitorSnapshot.isEmpty) return;
  afterStoreCommit(() {
    for (final nid in sshSnapshot) {
      forgetHostKeysIfGone(nid, stamp: stampHostKeys);
    }
    for (final entry in monitorSnapshot.entries) {
      dropMonitorDevicesIfGone(entry.key, oldEndpoint: entry.value);
    }
  });
}

/// Whether [nodeId] is currently a live (non-held, non-held-owner) row in `node`.
///
/// Checked inside post-commit cleanup callbacks and queued host-key writes so
/// a node that was promoted or restored later in the same transaction never
/// loses its SSH host keys or Monitor device registration.
bool isNodeLive(String nodeId) {
  if (!SqliteDb.isOpen) return false;
  return SqliteDb.instance
      .select(
        'SELECT 1 FROM node n '
        'LEFT JOIN server s ON s.id = n.owner_server_id '
        'WHERE n.id = ? AND n.held = 0 '
        '  AND (s.id IS NULL OR s.held = 0) '
        'LIMIT 1;',
        [nodeId],
      )
      .isNotEmpty;
}

/// Queues SSH host-key fingerprint removal for [nodeId] only if it is no
/// longer live when the queued write executes.
void forgetHostKeysIfGone(String nodeId, {bool stamp = true}) {
  if (!storesAreRegistered) return;
  final forget = StoreHooks.forgetHostKeyFingerprints;
  if (forget == null) return;
  unawaited(
    forget(
      nodeId,
      stamp: stamp,
      onlyIf: () => !isNodeLive(nodeId),
    ),
  );
}

/// Drops stored Monitor login devices for [nodeId] if it is no longer live.
void dropMonitorDevicesIfGone(String nodeId, {String? oldEndpoint}) {
  if (isNodeLive(nodeId)) return;
  final drop = StoreHooks.dropMonitorDevicesForNode;
  if (drop == null) return;
  unawaited(
    drop(nodeId, oldEndpoint: oldEndpoint),
  );
}
