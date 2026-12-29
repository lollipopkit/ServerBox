import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/sync/backup_common.dart';
import 'package:server_box/core/sync/backup_remappers.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/model/bmc/bmc_credential.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_ids.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/ssh_proxy.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/stores.dart';

typedef RestoredServerGraph = ({
  Map<String, Object?> liftedProxyNodes,
  Map<String, Object?> liftedProxyCreds,
  Map<String, Object?> routeCredentials,
  Map<String, Object?> routeNodes,
  Map<String, String> proxyIds,
  Map<String, Object?> tailscaleAccounts,
  Map<String, String> tailscaleIds,
  Map<String, Object?> servers,
  Map<String, String> serverIds,
  Map<String, String> credIds,
});

/// Resolves backup entity identities and unique names against local stores
/// before the restore transaction begins.
///
/// A pre-table backup identifies a private key by its name. When that name
/// already exists locally, `PrivateKeyStore.reconcile` correctly keeps the
/// local generated id; the server's old reference must follow it before the
/// foreign key can accept the server row.
///
/// `BmcCredentialStore.reconcile` does the same thing for the same reason,
/// so `bmc.credId` needs the same treatment — restoring one backup twice
/// would otherwise leave every server pointing at an account id that the
/// second restore did not create.
///
/// A server is matched by name only as `ServerStore.reconcile` matches it
/// in `EntityStore.merge`: in a restore ([force]) or for a record carrying
/// no id. In a sync, another device's server of the same name is another
/// server. Never onto an id another server of the backup has: both would
/// be restored as one.
RestoredServerGraph planRestoredServerGraph(
  BackupV2 backup, {
  required bool force,
}) {
  final keyIds = _restoredIds(
    backup.keys,
    PrivateKeyInfo.fromJson,
    (key) => key.id,
    (key, allowByName) => Stores.key.fetchOneRaw(key.id) != null
        ? key.id
        : (allowByName ? Stores.key.fetchByName(key.name)?.id : null),
    force: force,
  );
  final credIds = _restoredIds(
    backup.bmcCredentials,
    BmcCredential.fromJson,
    (cred) => cred.id,
    (cred, allowByName) => Stores.bmcCredential.fetchOneRaw(cred.id) != null
        ? cred.id
        : (allowByName ? Stores.bmcCredential.fetchByName(cred.name)?.id : null),
    force: force,
  );
  final (:tailscaleAccounts, :tailscaleIds) = _restoredTailscaleAccounts(
    backup.tailscaleAccounts,
    force: force,
  );
  final (:liftedProxyNodes, :liftedProxyCreds, :proxyIds) =
      _restoredLegacyProxies(backup.sshProxies, force: force);
  // Every local id per name, not one: a server's name is not unique, and a
  // map keyed by it answers with whichever record happened to be last.
  final localByName = <String, List<String>>{};
  for (final server in Stores.server.fetch()) {
    (localByName[server.name] ??= <String>[]).add(server.id);
  }
  final serverIds = <String, String>{};
  final decoded = <String, Map<String, Object?>>{};
  final sourceOwners = <String, String>{};
  final destinationOwners = <String, String>{};

  void claimSourceId(String id, String sourceKey) {
    final owner = sourceOwners[id];
    if (owner != null && owner != sourceKey) {
      throw FormatException(
        'Backup server id $id is shared by $owner and $sourceKey',
      );
    }
    sourceOwners[id] = sourceKey;
  }

  final spis = backup.spis;
  final parsedSpisTimestamps = EntityStore.parseTimestamps(
    spis[StoreDefaults.defaultLastUpdateTsKey],
  );
  final malformedSpisKeys = <String>{
    for (final entry in spis.entries)
      if (!isInternalStoreKey(entry.key) && entry.value is! Map) entry.key,
  };
  final backupIds = <String>{
    for (final entry in spis.entries)
      if (!isInternalStoreKey(entry.key) && entry.value is Map) ...[
        entry.key,
        if ((entry.value as Map)['id'] case final String id when id.isNotEmpty)
          id,
      ],
    // Include tombstoned ids so another backup record reusing a deleted
    // server's name does not reconcile onto the row being deleted.
    ...parsedSpisTimestamps.keys,
  };

  for (final entry in spis.entries) {
    if (isInternalStoreKey(entry.key) || entry.value is! Map) continue;
    final server = Map<String, Object?>.from(entry.value as Map);
    final embedded = server['id'];
    final backupId = embedded is String && embedded.isNotEmpty
        ? embedded
        : entry.key;
    final name = server['name'];
    // An id this device already holds is the identity; a name only stands in
    // for a record that carries none. A name is ambiguous when more than one
    // local server has it, and resolves to nothing then — the same rule
    // `ServerStore.reconcile` applies, and it has to be the same one, since
    // the id decided here is what reconcile is later handed. Resolving it to
    // one of them instead overwrote whichever the lookup answered with.
    final idLess = embedded is! String || embedded.isEmpty;
    final namedLocally =
        (force || idLess) && name is String ? localByName[name] : null;
    final restoredId = Stores.server.fetchOneRaw(backupId) != null
        ? backupId
        : (namedLocally != null &&
                  namedLocally.length == 1 &&
                  !backupIds.contains(namedLocally.single)
              ? namedLocally.single
              : backupId);
    claimSourceId(entry.key, entry.key);
    claimSourceId(backupId, entry.key);
    final destinationOwner = destinationOwners[restoredId];
    if (destinationOwner != null && destinationOwner != entry.key) {
      throw FormatException(
        'Backup servers $destinationOwner and ${entry.key} restore to the same id $restoredId',
      );
    }
    destinationOwners[restoredId] = entry.key;
    serverIds[entry.key] = restoredId;
    serverIds[backupId] = restoredId;
    server['id'] = restoredId;
    decoded[restoredId] = server;
  }

  final servers = <String, Object?>{
    for (final entry in spis.entries)
      if (isInternalStoreKey(entry.key)) entry.key: entry.value,
    for (final entry in decoded.entries)
      entry.key: serverWithRestoredIds(
        entry.value,
        keyIds,
        proxyIds,
        tailscaleIds,
        credIds,
        serverIds,
      ),
  };
  if (parsedSpisTimestamps.isNotEmpty) {
    servers[StoreDefaults.defaultLastUpdateTsKey] = {
      for (final entry in parsedSpisTimestamps.entries)
        if (!malformedSpisKeys.contains(entry.key))
          serverIds[entry.key] ?? entry.key: entry.value,
    };
  }

  final routeCredentials = _routeCredentialsWithRestoredIds(
    backup.credentials,
    serverIds: serverIds,
    keyIds: keyIds,
    force: force,
  );
  final routeNodes = _routeNodesWithRestoredIds(
    backup.nodes,
    serverIds: serverIds,
    tailscaleIds: tailscaleIds,
    force: force,
  );

  return (
    liftedProxyNodes: liftedProxyNodes,
    liftedProxyCreds: liftedProxyCreds,
    routeCredentials: routeCredentials,
    routeNodes: routeNodes,
    proxyIds: proxyIds,
    tailscaleAccounts: tailscaleAccounts,
    tailscaleIds: tailscaleIds,
    servers: servers,
    serverIds: serverIds,
    credIds: credIds,
  );
}

