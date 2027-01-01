import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/entity_store.dart'
    show runStoreTransaction;
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/store_invalidation.dart';
import 'package:server_box/data/store/stores.dart';

/// A v53 route-native bulk server import bundle (`servers`, `nodes`,
/// `credentials`), distinct from `BackupReader.isBackup`'s `version` + `spis`
/// full-backup schema.
final class RouteNativeImportBundle {
  const RouteNativeImportBundle({
    required this.servers,
    this.nodes = const [],
    this.credentials = const [],
  });

  final List<({Spi spi, PveConfig? pve})> servers;
  final List<Node> nodes;
  final List<Credential> credentials;
}

/// Decoded payload accepted by bulk server import: either a v53 route-native
/// object bundle or a legacy top-level array of [LegacySpiData] entries.
sealed class ParsedServerImport {
  const ParsedServerImport();

  int get serverCount;
  List<({String name, String command})> get proxyCommandEntries;
}

final class ParsedRouteNativeImport extends ParsedServerImport {
  const ParsedRouteNativeImport(this.bundles);

  final List<RouteNativeImportBundle> bundles;

  @override
  int get serverCount =>
      bundles.fold(0, (sum, bundle) => sum + bundle.servers.length);

  @override
  List<({String name, String command})> get proxyCommandEntries {
    final entries = <({String name, String command})>[];
    for (final bundle in bundles) {
      final serverNames = {
        for (final s in bundle.servers) s.spi.id.trim(): s.spi.name,
      };
      for (final node in bundle.nodes) {
        if (node is CommandNode && node.command.trim().isNotEmpty) {
          entries.add((
            name: _commandNodeLabel(node, serverNames),
            command: node.command.trim(),
          ));
        }
      }
    }
    return entries;
  }

  static String _commandNodeLabel(
    CommandNode node,
    Map<String, String> serverNames,
  ) {
    final explicit = node.name?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final owner = node.ownerServerId?.trim();
    if (owner != null && owner.isNotEmpty) {
      final serverName = serverNames[owner]?.trim();
      if (serverName != null && serverName.isNotEmpty) return serverName;
    }
    return node.id;
  }
}

final class ParsedLegacyServerImport extends ParsedServerImport {
  const ParsedLegacyServerImport(this.records);

  final List<({LegacySpiData data, PveConfig? pve})> records;

  @override
  int get serverCount => records.length;

  @override
  List<({String name, String command})> get proxyCommandEntries => [
    for (final r in records)
      if (r.data.ssh?.proxyCommand?.trim() case final cmd? when cmd.isNotEmpty)
        (name: r.data.base.name, command: cmd),
  ];
}

/// Pure JSON parsing and transactional SQLite persistence for bulk server
/// imports (v53 route-native bundles and legacy server arrays).
abstract final class ServerImportService {
  /// Example v53 route-native object schema shown by bulk server import.
  ///
  /// Uses `servers` / `nodes` / `credentials` without `version` + `spis` so
  /// `BackupReader.isBackup` never routes it to full backup restore.
  static Map<String, dynamic> get serverImportModelDef => {
    'servers': [
      {
        ...const Spi(
          id: 'srv-example',
          name: 'Example Server',
          routes: [ServerRoute(nodeId: 'node-ssh-example')],
        ).toJson(),
        'pve': PveConfig.example.toJson(),
      },
    ],
    'nodes': [
      const SshNode(
        id: 'node-ssh-example',
        ownerServerId: 'srv-example',
        host: '192.168.1.10',
        port: 22,
        credentialId: 'cred-ssh-example',
      ).toJson(),
    ],
    'credentials': [
      const SshCredential(
        id: 'cred-ssh-example',
        ownerServerId: 'srv-example',
        user: 'root',
        pwd: 'password',
      ).toJson(),
    ],
  };

  static Map<String, dynamic> _asStringKeyMap(Object? raw, String label) {
    if (raw is! Map) {
      throw FormatException('$label must be a JSON object.');
    }
    final out = <String, dynamic>{};
    for (final entry in raw.entries) {
      if (entry.key is! String) {
        throw FormatException('$label keys must be Strings.');
      }
      out[entry.key as String] = entry.value;
    }
    return out;
  }

