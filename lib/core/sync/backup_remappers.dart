import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/core/sync/backup_common.dart';
import 'package:server_box/data/store/stores.dart';

/// Remaps legacy `serverId::keyType` entries in `sshKnownHostFingerprints`
/// onto the derived `nodeId::keyType` keys of each server's own SSH nodes so
/// restoring a pre-v53 backup does not prompt for every host key again (#2107).
Map<String, Object?> settingsWithRemappedKnownHosts(
  Map<String, Object?> rawSettings,
  Map<String, String> serverIds,
) {
  final rawKnown = rawSettings['sshKnownHostFingerprints'];
  if (rawKnown is! Map || rawKnown.isEmpty) return rawSettings;
  final known = <String, String>{
    for (final e in rawKnown.entries)
      if (e.key is String && e.value is String)
        e.key as String: e.value as String,
  };
  if (known.isEmpty) return rawSettings;

  final sshNodeIdsByServer = <String, List<String>>{};
  for (final row in Stores.node.db.select(
    'SELECT id, owner_server_id FROM node '
    "WHERE kind = 'ssh' AND owner_server_id IS NOT NULL AND held = 0;",
  )) {
    final sid = row['owner_server_id'] as String;
    (sshNodeIdsByServer[sid] ??= []).add(row['id'] as String);
  }
  for (final entry in serverIds.entries) {
    final nodes = sshNodeIdsByServer[entry.value];
    if (nodes != null && nodes.isNotEmpty) {
      sshNodeIdsByServer.putIfAbsent(entry.key, () => nodes);
    }
  }

  final remapped = remapHostKeys(
    known: known,
    homes: sshNodeIdsByServer,
  );
  return {...rawSettings, 'sshKnownHostFingerprints': remapped};
}

Map<String, Object?> snippetsWithRestoredServerIds(
  Map<String, Object?> snippets,
  Map<String, String> serverIds,
) => {
  for (final entry in snippets.entries)
    entry.key: _snippetWithRestoredServerIds(entry.value, serverIds),
};

Map<String, Object?> portForwardsWithRestoredServerIds(
  Map<String, Object?> portForwards,
  Map<String, String> serverIds,
) => {
  for (final entry in portForwards.entries)
    entry.key: _recordWithRestoredServerId(entry.value, serverIds),
};

Map<String, Object?> remoteDesktopsWithRestoredServerIds(
  Map<String, Object?> remoteDesktopProfiles,
  Map<String, String> serverIds,
) => {
  for (final entry in remoteDesktopProfiles.entries)
    entry.key: _recordWithRestoredServerId(entry.value, serverIds),
};

/// Rewrites `credId` and `serverId` on [bmcTargets], or lifts legacy nested
/// `spi.bmc` entries from backups written at schema v43 and earlier.
({Map<String, Object?>? data, Set<String> liftedServerIds})
bmcTargetsToRestore({
  required bool carriesBmcTargetsSection,
  required Map<String, Object?> bmcTargets,
  required Map<String, Object?> restoredServers,
  required Set<String> appliedServerIds,
  required Map<String, String> serverIds,
  required Map<String, String> credIds,
}) {
  if (carriesBmcTargetsSection || bmcTargets.isNotEmpty) {
    return (
      data: {
        for (final entry in bmcTargets.entries)
          entry.key: isInternalStoreKey(entry.key)
              ? entry.value
              : _bmcTargetWithRestoredIds(
                  entry.value,
                  serverIds,
                  credIds,
                ),
      },
      liftedServerIds: const <String>{},
    );
  }

  // Legacy backup (<= v43): promote any `spis[*].bmc` into `bmc_target`
  // records for servers that were actually applied by this restore.
  final serverTs = restoredServers[StoreDefaults.defaultLastUpdateTsKey];
  final lifted = <String, Object?>{};
  final liftedTs = <String, Object?>{};
  final liftedServerIds = <String>{};
  for (final entry in restoredServers.entries) {
    if (isInternalStoreKey(entry.key) || entry.value is! Map) continue;
    final server = entry.value as Map;
    final serverId = (server['id'] as String?) ?? entry.key;
    if (!appliedServerIds.contains(serverId)) continue;
    final bmc = server['bmc'];
    if (bmc is! Map) continue;
    final addr = bmc['addr'];
    if (addr is! String || addr.trim().isEmpty) continue;
    // Reuse an existing linked target id so updating never collides with
    // the unique `server_id` index.
    final targetId =
        Stores.bmcTarget.forServer(serverId)?.id ?? 'bmc_$serverId';
    final rawCredId = bmc['credId'];
    // `serverWithRestoredIds` already remapped `bmc['credId']` through `credIds`.
    final credId = rawCredId is String ? rawCredId : null;
    liftedServerIds.add(serverId);
    lifted[targetId] = <String, Object?>{
      'id': targetId,
      'name': (server['name'] as String?) ?? addr,
      'addr': addr,
      'credId': ?credId,
      if (bmc['certSha256'] is String) 'certSha256': bmc['certSha256'],
      'serverId': serverId,
      if (server['tags'] is List) 'tags': server['tags'],
    };
    if (serverTs is Map && serverTs[entry.key] != null) {
      liftedTs[targetId] = serverTs[entry.key];
    }
  }
  if (lifted.isEmpty) {
    return (data: null, liftedServerIds: liftedServerIds);
  }
  if (liftedTs.isNotEmpty) {
    lifted[StoreDefaults.defaultLastUpdateTsKey] = liftedTs;
  }
  return (data: lifted, liftedServerIds: liftedServerIds);
}

