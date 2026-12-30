import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/app/bak/backup_reader.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/data/store/entity_store.dart'
    show runStoreTransaction;
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/store_reload.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/backup/service.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';
import 'package:server_box/view/widget/proxy_command_sheet.dart';

/// A v53 route-native bulk server import bundle (`servers`, `nodes`,
/// `credentials`), distinct from [BackupReader.isBackup]'s `version` + `spis`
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

/// Decoded payload accepted by [BackupImportActions.bulkImportServers]:
/// either a v53 route-native object bundle or a legacy top-level array of
/// [LegacySpiData] entries.
sealed class ParsedServerImport {
  const ParsedServerImport();

  int get serverCount;
  List<ProxyCommandReviewEntry> get proxyCommandEntries;
}

final class ParsedRouteNativeImport extends ParsedServerImport {
  const ParsedRouteNativeImport(this.bundles);

  final List<RouteNativeImportBundle> bundles;

  @override
  int get serverCount =>
      bundles.fold(0, (sum, bundle) => sum + bundle.servers.length);

  @override
  List<ProxyCommandReviewEntry> get proxyCommandEntries {
    final entries = <ProxyCommandReviewEntry>[];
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
  List<ProxyCommandReviewEntry> get proxyCommandEntries => [
    for (final r in records)
      if (r.data.ssh?.proxyCommand?.trim() case final cmd? when cmd.isNotEmpty)
        (name: r.data.base.name, command: cmd),
  ];
}

abstract final class BackupImportActions {
  static Future<void> importSnippet(BuildContext context, WidgetRef ref) async {
    final data = await context.showImportSheet(
      title: libL10n.snippet,
      // Without its id: every entry made from it would be the same record.
      modelDef: Snippet.example.toJson()..remove('id'),
    );
    if (data == null || !context.mounted) return;
    String str;
    try {
      str = utf8.decode(data);
    } on FormatException catch (e, s) {
      context.showErrSheet(e, s, libL10n.error);
      return;
    }
    final text = str.trim();
    if (!await _routeImport(context, text)) return;
    final (list, _) = await context.showLoadingSheet(
      fn: () => compute((s) => json.decode(s) as List, text),
    );
    if (list == null || list.isEmpty || !context.mounted) return;
    final snippets = <Snippet>[];
    final errs = <String>[];
    for (final item in list) {
      try {
        final snippet = Snippet.fromJson(
          Map<String, dynamic>.from(item as Map),
        );
        snippets.add(snippet);
      } catch (e) {
        errs.add(e.toString());
      }
    }
    if (errs.isNotEmpty) {
      await context.showSheet(
        title: libL10n.error,
        child: SingleChildScrollView(child: Text(errs.join('\n'))),
      );
      return;
    }
    if (snippets.isEmpty) {
      Toast.show(libL10n.empty);
      return;
    }
    final snippetNames = snippets.map((e) => e.name).join(', ');
    // The dialog answers; the page acts on the answer, and closes
    // itself. Doing both from the button meant two pops in a row from a
    // callback that can see two navigators.
    final confirmed = await context.showSheet<bool>(
      title: libL10n.attention,
      child: SingleChildScrollView(
        child: Text(libL10n.askContinue('${libL10n.import} [$snippetNames]')),
      ),
      actions: Btn.ok().toList,
    );
    if (confirmed != true || !context.mounted) return;
    if (!await ensureVaultPersisted(context) || !context.mounted) return;
    try {
      ref.read(snippetProvider.notifier).addAll(snippets);
    } catch (e, s) {
      Loggers.app.warning('Import snippets failed', e, s);
      context.showErrSheet(e, s, libL10n.import);
      return;
    }
    context.pop();
  }

  /// Example v53 route-native object schema shown by [bulkImportServers].
  ///
  /// Uses `servers` / `nodes` / `credentials` without `version` + `spis` so
  /// [BackupReader.isBackup] never routes it to full backup restore.
  @visibleForTesting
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