  /// Parses either a v53 route-native bulk-import JSON object
  /// (`{servers, nodes, credentials}` — or an array of such objects as emitted
  /// by `showImportSheet`'s Example button) or a legacy top-level JSON array
  /// of [LegacySpiData] entries.
  static ParsedServerImport parseServerImportJson(String text) {
    final decoded = json.decode(text);
    if (decoded is Map) {
      return ParsedRouteNativeImport([
        _parseRouteNativeMap(_asStringKeyMap(decoded, 'Import payload')),
      ]);
    }
    if (decoded is List) {
      if (decoded.isNotEmpty &&
          decoded.every((e) => e is Map && e.containsKey('servers'))) {
        return ParsedRouteNativeImport([
          for (final entry in decoded)
            _parseRouteNativeMap(_asStringKeyMap(entry, 'Import bundle')),
        ]);
      }
      return ParsedLegacyServerImport([
        for (final e in decoded)
          () {
            final record = _asStringKeyMap(e, 'Server entry');
            return (
              data: LegacySpiData.fromJson(record),
              pve: PveConfig.fromServerRecord(record),
            );
          }(),
      ]);
    }
    throw const FormatException(
      'Expected a JSON object with "servers" or a JSON array of servers.',
    );
  }

  static RouteNativeImportBundle _parseRouteNativeMap(
    Map<String, dynamic> map,
  ) {
    final rawServers = map['servers'];
    if (rawServers is! List) {
      throw const FormatException('Missing or invalid "servers" list.');
    }
    final rawNodes = map['nodes'];
    final List<dynamic> nodeList;
    if (rawNodes == null) {
      nodeList = const <dynamic>[];
    } else if (rawNodes is List) {
      nodeList = rawNodes;
    } else {
      throw const FormatException('Invalid "nodes" list.');
    }
    final rawCredentials = map['credentials'];
    final List<dynamic> credentialList;
    if (rawCredentials == null) {
      credentialList = const <dynamic>[];
    } else if (rawCredentials is List) {
      credentialList = rawCredentials;
    } else {
      throw const FormatException('Invalid "credentials" list.');
    }
    final servers = <({Spi spi, PveConfig? pve})>[
      for (final e in rawServers)
        () {
          final record = _asStringKeyMap(e, 'Server entry');
          return (
            spi: Spi.fromJson(record),
            pve: PveConfig.fromServerRecord(record),
          );
        }(),
    ];
    final nodes = <Node>[
      for (final e in nodeList) Node.fromJson(_asStringKeyMap(e, 'Node entry')),
    ];
    final credentials = <Credential>[
      for (final e in credentialList)
        Credential.fromJson(_asStringKeyMap(e, 'Credential entry')),
    ];
    return RouteNativeImportBundle(
      servers: servers,
      nodes: nodes,
      credentials: credentials,
    );
  }

  static StoreBeforeSnapshot _captureBeforeSnapshot() => StoreBeforeSnapshot(
    credentials: Stores.credential.fetch(),
    nodes: Stores.node.fetch(),
    pendingNodeVias: Stores.node.allPendingVias(),
    pendingNodeCreds: Stores.node.allPendingCreds(),
  );

  static void _invalidateAfterBulkImport(
    StoreBeforeSnapshot before, {
    required bool wrotePve,
  }) {
    StoreInvalidation.after(
      const {
        InvalidatedStore.servers,
        InvalidatedStore.nodes,
        InvalidatedStore.routeCredentials,
      },
      before: before,
      cascadeServerDependents: false,
    );
    if (wrotePve) Stores.pve.invalidate();
  }

  /// Persists a v53 route-native [RouteNativeImportBundle] atomically inside
  /// one transaction, remapping colliding server, node, and credential IDs
  /// (and shared names) so existing live, held, or pending records are never
  /// overwritten.
  ///
  /// For security parity with legacy bulk import, [CommandNode] entries are
  /// stripped by default unless [allowProxyCommand] is explicitly true.
  static void persistImportedRouteBundle(
    RouteNativeImportBundle bundle, {
    bool allowProxyCommand = false,
  }) => persistImportedRouteBundles(
    [bundle],
    allowProxyCommand: allowProxyCommand,
  );

