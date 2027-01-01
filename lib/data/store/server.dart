import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show LlmStores;
import 'package:flutter/foundation.dart' show mapEquals, visibleForTesting;
import 'package:server_box/core/route/route_planner.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/custom.dart';
import 'package:server_box/data/model/server/geo.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/data/model/server/wol_cfg.dart';
import 'package:server_box/data/store/bmc_target.dart';
import 'package:server_box/data/store/connection_stats.dart';
import 'package:server_box/data/store/credential.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/locator.dart';
import 'package:server_box/data/store/node.dart';
import 'package:server_box/data/store/node_cleanup.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/port_forward.dart';
import 'package:server_box/data/store/pve.dart';
import 'package:server_box/data/store/remote_desktop.dart';
import 'package:server_box/data/store/server_dependents.dart';
import 'package:server_box/data/store/server_dist.dart';
import 'package:server_box/data/store/snippet.dart';
import 'package:server_box/data/store/store_hooks.dart';
import 'package:server_box/data/store/tailscale_account.dart';
import 'package:sqlite3/sqlite3.dart';

part 'server_legacy_lift.dart';

/// Servers, as rows in `server` plus `server_route`, `server_tag`,
/// `server_env`, and `server_disabled_cmd` (#2107).
class ServerStore extends EntityStore<Spi> with _ServerStoreLegacyLift {
  ServerStore({
    this._credentials,
    this._nodes,
    this._tailscaleAccounts,
    this._portForwards,
    this._remoteDesktops,
    this._snippets,
    this._pve,
    this._bmcTargets,
    this._serverDist,
  });

  final CredentialStore? _credentials;
  final NodeStore? _nodes;
  final TailscaleAccountStore? _tailscaleAccounts;
  final PortForwardStore? _portForwards;
  final RemoteDesktopStore? _remoteDesktops;
  final SnippetStore? _snippets;
  final PveStore? _pve;
  final BmcTargetStore? _bmcTargets;
  final ServerDistStore? _serverDist;

  CredentialStore get _credStore => _credentials ?? CredentialStore();
  NodeStore get _nodeStore => _nodes ?? NodeStore();
  TailscaleAccountStore get _tailscaleAccountStore =>
      _tailscaleAccounts ?? TailscaleAccountStore();

  bool _hasPve(String id) => db.select(
    'SELECT 1 FROM server_pve WHERE server_id = ?;',
    [id],
  ).isNotEmpty;

  @override
  String get table => 'server';

  @override
  bool get hasHeldColumn => true;

  @override
  String idOf(Spi item) => item.id;

  @override
  String? nameOf(Spi item) => item.name;

  @override
  Spi reconcile(Spi incoming) {
    if (fetchOneRaw(incoming.id) != null) return incoming;
    final named = fetch().where((server) => server.name == incoming.name);
    if (named.length != 1) return incoming;
    return incoming.copyWith(
      id: named.first.id,
      createdAt: incoming.createdAt ?? named.first.createdAt,
    );
  }

  @override
  List<Spi> readAll() {
    final rows = db.select('SELECT * FROM server WHERE held = 0;');
    if (rows.isEmpty) return const [];

    final tags = _group('SELECT server_id, tag FROM server_tag;', 'tag');
    final disabled = _group(
      'SELECT server_id, cmd_type FROM server_disabled_cmd;',
      'cmd_type',
    );
    final envs = _pairs(
      'SELECT server_id, key, value FROM server_env;',
      'key',
      'value',
    );
    final routesByServer = _readRoutesByServer();

    return [
      for (final row in rows)
        _toBaseSpi(
          row,
          tags: tags[row['id']],
          disabled: disabled[row['id']],
          envs: envs[row['id']],
          routes: routesByServer[row['id']] ?? const [],
        ),
    ];
  }

  Map<String, List<ServerRoute>> _readRoutesByServer() {
    final byServer = <String, List<(int ord, ServerRoute route)>>{};
    for (final row in db.select(
      'SELECT server_id, ord, node_id, enabled FROM server_route ORDER BY ord;',
    )) {
      final serverId = row['server_id'] as String;
      final ord = row['ord'] as int;
      final route = ServerRoute(
        nodeId: row['node_id'] as String,
        enabled: (row['enabled'] as int? ?? 1) == 1,
      );
      (byServer[serverId] ??= []).add((ord, route));
    }

    final pendingRoutes = PendingRefs.allServerRoutes(db);
    for (final entry in pendingRoutes.entries) {
      final list = byServer[entry.key] ??= [];
      for (final pr in entry.value) {
        if (!list.any((e) => e.$2.nodeId == pr.nodeId && e.$1 == pr.ord)) {
          list.add((pr.ord, ServerRoute(nodeId: pr.nodeId, enabled: pr.enabled)));
        }
      }
    }

    final out = <String, List<ServerRoute>>{};
    for (final entry in byServer.entries) {
      entry.value.sort((a, b) => a.$1.compareTo(b.$1));
      out[entry.key] = List.unmodifiable([for (final e in entry.value) e.$2]);
    }
    return out;
  }

  Map<String, List<String>> _group(String sql, String column) {
    final out = <String, List<String>>{};
    for (final row in db.select(sql)) {
      (out[row['server_id'] as String] ??= []).add(row[column] as String);
    }
    return out;
  }

  Map<String, Map<String, String>> _pairs(String sql, String k, String v) {
    final out = <String, Map<String, String>>{};
    for (final row in db.select(sql)) {
      (out[row['server_id'] as String] ??= {})[row[k] as String] =
          row[v] as String;
    }
    return out;
  }