/// Matches [EntityStore.merge]'s LWW rule: forced restores always win; an
/// unseen local id always wins; otherwise the incoming timestamp must be
/// strictly greater than the local timestamp.
bool _lwwWins(
  bool force,
  Map<String, int>? incomingTs,
  Map<String, int> currentTs,
  String id,
) {
  if (force) return true;
  if (!currentTs.containsKey(id)) return true;
  return (incomingTs?[id] ?? 0) > (currentTs[id] ?? 0);
}

Map<String, Object?> _routeCredentialsWithRestoredIds(
  Map<String, Object?> raw, {
  required Map<String, String> serverIds,
  required Map<String, String> keyIds,
  required bool force,
}) {
  if (raw.isEmpty) return const {};
  // Track occupied shared credential names per kind using LWW outcomes so
  // surviving local shared rows reserve their names and losing incoming rows
  // never reserve or trigger spurious renames on winning entries.
  final incomingTs = EntityStore.parseTimestamps(
    raw[StoreDefaults.defaultLastUpdateTsKey],
  );
  final currentTs = Stores.credential.timestamps;
  bool wins(String id) => _lwwWins(force, incomingTs, currentTs, id);

  final incomingIds = {
    for (final e in raw.entries)
      if (!isInternalStoreKey(e.key) && e.value is Map) e.key,
  };
  final occupiedByKind = <String, Set<String>>{};
  for (final c in Stores.credential.fetchShared()) {
    final isUpdated = incomingIds.contains(c.id) && wins(c.id);
    final isDeleted =
        !incomingIds.contains(c.id) &&
        incomingTs.containsKey(c.id) &&
        wins(c.id);
    if (isUpdated || isDeleted) continue;
    if (c.name case final name?) {
      (occupiedByKind[c.kind.name] ??= {}).add(name);
    }
  }

  final out = <String, Object?>{};
  final winningUpdates = <String, Map<String, Object?>>{};
  final winningInserts = <String, Map<String, Object?>>{};
  for (final entry in raw.entries) {
    if (isInternalStoreKey(entry.key) || entry.value is! Map) {
      out[entry.key] = entry.value;
      continue;
    }
    final m = Map<String, Object?>.from(entry.value as Map);
    final owner = m['ownerServerId'];
    if (owner is String && serverIds.containsKey(owner)) {
      m['ownerServerId'] = serverIds[owner];
    }
    final kIds = m['keyIds'];
    if (kIds is List) {
      m['keyIds'] = [
        for (final id in kIds) id is String ? keyIds[id] ?? id : id,
      ];
    }
    out[entry.key] = m;
    if (!wins(entry.key)) continue;
    if (currentTs.containsKey(entry.key)) {
      winningUpdates[entry.key] = m;
    } else {
      winningInserts[entry.key] = m;
    }
  }

  void assignUniqueSharedName(String key, Map<String, Object?> m) {
    if (m['ownerServerId'] != null ||
        m['name'] is! String ||
        m['kind'] is! String) {
      return;
    }
    final kind = m['kind'] as String;
    final taken = occupiedByKind[kind] ??= <String>{};
    var name = m['name'] as String;
    if (taken.contains(name)) {
      name = _freeUniqueName(name, (m['id'] as String?) ?? key, taken);
      m['name'] = name;
    }
    taken.add(name);
  }

  winningUpdates.forEach(assignUniqueSharedName);
  winningInserts.forEach(assignUniqueSharedName);
  return out;
}