  /// Persists one or more v53 route-native [RouteNativeImportBundle]s
  /// atomically inside one transaction while keeping each bundle's internal ID
  /// namespace isolated so independently authored bundles reusing example IDs
  /// never cross-wire servers, nodes, or credentials.
  static void persistImportedRouteBundles(
    List<RouteNativeImportBundle> bundles, {
    bool allowProxyCommand = false,
  }) {
    final before = _captureBeforeSnapshot();
    var wrotePve = false;
    try {
      runStoreTransaction(() {
        final at = SyncClock.now();
        final usedServerIds = <String>{};
        final usedCredIds = <String>{};
        final usedNodeIds = <String>{};
        final takenCredNames = <(CredentialKind, String)>{
          for (final c in Stores.credential.fetch())
            if (c.name != null) (c.kind, c.name!),
        };
        final takenNodeNames = <String>{
          for (final n in Stores.node.fetch())
            if (n.name != null) n.name!,
        };

        for (final bundle in bundles) {
          final strippedCommandIds = allowProxyCommand
              ? const <String>{}
              : {
                  for (final n in bundle.nodes)
                    if (n is CommandNode) n.id.trim(),
                };
          final filteredNodes = allowProxyCommand
              ? bundle.nodes
              : [
                  for (final n in bundle.nodes)
                    if (n is! CommandNode)
                      n.via != null && strippedCommandIds.contains(n.via)
                          ? n.withVia(null)
                          : n,
                ];

          // 1. Resolve collision-free server IDs within this bundle's namespace.
          final serverIdMap = <String, String>{};
          final resolvedServers = <({Spi spi, PveConfig? pve})>[];
          for (final (:spi, :pve) in bundle.servers) {
            final rawId = spi.id.trim();
            if (rawId.isNotEmpty && serverIdMap.containsKey(rawId)) {
              throw FormatException(
                'Duplicate server id "$rawId" in import bundle.',
              );
            }
            final invalidId = rawId.isEmpty || !isValidFileEntryName(rawId);
            final collides =
                invalidId ||
                usedServerIds.contains(rawId) ||
                Stores.server.hasRawId(rawId);
            final resolvedId = collides
                ? Stores.server.generateFreshId(exclude: usedServerIds)
                : rawId;
            if (rawId.isNotEmpty) {
              serverIdMap[rawId] = resolvedId;
            }
            usedServerIds.add(resolvedId);
            resolvedServers.add((
              spi: spi.copyWith(id: resolvedId).withJoinTimestamp(),
              pve: pve,
            ));
          }

          String? resolveOwnerServerId(String? rawOwner) {
            final trimmed = rawOwner?.trim();
            if (trimmed == null || trimmed.isEmpty) return null;
            final mapped = serverIdMap[trimmed];
            if (mapped == null) {
              throw FormatException(
                'Unknown ownerServerId "$trimmed" in import bundle.',
              );
            }
            return mapped;
          }

          // 2. Resolve collision-free credential IDs and shared names.
          final credIdMap = <String, String>{};
          final resolvedCreds = <Credential>[];
          for (final rawCred in bundle.credentials) {
            final rawId = rawCred.id.trim();
            if (rawId.isNotEmpty && credIdMap.containsKey(rawId)) {
              throw FormatException(
                'Duplicate credential id "$rawId" in import bundle.',
              );
            }
            final collides =
                rawId.isEmpty ||
                usedCredIds.contains(rawId) ||
                Stores.credential.hasRawId(rawId) ||
                Stores.credential.hasPendingRecord(rawId);
            final resolvedId = collides
                ? Stores.credential.generateFreshId(
                    exclude: usedCredIds,
                    checkPending: true,
                  )
                : rawId;
            if (rawId.isNotEmpty) {
              credIdMap[rawId] = resolvedId;
            }
            usedCredIds.add(resolvedId);

            final mappedOwner = resolveOwnerServerId(rawCred.ownerServerId);
            if (mappedOwner != null) {
              resolvedCreds.add(
                rawCred
                    .withId(resolvedId)
                    .withOwnership(name: null, ownerServerId: mappedOwner),
              );
            } else {
              final baseName = (rawCred.name?.trim().isNotEmpty ?? false)
                  ? rawCred.name!.trim()
                  : rawCred.derivedLabel;
              final uniqueName = _uniqueName(
                baseName,
                (candidate) =>
                    takenCredNames.contains((rawCred.kind, candidate)),
              );
              takenCredNames.add((rawCred.kind, uniqueName));
              resolvedCreds.add(
                rawCred
                    .withId(resolvedId)
                    .withOwnership(name: uniqueName, ownerServerId: null),
              );
            }
          }

          // 3. Resolve collision-free node IDs, shared names, and internal refs.
          final nodeIdMap = <String, String>{};
          final allocatedNodes =
              <({Node raw, String id, String? ownerServerId, String? sharedName})>[];
          for (final rawNode in filteredNodes) {
            final rawId = rawNode.id.trim();
            if (rawId.isNotEmpty && nodeIdMap.containsKey(rawId)) {
              throw FormatException(
                'Duplicate node id "$rawId" in import bundle.',
              );
            }
            final collides =
                rawId.isEmpty ||
                usedNodeIds.contains(rawId) ||
                Stores.node.hasRawId(rawId) ||
                Stores.node.hasPendingRecord(rawId);
            final resolvedId = collides
                ? Stores.node.generateFreshId(
                    exclude: usedNodeIds,
                    checkPending: true,
                  )
                : rawId;
            if (rawId.isNotEmpty) {
              nodeIdMap[rawId] = resolvedId;
            }
            usedNodeIds.add(resolvedId);

            final mappedOwner = resolveOwnerServerId(rawNode.ownerServerId);
            String? sharedName;
            if (mappedOwner == null) {
              final baseName = (rawNode.name?.trim().isNotEmpty ?? false)
                  ? rawNode.name!.trim()
                  : rawNode.derivedLabel();
              sharedName = _uniqueName(baseName, takenNodeNames.contains);
              takenNodeNames.add(sharedName);
            }
            allocatedNodes.add((
              raw: rawNode,
              id: resolvedId,
              ownerServerId: mappedOwner,
              sharedName: sharedName,
            ));
          }

          final resolvedNodes = <Node>[
            for (final entry in allocatedNodes)
              _rewriteImportedNode(
                entry.raw,
                id: entry.id,
                ownerServerId: entry.ownerServerId,
                sharedName: entry.sharedName,
                nodeIdMap: nodeIdMap,
                credIdMap: credIdMap,
              ),
          ];

          // 4. Write servers first so owned credential/node owner_server_id FKs
          // are satisfied immediately, then credentials, nodes, links, and PVE.
          final remappedServers = <({Spi spi, PveConfig? pve})>[
            for (final (:spi, :pve) in resolvedServers)
              (
                spi: spi.copyWith(
                  routes: [
                    for (final r in spi.routes)
                      if (!strippedCommandIds.contains(r.nodeId.trim()))
                        r.copyWith(
                          nodeId: nodeIdMap[r.nodeId.trim()] ?? r.nodeId,
                        ),
                  ],
                ),
                pve: pve,
              ),
          ];
          for (final (:spi, pve: _) in remappedServers) {
            Stores.server.write(spi);
            Stores.server.synced.stamp(spi.id, at: at);
          }
          for (final cred in resolvedCreds) {
            Stores.credential.write(cred);
            Stores.credential.writeLinks(cred, strict: false);
            Stores.credential.synced.stamp(cred.id, at: at);
          }
          final writtenNodes = <Node>[];
          for (final node in resolvedNodes) {
            if (node is TailscaleNode &&
                Stores.tailscaleAccount.fetchOne(node.accountId) == null) {
              PendingRefs.setPendingNode(
                Stores.node.db,
                node.id,
                node.toJson(),
              );
              continue;
            }
            Stores.node.write(node);
            writtenNodes.add(node);
          }
          for (final node in writtenNodes) {
            Stores.node.writeLinks(node, strict: false);
            Stores.node.synced.stamp(node.id, at: at);
          }
          for (final (:spi, :pve) in remappedServers) {
            Stores.server.writeLinks(spi, strict: false);
            if (pve != null) {
              Stores.pve.put(spi.id, pve, notify: false);
              wrotePve = true;
            }
          }
        }
      });
    } catch (_) {
      Stores.credential.dropCache();
      Stores.node.dropCache();
      Stores.server.dropCache();
      rethrow;
    }
    _invalidateAfterBulkImport(before, wrotePve: wrotePve);
  }

