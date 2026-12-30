import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/core/ssh/identities.dart';
import 'package:server_box/core/ssh/key_unlock.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/server.dart';
import 'package:server_box/data/store/stores.dart';

/// Main-isolate builders that snapshot stores, route graphs, credentials, and
/// host-key state into serializable [FileRef] / [SshTransferCreds] values for
/// file transfers.
abstract final class TransferRefs {
  /// Builds an [SshFileRef] for [spi] at [path], resolving its route snapshot
  /// and keys on the isolate that holds the stores.
  static SshFileRef sshForServer(Spi spi, String path) =>
      SshFileRef(creds: sshCredsForServer(spi), path: path);

  /// Captures [spi]'s SSH route graph, keys, host keys, and dial mode into an
  /// isolate-safe [SshTransferCreds].
  static SshTransferCreds sshCredsForServer(Spi spi) {
    // Read here, where the stores are: the isolate has none to read them from.
    final knownHostFingerprints = loadKnownHostFingerprints();
    final hostCertAuthorities = loadHostCertAuthorities();

    // Build an isolate-safe RouteGraph snapshot for RouteDialService.dialGraph
    // (#2107 Dial layer), capturing the effective global dialMode on the main
    // isolate because worker isolates have no SettingStore.
    final dialMode = RouteDialService.resolveDialMode(null, spi.dialMode);
    final serverNames = getIt.isRegistered<ServerStore>()
        ? {
            for (final s in Stores.server.fetch()) s.id: s.name,
            spi.id: spi.name,
          }
        : <String, String>{spi.id: spi.name};
    final routeGraph = RouteDialService.snapshotGraph(
      spi,
      knownHostFingerprints: knownHostFingerprints,
    );
    // Keyed as a dial looks keys up (`route.SshCredential.keyRefsAt`), for
    // every SSH node of the enabled routes, recording which belong to the
    // primary route so `unlockKeys` asks only for those.
    final enabledSshDests = <SshNode>[
      for (final r in routeGraph.routes)
        if (r.enabled)
          if (routeGraph.nodes[r.nodeId] case final SshNode dest) dest,
    ];
    final singleEnabledSshRoute = enabledSshDests.length == 1;
    final mergedKeys = <String, String>{};
    final primaryRefs = <String>{};
    String? primaryDestCredId;
    var sawFirstEnabledSsh = false;
    for (final dest in enabledSshDests) {
      final isPrimary = !sawFirstEnabledSsh;
      sawFirstEnabledSsh = true;
      if (isPrimary) primaryDestCredId = dest.credentialId;
      final destCred = routeGraph.credentials[dest.credentialId];
      final destHasFallback =
          destCred is route.SshCredential &&
          (destCred.pwd?.isNotEmpty == true || destCred.identityAgent != null);
      final visited = <String>{};
      Node? cur = dest;
      while (cur != null && visited.add(cur.id)) {
        if (cur is SshNode) {
          _preloadNodeKeys(
            cur,
            routeGraph,
            serverNames,
            into: mergedKeys,
            primaryRefs: isPrimary ? primaryRefs : null,
            throwOnMissingKey:
                singleEnabledSshRoute &&
                isPrimary &&
                identical(cur, dest) &&
                !destHasFallback,
          );
        }
        cur = cur.via == null ? null : routeGraph.nodes[cur.via!];
      }
    }
    final primaryDestCred = primaryDestCredId == null
        ? null
        : routeGraph.credentials[primaryDestCredId];
    final primaryHasFallback =
        primaryDestCred is route.SshCredential &&
        (primaryDestCred.pwd?.isNotEmpty == true ||
            primaryDestCred.identityAgent != null);
    return SshTransferCreds(
      spi: spi,
      routeGraph: routeGraph,
      dialMode: dialMode,
      privateKeysByKeyId: mergedKeys.isEmpty ? null : mergedKeys,
      hostCertAuthorities: hostCertAuthorities,
      primaryKeyRefs: primaryRefs,
      primaryHasFallback: primaryHasFallback,
      singleEnabledSshRoute: singleEnabledSshRoute,
    );
  }