Map<String, Object?> _routeNodesWithRestoredIds(
  Map<String, Object?> raw, {
  required Map<String, String> serverIds,
  required Map<String, String> tailscaleIds,
  required bool force,
}) {
  if (raw.isEmpty) return const {};
  final incomingTs = EntityStore.parseTimestamps(
    raw[StoreDefaults.defaultLastUpdateTsKey],
  );
  final currentTs = Stores.node.timestamps;
  bool wins(String id) => _lwwWins(force, incomingTs, currentTs, id);

  final incomingIds = {
    for (final e in raw.entries)
      if (!isInternalStoreKey(e.key) && e.value is Map) e.key,
  };
  final occupiedNames = <String>{};
  for (final n in Stores.node.fetchShared()) {
    final isUpdated = incomingIds.contains(n.id) && wins(n.id);
    final isDeleted =
        !incomingIds.contains(n.id) &&
        incomingTs.containsKey(n.id) &&
        wins(n.id);
    if (isUpdated || isDeleted) continue;
    if (n.name case final name?) occupiedNames.add(name);
  }

  final out = <String, Object?>{};
  final winningUpdates = <String, Map<String, Object?>>{};
  final winningInserts = <String, Map<String, Object?>>{};
  for (final entry in raw.entries) {
    if (isInternalStoreKey(entry.key) || entry.value is! Map) {
      out[entry.key] = entry.value;
      continue;
    }
    final m = Map<String, Object?>.from(entry.value as Map);
    final owner = m['ownerServerId'];
    if (owner is String && serverIds.containsKey(owner)) {
      m['ownerServerId'] = serverIds[owner];
    }
    final accId = m['accountId'];
    if (accId is String && tailscaleIds.containsKey(accId)) {
      m['accountId'] = tailscaleIds[accId];
    }
    out[entry.key] = m;
    if (!wins(entry.key)) continue;
    if (currentTs.containsKey(entry.key)) {
      winningUpdates[entry.key] = m;
    } else {
      winningInserts[entry.key] = m;
    }
  }

  void assignUniqueSharedName(String key, Map<String, Object?> m) {
    if (m['ownerServerId'] != null || m['name'] is! String) return;
    var name = m['name'] as String;
    if (occupiedNames.contains(name)) {
      name = _freeUniqueName(
        name,
        (m['id'] as String?) ?? key,
        occupiedNames,
      );
      m['name'] = name;
    }
    occupiedNames.add(name);
  }

  winningUpdates.forEach(assignUniqueSharedName);
  winningInserts.forEach(assignUniqueSharedName);
  return out;
}

/// Temporarily parks names of existing shared `node` or `credential` rows
/// that will be overwritten or renamed during a v53 backup merge, so swaps
/// or chained renames never trip the partial unique index mid-batch.
Map<String, String> parkSharedRouteNames(
  Map<String, Object?> incoming, {
  required String table,
  required String tmpPrefix,
  required bool scopedByKind,
  required bool force,
}) {
  if (incoming.isEmpty) return const {};
  final db = SqliteDb.instance;
  final incomingTs = EntityStore.parseTimestamps(
    incoming[StoreDefaults.defaultLastUpdateTsKey],
  );
  final storeTs = table == 'node'
      ? Stores.node.timestamps
      : Stores.credential.timestamps;

  final claimedNames = <(String?, String)>{};
  final winningIds = <String>{};
  for (final entry in incoming.entries) {
    if (isInternalStoreKey(entry.key) || entry.value is! Map) continue;
    final m = entry.value as Map;
    if (m['ownerServerId'] != null || m['name'] is! String) continue;
    final id = entry.key;
    if (!_lwwWins(force, incomingTs, storeTs, id)) continue;
    winningIds.add(id);
    final scope = scopedByKind ? m['kind'] as String? : null;
    claimedNames.add((scope, m['name'] as String));
  }
  if (claimedNames.isEmpty) return const {};

  final parked = <String, String>{};
  final rows = db.select(
    'SELECT id, kind, name FROM $table '
    'WHERE name IS NOT NULL AND held = 0;',
  );
  for (final row in rows) {
    final id = row['id'] as String;
    final name = row['name'] as String;
    final scope = scopedByKind ? row['kind'] as String : null;
    if (!claimedNames.contains((scope, name))) continue;
    // Only park rows that will be updated or tombstoned by this restore.
    final isDeleted =
        !incoming.containsKey(id) &&
        incomingTs.containsKey(id) &&
        _lwwWins(force, incomingTs, storeTs, id);
    if (!winningIds.contains(id) && !isDeleted) continue;
    final tmp = '$tmpPrefix${ShortId.generate()}';
    db.execute('UPDATE $table SET name = ? WHERE id = ?;', [tmp, id]);
    parked[id] = tmp;
  }
  return parked;
}