  /// Parses either a v53 route-native bulk-import JSON object
  /// (`{servers, nodes, credentials}` — or an array of such objects as emitted
  /// by `showImportSheet`'s Example button) or a legacy top-level JSON array
  /// of [LegacySpiData] entries.
  @visibleForTesting
  static ParsedServerImport parseServerImportJson(String text) {
    final decoded = json.decode(text);
    if (decoded is Map) {
      return ParsedRouteNativeImport([
        _parseRouteNativeMap(Map<String, dynamic>.from(decoded)),
      ]);
    }
    if (decoded is List) {
      if (decoded.isNotEmpty &&
          decoded.every((e) => e is Map && e.containsKey('servers'))) {
        return ParsedRouteNativeImport([
          for (final entry in decoded)
            _parseRouteNativeMap(Map<String, dynamic>.from(entry as Map)),
        ]);
      }
      return ParsedLegacyServerImport([
        for (final e in decoded)
          (
            data: LegacySpiData.fromJson(Map<String, dynamic>.from(e as Map)),
            pve: PveConfig.fromServerRecord(e),
          ),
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
          final record = Map<String, dynamic>.from(e as Map);
          return (
            spi: Spi.fromJson(record),
            pve: PveConfig.fromServerRecord(record),
          );
        }(),
    ];
    final nodes = <Node>[
      for (final e in nodeList)
        Node.fromJson(Map<String, dynamic>.from(e as Map)),
    ];
    final credentials = <Credential>[
      for (final e in credentialList)
        Credential.fromJson(Map<String, dynamic>.from(e as Map)),
    ];
    return RouteNativeImportBundle(
      servers: servers,
      nodes: nodes,
      credentials: credentials,
    );
  }

  static Future<void> bulkImportServers(BuildContext context) async {
    final data = await context.showImportSheet(
      title: libL10n.server,
      modelDef: serverImportModelDef,
    );
    if (data == null || !context.mounted) return;
    String text;
    try {
      text = utf8.decode(data);
    } on FormatException catch (e, s) {
      context.showErrSheet(e, s, libL10n.error);
      return;
    }

    try {
      text = text.trim();
      if (!await _routeImport(context, text)) return;
      final (parsed, err) = await context.showLoadingSheet(
        fn: () => compute(parseServerImportJson, text),
      );
      if (err != null || parsed == null || !context.mounted) return;
      final cmdEntries = parsed.proxyCommandEntries;
      final bool allowProxyCommand;
      if (cmdEntries.isNotEmpty) {
        final choice = await showProxyCommandImportReviewSheet(
          context,
          cmdEntries,
        );
        if (choice == null || !context.mounted) return;
        allowProxyCommand = choice;
      } else {
        final sure = await context.showSheet<bool>(
          title: libL10n.import,
          child: Text(
            libL10n.askContinue('${parsed.serverCount} ${libL10n.server}'),
          ),
          actions: Btnx.oks,
        );
        if (sure != true || !context.mounted) return;
        allowProxyCommand = false;
      }
      if (!await ensureVaultPersisted(context) || !context.mounted) return;
      final (suc, saveErr) = await context.showLoadingSheet(
        fn: () async {
          switch (parsed) {
            case ParsedRouteNativeImport(:final bundles):
              persistImportedRouteBundles(
                bundles,
                allowProxyCommand: allowProxyCommand,
              );
            case ParsedLegacyServerImport(:final records):
              persistImportedServers(
                records,
                allowProxyCommand: allowProxyCommand,
              );
          }
          return true;
        },
      );
      if (saveErr != null || suc != true) return;
      StoreReload.after(const {
        ReloadedStore.servers,
        ReloadedStore.nodes,
        ReloadedStore.credentials,
      });
      if (context.mounted) {
        final scope = ProviderScope.containerOf(context, listen: false);
        if (StoreReload.reload == null ||
            !identical(scope, AppContainer.maybeContainer)) {
          scope.read(routeCredentialsProvider.notifier).reload();
          scope.read(routeNodesProvider.notifier).reload();
        }
      }
      Toast.success(libL10n.success);
    } catch (e, s) {
      if (context.mounted) context.showErrSheet(e, s, libL10n.import);
      Loggers.app.warning('Import servers failed', e, s);
    }
  }

  /// Persists a v53 route-native [RouteNativeImportBundle] atomically inside
  /// one transaction, remapping colliding server, node, and credential IDs
  /// (and shared names) so existing live, held, or pending records are never
  /// overwritten.
  ///
  /// For security parity with legacy bulk import, [CommandNode] entries are
  /// stripped by default unless [allowProxyCommand] is explicitly true.
  @visibleForTesting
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
  @visibleForTesting
  static void persistImportedRouteBundles(
    List<RouteNativeImportBundle> bundles, {
    bool allowProxyCommand = false,
  }) {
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
                      _clearStrippedVia(n, strippedCommandIds),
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
    Stores.credential.invalidate();
    Stores.node.invalidate();
    Stores.server.invalidate();
    if (wrotePve) Stores.pve.invalidate();
  }

  static String _uniqueName(String base, bool Function(String) isTaken) {
    if (!isTaken(base)) return base;
    for (var n = 1; ; n++) {
      final candidate = '$base ($n)';
      if (!isTaken(candidate)) return candidate;
    }
  }

  static Node _clearStrippedVia(Node node, Set<String> strippedIds) {
    final via = node.via;
    if (via == null || !strippedIds.contains(via)) return node;
    return switch (node) {
      SshNode n => n.copyWith(via: () => null),
      MonitorNode n => n.copyWith(via: () => null),
      ProxyNode n => n.copyWith(via: () => null),
      TailscaleNode() ||
      TailcatNode() ||
      CommandNode() ||
      CloudflareNode() ||
      LocalNode() => node,
    };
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
  /// For security, legacy `ssh.proxyCommand` values are
  /// stripped by default unless [allowProxyCommand] is explicitly true.
  @visibleForTesting
  static void persistImportedServers(
    List<({LegacySpiData data, PveConfig? pve})> records, {
    bool allowProxyCommand = false,
  }) {
    var wrotePve = false;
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
      // Topologically order imported servers by `resolvedJumpIds` so multi-hop
      // jump chains (e.g. C -> B -> A) persist upstream jumps before downstream
      // targets resolve `dialableSshNodeIdsOf`.
      final byId = {for (final item in prepared) item.data.base.id: item};
      final ordered = <({LegacySpiData data, PveConfig? pve})>[];
      final visited = <String>{};
      final visiting = <String>{};
      void visit(String id) {
        if (!visited.add(id)) return;
        visiting.add(id);
        final item = byId[id];
        if (item != null) {
          for (final jid in item.data.ssh?.resolvedJumpIds ?? const <String>[]) {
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
            credentials: lifted.credentials,
            nodes: lifted.nodes,
            pendingTailscaleNodes: {
              for (final n in lifted.sharedTailscaleNodes) n.id: n,
            },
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
    Stores.credential.invalidate();
    Stores.node.invalidate();
    Stores.server.invalidate();
    if (wrotePve) Stores.pve.invalidate();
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

    // Only owned internal hops (`CommandNode` / `TailcatNode` / `CloudflareNode`)
    // can be `via` targets inside `lifted.nodes`; external hop IDs must never
    // be rewritten.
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

  /// Hands an imported document to whichever reader owns it, and answers
  /// whether that is the calling tile.
  ///
  /// Every import tile here takes the same dialog and the same document, so a
  /// backup can arrive at any of them. Restoring it is what keeps that from
  /// being an error, since the tile's own reader would answer with a cast
  /// failure — which says what went wrong and not what to do instead.
  ///
  /// A document this answers false for is not the caller's to read: it was a
  /// backup and has been restored, it could not be read and the failure is on
  /// screen, or the page was gone before that could be decided. Every caller's
  /// next step opens another dialog, which is why none of the three continues.
  static Future<bool> _routeImport(BuildContext context, String text) async {
    // An encrypted envelope is not JSON, so it is recognised before anything
    // tries to parse it.
    if (AgeCryptor.isEncryptedText(text)) {
      await BackupService.restoreFromText(context, text);
      return false;
    }
    final (isBackup, err) = await context.showLoadingSheet(
      fn: () => compute(BackupReader.isBackup, text),
    );
    // A context that has been deactivated cannot open the dialog every caller
    // leads with, and `showLoadingSheet` closes the one it was reading behind
    // on its own, so this is reachable.
    if (!context.mounted) return false;
    // Reported by `showLoadingSheet` in a dialog of its own already; throwing
    // it raised a second one for the same failure.
    if (err != null) return false;
    if (isBackup != true) return true;
    await BackupService.restoreFromText(context, text);
    return false;
  }
}