  /// Captures [spi]'s Monitor routes into an isolate-safe [RouteGraph]
  /// snapshot (#2107).
  static MonitorFileRef monitorForServer(
    Spi spi,
    String path, {
    String? pinnedNodeId,
  }) {
    if (!SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor)) {
      throw StateError('${spi.name} has no Monitor to browse');
    }
    final graph = RouteDialService.snapshotGraph(spi);
    return monitorFromGraph(
      spi,
      path,
      routeGraph: graph,
      pinnedNodeId: pinnedNodeId,
    );
  }

  /// Builds a [MonitorFileRef] directly from an already-captured [RouteGraph]
  /// snapshot without requiring live Monitor routes to still be enabled on
  /// [spi] (e.g. downloading a large file from an already-open viewer).
  static MonitorFileRef monitorFromGraph(
    Spi spi,
    String path, {
    required RouteGraph routeGraph,
    String? pinnedNodeId,
  }) {
    final mode = RouteDialService.resolveDialMode(null, routeGraph.dialMode);
    final monitorTsIds = tailscaleAccountIdsForRouteKind(
      routeGraph,
      NodeKind.monitor,
      onlyNodeId: pinnedNodeId,
    );
    final tsAccount = monitorTsIds.isEmpty
        ? null
        : routeGraph.tailscaleAccounts[monitorTsIds.first];
    final hostCAs = loadHostCertAuthorities();
    return MonitorFileRef(
      spi: spi,
      path: path,
      routeGraph: routeGraph,
      dialMode: mode,
      tailscale: tsAccount == null
          ? null
          : MonitorTransferTailscale(account: tsAccount),
      hostCertAuthorities: hostCAs,
      pinnedNodeId: pinnedNodeId,
    );
  }

  /// Adds [node]'s keys to [into] under the references a dial on [node]
  /// looks them up by: stored keys from the snapshot, `IdentityFile`s read
  /// here, expanded against [node] (its host, port, user, owner's name).
  static void _preloadNodeKeys(
    SshNode node,
    RouteGraph graph,
    Map<String, String> serverNames, {
    required Map<String, String> into,
    Set<String>? primaryRefs,
    bool throwOnMissingKey = false,
  }) {
    final cred = graph.credentials[node.credentialId];
    if (cred is! route.SshCredential) return;
    final refs = cred.keyRefsAt(node.id);
    primaryRefs?.addAll(refs);
    if (cred.keyIds.isNotEmpty) {
      var foundAny = false;
      for (final kid in cred.keyIds) {
        final stored = graph.privateKeys[kid];
        if (stored != null) {
          foundAny = true;
          into.putIfAbsent(
            route.SshCredential.keyRefForId(kid),
            () => stored.key,
          );
        }
      }
      if (!foundAny && throwOnMissingKey) {
        throw SSHErr(
          type: SSHErrType.noPrivateKey,
          message: l10n.privateKeyNotFoundFmt(cred.keyIds.first),
        );
      }
      return;
    }
    final missing = [
      for (final path in cred.identityFiles)
        if (path.isNotEmpty &&
            !into.containsKey(
              route.SshCredential.identityFileRef(path, node.id),
            ))
          path,
    ];
    if (missing.isEmpty) return;
    final owner = node.ownerServerId;
    try {
      into.addAll(
        resolvePrivateKeys(
          node,
          cred.copyWith(identityFiles: missing),
          via: node.via == null ? null : graph.nodes[node.via!],
          originalHost: node.tokenOriginalHost(
            (owner == null ? null : serverNames[owner]) ??
                node.name ??
                node.host,
          ),
        ),
      );
    } catch (e) {
      if (throwOnMissingKey) rethrow;
      Loggers.app.warning('Transfer route identity file unavailable', e);
    }
  }
}

/// Main-isolate Tailscale preparation for [MonitorTransferTailscale].
extension MonitorTransferTailscalePrep on MonitorTransferTailscale {
  Future<void> prepare() async {
    stateRoot ??= await TailscaleManager.shared.stateRootDir();
  }
}