void assertNoParkedNamesLeft(
  String table,
  Map<String, String> parked,
) {
  final db = SqliteDb.instance;
  for (final MapEntry(key: id, value: tmp) in parked.entries) {
    final stuck = db.select(
      'SELECT 1 FROM $table WHERE id = ? AND name = ? AND held = 0;',
      [id, tmp],
    ).isNotEmpty;
    if (stuck) {
      throw StateError(
        'Restore aborted: parked $table/$id was not finalized',
      );
    }
  }
}

/// Lifts legacy pre-v53 `sshProxies` backup entries into v53 `node` and
/// `credential` maps, reusing [_restoredUniqueNamedEntities] for conflict
/// planning, port validation, and deterministic IDs.
///
/// TODO(#2107): remove once pre-v53 backup compatibility is retired.
({
  Map<String, Object?> liftedProxyNodes,
  Map<String, Object?> liftedProxyCreds,
  Map<String, String> proxyIds,
})
_restoredLegacyProxies(
  Map<String, Object?> sshProxies, {
  required bool force,
}) {
  if (sshProxies.isEmpty) {
    return (
      liftedProxyNodes: const {},
      liftedProxyCreds: const {},
      proxyIds: const {},
    );
  }

  // 1. Lift valid legacy SshProxy JSON entries into ProxyNode JSON while
  //    preserving original embedded IDs, timestamps, and proxy credentials.
  final rawNodeMap = <String, Object?>{};
  final proxyCredSourceByBackupId = <String, ({String? user, String? pwd})>{};
  for (final entry in sshProxies.entries) {
    if (isInternalStoreKey(entry.key)) {
      rawNodeMap[entry.key] = entry.value;
      continue;
    }
    if (entry.value is! Map) {
      rawNodeMap[entry.key] = entry.value;
      continue;
    }
    final itemMap = Map<String, Object?>.from(entry.value as Map);
    final embedded = itemMap['id'];
    final idLess = embedded is! String || embedded.isEmpty;
    final backupId = idLess ? entry.key : embedded;
    try {
      final proxy = SshProxy.fromJson(<String, dynamic>{
        ...itemMap,
        'id': backupId,
      });
      if (proxy.port < 1 || proxy.port > 65535) {
        // Leave invalid port out of planning (matching legacy isValid).
        rawNodeMap[entry.key] = entry.value;
        continue;
      }
      final hasAuth =
          (proxy.user != null && proxy.user!.isNotEmpty) ||
          (proxy.pwd != null && proxy.pwd!.isNotEmpty);
      if (hasAuth) {
        proxyCredSourceByBackupId[entry.key] = (
          user: proxy.user,
          pwd: proxy.pwd,
        );
        proxyCredSourceByBackupId[backupId] = (
          user: proxy.user,
          pwd: proxy.pwd,
        );
      }
      final lifted = LegacySpi.liftProxy(proxy);
      final nodeJson = lifted.node.toJson();
      if (idLess) nodeJson.remove('id');
      rawNodeMap[entry.key] = nodeJson;
    } catch (_) {
      rawNodeMap[entry.key] = entry.value;
    }
  }

  // 2. Plan unique names, ID reconciliation, and conflict resolution using
  //    the shared planner against `Stores.node`.
  final planned = _restoredUniqueNamedEntities<Node>(
    rawRecords: rawNodeMap,
    store: Stores.node,
    label: 'SSH proxy',
    pluralLabel: 'SSH proxies',
    fromJson: Node.fromJson,
    idOf: (n) => n.id,
    nameOf: (n) => n.name ?? '',
    fetchByName: (name) =>
        Stores.node.fetchShared().firstWhereOrNull((n) => n.name == name),
    isValid: (n) => n is ProxyNode && n.port >= 1 && n.port <= 65535,
    force: force,
  );

  // 3. Emit planned ProxyNode + derived ProxyCredential entries so
  //    `credentialId` follows any reconciled node ID.
  final plannedTs = EntityStore.parseTimestamps(
    planned.records[StoreDefaults.defaultLastUpdateTsKey],
  );
  final reverseIdMap = <String, List<String>>{};
  planned.idMap.forEach((src, dst) {
    (reverseIdMap[dst] ??= []).add(src);
  });

  final nodeMap = <String, Object?>{};
  final credMap = <String, Object?>{};
  final credTs = <String, int>{};
  final takenCredNames = {
    for (final c in Stores.credential.fetchShared(
      kind: route.CredentialKind.proxy,
    ))
      if (c.name != null) c.name!,
  };

  final droppedMalformedNodeKeys = <String>{};
  for (final entry in planned.records.entries) {
    if (isInternalStoreKey(entry.key)) {
      nodeMap[entry.key] = entry.value;
      continue;
    }
    if (entry.value is! Map) {
      droppedMalformedNodeKeys.add(entry.key);
      continue;
    }
    final m = Map<String, Object?>.from(entry.value as Map);
    if (m['kind'] != NodeKind.proxy.name) {
      droppedMalformedNodeKeys.add(entry.key);
      continue;
    }
    final nodeId = (m['id'] as String?) ?? entry.key;
    ({String? user, String? pwd})? auth;
    for (final srcId in [nodeId, ...?reverseIdMap[nodeId]]) {
      auth = proxyCredSourceByBackupId[srcId];
      if (auth != null) break;
    }
    if (auth != null) {
      final credId = RouteIds.proxyCredential(nodeId);
      m['credentialId'] = credId;
      var credName = (m['name'] as String?) ?? nodeId;
      if (Stores.credential.fetchOneRaw(credId) == null &&
          takenCredNames.contains(credName)) {
        credName = _freeUniqueName(credName, credId, takenCredNames);
      }
      takenCredNames.add(credName);
      credMap[credId] = route.ProxyCredential(
        id: credId,
        name: credName,
        user: auth.user,
        pwd: auth.pwd,
      ).toJson();
      final ts = plannedTs[nodeId];
      if (ts != null) credTs[credId] = ts;
    } else {
      m.remove('credentialId');
    }
    nodeMap[entry.key] = m;
  }

  if (droppedMalformedNodeKeys.isNotEmpty && plannedTs.isNotEmpty) {
    nodeMap[StoreDefaults.defaultLastUpdateTsKey] = {
      for (final entry in plannedTs.entries)
        if (!droppedMalformedNodeKeys.contains(entry.key))
          entry.key: entry.value,
    };
  }

  if (credTs.isNotEmpty) {
    credMap[StoreDefaults.defaultLastUpdateTsKey] = credTs;
  }

  return (
    liftedProxyNodes: nodeMap,
    liftedProxyCreds: credMap,
    proxyIds: planned.idMap,
  );
}