Object? _bmcTargetWithRestoredIds(
  Object? value,
  Map<String, String> serverIds,
  Map<String, String> credIds,
) {
  if (value is! Map) return value;
  final map = Map<String, Object?>.from(value);
  final credId = map['credId'];
  if (credId is String && credIds.containsKey(credId)) {
    map['credId'] = credIds[credId];
  }
  final serverId = map['serverId'];
  if (serverId is String && serverIds.containsKey(serverId)) {
    map['serverId'] = serverIds[serverId];
  }
  return map;
}

Map<String, Object?> containerWithRestoredServerIds(
  Map<String, Object?> container,
  Map<String, String> serverIds,
) => {
  for (final entry in container.entries)
    serverIds[entry.key] ?? entry.key: entry.value,
};

Map<String, Object?> pveWithRestoredServerIds(
  Map<String, Object?> pve,
  Map<String, String> serverIds,
) => {
  for (final entry in pve.entries)
    if (!isInternalStoreKey(entry.key))
      serverIds[entry.key] ?? entry.key: entry.value,
};

/// What restoring [serverId]'s PVE configuration writes: an entry for
/// `PveStore.restoreOne` (empty removes the row, unreadable is skipped
/// there), or null to leave the row as it is.
///
/// **A file with a `pve` section** ([carriesPveSection]) is the whole
/// truth: its entry, or none, which removes the row. That is how removing
/// PVE on one device reaches the others.
///
/// **A file from an older build** has no section and cannot say "removed"
/// any other way than it says "never had", so a sync leaves the row alone.
/// Restoring one ([force]) is the file's state, and at the time it was
/// written the server had no PVE here. The `custom.pveAddr`/`pvePwd` such a
/// file may carry are not read.
Object? pveToRestore(
  String serverId,
  Map<String, Object?> restoredPve, {
  required bool carriesPveSection,
  required bool force,
}) {
  if (!carriesPveSection) return force ? const <String, Object?>{} : null;
  if (!restoredPve.containsKey(serverId)) return const <String, Object?>{};
  // A malformed entry (including explicit null) is passed through as-is so
  // `PveStore.restoreOne` skips it instead of deleting saved credentials.
  return restoredPve[serverId];
}

Map<String, Object?> remapStoreServerIds(
  Map<String, Object?> raw,
  Map<String, String> serverIds,
) {
  if (raw.isEmpty ||
      serverIds.isEmpty ||
      serverIds.entries.every((e) => e.key == e.value)) {
    return raw;
  }
  final recordKeys = [
    for (final k in raw.keys)
      if (!isInternalStoreKey(k)) k,
  ];
  final out = <String, Object?>{};
  // Track which raw key supplied each winning non-internal value so its
  // `lastUpdateTs` follows that exact record rather than a colliding alias
  // or tombstone.
  final valueSource = <String, String>{};
  // Apply remapped entries first, then canonical entries so an explicit
  // canonical key in the backup wins over a colliding remapped alias.
  for (final entry in raw.entries) {
    if (isInternalStoreKey(entry.key)) continue;
    final target = serverIds[entry.key] ?? entry.key;
    if (target != entry.key) {
      out[target] = entry.value;
      valueSource[target] = entry.key;
    }
  }
  for (final entry in raw.entries) {
    if (isInternalStoreKey(entry.key)) continue;
    final target = serverIds[entry.key] ?? entry.key;
    if (target == entry.key) {
      out[entry.key] = entry.value;
      valueSource[entry.key] = entry.key;
    }
  }
  for (final entry in raw.entries) {
    if (entry.key == StoreDefaults.defaultLastUpdateTsKey) {
      final ts = kvTimestamps(entry.value, recordKeys);
      if (ts.isNotEmpty) {
        final remappedTs = <String, int>{};
        // Pure tombstones (no winning live value): remapped first, then
        // canonical so canonical tombstones win on collision.
        for (final t in ts.entries) {
          final target = serverIds[t.key] ?? t.key;
          if (valueSource.containsKey(target)) continue;
          if (target != t.key) remappedTs[target] = t.value;
        }
        for (final t in ts.entries) {
          final target = serverIds[t.key] ?? t.key;
          if (valueSource.containsKey(target)) continue;
          if (target == t.key) remappedTs[t.key] = t.value;
        }
        // Live values: carry only the winning source key's timestamp.
        for (final MapEntry(key: target, value: source)
            in valueSource.entries) {
          final stamp = ts[source];
          if (stamp != null) remappedTs[target] = stamp;
        }
        out[entry.key] = remappedTs;
      } else {
        out[entry.key] = entry.value;
      }
    } else if (isInternalStoreKey(entry.key)) {
      out[entry.key] = entry.value;
    }
  }
  return out;
}