  static String _uniqueName(String base, bool Function(String) isTaken) {
    if (!isTaken(base)) return base;
    for (var n = 1; ; n++) {
      final candidate = '$base ($n)';
      if (!isTaken(candidate)) return candidate;
    }
  }

  static Node _rewriteImportedNode(
    Node node, {
    required String id,
    required String? ownerServerId,
    required String? sharedName,
    required Map<String, String> nodeIdMap,
    required Map<String, String> credIdMap,
  }) {
    final mappedVia = node.via == null
        ? null
        : (nodeIdMap[node.via!] ?? node.via!);
    final mappedCred = node.credentialId == null
        ? null
        : (credIdMap[node.credentialId!] ?? node.credentialId!);
    return switch (node) {
      SshNode n => n.copyWith(
        id: id,
        name: () => sharedName,
        ownerServerId: () => ownerServerId,
        credentialId: mappedCred ?? n.credentialId,
        via: () => mappedVia,
      ),
      MonitorNode n => n.copyWith(
        id: id,
        name: () => sharedName,
        ownerServerId: () => ownerServerId,
        credentialId: mappedCred ?? n.credentialId,
        via: () => mappedVia,
      ),
      ProxyNode n => n.copyWith(
        id: id,
        name: () => sharedName,
        ownerServerId: () => ownerServerId,
        credentialId: () => mappedCred,
        via: () => mappedVia,
      ),
      TailscaleNode n => TailscaleNode(
        id: id,
        name: sharedName,
        ownerServerId: ownerServerId,
        accountId: n.accountId,
      ),
      TailcatNode n => n.copyWith(
        id: id,
        name: () => sharedName,
        ownerServerId: () => ownerServerId,
      ),
      CommandNode n => n.copyWith(
        id: id,
        name: () => sharedName,
        ownerServerId: () => ownerServerId,
      ),
      CloudflareNode n => n.copyWith(
        id: id,
        name: () => sharedName,
        ownerServerId: () => ownerServerId,
        credentialId: () => mappedCred,
      ),
      LocalNode n => n.copyWith(
        id: id,
        name: () => sharedName,
        ownerServerId: () => ownerServerId,
      ),
    };
  }