  static Spi _toBaseSpi(
    Row row, {
    List<String>? tags,
    List<String>? disabled,
    Map<String, String>? envs,
    List<ServerRoute> routes = const [],
  }) {
    final fileTransport =
        SshFileTransport.values.firstWhereOrNull(
          (e) => e.name == row['ssh_file_transport'],
        ) ??
        SshFileTransport.sftp;
    final moshEnabled = (row['ssh_mosh_enabled'] as int? ?? 0) == 1;
    final moshPort = row['ssh_mosh_port'] as String?;
    final moshServerPath = row['ssh_mosh_server_path'] as String?;
    final moshPrediction =
        MoshPrediction.values.firstWhereOrNull(
          (e) => e.name == row['ssh_mosh_prediction'],
        ) ??
        MoshPrediction.adaptive;
    final usage = SshUsage(
      fileTransport: fileTransport,
      moshEnabled: moshEnabled,
      moshPort: moshPort,
      moshServerPath: moshServerPath,
      moshPrediction: moshPrediction,
    );

    return Spi(
      id: row['id'] as String,
      name: row['name'] as String,
      autoConnect: (row['auto_connect'] as int) == 1,
      customSystemType: SystemType.values.firstWhereOrNull(
        (e) => e.name == row['system_type'],
      ),
      tags: tags,
      disabledCmdTypes: disabled,
      envs: envs,
      routes: routes,
      dialMode: DialMode.tryFromName(row['dial_mode']),
      sshUsage: usage.isDefault ? null : usage,
      wolCfg: row['wol_mac'] == null
          ? null
          : WakeOnLanCfg(
              mac: row['wol_mac'] as String,
              ip: row['wol_ip'] as String? ?? '',
              pwd: row['wol_pwd'] as String?,
            ),
      custom: _customOf(row),
      createdAt: row['created_at'] as int?,
    );
  }

  static ServerCustom? _customOf(Row row) {
    const strings = [
      'prefer_temp_dev',
      'logo_url',
      'net_dev',
      'script_dir',
    ];
    final tempIsCelsius = (row['temp_is_celsius'] as int) == 1;
    final diskCountsNetwork = (row['disk_counts_network'] as int) == 1;
    final geo = GeoCoord.tryNew(
      (row['geo_lat'] as num?)?.toDouble(),
      (row['geo_lon'] as num?)?.toDouble(),
    );
    if (!tempIsCelsius &&
        !diskCountsNetwork &&
        geo == null &&
        strings.every((c) => row[c] == null)) {
      return null;
    }
    return ServerCustom(
      preferTempDev: row['prefer_temp_dev'] as String?,
      tempIsCelsius: tempIsCelsius,
      logoUrl: row['logo_url'] as String?,
      netDev: row['net_dev'] as String?,
      scriptDir: row['script_dir'] as String?,
      geo: geo,
      diskCountsNetwork: diskCountsNetwork,
    );
  }

  Set<String> _mergePromotedNodeIds = const {};
  Set<String> _mergePromotedCredentialIds = const {};

  @override
  bool merge(
    Map<String, Object?> backupData, {
    required bool force,
    bool notify = true,
    Set<String>? appliedIds,
    bool byName = true,
    Set<String> promotedNodeIds = const {},
    Set<String> promotedCredentialIds = const {},
  }) {
    final prevNodes = _mergePromotedNodeIds;
    final prevCreds = _mergePromotedCredentialIds;
    _mergePromotedNodeIds = promotedNodeIds;
    _mergePromotedCredentialIds = promotedCredentialIds;
    final bool changed;
    try {
      changed = runStoreTransaction(() {
        onStoreRollback(() {
          _nodes?.dropCache();
          _credentials?.dropCache();
        });
        return super.merge(
          backupData,
          force: force,
          notify: false,
          appliedIds: appliedIds,
          byName: byName,
        );
      });
    } finally {
      _mergePromotedNodeIds = prevNodes;
      _mergePromotedCredentialIds = prevCreds;
    }
    if (changed) {
      finishWrite(
        notify: notify,
        fromSync: !force,
        related: [_nodes, _credentials],
      );
    }
    return changed;
  }

  @override
  void deleteRowForMerge(
    String id, {
    required int? at,
    required bool force,
  }) => _deleteServerForMerge(
    id,
    at: at,
    force: force,
    promotedNodeIds: _mergePromotedNodeIds,
    promotedCredentialIds: _mergePromotedCredentialIds,
  );

  void _deleteServerForMerge(
    String id, {
    required int? at,
    required bool force,
    Set<String> promotedNodeIds = const {},
    Set<String> promotedCredentialIds = const {},
  }) {
    final willBeHeld = hasHeldColumn && HeldRows.isReferenced(db, table, id);
    ServerDependents.of(db, id).recordDeletion(
      at: at,
      keepNewerBmc: !force,
      recordOwned: !willBeHeld,
      stampHostKeys: force,
      promotedNodeIds: promotedNodeIds,
      promotedCredentialIds: promotedCredentialIds,
    );
    if (willBeHeld) {
      HeldRows.markHeld(db, table, id);
    } else {
      db.execute('DELETE FROM $table WHERE $idColumn = ?;', [id]);
      PendingRefs.clearForServer(db, id);
    }
  }

  // ---- Write & atomic save ----

  /// Atomically writes [spi] together with its owned [commit] credentials and
  /// nodes, then deletes any previously owned nodes/credentials of [spi.id]
  /// that are no longer referenced (each removed owned object gets its own
  /// tombstone).
  ///
  /// When [old] is provided, checks for concurrent modifications against the
  /// stored server before writing. Set [insideTransaction] when the caller
  /// already owns the outer `runStoreTransaction` and will invalidate caches
  /// after commit.
  void saveWithOwned(
    Spi spi, {
    Spi? old,
    OwnedRouteCommit commit = const OwnedRouteCommit(),
    List<Node> deferredPendingNodes = const [],
    List<PendingViaRef> pendingViaRefs = const [],
    bool strict = true,
    bool insideTransaction = false,
  }) {
    try {
      runStoreTransaction(() {
        onStoreRollback(dropCache);
        onStoreRollback(() {
          _nodes?.dropCache();
          _credentials?.dropCache();
        });
        if (old != null) {
          _requireStored(old);
          _requireStoredOwned(
            old.id,
            expectedCredentials: commit.expectedCredentials,
            expectedNodes: commit.expectedNodes,
          );
        }
        final at = SyncClock.now();
        _writeWithOwnedInTx(
          spi,
          commit: commit,
          deferredPendingNodes: deferredPendingNodes,
          pendingViaRefs: pendingViaRefs,
          strict: strict,
          at: at,
        );
        synced.stamp(spi.id, at: at);
      });
    } on SqliteException catch (e) {
      if (e.extendedResultCode == 2067) {
        throw DuplicateNameException(spi.name);
      }
      rethrow;
    }
    finishWrite(
      notify: !insideTransaction,
      related: [_credentials, _nodes],
    );
  }