Object? serverWithRestoredIds(
  Object? value,
  Map<String, String> keyIds,
  Map<String, String> proxyIds,
  Map<String, String> tailscaleIds,
  Map<String, String> credIds,
  Map<String, String> serverIds,
) {
  if (value is! Map) return value;
  final server = Map<String, Object?>.from(value);
  final ssh = server['ssh'];
  if (ssh is Map) {
    server['ssh'] = _sshWithRestoredIds(
      ssh,
      keyIds,
      proxyIds,
      tailscaleIds,
      serverIds,
    );
  } else {
    for (final key in const ['pubKeyId', 'keyId']) {
      final id = server[key];
      if (id is String && keyIds.containsKey(id)) server[key] = keyIds[id];
    }
  }
  final monitorHttp = server['monitorHttp'];
  if (monitorHttp is Map) {
    final restored = Map<String, Object?>.from(monitorHttp);
    final id = restored['tailscaleAccountId'];
    if (id is String && tailscaleIds.containsKey(id)) {
      restored['tailscaleAccountId'] = tailscaleIds[id];
    }
    server['monitorHttp'] = restored;
  }
  final bmc = server['bmc'];
  if (bmc is Map) {
    final restored = Map<String, Object?>.from(bmc);
    final id = restored['credId'];
    if (id is String && credIds.containsKey(id)) {
      restored['credId'] = credIds[id];
    }
    server['bmc'] = restored;
  }
  return server;
}

Map<String, Object?> _sshWithRestoredKeyId(
  Map<Object?, Object?> value,
  Map<String, String> keyIds,
) {
  final ssh = Map<String, Object?>.from(value);
  for (final key in const ['pubKeyId', 'keyId']) {
    final id = ssh[key];
    if (id is String && keyIds.containsKey(id)) ssh[key] = keyIds[id];
  }
  final list = ssh['keyIds'];
  if (list is List) {
    ssh['keyIds'] = [
      for (final id in list) id is String ? keyIds[id] ?? id : id,
    ];
  }
  return ssh;
}

Map<String, Object?> _sshWithRestoredIds(
  Map<Object?, Object?> value,
  Map<String, String> keyIds,
  Map<String, String> proxyIds,
  Map<String, String> tailscaleIds,
  Map<String, String> serverIds,
) {
  final ssh = _sshWithRestoredKeyId(value, keyIds);
  final proxyId = ssh['proxyId'];
  if (proxyId is String) ssh['proxyId'] = proxyIds[proxyId] ?? proxyId;
  final tailscaleAccountId = ssh['tailscaleAccountId'];
  if (tailscaleAccountId is String) {
    ssh['tailscaleAccountId'] =
        tailscaleIds[tailscaleAccountId] ?? tailscaleAccountId;
  }
  final jumpId = ssh['jumpId'];
  if (jumpId is String) ssh['jumpId'] = serverIds[jumpId] ?? jumpId;
  final jumpIds = ssh['jumpIds'];
  if (jumpIds is List) {
    ssh['jumpIds'] = [
      for (final id in jumpIds) id is String ? serverIds[id] ?? id : id,
    ];
  }
  return ssh;
}

Object? _snippetWithRestoredServerIds(
  Object? value,
  Map<String, String> serverIds,
) {
  if (value is! Map) return value;
  final snippet = Map<String, Object?>.from(value);
  final targets = snippet['autoRunOn'];
  if (targets is List) {
    snippet['autoRunOn'] = [
      for (final id in targets) id is String ? serverIds[id] ?? id : id,
    ];
  }
  return snippet;
}

Object? _recordWithRestoredServerId(
  Object? value,
  Map<String, String> serverIds,
) {
  if (value is! Map) return value;
  final record = Map<String, Object?>.from(value);
  final id = record['serverId'];
  if (id is String) record['serverId'] = serverIds[id] ?? id;
  return record;
}