  /// Persists bulk-imported server records atomically in topological jump
  /// order, lifting legacy records into v53 routes and preserving unresolved
  /// proxy / Tailscale / jump hops as pending references instead of silently
  /// dropping them.
  ///
  /// For security, legacy `ssh.proxyCommand` values are stripped by default
  /// unless [allowProxyCommand] is explicitly true.
  static void persistImportedServers(
    List<({LegacySpiData data, PveConfig? pve})> records, {
    bool allowProxyCommand = false,
  }) {
    final before = _captureBeforeSnapshot();
    var wrotePve = false;
    try {
      runStoreTransaction(() {
        final usedIds = <String>{};
        final remappedHeldServerIds = <String, String>{};
        final rawPrepared = <({LegacySpiData data, PveConfig? pve})>[];
        for (final (:data, :pve) in records) {
          final sanitized = allowProxyCommand ? data : _stripProxyCommand(data);
          final id = sanitized.base.id.trim();
          final invalidId = id.isEmpty || !isValidFileEntryName(id);
          final hitsHeld =
              !invalidId && !usedIds.contains(id) && Stores.server.isHeld(id);
          final isIdUsed = invalidId || usedIds.contains(id) || hitsHeld;
          final resolvedId = isIdUsed
              ? Stores.server.generateFreshId(exclude: usedIds)
              : id;
          if (hitsHeld || (invalidId && id.isNotEmpty)) {
            remappedHeldServerIds.putIfAbsent(id, () => resolvedId);
          }
          final resolved = resolvedId == sanitized.base.id
              ? sanitized
              : sanitized.withId(resolvedId);
          usedIds.add(resolved.base.id);
          rawPrepared.add((data: resolved, pve: pve));
        }
        final prepared = remappedHeldServerIds.isEmpty
            ? rawPrepared
            : [
                for (final (:data, :pve) in rawPrepared)
                  (data: _remapJumpIds(data, remappedHeldServerIds), pve: pve),
              ];
        // Topologically order imported servers by `resolvedJumpIds` so
        // multi-hop jump chains (e.g. C -> B -> A) persist upstream jumps
        // before downstream targets resolve `dialableSshNodeIdsOf`.
        final byId = {for (final item in prepared) item.data.base.id: item};
        final ordered = <({LegacySpiData data, PveConfig? pve})>[];
        final visited = <String>{};
        final visiting = <String>{};
        void visit(String id) {
          if (!visited.add(id)) return;
          visiting.add(id);
          final item = byId[id];
          if (item != null) {
            for (final jid
                in item.data.ssh?.resolvedJumpIds ?? const <String>[]) {
              if (byId.containsKey(jid) && !visiting.contains(jid)) {
                visit(jid);
              }
            }
            ordered.add(item);
          }
          visiting.remove(id);
        }
        for (final item in prepared) {
          visit(item.data.base.id);
        }
        for (final (:data, :pve) in ordered) {
          final isNew = Stores.server.fetchOneRaw(data.base.id) == null;
          if (data.hasLegacyConnectionFields && data.base.routes.isEmpty) {
            final lifted = _remapCollidingOwned(
              LegacySpi.liftData(
                data,
                resolveJumpNodes: Stores.server.dialableSshNodeIdsOf,
                proxyExists: (id) => Stores.node.fetchOne(id) is ProxyNode,
                tailscaleAccountName: (id) =>
                    Stores.tailscaleAccount.fetchOne(id)?.name,
              ),
            );
            final spi = isNew ? lifted.spi.withJoinTimestamp() : lifted.spi;
            Stores.server.saveWithOwned(
              spi,
              commit: OwnedRouteCommit(
                credentials: lifted.credentials,
                nodes: lifted.nodes,
                pendingTailscaleNodes: {
                  for (final n in lifted.sharedTailscaleNodes) n.id: n,
                },
              ),
              deferredPendingNodes: lifted.pendingTailscaleNodes,
              pendingViaRefs: lifted.pendingViaRefs,
              insideTransaction: true,
            );
          } else {
            final spi = isNew ? data.base.withJoinTimestamp() : data.base;
            Stores.server.put(spi);
          }
          // Only when the record has one: an import adds, and a record without
          // PVE says nothing about a server that already had it.
          if (pve != null) {
            Stores.pve.put(data.base.id, pve, notify: false);
            wrotePve = true;
          }
        }
      });
    } catch (_) {
      Stores.credential.dropCache();
      Stores.node.dropCache();
      Stores.server.dropCache();
      rethrow;
    }
    _invalidateAfterBulkImport(before, wrotePve: wrotePve);
  }