  void _writeWithOwnedInTx(
    Spi spi, {
    required OwnedRouteCommit commit,
    List<Node> deferredPendingNodes = const [],
    List<PendingViaRef> pendingViaRefs = const [],
    required bool strict,
    required int at,
  }) {
    final credentials = commit.credentials;
    final nodes = commit.nodes;
    final pendingTailscaleNodes = commit.pendingTailscaleNodes;
    final clearedPendingViaNodeIds = commit.clearedPendingViaNodeIds;
    for (final c in credentials) {
      if (c.ownerServerId != spi.id) {
        throw ArgumentError.value(
          c.ownerServerId,
          'credentials[${c.id}].ownerServerId',
          'Expected owned credential belonging to server ${spi.id}',
        );
      }
    }
    for (final n in nodes) {
      if (n.ownerServerId != spi.id) {
        throw ArgumentError.value(
          n.ownerServerId,
          'nodes[${n.id}].ownerServerId',
          'Expected owned node belonging to server ${spi.id}',
        );
      }
    }
    if (pendingViaRefs.isNotEmpty) {
      final ownedById = {for (final n in nodes) n.id: n};
      for (final pvr in pendingViaRefs) {
        final node = ownedById[pvr.nodeId];
        if (node == null) {
          throw ArgumentError.value(
            pvr.nodeId,
            'pendingViaRefs.nodeId',
            'Expected node owned by server ${spi.id}',
          );
        }
        if (node.via != null) {
          throw ArgumentError.value(
            node.via,
            'nodes[${pvr.nodeId}].via',
            'Cannot set pendingViaRef on a node with a resolved via',
          );
        }
      }
    }

    // Materialize any lazy shared TailscaleNode(s) atomically inside the same
    // transaction so a rejected/rolled-back save leaves no orphan shared nodes.
    var effectiveNodes = nodes;
    if (pendingTailscaleNodes.isNotEmpty) {
      final remap = <String, String>{};
      for (final entry in pendingTailscaleNodes.entries) {
        final ensured = _nodeStore.ensureTailscaleNodeInTx(
          entry.value.accountId,
          accountName: entry.value.name,
          at: at,
        );
        if (ensured.id != entry.key) {
          remap[entry.key] = ensured.id;
        }
      }
      if (remap.isNotEmpty) {
        effectiveNodes = [
          for (final n in nodes) n.withRemappedVia(remap),
        ];
      }
    }

    final credSync = SyncedTable('credential');
    final nodeSync = SyncedTable('node');

    _writeServerRowAndChildren(spi);

    // Read transaction-visible rows directly from SQLite for only the submitted
    // IDs (skipping empty write sets) so diff-skipping never acts on a stale
    // cache and save cost stays proportional to the server being saved.
    final storedCreds = credentials.isEmpty
        ? const <String, Credential>{}
        : _credStore.readByIds(credentials.map((c) => c.id));
    final storedNodes = effectiveNodes.isEmpty
        ? const <String, Node>{}
        : _nodeStore.readByIds(effectiveNodes.map((n) => n.id));

    for (final c in credentials) {
      final existing = storedCreds[c.id];
      if (existing != c) {
        _credStore.write(c);
        _credStore.writeLinks(c, strict: strict);
        credSync.stamp(c.id, at: at);
      }
    }
    final changedNodes = <Node>[];
    for (final n in effectiveNodes) {
      final existing = storedNodes[n.id];
      final reconcilePending =
          (n.via != null || clearedPendingViaNodeIds.contains(n.id)) &&
          PendingRefs.hasNodeLinkRef(db, n.id);
      if (existing != n || reconcilePending) {
        changedNodes.add(n);
        _nodeStore.write(n);
      }
    }
    for (final n in changedNodes) {
      _nodeStore.writeLinks(
        n,
        strict: strict,
        preservePendingVia: !clearedPendingViaNodeIds.contains(n.id),
        // A node that drops its optional credential gets a new id, so a
        // pending one on the same id is still wanted.
        preservePendingCred: true,
      );
      nodeSync.stamp(n.id, at: at);
    }

    for (final pendingNode in deferredPendingNodes) {
      PendingRefs.setPendingNode(db, pendingNode.id, pendingNode.toJson());
    }
    if (pendingViaRefs.isNotEmpty) {
      final stampedNodeIds = {for (final n in changedNodes) n.id};
      for (final pvr in pendingViaRefs) {
        final prev = PendingRefs.nodeViaOf(db, pvr.nodeId);
        PendingRefs.setNodeVia(db, pvr.nodeId, pvr.targetNodeId);
        if (prev != pvr.targetNodeId && stampedNodeIds.add(pvr.nodeId)) {
          nodeSync.stamp(pvr.nodeId, at: at);
        }
      }
    }

    _writeServerRoutes(spi.id, spi.routes, strict: strict);
    final cleaned = cleanupOrphanedOwned(spi.id, at: at);
    if (cleaned.sshNodes.isNotEmpty || cleaned.monitorNodes.isNotEmpty) {
      final sshNodes = Set<String>.of(cleaned.sshNodes);
      final monitorNodes = Map<String, String?>.of(cleaned.monitorNodes);
      afterStoreCommit(() {
        _scheduleForgetHostKeys(sshNodes);
        _scheduleDropMonitorDevices(monitorNodes);
      });
    }
  }

  @override
  Iterable<EntityStore<Object>?> get relatedStoresForPut => [
    _nodes,
    _credentials,
  ];

  @override
  void write(Spi item) {
    _writeServerRowAndChildren(item);
  }

  int? _storedCreatedAt(String id) {
    final rows = db.select('SELECT created_at FROM server WHERE id = ?;', [id]);
    if (rows.isEmpty) return null;
    return rows.single['created_at'] as int?;
  }