/// Collects backup record IDs (both original and remapped) whose winning
/// deletion stamp means any pending server link targeting them should be
/// cleared, even when no local row or tombstone existed.
Set<String> winningDeletedIds({
  required Map<String, Object?> rawRecordsMap,
  required Map<String, Object?> restoredRecordsMap,
  required Map<String, String> idRemap,
  required Map<String, int> tsBefore,
  required Iterable<String> tombstonedIds,
  required bool force,
}) {
  final restoredRecords = {
    for (final key in restoredRecordsMap.keys)
      if (!isInternalStoreKey(key)) key,
  };
  final rawRecords = {
    for (final key in rawRecordsMap.keys)
      if (!isInternalStoreKey(key)) key,
  };
  final deleted = <String>{};

  bool wins(String id, int bakTs) {
    if (force) return true;
    if (!tsBefore.containsKey(id)) return true;
    return bakTs > tsBefore[id]!;
  }

  final restoredTs = EntityStore.parseTimestamps(
    restoredRecordsMap[StoreDefaults.defaultLastUpdateTsKey],
  );
  for (final MapEntry(key: id, value: bakTs) in restoredTs.entries) {
    if (restoredRecords.contains(id)) continue;
    if (wins(id, bakTs)) deleted.add(id);
  }

  final rawTs = EntityStore.parseTimestamps(
    rawRecordsMap[StoreDefaults.defaultLastUpdateTsKey],
  );
  for (final MapEntry(key: rawId, value: bakTs) in rawTs.entries) {
    if (rawRecords.contains(rawId) || idRemap.containsKey(rawId)) continue;
    if (wins(rawId, bakTs)) deleted.add(rawId);
  }

  deleted.addAll(tombstonedIds);
  return deleted;
}