Map<Object?, Object?>? _remapServerIdMap(
  Map<Object?, Object?> raw,
  Map<String, String> serverIds,
) {
  if (raw.isEmpty) return null;
  final remapped = <Object?, Object?>{};
  var changed = false;
  // Apply remapped entries first, then canonical entries so an explicit
  // canonical key in the backup wins over a colliding remapped alias.
  for (final entry in raw.entries) {
    final rawKey = entry.key;
    if (rawKey is! String) continue;
    final target = serverIds[rawKey] ?? rawKey;
    if (target != rawKey) {
      changed = true;
      remapped[target] = entry.value;
    }
  }
  if (!changed) return null;
  for (final entry in raw.entries) {
    final rawKey = entry.key;
    if (rawKey is String) {
      final target = serverIds[rawKey] ?? rawKey;
      if (target == rawKey) {
        remapped[rawKey] = entry.value;
      }
    } else {
      remapped[rawKey] = entry.value;
    }
  }
  return remapped;
}

String? _workspacesJsonWithRestoredServerIds(
  String rawJson,
  Map<String, String> serverIds,
) {
  if (rawJson.isEmpty) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(rawJson);
  } catch (_) {
    return null;
  }
  if (decoded is! List) return null;
  var changed = false;
  for (final ws in decoded) {
    if (ws is! Map) continue;
    final panes = ws['panes'];
    if (panes is! List) continue;
    for (final pane in panes) {
      if (pane is! Map) continue;
      final tabs = pane['tabs'];
      if (tabs is! List) continue;
      for (final tab in tabs) {
        if (tab is! Map) continue;
        final serverId = tab['server'];
        if (serverId is! String) continue;
        final target = serverIds[serverId];
        if (target != null && target != serverId) {
          tab['server'] = target;
          changed = true;
        }
      }
    }
  }
  return changed ? jsonEncode(decoded) : null;
}

Map<String, Object?> historyWithRestoredServerIds(
  Map<String, Object?> history,
  Map<String, String> serverIds,
) {
  final restored = Map<String, Object?>.from(history);
  // This key belonged to the retired recent-server dialog. Older backups
  // may still contain it, but restoring one must not put unused history back
  // into the database after the local migration removed it.
  // TODO: Remove once supported backups can no longer contain this key.
  restored.remove('sshServerHistory');
  final hasRemap =
      serverIds.isNotEmpty && serverIds.entries.any((e) => e.key != e.value);
  if (hasRemap) {
    final lastPaths = restored['sftpLastPath'];
    if (lastPaths is Map) {
      final remapped = _remapServerIdMap(lastPaths, serverIds);
      if (remapped != null) restored['sftpLastPath'] = remapped;
    }
    final workspaces = restored['workspaces'];
    if (workspaces is String) {
      final remapped = _workspacesJsonWithRestoredServerIds(
        workspaces,
        serverIds,
      );
      if (remapped != null) restored['workspaces'] = remapped;
    }
  }
  // The terminal and file tabs' saved sessions, which a cold start no longer
  // reopens (m037).
  // TODO: Remove once supported backups can no longer contain these keys.
  restored.remove('sshTabs');
  restored.remove('fileTabs');
  return restored;
}

/// Remaps server IDs inside backed-up settings whenever server records in the
/// backup were reconciled onto existing local server IDs (#2260).
Map<String, Object?> settingsWithRestoredServerIds(
  Map<String, Object?> rawSettings,
  Map<String, String> serverIds,
) {
  if (rawSettings.isEmpty ||
      serverIds.isEmpty ||
      serverIds.entries.every((e) => e.key == e.value)) {
    return rawSettings;
  }

  Map<String, Object?>? updated;
  Map<String, Object?> ensureMutable() =>
      updated ??= Map<String, Object?>.from(rawSettings);

  for (final key in const [
    'serverOrder',
    'watchServerIds',
    'watchExcludedServerIds',
  ]) {
    final raw = rawSettings[key];
    if (raw is! List || raw.isEmpty) continue;
    final seen = <String>{};
    final remapped = <Object?>[];
    var changed = false;
    for (final item in raw) {
      if (item is String) {
        final target = serverIds[item] ?? item;
        if (target != item) changed = true;
        if (seen.add(target)) {
          remapped.add(target);
        } else {
          changed = true;
        }
      } else {
        remapped.add(item);
      }
    }
    if (changed) ensureMutable()[key] = remapped;
  }

  for (final key in const [
    'serverCardMetric',
    'serverCardExpandedOverride',
  ]) {
    final raw = rawSettings[key];
    if (raw is! Map || raw.isEmpty) continue;
    final remapped = _remapServerIdMap(raw, serverIds);
    if (remapped != null) ensureMutable()[key] = remapped;
  }

  return updated ?? rawSettings;
}
