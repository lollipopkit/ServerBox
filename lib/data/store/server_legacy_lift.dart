part of 'server.dart';

/// Pre-v53 [LegacySpiData] compatibility and route-lifting helpers split out of
/// [ServerStore].
///
/// TODO(#2107): remove once pre-v53 backup/sync/share compatibility is retired.
mixin _ServerStoreLegacyLift on EntityStore<Spi> {
  ServerStore get _self => this as ServerStore;
  /// Returns an unresolved SSH proxy node ID pending on [serverId]'s primary
  /// SSH route, or null if resolved.
  String? pendingProxyIdOf(String serverId) {
    final pendingVias = PendingRefs.allNodeVias(db);
    if (pendingVias.isEmpty) return null;
    final pendingTs = PendingRefs.pendingTailscaleAccountsByNodeId(db);
    for (final row in db.select(
      'SELECT n.id FROM server_route sr JOIN node n ON n.id = sr.node_id '
      "WHERE sr.server_id = ? AND n.kind = 'ssh' ORDER BY sr.ord;",
      [serverId],
    )) {
      final target = pendingVias[row['id'] as String];
      if (target != null && !pendingTs.containsKey(target)) {
        return target;
      }
    }
    return null;
  }

  /// Returns an unresolved SSH Tailscale account ID pending on [serverId].
  String? pendingSshTailscaleIdOf(String serverId) =>
      _pendingTailscaleAccountOf(serverId, NodeKind.ssh);

  /// Returns an unresolved Monitor Tailscale account ID pending on [serverId].
  String? pendingMonitorTailscaleIdOf(String serverId) =>
      _pendingTailscaleAccountOf(serverId, NodeKind.monitor);

  String? _pendingTailscaleAccountOf(String serverId, NodeKind nodeKind) {
    final pendingVias = PendingRefs.allNodeVias(db);
    if (pendingVias.isEmpty) return null;
    final pendingTs = PendingRefs.pendingTailscaleAccountsByNodeId(db);
    if (pendingTs.isEmpty) return null;
    for (final row in db.select(
      'SELECT n.id FROM server_route sr JOIN node n ON n.id = sr.node_id '
      'WHERE sr.server_id = ? AND n.kind = ? ORDER BY sr.ord;',
      [serverId, nodeKind.name],
    )) {
      final target = pendingVias[row['id'] as String];
      if (target != null && pendingTs.containsKey(target)) {
        return pendingTs[target];
      }
    }
    return null;
  }

  /// Persists a pre-v53 [LegacySpiData] record by lifting its connection fields
  /// into owned/shared route objects and `server_route` entries.
  ///
  /// Test-only helper for legacy backup/import compatibility and migration
  /// tests; production code writes route-native records directly.
  /// TODO(#2107): remove once legacy backup/import compatibility is retired.
  @visibleForTesting
  void saveLegacy(LegacySpiData data, {bool strict = true}) {
    try {
      runStoreTransaction(() {
        onStoreRollback(dropCache);
        onStoreRollback(() {
          _self._nodes?.dropCache();
          _self._credentials?.dropCache();
        });
        final at = SyncClock.now();
        _self._writeServerRowAndChildren(data.base);
        _applyLegacyLiftData(data, strict: strict, at: at);
        synced.stamp(data.base.id, at: at);
      });
    } on SqliteException catch (e) {
      if (e.extendedResultCode == 2067) {
        throw DuplicateNameException(data.base.name);
      }
      rethrow;
    }
    finishWrite(related: [_self._nodes, _self._credentials]);
  }

  /// Replaces all servers with lifted pre-v53 [items] (used by v1 backup
  /// restore), topologically sorted by `jumpIds`.
  ///
  /// TODO(#2107): remove with [BackupV1Restore].
  bool replaceAllLegacy(
    Iterable<LegacySpiData> items, {
    bool notify = true,
    bool fromSync = false,
    Map<String, String>? outIdMap,
    List<String>? outFinalIds,
  }) {
    runStoreTransaction(() {
      onStoreRollback(dropCache);
      onStoreRollback(() {
        _self._nodes?.dropCache();
        _self._credentials?.dropCache();
      });
      final at = SyncClock.now();
      final priorCreatedAt = <String, int>{
        for (final row in db.select(
          'SELECT id, created_at FROM server WHERE created_at IS NOT NULL;',
        ))
          row['id'] as String: row['created_at'] as int,
      };
      final nodeSync = SyncedTable('node');
      final credSync = SyncedTable('credential');
      for (final row in db.select(
        'SELECT id FROM node WHERE owner_server_id IS NOT NULL;',
      )) {
        final nid = row['id'] as String;
        PendingRefs.clearForNode(db, nid);
        nodeSync.tombstone(nid, at: at);
      }
      for (final row in db.select(
        'SELECT id FROM credential WHERE owner_server_id IS NOT NULL;',
      )) {
        credSync.tombstone(row['id'] as String, at: at);
      }
      for (final id in keys()) {
        synced.tombstone(id, at: at);
      }
      db.execute('DELETE FROM $table;');
      onClearedInTransaction();

      // Reserve all explicit non-empty backup IDs before name matching so a
      // name-reconciled server can never steal an ID that belongs to another
      // server in the same backup.
      final itemList = items.toList();
      final backupIds = <String>{
        for (final item in itemList)
          if (item.base.id.isNotEmpty) item.base.id,
      };
      final idRemap = <String, String>{};
      final assignedIds = <String>{};
      final resolvedItems = <LegacySpiData>[];
      for (final item in itemList) {
        final originalId = item.base.id;
        var resolvedBase = reconcile(item.base);
        if (resolvedBase.id != originalId &&
            (backupIds.contains(resolvedBase.id) ||
                assignedIds.contains(resolvedBase.id))) {
          resolvedBase = item.base;
        }
        if (resolvedBase.id.isEmpty || !assignedIds.add(resolvedBase.id)) {
          String fresh;
          do {
            fresh = ShortId.generate();
          } while (backupIds.contains(fresh) || !assignedIds.add(fresh));
          resolvedBase = resolvedBase.copyWith(id: fresh);
        }
        if (originalId.isNotEmpty) {
          idRemap[originalId] = resolvedBase.id;
        }
        outFinalIds?.add(resolvedBase.id);
        resolvedItems.add(item.copyWith(base: resolvedBase));
      }
      outIdMap?.addAll(idRemap);

      final remapped = <LegacySpiData>[
        for (final item in resolvedItems)
          if (item.ssh case final ssh? when ssh.resolvedJumpIds.isNotEmpty)
            item.copyWith(
              ssh: () => ssh.copyWith(
                jumpIds: () => [
                  for (final jid in ssh.resolvedJumpIds) idRemap[jid] ?? jid,
                ],
              ),
            )
          else
            item,
      ];

      for (final item in remapped) {
        final base = item.base.createdAt != null
            ? item.base
            : switch (priorCreatedAt[item.base.id]) {
                final ts? => item.base.copyWith(createdAt: ts),
                null => item.base,
              };
        _self._writeServerRowAndChildren(base);
        synced.stamp(base.id, at: at);
      }
      for (final item in _topologicalLegacyOrder(remapped)) {
        _applyLegacyLiftData(item, strict: false, at: at);
      }
    });
    finishWrite(
      notify: notify,
      fromSync: fromSync,
      related: [_self._nodes, _self._credentials],
    );
    return true;
  }

  /// Merges a pre-v53 `spis` backup map using the same LWW rules as
  /// [EntityStore.merge], lifting each winning legacy record into route rows.
  ///
  /// TODO(#2107): remove once pre-v53 backup restore is retired.
  bool mergeLegacy(
    Map<String, Object?> backupData, {
    required bool force,
    bool notify = true,
    Set<String>? appliedIds,
    bool byName = true,
    Set<String> promotedNodeIds = const {},
    Set<String> promotedCredentialIds = const {},
  }) {
    final incoming = EntityStore.parseTimestamps(
      backupData[EntityStore.lastModKey],
    );
    final current = timestamps;
    final records = backupData.keys
        .where((k) => !k.startsWith(StoreDefaults.prefixKey))
        .toSet();

    var changed = false;
    runStoreTransaction(() {
      onStoreRollback(dropCache);
      onStoreRollback(() {
        _self._nodes?.dropCache();
        _self._credentials?.dropCache();
      });
      final pendingLegacy = <(LegacySpiData data, int? at)>[];
      final writtenRoutes = <Spi>[];
      for (final id in {...records, ...current.keys}) {
        final bakTs = incoming[id];
        final known = current.containsKey(id);
        if (!force && known && (bakTs ?? 0) <= (current[id] ?? 0)) continue;
        // As [EntityStore.merge]: a restore is stamped by the clock.
        final at = force ? null : bakTs ?? SyncClock.now();

        if (!records.contains(id)) {
          if (!known || bakTs == null) continue;
          _self._deleteServerForMerge(
            id,
            at: at,
            force: force,
            promotedNodeIds: promotedNodeIds,
            promotedCredentialIds: promotedCredentialIds,
          );
          PendingRefs.clearForRecord(db, table, id);
          synced.tombstone(id, at: at);
          appliedIds?.add(id);
          changed = true;
          continue;
        }

        final raw = backupData[id];
        if (raw is! Map) continue;
        final json = Map<String, dynamic>.from(raw);
        final idLess = json['id'] == null;
        if (idLess) json['id'] = id;

        final rawRoutes = json['routes'];
        if (rawRoutes is List && rawRoutes.isNotEmpty) {
          final item = fromJson(json);
          if (item == null) continue;
          try {
            final resolved =
                byName && (force || idLess) ? reconcile(item) : item;
            runStoreTransaction(() {
              write(resolved);
              synced.stamp(resolved.id, at: at);
            });
            writtenRoutes.add(resolved);
            appliedIds?.add(resolved.id);
            changed = true;
          } on SqliteException catch (e) {
            Loggers.app.warning('Restore skipped $table/$id', e);
          }
          continue;
        }

        final LegacySpiData legacy;
        try {
          legacy = LegacySpiData.fromJson(json);
        } catch (e, s) {
          Loggers.app.warning('Failed to parse legacy server record $id', e, s);
          continue;
        }
        if (!legacy.hasLegacyConnectionFields) {
          try {
            final resolved =
                byName && (force || idLess)
                    ? reconcile(legacy.base)
                    : legacy.base;
            runStoreTransaction(() {
              write(resolved);
              synced.stamp(resolved.id, at: at);
            });
            writtenRoutes.add(resolved);
            appliedIds?.add(resolved.id);
            changed = true;
          } on SqliteException catch (e) {
            Loggers.app.warning('Restore skipped $table/$id', e);
          }
          continue;
        }
        final resolvedBase =
            byName && (force || idLess) ? reconcile(legacy.base) : legacy.base;
        pendingLegacy.add((legacy.copyWith(base: resolvedBase), at));
      }

      // Link winning route-native servers first so legacy jump dependants in
      // the same batch resolve against the updated routes.
      for (final item in writtenRoutes) {
        writeLinks(item);
      }
      if (pendingLegacy.isNotEmpty) {
        final atById = {for (final e in pendingLegacy) e.$1.base.id: e.$2};
        final ordered = _topologicalLegacyOrder([
          for (final e in pendingLegacy) e.$1,
        ]);
        for (final item in ordered) {
          final at = atById[item.base.id];
          try {
            // Keep each legacy server's base write, route lift, and stamp
            // inside one per-record savepoint so one malformed row (e.g. an
            // out-of-range port) rolls back cleanly without aborting valid
            // records in the same restore.
            runStoreTransaction(() {
              _self._writeServerRowAndChildren(item.base);
              _applyLegacyLiftData(
                item,
                strict: false,
                at: at,
                respectExistingStamps: !force,
              );
              synced.stamp(item.base.id, at: at);
            });
            appliedIds?.add(item.base.id);
            changed = true;
          } on SqliteException catch (e) {
            _self._nodes?.dropCache();
            _self._credentials?.dropCache();
            Loggers.app.warning(
              'Restore skipped legacy $table/${item.base.id}',
              e,
            );
          }
        }
      }
    });
    if (changed) {
      finishWrite(
        notify: notify,
        fromSync: !force,
        related: [_self._nodes, _self._credentials],
      );
    }
    return changed;
  }

  static List<LegacySpiData> _topologicalLegacyOrder(
    List<LegacySpiData> items,
  ) {
    if (items.length <= 1) return items;
    final byId = <String, LegacySpiData>{
      for (final item in items) item.base.id: item,
    };
    final ordered = <LegacySpiData>[];
    final state = <String, int>{}; // 0/null = unvisited, 1 = visiting, 2 = done

    void visit(String id) {
      final st = state[id];
      if (st == 2 || st == 1) return;
      state[id] = 1;
      final item = byId[id];
      if (item != null) {
        for (final jumpId in item.resolvedJumpIds) {
          if (byId.containsKey(jumpId)) visit(jumpId);
        }
        ordered.add(item);
      }
      state[id] = 2;
    }

    for (final item in items) {
      visit(item.base.id);
    }
    return ordered;
  }

  void _applyLegacyLiftData(
    LegacySpiData data, {
    required bool strict,
    required int? at,
    bool respectExistingStamps = false,
  }) {
    final serverId = data.base.id;
    final sshNodesBefore = _self.sshNodeAddressesOf(serverId);
    final credSync = SyncedTable('credential');
    final nodeSync = SyncedTable('node');
    final existingCredTs =
        respectExistingStamps ? _self._credStore.timestamps : const <String, int>{};
    final existingNodeTs =
        respectExistingStamps ? _self._nodeStore.timestamps : const <String, int>{};
    bool canOverwriteDerived(String tbl, String objId) {
      if (!respectExistingStamps) return true;
      final existingTs =
          (tbl == 'credential' ? existingCredTs : existingNodeTs)[objId];
      return existingTs == null || at == null || at > existingTs;
    }

    final existingPendingProxy = pendingProxyIdOf(serverId);
    final existingPendingSshTs = pendingSshTailscaleIdOf(serverId);
    final existingPendingMonTs = pendingMonitorTailscaleIdOf(serverId);

    final enforceFk =
        (db.select('PRAGMA foreign_keys;').firstOrNull?['foreign_keys']
                as int? ??
            0) !=
        0;

    bool proxyAvailable(String proxyId) {
      final exists = db.select(
        "SELECT 1 FROM node WHERE id = ? AND kind = 'proxy' AND held = 0;",
        [proxyId],
      ).isNotEmpty;
      if (exists) return true;
      if (strict && enforceFk && proxyId != existingPendingProxy) {
        // Force FK check at commit for newly-entered missing proxyId.
        return true;
      }
      return false;
    }

    String? tailscaleNameFor(String accountId, {required bool isSsh}) {
      final row = db
          .select(
            'SELECT name FROM tailscale_account WHERE id = ? AND held = 0;',
            [accountId],
          )
          .firstOrNull;
      if (row != null) return row['name'] as String;
      final existingPending =
          isSsh ? existingPendingSshTs : existingPendingMonTs;
      if (strict && enforceFk && accountId != existingPending) {
        // Trigger SQLite FK check by trying to write a TailscaleNode for it.
        return 'tailscale-$accountId';
      }
      return null;
    }

    // Track which Tailscale account belongs to SSH vs Monitor during lookup.
    final sshTsId = data.ssh?.tailscaleAccountId?.trim();
    final lifted = LegacySpi.liftData(
      data,
      resolveJumpNodes: _self.dialableSshNodeIdsOf,
      proxyExists: proxyAvailable,
      tailscaleAccountName: (accountId) =>
          tailscaleNameFor(accountId, isSsh: accountId == sshTsId),
    );

    // Ensure `sshUsage` derived from legacy SSH fields is persisted on the row.
    _self._writeServerRowAndChildren(lifted.spi);

    // 1. Ensure shared TailscaleNode(s) exist.
    for (final tsNode in lifted.sharedTailscaleNodes) {
      final existing = db
          .select('SELECT id, held FROM node WHERE id = ?;', [tsNode.id])
          .firstOrNull;
      if ((existing == null || (existing['held'] as int? ?? 0) == 1) &&
          canOverwriteDerived('node', tsNode.id)) {
        final uniqueName = _uniqueSharedNodeName(tsNode.name ?? 'tailscale');
        final toWrite = tsNode.copyWith(name: () => uniqueName);
        _self._nodeStore.write(toWrite);
        _self._nodeStore.writeLinks(toWrite, strict: strict);
        nodeSync.stamp(toWrite.id, at: at);
      }
    }

    // 2. Write owned credentials (never overwriting a promoted shared one or a
    // newer local edit on non-force merge).
    // One unchanged since the last lift is neither written nor stamped: a
    // stamp is an edit every peer takes over its own.
    _self._credStore.dropCache();
    _self._nodeStore.dropCache();
    for (final cred in lifted.credentials) {
      if (_isSharedRow('credential', cred.id)) continue;
      if (!canOverwriteDerived('credential', cred.id)) continue;
      if (_self._credStore.fetchOneRaw(cred.id) == cred) continue;
      _self._credStore.write(cred);
      _self._credStore.writeLinks(cred, strict: strict);
      credSync.stamp(cred.id, at: at);
    }

    // 3. Write owned nodes (never overwriting a promoted shared one or a newer
    // local edit on non-force merge).
    final pendingViaByNode = {
      for (final pvr in lifted.pendingViaRefs) pvr.nodeId: pvr.targetNodeId,
    };
    final writtenNodes = <Node>[];
    for (final node in lifted.nodes) {
      if (_isSharedRow('node', node.id)) continue;
      if (!canOverwriteDerived('node', node.id)) continue;
      if (_self._nodeStore.fetchOneRaw(node.id) == node &&
          !PendingRefs.hasNodeLinkRef(db, node.id) &&
          !pendingViaByNode.containsKey(node.id)) {
        continue;
      }
      _self._nodeStore.write(node);
      writtenNodes.add(node);
    }
    final writtenNodeIds = {for (final node in writtenNodes) node.id};
    for (final node in writtenNodes) {
      _self._nodeStore.writeLinks(node, strict: strict);
      nodeSync.stamp(node.id, at: at);
    }

    // 4. Persist pending via refs & pending Tailscale nodes from the lift.
    for (final pendingTs in lifted.pendingTailscaleNodes) {
      if (!respectExistingStamps ||
          lifted.pendingViaRefs.any(
            (pvr) =>
                pvr.targetNodeId == pendingTs.id &&
                writtenNodeIds.contains(pvr.nodeId),
          )) {
        PendingRefs.setPendingNode(db, pendingTs.id, pendingTs.toJson());
      }
    }
    for (final pvr in lifted.pendingViaRefs) {
      if (respectExistingStamps && !writtenNodeIds.contains(pvr.nodeId)) {
        continue;
      }
      PendingRefs.setNodeVia(db, pvr.nodeId, pvr.targetNodeId);
    }

    // 5. Write server_route rows.
    _self._writeServerRoutes(serverId, lifted.spi.routes, strict: strict);

    // 6. Clean up owned nodes/credentials left unreferenced after this save.
    // The host did not change with the nodes the legacy fields lift to: their
    // keys move to the nodes that replace them, and v52's `serverId::*` too.
    final cleaned = _self.cleanupOrphanedOwned(
      serverId,
      at: at,
      mayDelete: respectExistingStamps ? canOverwriteDerived : null,
    );
    ServerStore._scheduleDropMonitorDevices(cleaned.monitorNodes);
    rehomeLiftedHostKeys(serverId, sshNodesBefore);

    _self._nodes?.dropCache();
    _self._credentials?.dropCache();
  }

  bool _isSharedRow(String tbl, String id) => db.select(
    'SELECT 1 FROM $tbl WHERE id = ? AND owner_server_id IS NULL AND held = 0;',
    [id],
  ).isNotEmpty;

  String _uniqueSharedNodeName(String base) {
    bool taken(String candidate) => db.select(
      'SELECT 1 FROM node WHERE name = ? AND held = 0;',
      [candidate],
    ).isNotEmpty;
    if (!taken(base)) return base;
    for (var n = 2; ; n++) {
      final candidate = '$base ($n)';
      if (!taken(candidate)) return candidate;
    }
  }

  /// Moves the host keys [serverId]'s SSH nodes held before a save
  /// ([before], from [sshNodeAddressesOf]) onto the nodes replacing them at
  /// the same address, and v52's `serverId::*` (or [formerId]'s) onto every
  /// node; a deleted node whose address is gone takes its keys with it, while
  /// a node that still exists in `node` (shared, still referenced as a hop, or
  /// spared by LWW) keeps its keys intact. In the caller's transaction, so a
  /// save rolled back moves nothing.
  ///
  /// TODO(#2107): remove once pre-v53 backup/sync/share compatibility is retired.
  void rehomeLiftedHostKeys(
    String serverId,
    Map<String, String> before, {
    String? formerId,
    bool stamp = true,
  }) {
    if (!storesAreRegistered) return;
    final after = _self.sshNodeAddressesOf(serverId);
    final removedFromServer = [
      for (final id in before.keys)
        if (!after.containsKey(id)) id,
    ];
    final stillAlive = <String>{
      if (removedFromServer.isNotEmpty)
        for (final row in db.select(
          'SELECT id FROM node WHERE id IN '
          '(${List.filled(removedFromServer.length, '?').join(', ')});',
          removedFromServer,
        ))
          row['id'] as String,
    };
    final move = <String, List<String>>{
      for (final id in {serverId, ?formerId}) id: after.keys.toList(),
    };
    final copyOnly = <String, List<String>>{};
    for (final id in removedFromServer) {
      final address = before[id]!;
      final matching = [
        for (final MapEntry(key: home, value: at) in after.entries)
          if (at == address) home,
      ];
      if (stillAlive.contains(id)) {
        if (matching.isNotEmpty) copyOnly[id] = matching;
      } else {
        move[id] = matching;
      }
    }
    StoreHooks.rehomeHostKeys?.call(move, copyOnly: copyOnly, stamp: stamp);
  }
}