/// Main-isolate preparation helpers for [MonitorFileRef].
extension MonitorFileRefPrep on MonitorFileRef {
  /// Reads the Cloudflare Access tokens of its SSH hops again, where the
  /// transfer starts.
  void refreshCloudflareTokens() {
    transferState.preparedRouteGraph =
        RouteDialService.withCurrentCloudflareTokens(effectiveRouteGraph);
  }

  /// Resolves the Tailscale state root and unlocks any encrypted SSH jump keys
  /// along Monitor routes on the main isolate before sending this ref across to
  /// a background transfer worker.
  Future<void> prepareForIsolate({DialCancel? cancel}) async {
    if (cancel?.isCancelled == true) return;
    final hasTs = tailscaleAccountIds.isNotEmpty || tailscale != null;
    if (hasTs) {
      transferState.tailscaleStateRoot ??=
          await TailscaleManager.shared.stateRootDir();
      if (cancel?.isCancelled == true) return;
      await tailscale?.prepare();
      if (cancel?.isCancelled == true) return;
    }
    final graph = routeGraph;
    final enabledMonitorDests = <MonitorNode>[
      for (final r in graph.routes)
        if (r.enabled && (pinnedNodeId == null || r.nodeId == pinnedNodeId))
          if (graph.nodes[r.nodeId] case final MonitorNode dest) dest,
    ];
    final singleEnabledMonitorRoute = enabledMonitorDests.length == 1;
    final mergedKeys = <String, String>{};
    final primaryRefs = <String>{};
    var sawFirstMonitor = false;
    var primaryHopHasFallback = false;
    for (final dest in enabledMonitorDests) {
      final isPrimary = !sawFirstMonitor;
      sawFirstMonitor = true;
      final visited = <String>{dest.id};
      Node? cur = dest.via == null ? null : graph.nodes[dest.via!];
      while (cur != null && visited.add(cur.id)) {
        if (cur is SshNode) {
          TransferRefs._preloadNodeKeys(
            cur,
            graph,
            graph.serverNames,
            into: mergedKeys,
            primaryRefs: isPrimary ? primaryRefs : null,
          );
          if (isPrimary) {
            final cred = graph.credentials[cur.credentialId];
            if (cred is route.SshCredential &&
                (cred.pwd?.isNotEmpty == true || cred.identityAgent != null)) {
              primaryHopHasFallback = true;
            }
          }
        }
        cur = cur.via == null ? null : graph.nodes[cur.via!];
      }
    }
    if (mergedKeys.isEmpty) return;
    final removedRefs = <String>{};
    final totalPrimary = mergedKeys.keys.where(primaryRefs.contains).length;
    Object? lastUnlockError;
    for (final ref in mergedKeys.keys.toList()) {
      if (cancel?.isCancelled == true) return;
      final pem = mergedKeys[ref]!;
      if (!PrivateKeyUnlock.isLocked(pem)) continue;
      final isPrimaryKey = primaryRefs.contains(ref);
      try {
        mergedKeys[ref] = await PrivateKeyUnlock.open(
          pem,
          cacheKey: ref,
          keyName: privateKeyDisplayName(ref),
          unattended: isPrimaryKey ? null : NonInteractiveSsh(),
          cancel: cancel,
        );
      } on SshInteractionRequired {
        mergedKeys.remove(ref);
        removedRefs.add(ref);
      } on SSHErr catch (e, s) {
        if (PrivateKeyUnlock.isCancelled(e) ||
            (singleEnabledMonitorRoute &&
                isPrimaryKey &&
                totalPrimary == 1 &&
                !primaryHopHasFallback)) {
          rethrow;
        }
        if (isPrimaryKey) lastUnlockError ??= e;
        mergedKeys.remove(ref);
        removedRefs.add(ref);
        Loggers.app.warning(
          'Skipping locked Monitor route SSH hop key ${privateKeyDisplayName(ref)}',
          e,
          s,
        );
      }
    }
    if (cancel?.isCancelled == true) return;
    transferState.privateKeysByKeyId = mergedKeys;
    if (removedRefs.isNotEmpty) {
      transferState.preparedRouteGraph = graph.copyWith(
        privateKeys: {
          for (final e in graph.privateKeys.entries)
            if (!removedRefs.contains(route.SshCredential.keyRefForId(e.key)))
              e.key: e.value,
        },
      );
    }
    final remainingPrimary = mergedKeys.keys.where(primaryRefs.contains).length;
    if (singleEnabledMonitorRoute &&
        remainingPrimary == 0 &&
        !primaryHopHasFallback &&
        lastUnlockError != null) {
      throw lastUnlockError;
    }
  }
}