  static LegacySpiData _stripProxyCommand(LegacySpiData data) {
    final ssh = data.ssh;
    if (ssh == null || ssh.proxyCommand == null) return data;
    return LegacySpiData(
      base: data.base,
      ssh: ssh.copyWith(proxyCommand: () => null),
      monitorHttp: data.monitorHttp,
      sshEnabled: data.sshEnabled,
      monitorEnabled: data.monitorEnabled,
      local: data.local,
      preferredTransport: data.preferredTransport,
    );
  }

  static LegacySpiData _remapJumpIds(
    LegacySpiData data,
    Map<String, String> remappedServerIds,
  ) {
    final ssh = data.ssh;
    if (ssh == null) return data;
    final oldJumps = ssh.resolvedJumpIds;
    if (oldJumps.isEmpty) return data;
    final newJumps = [
      for (final jid in oldJumps) remappedServerIds[jid] ?? jid,
    ];
    if (listEquals(oldJumps, newJumps)) return data;
    return LegacySpiData(
      base: data.base,
      ssh: ssh.copyWith(jumpIds: () => newJumps),
      monitorHttp: data.monitorHttp,
      sshEnabled: data.sshEnabled,
      monitorEnabled: data.monitorEnabled,
      local: data.local,
      preferredTransport: data.preferredTransport,
    );
  }