/// Resolves every backup Tailscale account to one distinct destination id
/// before the restore transaction starts, avoiding UNIQUE(name) collisions
/// without requiring secrets (`authKey` may be absent in a legacy plain export).
({
  Map<String, Object?> tailscaleAccounts,
  Map<String, String> tailscaleIds,
})
_restoredTailscaleAccounts(
  Map<String, Object?> tailscaleAccounts, {
  required bool force,
}) {
  final res = _restoredUniqueNamedEntities<TailscaleAccount>(
    rawRecords: tailscaleAccounts,
    store: Stores.tailscaleAccount,
    label: 'Tailscale account',
    pluralLabel: 'Tailscale accounts',
    fromJson: TailscaleAccount.fromJson,
    idOf: (a) => a.id,
    nameOf: (a) => a.name,
    fetchByName: Stores.tailscaleAccount.fetchByName,
    force: force,
  );
  // TODO: remove once legacy plain exports (`srvbox_bak_v4.json`, no longer
  // written) are gone: they lack `authKey` while keeping
  // `authMode == authKey`. Preserve a saved local auth key for the same
  // account and control server rather than silently overwriting it with NULL.
  final preserved = <String, Object?>{};
  for (final entry in res.records.entries) {
    if (isInternalStoreKey(entry.key)) {
      preserved[entry.key] = entry.value;
      continue;
    }
    if (entry.value case final TailscaleAccount incoming) {
      if (incoming.authMode == TailscaleAuthMode.authKey &&
          !incoming.hasAuthKey) {
        final local = Stores.tailscaleAccount.fetchOne(entry.key);
        if (local != null &&
            local.hasAuthKey &&
            local.sameControlServerAs(incoming)) {
          preserved[entry.key] = incoming.copyWith(
            authKey: () => local.authKey,
          );
          continue;
        }
      }
      preserved[entry.key] = incoming;
      continue;
    }
    if (entry.value case final Map<Object?, Object?> raw) {
      final map = Map<String, Object?>.from(raw);
      try {
        final incoming = TailscaleAccount.fromJson(
          map.cast<String, dynamic>(),
        );
        if (incoming.authMode == TailscaleAuthMode.authKey &&
            !incoming.hasAuthKey) {
          final local = Stores.tailscaleAccount.fetchOne(entry.key);
          if (local != null &&
              local.hasAuthKey &&
              local.sameControlServerAs(incoming)) {
            map['authKey'] = local.authKey;
          }
        }
      } catch (_) {
        // Leave malformed entries untouched for downstream store validation.
      }
      preserved[entry.key] = map;
      continue;
    }
    preserved[entry.key] = entry.value;
  }
  return (tailscaleAccounts: preserved, tailscaleIds: res.idMap);
}