/// Main-isolate preparation helpers for [SshTransferCreds].
extension SshTransferCredsPrep on SshTransferCreds {
  /// Reads the Cloudflare Access tokens again, where the transfer starts:
  /// after however long it queued and a passphrase took.
  void refreshCloudflareTokens() {
    routeGraph = RouteDialService.withCurrentCloudflareTokens(routeGraph);
  }

  /// Opens any key in this bundle that is stored encrypted.
  ///
  /// Not in the constructor, for two reasons that point the same way: asking
  /// for a passphrase is a dialog and the constructor is synchronous, and the
  /// isolate this bundle is *for* has no screen to ask on. A key that is still
  /// locked when it crosses can only fail over there, with nothing to say why.
  ///
  /// Awaited once, where the transfer starts. A key already opened this run
  /// costs nothing here.
  Future<void> unlockKeys({DialCancel? cancel}) async {
    if (cancel?.isCancelled == true) return;
    if (tailscaleAccountIds.isNotEmpty) {
      tailscaleStateRoot ??= await TailscaleManager.shared.stateRootDir();
      if (cancel?.isCancelled == true) return;
    }
    final keys = privateKeysByKeyId;
    if (keys == null) return;
    final total = keys.keys.where(primaryKeyRefs.contains).length;
    final hasFallback = primaryHasFallback;
    final removedRefs = <String>{};
    Object? lastUnlockError;
    for (final ref in keys.keys.toList()) {
      if (cancel?.isCancelled == true) return;
      final pem = keys[ref]!;
      if (!PrivateKeyUnlock.isLocked(pem)) continue;
      final isPrimaryKey = primaryKeyRefs.contains(ref);
      try {
        keys[ref] = await PrivateKeyUnlock.open(
          pem,
          cacheKey: ref,
          keyName: privateKeyDisplayName(ref),
          // Secondary fallback routes' encrypted keys reuse cached/vault
          // passphrases without interrupting transfer startup with prompts for
          // routes that may never be tried.
          unattended: isPrimaryKey ? null : NonInteractiveSsh(),
          cancel: cancel,
        );
      } on SshInteractionRequired {
        // Uncached encrypted key on a secondary route: leave it out so the
        // isolate skips it without failing primary transfer startup.
        keys.remove(ref);
        removedRefs.add(ref);
      } on SSHErr catch (e, s) {
        if (PrivateKeyUnlock.isCancelled(e) ||
            (singleEnabledSshRoute &&
                isPrimaryKey &&
                total == 1 &&
                !hasFallback)) {
          rethrow;
        }
        if (isPrimaryKey) lastUnlockError ??= e;
        keys.remove(ref);
        removedRefs.add(ref);
        Loggers.app.warning(
          'Skipping locked transfer SSH key ${privateKeyDisplayName(ref)}',
          e,
          s,
        );
      }
    }
    if (cancel?.isCancelled == true) return;
    if (removedRefs.isNotEmpty) {
      final g = routeGraph;
      routeGraph = g.copyWith(
        privateKeys: {
          for (final e in g.privateKeys.entries)
            if (!removedRefs.contains(route.SshCredential.keyRefForId(e.key)))
              e.key: e.value,
        },
      );
    }
    final remainingPrimaryKeys = keys.keys.where(primaryKeyRefs.contains).length;
    if (singleEnabledSshRoute &&
        remainingPrimaryKeys == 0 &&
        !hasFallback &&
        lastUnlockError != null) {
      throw lastUnlockError;
    }
  }
}