  void _writeServerRowAndChildren(Spi item) {
    final custom = item.custom;
    final usage = item.sshUsage;
    // Preserve an existing non-null `created_at` when an update comes from a
    // pre-v57 peer/backup or a caller that did not carry `createdAt`.
    final createdAt = item.createdAt ?? _storedCreatedAt(item.id);
    const columns = [
      'id',
      'name',
      'auto_connect',
      'system_type',
      'held',
      'dial_mode',
      'ssh_file_transport',
      'ssh_mosh_enabled',
      'ssh_mosh_port',
      'ssh_mosh_server_path',
      'ssh_mosh_prediction',
      'wol_mac',
      'wol_ip',
      'wol_pwd',
      'prefer_temp_dev',
      'temp_is_celsius',
      'logo_url',
      'net_dev',
      'script_dir',
      'geo_lat',
      'geo_lon',
      'disk_counts_network',
      'created_at',
    ];
    upsert(columns, [
      item.id,
      item.name,
      item.autoConnect ? 1 : 0,
      item.customSystemType?.name,
      0,
      item.dialMode?.name,
      usage?.fileTransport.name,
      (usage?.moshEnabled ?? false) ? 1 : 0,
      usage?.moshPort,
      usage?.moshServerPath,
      usage?.moshPrediction.name,
      item.wolCfg?.mac,
      item.wolCfg?.ip,
      item.wolCfg?.pwd,
      custom?.preferTempDev,
      (custom?.tempIsCelsius ?? false) ? 1 : 0,
      custom?.logoUrl,
      custom?.netDev,
      custom?.scriptDir,
      custom?.geo?.lat,
      custom?.geo?.lon,
      (custom?.diskCountsNetwork ?? false) ? 1 : 0,
      createdAt,
    ]);

    for (final t in const [
      'server_tag',
      'server_env',
      'server_disabled_cmd',
    ]) {
      db.execute('DELETE FROM $t WHERE server_id = ?;', [item.id]);
    }

    for (final tag in item.tags ?? const <String>[]) {
      db.execute('INSERT OR IGNORE INTO server_tag VALUES (?, ?);', [
        item.id,
        tag,
      ]);
    }
    (item.envs ?? const <String, String>{}).forEach((k, v) {
      db.execute('INSERT OR IGNORE INTO server_env VALUES (?, ?, ?);', [
        item.id,
        k,
        v,
      ]);
    });
    for (final cmd in item.disabledCmdTypes ?? const <String>[]) {
      db.execute('INSERT OR IGNORE INTO server_disabled_cmd VALUES (?, ?);', [
        item.id,
        cmd,
      ]);
    }
  }

  @override
  void writeLinks(Spi item, {bool strict = false}) {
    _writeServerRoutes(item.id, item.routes, strict: strict);
    if (strict) {
      final cleaned = cleanupOrphanedOwned(item.id, at: SyncClock.now());
      _scheduleForgetHostKeys(cleaned.sshNodes);
      _scheduleDropMonitorDevices(cleaned.monitorNodes);
    }
    _nodes?.dropCache();
    _credentials?.dropCache();
  }

  /// The SSH nodes a server going through [jumpServerId] goes via.
  List<String> dialableSshNodeIdsOf(String jumpServerId) =>
      ServerRoute.dialableSshNodeIds([
        for (final r in db.select(
          'SELECT sr.node_id, sr.enabled FROM server_route sr '
          'JOIN node n ON n.id = sr.node_id '
          "WHERE sr.server_id = ? AND n.kind = 'ssh' AND n.held = 0 "
          'ORDER BY sr.ord;',
          [jumpServerId],
        ))
          ServerRoute(
            nodeId: r['node_id'] as String,
            enabled: (r['enabled'] as int? ?? 1) == 1,
          ),
      ]);

  void _writeServerRoutes(
    String serverId,
    List<ServerRoute> routes, {
    required bool strict,
  }) {
    db.execute('DELETE FROM server_route WHERE server_id = ?;', [serverId]);
    final pending = <PendingServerRoute>[];
    final enforceFk =
        (db.select('PRAGMA foreign_keys;').firstOrNull?['foreign_keys']
                as int? ??
            0) !=
        0;
    for (var i = 0; i < routes.length; i++) {
      final r = routes[i];
      if (!strict && enforceFk) {
        final exists = db.select(
          'SELECT 1 FROM node WHERE id = ? AND held = 0;',
          [r.nodeId],
        ).isNotEmpty;
        if (!exists) {
          pending.add(
            PendingServerRoute(ord: i, nodeId: r.nodeId, enabled: r.enabled),
          );
          continue;
        }
      }
      db.execute(
        'INSERT INTO server_route (server_id, ord, node_id, enabled) '
        'VALUES (?, ?, ?, ?);',
        [serverId, i, r.nodeId, r.enabled ? 1 : 0],
      );
    }
    PendingRefs.setServerRoutes(db, serverId, pending);
  }