({Map<String, Object?> records, Map<String, String> idMap})
_restoredUniqueNamedEntities<T extends Object>({
  required Map<String, Object?> rawRecords,
  required EntityStore<T> store,
  required String label,
  required String pluralLabel,
  required T Function(Map<String, dynamic>) fromJson,
  required String Function(T) idOf,
  required String Function(T) nameOf,
  required T? Function(String name) fetchByName,
  bool Function(T)? isValid,
  required bool force,
}) {
  final rawTimestamps = rawRecords[StoreDefaults.defaultLastUpdateTsKey];
  final parsedTimestamps = EntityStore.parseTimestamps(rawTimestamps);
  final backupIds = <String>{
    for (final entry in rawRecords.entries)
      if (!isInternalStoreKey(entry.key) && entry.value is Map) ...[
        entry.key,
        if ((entry.value as Map)['id'] case final String id when id.isNotEmpty)
          id,
      ],
    // Include tombstoned ids so another backup record reusing a deleted
    // record's name does not reconcile onto the row being deleted.
    ...parsedTimestamps.keys,
  };

  final idMap = <String, String>{};
  final existingUpdates = <String, Map<String, Object?>>{};
  final newInserts = <String, Map<String, Object?>>{};
  final passthroughMalformed = <String, Object?>{};
  final sourceOwners = <String, String>{};
  final destinationOwners = <String, String>{};

  void claimSourceId(String id, String sourceKey) {
    final owner = sourceOwners[id];
    if (owner != null && owner != sourceKey) {
      throw FormatException(
        'Backup $label id $id is shared by $owner and $sourceKey',
      );
    }
    sourceOwners[id] = sourceKey;
  }

  for (final entry in rawRecords.entries) {
    if (isInternalStoreKey(entry.key) || entry.value is! Map) continue;
    final itemMap = Map<String, Object?>.from(entry.value as Map);
    final embedded = itemMap['id'];
    final idLess = embedded is! String || embedded.isEmpty;
    final backupId = idLess ? entry.key : embedded;
    final T decoded;
    try {
      decoded = fromJson(<String, dynamic>{...itemMap, 'id': backupId});
      if (isValid != null && !isValid(decoded)) {
        passthroughMalformed[entry.key] = entry.value;
        continue;
      }
    } catch (_) {
      // Malformed records are skipped by merge too; preserve as-is.
      passthroughMalformed[entry.key] = entry.value;
      continue;
    }

    final hasLocalById = store.fetchOneRaw(backupId) != null;
    final localByName = (force || idLess) ? fetchByName(nameOf(decoded)) : null;
    final restoredId = hasLocalById
        ? backupId
        : (localByName != null && !backupIds.contains(idOf(localByName))
              ? idOf(localByName)
              : backupId);

    claimSourceId(entry.key, entry.key);
    claimSourceId(backupId, entry.key);
    final destinationOwner = destinationOwners[restoredId];
    if (destinationOwner != null && destinationOwner != entry.key) {
      throw FormatException(
        'Backup $pluralLabel $destinationOwner and ${entry.key} restore to the same id $restoredId',
      );
    }
    destinationOwners[restoredId] = entry.key;

    idMap[entry.key] = restoredId;
    idMap[backupId] = restoredId;
    itemMap['id'] = restoredId;
    if (hasLocalById || restoredId != backupId) {
      existingUpdates[restoredId] = itemMap;
    } else {
      newInserts[restoredId] = itemMap;
    }
  }

  Map<String, int>? remappedTimestamps;
  if (rawTimestamps != null) {
    remappedTimestamps = <String, int>{};
    for (final entry in parsedTimestamps.entries) {
      final targetKey = idMap[entry.key] ?? entry.key;
      final prev = remappedTimestamps[targetKey];
      if (prev != null && prev > entry.value) continue;
      remappedTimestamps[targetKey] = entry.value;
    }
  }

  // A backup record whose name collides with a distinct surviving local row
  // would fail the UNIQUE(name) constraint and be skipped, leaving dependent
  // servers without their link. Resolve such collisions explicitly before
  // insertion for both forced and non-forced restores.
  {
    final currentTs = store.timestamps;
    bool wins(String id) => _lwwWins(force, remappedTimestamps, currentTs, id);

    final localById = {for (final local in store.fetch()) idOf(local): local};
    final occupiedNames = <String>{};
    for (final local in localById.values) {
      final localId = idOf(local);
      final isUpdated = existingUpdates.containsKey(localId) && wins(localId);
      final isDeleted =
          !existingUpdates.containsKey(localId) &&
          !newInserts.containsKey(localId) &&
          !passthroughMalformed.containsKey(localId) &&
          remappedTimestamps != null &&
          remappedTimestamps.containsKey(localId) &&
          wins(localId);
      if (!isUpdated && !isDeleted) {
        occupiedNames.add(nameOf(local));
      }
    }

    // Compute transitively blocked updates via a fixed point so blocked
    // updates keep their existing name (applying their other field changes
    // without hitting UNIQUE(name)) and new inserts never claim a still-held
    // name.
    final movableTargets = <String, String>{};
    final claimedTargets = <String>{};
    for (final entry in existingUpdates.entries) {
      if (!wins(entry.key)) continue;
      final name = entry.value['name'];
      if (name is! String) continue;
      if (claimedTargets.add(name)) {
        movableTargets[entry.key] = name;
      } else {
        final local = localById[entry.key];
        if (local != null) {
          entry.value['name'] = nameOf(local);
          occupiedNames.add(nameOf(local));
        }
      }
    }
    var changed = true;
    while (changed) {
      changed = false;
      final blocked = <String>[];
      for (final entry in movableTargets.entries) {
        if (occupiedNames.contains(entry.value)) {
          blocked.add(entry.key);
        }
      }
      for (final id in blocked) {
        movableTargets.remove(id);
        final local = localById[id];
        if (local != null) {
          existingUpdates[id]!['name'] = nameOf(local);
          if (occupiedNames.add(nameOf(local))) {
            changed = true;
          }
        }
      }
    }
    occupiedNames.addAll(movableTargets.values);

    for (final entry in newInserts.entries) {
      if (!wins(entry.key)) continue;
      final name = entry.value['name'];
      if (name is! String) continue;
      if (occupiedNames.contains(name)) {
        final unique = _freeUniqueName(name, entry.key, occupiedNames);
        entry.value['name'] = unique;
        occupiedNames.add(unique);
      } else {
        occupiedNames.add(name);
      }
    }
  }

  // Apply updates to existing local rows before inserts so a rename frees
  // its old unique name before another backup record claims it. Keep
  // malformed entries first so they can never overwrite a resolved record.
  final records = <String, Object?>{
    for (final entry in rawRecords.entries)
      if (isInternalStoreKey(entry.key)) entry.key: entry.value,
    ...passthroughMalformed,
    ...existingUpdates,
    ...newInserts,
  };
  if (remappedTimestamps != null) {
    records[StoreDefaults.defaultLastUpdateTsKey] = remappedTimestamps;
  }
  return (records: records, idMap: idMap);
}

String _freeUniqueName(
  String name,
  String id,
  Set<String> occupiedNames,
) {
  for (final len in [6, id.length]) {
    final candidate = '$name (${id.substring(0, len.clamp(0, id.length))})';
    if (!occupiedNames.contains(candidate)) return candidate;
  }
  for (var n = 2; ; n++) {
    final candidate = '$name ($id) $n';
    if (!occupiedNames.contains(candidate)) return candidate;
  }
}