  /// Remaps any owned credential or node ID in [lifted] that collides with a
  /// raw SQLite row not live-owned by `lifted.spi.id` (e.g. a shared row
  /// promoted from an earlier lift, a foreign server's row, a `held = 1` row
  /// or inherited-held row, or a pending sync record in `sync_state`) so bulk
  /// import never overwrites rows it does not own.
  static LiftedServer _remapCollidingOwned(LiftedServer lifted) {
    final serverId = lifted.spi.id;

    final takenCredIds = {for (final c in lifted.credentials) c.id};
    final credIdMap = <String, String>{};
    for (final c in lifted.credentials) {
      if (Stores.credential.collidesForOwned(
        c.id,
        ownerServerId: serverId,
        kind: c.kind,
      )) {
        final fresh = Stores.credential.generateFreshId(
          exclude: takenCredIds,
          checkPending: true,
        );
        takenCredIds.add(fresh);
        credIdMap[c.id] = fresh;
      }
    }

    final takenNodeIds = {for (final n in lifted.nodes) n.id};
    final nodeIdMap = <String, String>{};
    for (final n in lifted.nodes) {
      if (Stores.node.collidesForOwned(
        n.id,
        ownerServerId: serverId,
        kind: n.kind,
      )) {
        final fresh = Stores.node.generateFreshId(
          exclude: takenNodeIds,
          checkPending: true,
        );
        takenNodeIds.add(fresh);
        nodeIdMap[n.id] = fresh;
      }
    }

    if (credIdMap.isEmpty && nodeIdMap.isEmpty) return lifted;

    // Only owned internal hops (`CommandNode` / `TailcatNode` /
    // `CloudflareNode`) can be `via` targets inside `lifted.nodes`; external
    // hop IDs must never be rewritten.
    final internalHopIdMap = <String, String>{
      for (final n in lifted.nodes)
        if ((n is CommandNode || n is TailcatNode || n is CloudflareNode) &&
            nodeIdMap.containsKey(n.id))
          n.id: nodeIdMap[n.id]!,
    };

    final credentials = <Credential>[
      for (final c in lifted.credentials)
        if (credIdMap[c.id] case final mapped?) c.withId(mapped) else c,
    ];
    final nodes = <Node>[
      for (final n in lifted.nodes)
        _remapOwnedNode(n, nodeIdMap, internalHopIdMap, credIdMap),
    ];
    final routes = [
      for (final r in lifted.spi.routes)
        if (nodeIdMap[r.nodeId] case final mapped?)
          r.copyWith(nodeId: mapped)
        else
          r,
    ];
    final pendingViaRefs = [
      for (final pvr in lifted.pendingViaRefs)
        PendingViaRef(
          nodeId: nodeIdMap[pvr.nodeId] ?? pvr.nodeId,
          targetNodeId: pvr.targetNodeId,
        ),
    ];
    final ownSshNodeIds = [
      for (final id in lifted.ownSshNodeIds) nodeIdMap[id] ?? id,
    ];

    return LiftedServer(
      spi: lifted.spi.copyWith(routes: routes),
      credentials: credentials,
      nodes: nodes,
      sharedTailscaleNodes: lifted.sharedTailscaleNodes,
      pendingViaRefs: pendingViaRefs,
      pendingTailscaleNodes: lifted.pendingTailscaleNodes,
      ownSshNodeIds: ownSshNodeIds,
      droppedMalformedAlterUrl: lifted.droppedMalformedAlterUrl,
    );
  }

  static Node _remapOwnedNode(
    Node node,
    Map<String, String> nodeIdMap,
    Map<String, String> internalHopIdMap,
    Map<String, String> credIdMap,
  ) {
    final mappedId = nodeIdMap[node.id] ?? node.id;
    final mappedVia = node.via == null
        ? null
        : (internalHopIdMap[node.via!] ?? node.via!);
    final mappedCred = node.credentialId == null
        ? null
        : (credIdMap[node.credentialId!] ?? node.credentialId!);
    if (mappedId == node.id &&
        mappedVia == node.via &&
        mappedCred == node.credentialId) {
      return node;
    }
    return switch (node) {
      SshNode() => node.copyWith(
        id: mappedId,
        credentialId: mappedCred ?? node.credentialId,
        via: () => mappedVia,
      ),
      MonitorNode() => node.copyWith(
        id: mappedId,
        credentialId: mappedCred ?? node.credentialId,
        via: () => mappedVia,
      ),
      ProxyNode() => node.copyWith(
        id: mappedId,
        credentialId: () => mappedCred,
        via: () => mappedVia,
      ),
      TailscaleNode() => node.withId(mappedId),
      TailcatNode() => node.withId(mappedId),
      CommandNode() => node.withId(mappedId),
      CloudflareNode() => node.copyWith(
        id: mappedId,
        credentialId: () => mappedCred,
      ),
      LocalNode() => node.withId(mappedId),
    };
  }
}