  /// Deletes owned nodes and owned credentials belonging to [serverId] that
  /// are no longer referenced by any `server_route` (disabled routes included)
  /// or any other `node.via`, writing an individual tombstone for each removed
  /// sync root. Returns the deleted `SshNode` IDs so callers can forget their
  /// host keys.
  ///
  /// [mayDelete] keeps a row it refuses: a synced op older than the row's own
  /// stamp removes nothing the row's own edit has not seen.
  ({
    Set<String> sshNodes,
    Map<String, String?> monitorNodes,
    bool nodesChanged,
    bool credentialsChanged,
  })
  cleanupOrphanedOwned(
    String serverId, {
    required int? at,
    bool Function(String table, String id)? mayDelete,
  }) {
    final nodeSync = SyncedTable('node');
    final credSync = SyncedTable('credential');
    final deletedSshNodes = <String>{};
    final deletedMonitorNodes = <String, String?>{};
    var deletedAnyNode = false;
    var deletedAnyCred = false;

    // Iteratively drop unreferenced owned nodes (so dropping a destination
    // node also frees an owned CommandNode / TailcatNode it pointed at).
    var progress = true;
    while (progress) {
      progress = false;
      final orphans = db
          .select(
            'SELECT n.id, n.kind, n.url FROM node n '
            'WHERE n.owner_server_id = ? AND n.held = 0 '
            '  AND NOT EXISTS (SELECT 1 FROM server_route sr WHERE sr.node_id = n.id) '
            '  AND NOT EXISTS (SELECT 1 FROM node other WHERE other.via = n.id);',
            [serverId],
          )
          .map(
            (r) => (
              id: r['id'] as String,
              kind: NodeKind.tryFromName(r['kind']),
              url: r['url'] as String?,
            ),
          )
          .toList();
      for (final o in orphans) {
        if (mayDelete?.call('node', o.id) == false) continue;
        if (o.kind == NodeKind.ssh) deletedSshNodes.add(o.id);
        if (o.kind == NodeKind.monitor) deletedMonitorNodes[o.id] = o.url;
        db.execute('DELETE FROM node WHERE id = ?;', [o.id]);
        PendingRefs.clearForNode(db, o.id);
        nodeSync.tombstone(o.id, at: at);
        deletedAnyNode = true;
        progress = true;
      }
    }

    final orphanCreds = db
        .select(
          'SELECT c.id FROM credential c '
          'WHERE c.owner_server_id = ? AND c.held = 0 '
          '  AND NOT EXISTS (SELECT 1 FROM node n WHERE n.credential_id = c.id);',
          [serverId],
        )
        .map((r) => r['id'] as String)
        .toList();
    for (final cid in orphanCreds) {
      if (mayDelete?.call('credential', cid) == false) continue;
      db.execute('DELETE FROM credential WHERE id = ?;', [cid]);
      credSync.tombstone(cid, at: at);
      deletedAnyCred = true;
    }
    return (
      sshNodes: deletedSshNodes,
      monitorNodes: deletedMonitorNodes,
      nodesChanged: deletedAnyNode,
      credentialsChanged: deletedAnyCred,
    );
  }

  /// A [RoutePlanner] over what is stored now.
  RoutePlanner routePlanner() => RoutePlanner(
    nodesById: {for (final n in _nodeStore.fetch()) n.id: n},
    credentialsById: {for (final c in _credStore.fetch()) c.id: c},
    tailscaleAccountsById: {
      for (final a in _tailscaleAccountStore.fetch()) a.id: a,
    },
    heldNodeIds: HeldRows.heldIds(db, 'node'),
    heldCredentialIds: HeldRows.heldIds(db, 'credential'),
    heldTailscaleAccountIds: HeldRows.heldIds(db, 'tailscale_account'),
    pendingNodeVias: PendingRefs.allNodeVias(db),
    pendingNodeCreds: PendingRefs.allNodeCreds(db),
  );

  /// The SSH nodes [serverId]'s routes go to, owned or shared, held or not
  /// (where its host keys are filed), each with the `host:port` it dials.
  Map<String, String> sshNodeAddressesOf(String serverId) => {
    for (final row in db.select(
      'SELECT DISTINCT n.id, n.host, n.port FROM server_route sr '
      'JOIN node n ON n.id = sr.node_id '
      "WHERE sr.server_id = ? AND n.kind = 'ssh' ORDER BY n.id;",
      [serverId],
    ))
      row['id'] as String: '${row['host']}:${row['port']}',
  };

  static void _scheduleForgetHostKeys(Iterable<String> sshNodeIds) =>
      scheduleNodeCleanup(sshNodeIds: sshNodeIds);

  static void _scheduleDropMonitorDevices(Map<String, String?> monitorNodes) =>
      scheduleNodeCleanup(monitorNodes: monitorNodes);

  @override
  void onClearedInTransaction() {
    PendingRefs.clearAll(db);
  }

  @override
  Map<String, dynamic> toJson(Spi item) {
    final effective = item.sshUsage?.isDefault == true
        ? item.copyWith(sshUsage: null)
        : item;
    return effective.toJson();
  }

  @override
  Spi decodeJson(Map<String, dynamic> json) => Spi.fromJson(json);

  // ---- Tags ----

  List<String> allTags() => db
      .select('SELECT DISTINCT tag FROM server_tag ORDER BY tag;')
      .map((r) => r['tag'] as String)
      .toList();

  void renameTag(String from, String to) {
    if (from == to) return;
    runStoreTransaction(() {
      onStoreRollback(dropCache);
      final owners = db
          .select('SELECT server_id FROM server_tag WHERE tag = ?;', [from])
          .map((r) => r['server_id'] as String)
          .toList();
      if (owners.isEmpty) return;
      db.execute(
        'UPDATE OR REPLACE server_tag SET tag = ? WHERE tag = ?;',
        [to, from],
      );
      for (final id in owners) {
        synced.stamp(id);
      }
    });
    finishWrite();
  }

  void removeTag(String tag) {
    runStoreTransaction(() {
      onStoreRollback(dropCache);
      final owners = db
          .select('SELECT server_id FROM server_tag WHERE tag = ?;', [tag])
          .map((r) => r['server_id'] as String)
          .toList();
      if (owners.isEmpty) return;
      db.execute('DELETE FROM server_tag WHERE tag = ?;', [tag]);
      for (final id in owners) {
        synced.stamp(id);
      }
    });
    finishWrite();
  }

  // ---- Delete impact & transitive closure deletion (#2107 Semantics) ----

  /// Reports which other servers depend (transitively through `node.via`) on
  /// [serverId]'s owned destination nodes, and which of those would be left
  /// with no enabled route after [serverId] is deleted.
  ({
    Set<String> affectedServerIds,
    Set<String> serversLeftWithoutEnabledRoute,
  })
  dependantsOf(String serverId) => dependantsOfMany([serverId]);