/// Temporarily parks the names of existing rows in [store] whose current name
/// is claimed by another safely-movable winning entry in this restore
/// (including local rows that `merge` is about to delete via tombstone,
/// since `EntityStore.merge` writes records before deleting tombstones).
///
/// Uses a fixed-point pass to exclude rows rejected by table constraints,
/// transitively blocked by an untouched local row, or shadowed by an earlier
/// duplicate target name in the same backup. Returns `id -> tmpName` parked
/// so the caller can verify none remain stuck.
Map<String, String> releaseRenamedUniqueNames<T extends Object>(
  Map<String, Object?> incoming, {
  required EntityStore<T> store,
  required String Function(T) idOf,
  required String Function(T) nameOf,
  bool Function(T)? isValid,
  required String tmpPrefix,
  required bool force,
}) {
  final localById = {for (final item in store.fetch()) idOf(item): item};
  if (localById.isEmpty) return const {};
  final currentTs = store.timestamps;
  final incomingTs = EntityStore.parseTimestamps(
    incoming[StoreDefaults.defaultLastUpdateTsKey],
  );

  bool wins(String id) => _lwwWins(force, incomingTs, currentTs, id);

  final winningDecoded = <String, T>{};
  for (final entry in incoming.entries) {
    if (isInternalStoreKey(entry.key) || entry.value is! Map) continue;
    if (!wins(entry.key)) continue;
    final json = Map<String, dynamic>.from(entry.value as Map);
    json['id'] ??= entry.key;
    final decoded = store.fromJson(json);
    if (decoded == null || (isValid != null && !isValid(decoded))) continue;
    winningDecoded[entry.key] = decoded;
  }
  if (winningDecoded.isEmpty) return const {};

  final deletingIds = <String>{};
  final blockedNames = <String>{};
  for (final local in localById.values) {
    final localId = idOf(local);
    if (winningDecoded.containsKey(localId)) continue;
    final deleted =
        !incoming.containsKey(localId) &&
        incomingTs[localId] is int &&
        wins(localId);
    if (deleted) {
      deletingIds.add(localId);
    } else {
      blockedNames.add(nameOf(local));
    }
  }

  final movable = <String, T>{};
  final claimedTargetNames = <String>{};
  for (final entry in winningDecoded.entries) {
    if (claimedTargetNames.add(nameOf(entry.value))) {
      movable[entry.key] = entry.value;
    } else {
      final local = localById[entry.key];
      if (local != null) blockedNames.add(nameOf(local));
    }
  }

  var changed = true;
  while (changed) {
    changed = false;
    final toRemove = <String>[];
    for (final entry in movable.entries) {
      if (blockedNames.contains(nameOf(entry.value))) {
        toRemove.add(entry.key);
      }
    }
    for (final id in toRemove) {
      movable.remove(id);
      final local = localById[id];
      if (local != null && blockedNames.add(nameOf(local))) {
        changed = true;
      }
    }
  }
  if (movable.isEmpty) return const {};

  final reservedNames = <String>{
    for (final item in localById.values) nameOf(item),
    for (final item in winningDecoded.values) nameOf(item),
  };
  final parked = <String, String>{};
  var seq = 0;
  void park(String id) {
    String tmpName;
    do {
      tmpName = '$tmpPrefix${id}_${seq++}';
    } while (reservedNames.contains(tmpName));
    reservedNames.add(tmpName);
    parked[id] = tmpName;
    store.db.execute(
      'UPDATE ${store.table} SET name = ? WHERE id = ?;',
      [tmpName, id],
    );
  }

  for (final entry in movable.entries) {
    final local = localById[entry.key];
    if (local == null || nameOf(entry.value) == nameOf(local)) continue;
    final claimedByOther = movable.entries.any(
      (other) =>
          other.key != entry.key && nameOf(other.value) == nameOf(local),
    );
    if (claimedByOther) park(entry.key);
  }
  for (final id in deletingIds) {
    final local = localById[id]!;
    final claimedByMovable = movable.values.any(
      (item) => nameOf(item) == nameOf(local),
    );
    if (claimedByMovable) park(id);
  }
  return parked;
}

/// Backup id -> local id, for the records of [store] whose name already
/// exists here.
///
/// A record that will not decode is skipped rather than failing the restore:
/// `merge` skips it too, so leaving its server reference untouched is what
/// makes the foreign key reject exactly the matching malformed record.
/// [decode] runs once per record; [idOf] and [localIdOf] are handed the
/// result. Passing them the raw map instead made each of them decode it
/// again, which is two decodes per record for one lookup.
Map<String, String> _restoredIds<T>(
  Map<String, Object?> store,
  T Function(Map<String, dynamic>) decode,
  String Function(T) idOf,
  String? Function(T, bool allowByName) localIdOf, {
  required bool force,
}) {
  final out = <String, String>{};
  for (final entry in store.entries) {
    if (isInternalStoreKey(entry.key) || entry.value is! Map) continue;
    try {
      final json = Map<String, dynamic>.from(entry.value as Map);
      final idLess = json['id'] == null;
      if (idLess) json['id'] = entry.key;
      final record = decode(json);
      final restored = localIdOf(record, force || idLess);
      if (restored != null) {
        out[entry.key] = restored;
        out[idOf(record)] = restored;
      }
    } catch (_) {
      continue;
    }
  }
  return out;
}