  /// Batch equivalent of [dependantsOf] for deleting [serverIds] together.
  ///
  /// Excludes [serverIds] themselves from both returned sets.
  ({
    Set<String> affectedServerIds,
    Set<String> serversLeftWithoutEnabledRoute,
  })
  dependantsOfMany(Iterable<String> serverIds) {
    final deleting = serverIds.toSet();
    if (deleting.isEmpty) {
      return (
        affectedServerIds: const {},
        serversLeftWithoutEnabledRoute: const {},
      );
    }
    final ownNodeIds = <String>{};
    for (final sid in deleting) {
      for (final row in db.select(
        'SELECT id FROM node WHERE owner_server_id = ?;',
        [sid],
      )) {
        ownNodeIds.add(row['id'] as String);
      }
    }
    if (ownNodeIds.isEmpty) {
      return (
        affectedServerIds: const {},
        serversLeftWithoutEnabledRoute: const {},
      );
    }
    final closure = _nodeStore.transitiveDependantNodes(
      ownNodeIds,
      includeHeld: true,
    );
    final affected = <String>{};
    for (final nid in closure) {
      for (final row in db.select(
        'SELECT sr.server_id FROM server_route sr '
        'JOIN server s ON s.id = sr.server_id '
        'WHERE sr.node_id = ? AND s.held = 0;',
        [nid],
      )) {
        final sid = row['server_id'] as String;
        if (!deleting.contains(sid)) affected.add(sid);
      }
    }
    final leftEmpty = <String>{};
    for (final sid in affected) {
      final remainingEnabled = db
          .select(
            'SELECT node_id FROM server_route WHERE server_id = ? AND enabled = 1;',
            [sid],
          )
          .map((r) => r['node_id'] as String)
          .where((nid) => !closure.contains(nid));
      if (remainingEnabled.isEmpty) leftEmpty.add(sid);
    }
    return (
      affectedServerIds: affected,
      serversLeftWithoutEnabledRoute: leftEmpty,
    );
  }

  @override
  void deleteById(String id, {bool notify = true}) {
    deleteByIdReturningAffected(id, notify: notify);
  }

  /// Deletes server [id] and its transitive route-dependant closure, returning
  /// the live set of surviving server IDs whose routes were modified.
  ///
  /// When [confirmedAffectedServerIds] or
  /// [confirmedServersLeftWithoutEnabledRoute] is supplied, checks the
  /// commit-time impact inside the transaction and throws
  /// [DeleteImpactChangedException] if any unconfirmed surviving server would
  /// lose routes or lose its last remaining enabled route.
  Set<String> deleteByIdReturningAffected(
    String id, {
    bool notify = true,
    Set<String>? confirmedAffectedServerIds,
    Set<String>? confirmedServersLeftWithoutEnabledRoute,
  }) {
    late final ServerDependents dependents;
    late final bool hadPve;
    late final Set<String> sshNodeIdsToForget;
    late final Set<String> affectedServerIds;
    final monitorNodesAfterTx = <String, String?>{};

    runStoreTransaction(() {
      onStoreRollback(dropCache);
      onStoreRollback(() {
        _nodes?.dropCache();
        _credentials?.dropCache();
      });
      dependents = ServerDependents.of(db, id);
      hadPve = _hasPve(id);

      final ownNodeIds = {for (final n in dependents.ownedNodes) n.id};

      final closure = ownNodeIds.isEmpty
          ? const <String>{}
          : _nodeStore.transitiveDependantNodes(ownNodeIds, includeHeld: true);
      final externalClosureNodes = closure.difference(ownNodeIds);

      affectedServerIds = <String>{};
      final heldAffectedServerIds = <String>{};
      for (final nid in closure) {
        for (final row in db.select(
          'SELECT sr.server_id, s.held FROM server_route sr '
          'JOIN server s ON s.id = sr.server_id '
          'WHERE sr.node_id = ? AND sr.server_id != ?;',
          [nid, id],
        )) {
          final sid = row['server_id'] as String;
          if ((row['held'] as int? ?? 0) == 0) {
            affectedServerIds.add(sid);
          } else {
            heldAffectedServerIds.add(sid);
          }
        }
      }
      final serversLeftWithoutEnabledRoute = <String>{};
      if (confirmedServersLeftWithoutEnabledRoute != null) {
        for (final sid in affectedServerIds) {
          final hasRemainingEnabled = db
              .select(
                'SELECT node_id FROM server_route '
                'WHERE server_id = ? AND enabled = 1;',
                [sid],
              )
              .any((r) => !closure.contains(r['node_id'] as String));
          if (!hasRemainingEnabled) {
            serversLeftWithoutEnabledRoute.add(sid);
          }
        }
      }
      final unconfirmedAffected =
          confirmedAffectedServerIds != null &&
          affectedServerIds.any(
            (sid) => !confirmedAffectedServerIds.contains(sid),
          );
      final unconfirmedLeftEmpty =
          confirmedServersLeftWithoutEnabledRoute != null &&
          serversLeftWithoutEnabledRoute.any(
            (sid) => !confirmedServersLeftWithoutEnabledRoute.contains(sid),
          );
      if (unconfirmedAffected || unconfirmedLeftEmpty) {
        throw DeleteImpactChangedException(
          Set<String>.unmodifiable(affectedServerIds),
          serversLeftWithoutEnabledRoute: Set<String>.unmodifiable(
            serversLeftWithoutEnabledRoute,
          ),
        );
      }

      // Owned SSH/Monitor node cleanup is handled by `dependents.recordDeletion`;
      // collect only external closure nodes here.
      final externalCleanup = NodeCleanupTargets();
      sshNodeIdsToForget = externalCleanup.sshNodeIds;

      final at = SyncClock.now();
      final nodeSync = SyncedTable('node');

      dependents.recordDeletion(at: at);
      if (dependents.bmcTargets.isNotEmpty) {
        db.execute(
          'UPDATE bmc_target SET server_id = NULL WHERE server_id = ?;',
          [id],
        );
      }

      // Remove affected routes on other servers and stamp each active affected
      // server. Also strip references on held servers (without stamping) and on
      // the server being deleted so deleting `externalClosureNodes` never
      // trips a `server_route(node_id)` foreign-key constraint.
      for (final sid in {...affectedServerIds, ...heldAffectedServerIds}) {
        final kept = db
            .select(
              'SELECT node_id, enabled FROM server_route WHERE server_id = ? ORDER BY ord;',
              [sid],
            )
            .where((r) => !closure.contains(r['node_id'] as String))
            .toList();
        db.execute('DELETE FROM server_route WHERE server_id = ?;', [sid]);
        for (var i = 0; i < kept.length; i++) {
          db.execute(
            'INSERT INTO server_route (server_id, ord, node_id, enabled) '
            'VALUES (?, ?, ?, ?);',
            [sid, i, kept[i]['node_id'], kept[i]['enabled']],
          );
        }
        if (affectedServerIds.contains(sid)) {
          synced.stamp(sid, at: at);
        }
      }
      db.execute('DELETE FROM server_route WHERE server_id = ?;', [id]);

      // Delete external closure nodes (each active node gets its own stamped
      // tombstone; already-held nodes keep their existing tombstone stamp).
      for (final nid in externalClosureNodes) {
        final row = db
            .select(
              'SELECT held, kind, url FROM node WHERE id = ? LIMIT 1;',
              [nid],
            )
            .firstOrNull;
        final wasHeld = (row?['held'] as int? ?? 0) == 1;
        externalCleanup.add(
          id: nid,
          kind: NodeKind.tryFromName(row?['kind']),
          url: row?['url'] as String?,
        );
        db.execute('DELETE FROM node WHERE id = ?;', [nid]);
        PendingRefs.clearForNode(db, nid);
        if (!wasHeld) {
          nodeSync.tombstone(nid, at: at);
        }
      }

      // Clean up owned objects left unreferenced on each affected server.
      for (final sid in affectedServerIds) {
        final cleaned = cleanupOrphanedOwned(sid, at: at);
        sshNodeIdsToForget.addAll(cleaned.sshNodes);
        externalCleanup.monitorNodes.addAll(cleaned.monitorNodes);
      }

      db.execute('DELETE FROM port_forward WHERE server_id = ?;', [id]);
      db.execute('DELETE FROM remote_desktop_profile WHERE server_id = ?;', [
        id,
      ]);
      db.execute('DELETE FROM $table WHERE $idColumn = ?;', [id]);
      PendingRefs.clearForServer(db, id);
      synced.tombstone(id, at: at);
      monitorNodesAfterTx.addAll(externalCleanup.monitorNodes);
    });
    _scheduleDropMonitorDevices(monitorNodesAfterTx);
    _scheduleForgetHostKeys(sshNodeIdsToForget);
    finishWrite(
      notify: notify,
      related: [
        _nodes,
        _credentials,
        if (dependents.portForwards.isNotEmpty) _portForwards,
        if (dependents.remoteDesktops.isNotEmpty) _remoteDesktops,
        if (dependents.snippets.isNotEmpty) _snippets,
        if (dependents.bmcTargets.isNotEmpty) _bmcTargets,
      ],
    );
    _serverDist?.dropCache();
    onStoreRollback(() => _serverDist?.dropCache());
    afterStoreCommit(() {
      ConnectionStatsStore.invalidateCache();
      StoreHooks.removeDialTraceServer?.call(id);
      if (notify) {
        _serverDist?.invalidate();
        if (hadPve) _pve?.invalidate();
      }
    });
    return affectedServerIds;
  }

  @override
  void update(Spi old, Spi neu) {
    runStoreTransaction(() {
      _requireStored(old);
      super.update(old, neu);
    });
  }

  void _requireStored(Spi old) {
    final stored = fetchOneRaw(old.id);
    if (stored == null) throw const ServerChangedConcurrently();
    if (stored == old) return;
    throw const ServerChangedConcurrently();
  }

  void _requireStoredOwned(
    String serverId, {
    Map<String, Credential>? expectedCredentials,
    Map<String, Node>? expectedNodes,
  }) {
    if (expectedCredentials != null) {
      final storedCreds = {
        for (final c in _credStore.readAll())
          if (c.ownerServerId == serverId) c.id: c,
      };
      if (!mapEquals(storedCreds, expectedCredentials)) {
        throw const ServerChangedConcurrently();
      }
    }
    if (expectedNodes != null) {
      final storedNodes = {
        for (final n in _nodeStore.readAll())
          if (n.ownerServerId == serverId) n.id: n,
      };
      if (!mapEquals(storedNodes, expectedNodes)) {
        throw const ServerChangedConcurrently();
      }
    }
  }

  /// Changes a server's stable id without exposing a state in which either
  /// the parent or one of its dependent rows is missing.
  void rename(
    Spi old,
    Spi replacement, {
    OwnedRouteCommit? routes,
    bool insideTransaction = false,
  }) {
    if (old.id == replacement.id) {
      if (routes != null) {
        saveWithOwned(
          replacement,
          old: old,
          commit: routes,
          insideTransaction: insideTransaction,
        );
      } else {
        update(old, replacement);
      }
      return;
    }
    if (db.select('SELECT 1 FROM server WHERE id = ?;', [
      replacement.id,
    ]).isNotEmpty) {
      throw StateError('server id already exists: ${replacement.id}');
    }

    final snippetIds = _referencingIds(
      'SELECT snippet_id AS id FROM snippet_auto_run_on WHERE server_id = ?;',
      old.id,
    );
    final portForwardIds = _referencingIds(
      'SELECT id FROM port_forward WHERE server_id = ?;',
      old.id,
    );
    final remoteDesktopIds = _referencingIds(
      'SELECT id FROM remote_desktop_profile WHERE server_id = ?;',
      old.id,
    );
    final bmcTargetIds = _referencingIds(
      'SELECT id FROM bmc_target WHERE server_id = ?;',
      old.id,
    );
    final hadPve = _hasPve(old.id);

    try {
      runStoreTransaction(() {
        onStoreRollback(dropCache);
        onStoreRollback(() {
          _nodes?.dropCache();
          _credentials?.dropCache();
          if (portForwardIds.isNotEmpty) _portForwards?.dropCache();
          if (remoteDesktopIds.isNotEmpty) _remoteDesktops?.dropCache();
          if (snippetIds.isNotEmpty) _snippets?.dropCache();
          if (bmcTargetIds.isNotEmpty) _bmcTargets?.dropCache();
        });
        _requireStored(old);
        _requireStoredOwned(
          old.id,
          expectedCredentials: routes?.expectedCredentials,
          expectedNodes: routes?.expectedNodes,
        );
        final at = SyncClock.now();
        final nodeSync = SyncedTable('node');
        final credSync = SyncedTable('credential');

        db.execute('UPDATE server SET name = ? WHERE id = ?;', [
          '__server_rename_${ShortId.generate()}',
          old.id,
        ]);
        final columns = [
          for (final row in db.select('PRAGMA table_info(server);'))
            '"${row['name']}"',
        ];
        final values = [
          for (final c in columns) c == '"id"' || c == '"name"' ? '?' : c,
        ];
        db.execute(
          'INSERT INTO server (${columns.join(', ')}) '
          'SELECT ${values.join(', ')} FROM server WHERE id = ?;',
          [
            for (final c in columns)
              if (c == '"id"')
                replacement.id
              else if (c == '"name"')
                '__server_rename_${ShortId.generate()}',
            old.id,
          ],
        );

        // Move owned credentials, owned nodes, and routes onto the new id
        // before deleting the old server row (which cascades `owner_server_id`).
        final ownedCredIds = db
            .select('SELECT id FROM credential WHERE owner_server_id = ?;', [
              old.id,
            ])
            .map((r) => r['id'] as String)
            .toList();
        final ownedNodeIds = db
            .select('SELECT id FROM node WHERE owner_server_id = ?;', [old.id])
            .map((r) => r['id'] as String)
            .toList();
        db.execute(
          'UPDATE credential SET owner_server_id = ? WHERE owner_server_id = ?;',
          [replacement.id, old.id],
        );
        db.execute(
          'UPDATE node SET owner_server_id = ? WHERE owner_server_id = ?;',
          [replacement.id, old.id],
        );
        db.execute(
          'UPDATE server_route SET server_id = ? WHERE server_id = ?;',
          [replacement.id, old.id],
        );
        for (final cid in ownedCredIds) {
          credSync.stamp(cid, at: at);
        }
        for (final nid in ownedNodeIds) {
          nodeSync.stamp(nid, at: at);
        }

        // Carry over pending server routes if any.
        final oldPendingRoutes = PendingRefs.serverRoutesOf(db, old.id);
        if (oldPendingRoutes.isNotEmpty) {
          PendingRefs.setServerRoutes(db, replacement.id, oldPendingRoutes);
          PendingRefs.clearServerRoutes(db, old.id);
        }

        final sshNodesBeforeWrite = sshNodeAddressesOf(replacement.id);

        if (routes != null) {
          _writeWithOwnedInTx(
            replacement,
            commit: routes,
            strict: true,
            at: at,
          );
        } else {
          write(replacement);
          writeLinks(replacement, strict: true);
        }

        rehomeLiftedHostKeys(
          replacement.id,
          sshNodesBeforeWrite,
          formerId: old.id,
        );

        for (final table in const [
          'container_host',
          'container_runtime',
          'server_pve',
          'bmc_target',
          'port_forward',
          'remote_desktop_profile',
          'conn_stat',
          'server_dist',
        ]) {
          db.execute('UPDATE $table SET server_id = ? WHERE server_id = ?;', [
            replacement.id,
            old.id,
          ]);
        }
        db.execute(
          'UPDATE snippet_auto_run_on SET server_id = ? WHERE server_id = ?;',
          [replacement.id, old.id],
        );
        // Drop cached BMC targets inside the transaction so subsequent
        // in-transaction lookups (`_writeLinkedBmcInTx`) see the moved target
        // under `replacement.id` without notifying listeners before commit.
        if (bmcTargetIds.isNotEmpty) {
          _bmcTargets?.dropCache();
        }

        _rescopeTerminalChats(old.id, replacement.id);

        final snippetSync = SyncedTable('snippet');
        for (final snippetId in snippetIds) {
          snippetSync.stamp(snippetId, at: at);
        }
        final forwardSync = SyncedTable('port_forward');
        for (final forwardId in portForwardIds) {
          forwardSync.stamp(forwardId, at: at);
        }
        final remoteDesktopSync = SyncedTable('remote_desktop_profile');
        for (final profileId in remoteDesktopIds) {
          remoteDesktopSync.stamp(profileId, at: at);
        }
        final bmcTargetSync = SyncedTable('bmc_target');
        for (final targetId in bmcTargetIds) {
          bmcTargetSync.stamp(targetId, at: at);
        }

        db.execute('DELETE FROM server WHERE id = ?;', [old.id]);
        PendingRefs.clearForServer(db, old.id);
        synced.tombstone(old.id, at: at);
        synced.stamp(replacement.id, at: at);
      });
    } on SqliteException catch (e) {
      if (e.extendedResultCode == 2067) {
        throw DuplicateNameException(replacement.name);
      }
      rethrow;
    }

    finishWrite(
      notify: !insideTransaction,
      related: [
        _nodes,
        _credentials,
        if (portForwardIds.isNotEmpty) _portForwards,
        if (remoteDesktopIds.isNotEmpty) _remoteDesktops,
        if (snippetIds.isNotEmpty) _snippets,
        if (bmcTargetIds.isNotEmpty) _bmcTargets,
      ],
    );
    _serverDist?.dropCache();
    onStoreRollback(() => _serverDist?.dropCache());
    afterStoreCommit(() {
      ConnectionStatsStore.invalidateCache();
      StoreHooks.removeDialTraceServer?.call(old.id);
      _serverDist?.invalidate();
      if (hadPve) _pve?.invalidate();
      if (insideTransaction) {
        if (portForwardIds.isNotEmpty) _portForwards?.invalidate();
        if (remoteDesktopIds.isNotEmpty) _remoteDesktops?.invalidate();
        if (snippetIds.isNotEmpty) _snippets?.invalidate();
        if (bmcTargetIds.isNotEmpty) _bmcTargets?.invalidate();
      }
    });
  }

  void _rescopeTerminalChats(String from, String to) {
    final chats = LlmStores.chat;
    for (final trashed in const [false, true]) {
      for (final meta in chats.all(scope: 'terminal:$from', trashed: trashed)) {
        if (!chats.set(meta.id, {...meta.toJson(), 'scope': 'terminal:$to'})) {
          throw StateError('Moving chat ${meta.id} to server $to failed');
        }
      }
    }
  }

  List<String> _referencingIds(String sql, String serverId) => db
      .select(sql, [serverId])
      .map((row) => row['id'] as String)
      .toSet()
      .toList();
}
