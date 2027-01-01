import 'dart:convert';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/theme.dart'
    show ThemeBackup, ThemeBlobStore, ThemeRestoreReport;
import 'package:flutter/foundation.dart' show compute;
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/sync/backup_common.dart';
import 'package:server_box/core/sync/backup_identity_planner.dart';
import 'package:server_box/core/sync/backup_kv_merge.dart';
import 'package:server_box/core/sync/backup_remappers.dart';
import 'package:server_box/core/sync/backup_v1_restore.dart';
import 'package:server_box/core/sync/category.dart';
import 'package:server_box/core/sync/lkc.dart';
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/res/misc.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/migrations/all.dart';
import 'package:server_box/data/store/migrations/m030_pve_virt.dart';
import 'package:server_box/data/store/migrations/m043_bmc_target.dart';
import 'package:server_box/data/store/migrations/m052_server_routes.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/store_invalidation.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/sync_records.dart';

export 'package:server_box/core/sync/backup_v1_restore.dart'
    show BackupV1Restore;

/// Adapts a decoded [BackupPayload] DTO to fl_lib's [Mergeable].
final class MergeableBackup implements Mergeable {
  const MergeableBackup(this.payload);

  final BackupPayload payload;

  @override
  Future<void> merge({bool force = false}) => switch (payload) {
    final BackupV2 v2 => v2.merge(force: force),
    final BackupV1 v1 => v1.merge(force: force),
  };
}

/// Snapshot export and store-loading orchestration for [BackupV2].
abstract final class BackupArchive {
  /// [only]: the categories carried beside the records every backup holds;
  /// all when null. [blobs]: where theme packages are kept apart, when the
  /// backup goes where they can be (LK Cloud).
  static Future<BackupV2> loadFromStore({
    Set<SyncCategory>? only,
    ThemeBlobStore? blobs,
  }) async {
    final categories = only ?? SyncCategory.values.toSet();
    final includeSettings = categories.contains(SyncCategory.settings);
    final includePlugins = categories.contains(SyncCategory.plugins);
    return BackupV2(
      version: BackupV2.formatVer,
      date: DateTimeX.timestamp,
      spis: Stores.server.getAllMap(),
      snippets: Stores.snippet.getAllMap(),
      keys: Stores.key.getAllMap(),
      credentials: Stores.credential.getAllMap(),
      nodes: Stores.node.getAllMap(),
      tailscaleAccounts: Stores.tailscaleAccount.getAllMap(),
      bmcCredentials: Stores.bmcCredential.getAllMap(),
      bmcTargets: Stores.bmcTarget.getAllMap(),
      portForwards: Stores.portForward.getAllMap(),
      remoteDesktopProfiles: Stores.remoteDesktop.getAllMap(),
      container: Stores.container.getAllMap(),
      pve: Stores.pve.getAllMap(),
      history: snapshotBackupStore(Stores.history),
      settings: includeSettings ? snapshotBackupStore(Stores.setting) : const {},
      themes: includeSettings ? await exportBackupThemes(blobs) : const {},
      stores: {
        for (final MapEntry(key: name, value: store) in syncedKvStores.entries)
          if (syncCategoryCoversKvStore(categories, name))
            name: snapshotBackupStore(store),
      },
      plugins: includePlugins ? await PluginBackup.exportSnapshot() : const {},
    );
  }

  /// [only] and [blobs] as [loadFromStore]; what [only] leaves out is
  /// taken from [carry] when given ([BackupV2Restore.carrying]). Never
  /// written unsealed: it holds private keys and credentials. Written to
  /// [dir], the documents folder unless given.
  static Future<String> backup(
    String? name,
    BackupSeal seal, {
    Set<SyncCategory>? only,
    ThemeBlobStore? blobs,
    BackupV2? carry,
    String? dir,
  }) async {
    var bak = await loadFromStore(only: only, blobs: blobs);
    if (carry != null && only != null) bak = bak.carrying(carry, only);
    final plain = await compute(
      encodeBackupArchive,
      (
        jsonTree: BackupV2.toJsonValue(bak.toJson()),
        compress: true,
      ),
    );
    final Uint8List bytes = switch (seal) {
      SealToKey(:final key) => await key.seal(plain: plain),
      SealWithPassword(:final password) =>
        utf8.encode(await AgeCryptor.encrypt(plain, password)),
    };

    final path = (dir ?? Paths.doc).joinPath(
      name ??
          switch (seal) {
            SealToKey() => Miscs.bakFileName,
            SealWithPassword() => Miscs.exportBakFileName,
          },
    );
    await const LocalFileBackend().write(
      path,
      () => Stream.value(bytes),
      size: bytes.length,
    );
    return path;
  }
}

/// What [BackupArchive.backup] seals a file with.
sealed class BackupSeal {
  const BackupSeal();
}

/// The synced backup (`Miscs.bakFileName`): sealed to the remote's sync key.
final class SealToKey extends BackupSeal {
  const SealToKey(this.key);

  final SyncKeyHandle key;
}

/// An export (`Miscs.exportBakFileName`): age with the backup password,
/// which `age -d` opens.
final class SealWithPassword extends BackupSeal {
  SealWithPassword(this.password) {
    if (password.isEmpty) {
      throw ArgumentError.value(password, 'password', 'empty');
    }
  }

  final String password;
}

/// Restoring a [BackupV2] into this device's stores: one transaction for every
/// store, then the migrations the file predates, then the providers told.
extension BackupV2Restore on BackupV2 {
  Future<void> merge({bool force = false}) async {
    await restoreStores(force: force);
  }

  /// Whether this file was written by a build with `server_pve`, and so has
  /// a [pve] section that is the complete state.
  bool get carriesPveSection => version > PveVirtMigration.appliedAt;

  /// Whether this file was written by a build with standalone `bmc_target`.
  bool get carriesBmcTargetsSection => version > BmcTargetMigration.appliedAt;

  /// Whether this file was written by a build with route-based `credential`
  /// and `node` sections (schema v53+).
  ///
  /// Backups carrying legacy `sshProxies` without `nodes`/`credentials` are
  /// always lifted through the pre-v53 path even if their version header is
  /// `formatVer`.
  bool get carriesRoutesSection =>
      credentials.isNotEmpty ||
      nodes.isNotEmpty ||
      (version > ServerRoutesMigration.appliedAt && sshProxies.isEmpty);

  /// This backup holding only what [categories] cover beside the records
  /// every backup holds: what a device that leaves the rest out takes.
  BackupV2 only(Set<SyncCategory> categories) => _mix(categories, null);

  /// This backup with what [categories] leave out taken from [from] as it
  /// is: a device that leaves something out carries the others' on.
  BackupV2 carrying(BackupV2 from, Set<SyncCategory> categories) =>
      _mix(categories, from);

  BackupV2 _mix(Set<SyncCategory> categories, BackupV2? from) {
    final withSettings = categories.contains(SyncCategory.settings);
    final withPlugins = categories.contains(SyncCategory.plugins);
    return copyWith(
      settings: withSettings ? settings : from?.settings ?? const {},
      themes: withSettings ? themes : from?.themes ?? const {},
      plugins: withPlugins ? plugins : from?.plugins ?? const {},
      stores: {
        for (final e in stores.entries)
          if (syncCategoryCoversKvStore(categories, e.key)) e.key: e.value,
        if (from != null)
          for (final e in from.stores.entries)
            if (!syncCategoryCoversKvStore(categories, e.key)) e.key: e.value,
      },
    );
  }

  /// Whether this file lacks a record this device holds, or holds one older
  /// than this device's, a delete included — see `SyncIface.lacks`.
  bool lacksLocal({required Set<SyncCategory> categories}) {
    if (categories.contains(SyncCategory.plugins) &&
        PluginBackup.lacksLocal(plugins)) {
      return true;
    }
    return [
      // Each read only when the ones before found nothing, and the entity
      // stores without their records: the comparison reads ids and stamps.
      () => (Stores.server.stampsOnly, spis),
      () => (Stores.credential.stampsOnly, credentials),
      () => (Stores.node.stampsOnly, nodes),
      () => (Stores.snippet.stampsOnly, snippets),
      () => (Stores.key.stampsOnly, keys),
      () => (Stores.tailscaleAccount.stampsOnly, tailscaleAccounts),
      () => (Stores.bmcCredential.stampsOnly, bmcCredentials),
      () => (Stores.bmcTarget.stampsOnly, bmcTargets),
      () => (Stores.portForward.stampsOnly, portForwards),
      () => (Stores.remoteDesktop.stampsOnly, remoteDesktopProfiles),
      () => (snapshotBackupStore(Stores.history), history),
      if (categories.contains(SyncCategory.settings))
        () => (snapshotBackupStore(Stores.setting), settings),
      for (final MapEntry(key: name, value: store) in syncedKvStores.entries)
        if (syncCategoryCoversKvStore(categories, name))
          () => (snapshotBackupStore(store), _storeRows(name)),
    ].any((pair) {
      final (local, remote) = pair();
      return kvBackupLacks(local, remote);
    });
  }

  Map<String, Object?> _storeRows(String name) => switch (stores[name]) {
    final Map<String, Object?> rows => rows,
    final Map<Object?, Object?> rows => {
      for (final entry in rows.entries)
        if (entry.key case final String k) k: entry.value,
    },
    _ => const {},
  };

  /// [merge], answering what became of [themes]: which came back,
  /// and which could not — for a restore the user started to say so.
  Future<ThemeRestoreReport?> restoreStores({bool force = false}) async {
    validateRestorableTypedStores();
    backupV2Logger.info('Merging...');

    // Before the settings that select one: the network is not something to
    // hold the transaction open for, and a selection is only restored onto a
    // theme that is there.
    final themeReport = themes.isEmpty
        ? null
        : await ThemeBackup.restore(themes, blobs: LkcThemeBlobs.available);
    if (themeReport != null && themeReport.failed.isNotEmpty) {
      backupV2Logger.warning('Themes not restored: ${themeReport.failed}');
    }

    // Every store shares this SQLite connection. Keep the reference order, but
    // commit the whole restore as one unit so a later failure cannot leave the
    // earlier stores visible without it.
    final restored = planRestoredServerGraph(this, force: force);
    final before = StoreBeforeSnapshot(
      keys: [for (final k in Stores.key.fetch()) k.key],
      tailscaleAccounts: Stores.tailscaleAccount.fetch(),
      credentials: Stores.credential.fetch(),
      nodes: Stores.node.fetch(),
      pendingNodeVias: Stores.node.allPendingVias(),
      pendingNodeCreds: Stores.node.allPendingCreds(),
    );
    // A restore the user started ([force]) is their change, and syncs out; a
    // sync's merge is another device's, stamped as no device's
    // (`SyncRecorder.applying`).
    T asChanged<T>(T Function() write) =>
        force ? write() : SyncRecorder.applying(write);
    final changed = asChanged(
      () => runStoreTransaction(() {
        final keysChanged = Stores.key.merge(keys, force: force, notify: false);
        final credsChanged = Stores.bmcCredential.merge(
          bmcCredentials,
          force: force,
          notify: false,
        );
        final tailscale = _mergeTailscaleStage(restored, force: force);
        final routesAndServers = _mergeRoutesAndServersStage(
          restored,
          force: force,
        );
        final finalized = _finalizeRouteGraphStage(
          restored: restored,
          appliedServerIds: routesAndServers.appliedServerIds,
          deletedTailscaleIds: tailscale.deletedIds,
          force: force,
        );
        final dependents = _mergeServerDependentsStage(
          restored: restored,
          appliedServerIds: routesAndServers.appliedServerIds,
          resolvedTables: finalized.resolvedTables,
          force: force,
        );
        final kv = _mergeKvAndSettingsStage(
          serverIds: restored.serverIds,
          force: force,
        );
        return (
          keys: keysChanged,
          credentials:
              routesAndServers.credentialsChanged ||
              finalized.credentialsChanged,
          nodes: routesAndServers.nodesChanged || finalized.nodesChanged,
          tailscale: tailscale.changed,
          creds: credsChanged,
          servers:
              routesAndServers.serversChanged ||
              finalized.serversChanged ||
              dependents.serversChanged,
          snippets: dependents.snippetsChanged,
          forwards: dependents.forwardsChanged,
          remoteDesktops: dependents.remoteDesktopsChanged,
          bmcTargets: dependents.bmcTargetsChanged,
          container: dependents.containerChanged,
          history: kv.history,
          settings: kv.settings,
          stores: kv.stores,
        );
      }),
    );

    // Notifications and provider reloads happen only after the outer
    // transaction commits, so a failed restore leaves every store as it was.
    // The themes installed before it stay installed, selected by nothing.
    StoreInvalidation.after(
      {
        if (changed.servers) InvalidatedStore.servers,
        if (changed.settings.contains(Stores.setting.serverOrder.key))
          InvalidatedStore.serverOrder,
        if (changed.credentials) InvalidatedStore.routeCredentials,
        if (changed.nodes) InvalidatedStore.nodes,
        if (changed.keys) InvalidatedStore.keys,
        if (changed.tailscale) InvalidatedStore.tailscaleAccounts,
        if (changed.creds) InvalidatedStore.bmcCredentials,
        if (changed.bmcTargets) InvalidatedStore.bmcTargets,
        if (changed.snippets) InvalidatedStore.snippets,
        if (changed.forwards) InvalidatedStore.portForwards,
        if (changed.remoteDesktops) InvalidatedStore.remoteDesktops,
        if (changed.container) InvalidatedStore.containers,
      },
      before: before,
      fromSync: !force,
    );
    Stores.history.notifyKeys(changed.history);
    Stores.setting.notifyKeys(changed.settings);
    for (final MapEntry(key: store, value: keys) in changed.stores.entries) {
      store.notifyKeys(keys);
    }

    // After the settings: it points what they restored at this device's
    // installations, and falls back where a theme did not come back.
    if (themeReport != null) ThemeBackup.reselect(themeReport);

    // Restore plugin metadata and non-sensitive KV state (never permissions).
    if (plugins.isNotEmpty) {
      await PluginBackup.restoreSnapshot(
        plugins,
        force: force,
        serverIds: restored.serverIds,
      );
      PluginBackup.syncAfterBackupRestore(force: force);
    }

    backupV2Logger.info('Merge completed');
    return themeReport;
  }

  ({bool changed, Set<String> deletedIds}) _mergeTailscaleStage(
    RestoredServerGraph restored, {
    required bool force,
  }) {
    final tailscaleTsBefore = Stores.tailscaleAccount.timestamps;
    final parkedTailscales = releaseRenamedUniqueNames<TailscaleAccount>(
      restored.tailscaleAccounts,
      store: Stores.tailscaleAccount,
      idOf: (a) => a.id,
      nameOf: (a) => a.name,
      tmpPrefix: '__sb_ts_restore_tmp_',
      force: force,
    );
    final tailscaleChanged = Stores.tailscaleAccount.merge(
      restored.tailscaleAccounts,
      force: force,
      notify: false,
      // `planRestoredServerGraph` matched them, and every server reference with them.
      byName: false,
    );
    for (final MapEntry(key: id, value: tmpName) in parkedTailscales.entries) {
      final stuck = Stores.tailscaleAccount.db.select(
        'SELECT 1 FROM tailscale_account WHERE id = ? AND name = ?;',
        [id, tmpName],
      ).isNotEmpty;
      if (stuck) {
        throw StateError(
          'Tailscale restore aborted: parked account $id was not finalized',
        );
      }
    }
    final deletedTailscaleIds = winningDeletedIds(
      rawRecordsMap: tailscaleAccounts,
      restoredRecordsMap: restored.tailscaleAccounts,
      idRemap: restored.tailscaleIds,
      tsBefore: tailscaleTsBefore,
      tombstonedIds: Stores.tailscaleAccount.tombstonedIds,
      force: force,
    );
    return (changed: tailscaleChanged, deletedIds: deletedTailscaleIds);
  }

  ({
    bool credentialsChanged,
    bool nodesChanged,
    bool serversChanged,
    Set<String> appliedServerIds,
  })
  _mergeRoutesAndServersStage(
    RestoredServerGraph restored, {
    required bool force,
  }) {
    var routeCredsChanged = false;
    var nodesChanged = false;
    final appliedServerIds = <String>{};
    var serversChanged = false;

    if (carriesRoutesSection) {
      final promotedRouteNodeIds = {
        for (final entry in restored.routeNodes.entries)
          if (!isInternalStoreKey(entry.key) &&
              entry.value is Map &&
              (entry.value as Map)['ownerServerId'] == null)
            entry.key,
      };
      final promotedRouteCredentialIds = {
        for (final entry in restored.routeCredentials.entries)
          if (!isInternalStoreKey(entry.key) &&
              entry.value is Map &&
              (entry.value as Map)['ownerServerId'] == null)
            entry.key,
      };
      final hasLegacyServers = _hasLegacyServerRecords(restored.servers);
      serversChanged = hasLegacyServers
          ? Stores.server.mergeLegacy(
              restored.servers,
              force: force,
              notify: false,
              appliedIds: appliedServerIds,
              byName: false,
              promotedNodeIds: promotedRouteNodeIds,
              promotedCredentialIds: promotedRouteCredentialIds,
            )
          : Stores.server.merge(
              restored.servers,
              force: force,
              notify: false,
              appliedIds: appliedServerIds,
              byName: false,
              promotedNodeIds: promotedRouteNodeIds,
              promotedCredentialIds: promotedRouteCredentialIds,
            );
      final parkedCreds = parkSharedRouteNames(
        restored.routeCredentials,
        table: 'credential',
        tmpPrefix: '__sb_cred_restore_tmp_',
        scopedByKind: true,
        force: force,
      );
      routeCredsChanged = Stores.credential.merge(
        restored.routeCredentials,
        force: force,
        notify: false,
        byName: false,
      );
      assertNoParkedNamesLeft('credential', parkedCreds);

      final parkedNodes = parkSharedRouteNames(
        restored.routeNodes,
        table: 'node',
        tmpPrefix: '__sb_node_restore_tmp_',
        scopedByKind: false,
        force: force,
      );
      nodesChanged = Stores.node.merge(
        restored.routeNodes,
        force: force,
        notify: false,
        byName: false,
      );
      assertNoParkedNamesLeft('node', parkedNodes);
    } else {
      final proxyTsBefore = Stores.node.timestamps;
      if (restored.liftedProxyCreds.isNotEmpty) {
        routeCredsChanged = Stores.credential.merge(
          restored.liftedProxyCreds,
          force: force,
          notify: false,
          byName: false,
        );
      }
      if (restored.liftedProxyNodes.isNotEmpty) {
        final parkedProxies = releaseRenamedUniqueNames<Node>(
          restored.liftedProxyNodes,
          store: Stores.node,
          idOf: (n) => n.id,
          nameOf: (n) => n.name ?? '',
          isValid: (n) => n is ProxyNode && n.port >= 1 && n.port <= 65535,
          tmpPrefix: '__sb_proxy_restore_tmp_',
          force: force,
        );
        nodesChanged = Stores.node.merge(
          restored.liftedProxyNodes,
          force: force,
          notify: false,
          byName: false,
        );
        for (final MapEntry(key: id, value: tmpName) in parkedProxies.entries) {
          final stuck = Stores.node.db.select(
            'SELECT 1 FROM node WHERE id = ? AND name = ?;',
            [id, tmpName],
          ).isNotEmpty;
          if (stuck) {
            throw StateError(
              'SSH proxy restore aborted: parked node $id was not finalized',
            );
          }
        }
      }
      final deletedProxyIds = winningDeletedIds(
        rawRecordsMap: sshProxies,
        restoredRecordsMap: restored.liftedProxyNodes,
        idRemap: restored.proxyIds,
        tsBefore: proxyTsBefore,
        tombstonedIds: Stores.node.tombstonedIds,
        force: force,
      );
      serversChanged = Stores.server.mergeLegacy(
        restored.servers,
        force: force,
        notify: false,
        appliedIds: appliedServerIds,
        byName: false,
      );
      if (deletedProxyIds.isNotEmpty) {
        final db = SqliteDb.instance;
        for (final entry in PendingRefs.allNodeVias(db).entries) {
          if (deletedProxyIds.contains(entry.value)) {
            PendingRefs.clearNodeVia(db, entry.key);
            serversChanged = true;
          }
        }
      }
    }

    return (
      credentialsChanged: routeCredsChanged,
      nodesChanged: nodesChanged,
      serversChanged: serversChanged,
      appliedServerIds: appliedServerIds,
    );
  }

  ({
    Set<String> resolvedTables,
    bool serversChanged,
    bool nodesChanged,
    bool credentialsChanged,
  })
  _finalizeRouteGraphStage({
    required RestoredServerGraph restored,
    required Set<String> appliedServerIds,
    required Set<String> deletedTailscaleIds,
    required bool force,
  }) {
    var serversChanged = false;
    var nodesChanged = false;
    var routeCredsChanged = false;

    final resolvedTables = EntityRecords.resolvePendingRefs(
      extraNodeAliases: restored.proxyIds,
      extraTailscaleAliases: restored.tailscaleIds,
    );
    for (final table in resolvedTables) {
      Stores.syncedEntities[table]?.dropCache();
    }
    if (resolvedTables.contains(Stores.server.table)) {
      serversChanged = true;
    }
    if (resolvedTables.contains(Stores.node.table)) {
      nodesChanged = true;
    }
    if (resolvedTables.contains(Stores.credential.table)) {
      routeCredsChanged = true;
    }
    if (carriesRoutesSection && force && appliedServerIds.isNotEmpty) {
      final at = SyncClock.now();
      var cleanedNodes = false;
      var cleanedCreds = false;
      for (final sid in appliedServerIds) {
        final cleaned = Stores.server.cleanupOrphanedOwned(sid, at: at);
        if (cleaned.nodesChanged) cleanedNodes = true;
        if (cleaned.credentialsChanged) cleanedCreds = true;
      }
      if (cleanedNodes) {
        Stores.node.dropCache();
        Stores.server.dropCache();
        nodesChanged = true;
      }
      if (cleanedCreds) {
        Stores.credential.dropCache();
        Stores.server.dropCache();
        routeCredsChanged = true;
      }
    }
    final purgedTables = HeldRows.purgeUnreferenced(SqliteDb.instance);
    if (purgedTables.contains(Stores.server.table)) {
      Stores.server.dropCache();
      serversChanged = true;
    }
    if (purgedTables.contains(Stores.node.table)) {
      Stores.node.dropCache();
      nodesChanged = true;
    }
    if (purgedTables.contains(Stores.credential.table)) {
      Stores.credential.dropCache();
      routeCredsChanged = true;
    }
    if (deletedTailscaleIds.isNotEmpty) {
      Stores.server.dropCache();
    }

    return (
      resolvedTables: resolvedTables,
      serversChanged: serversChanged,
      nodesChanged: nodesChanged,
      credentialsChanged: routeCredsChanged,
    );
  }

  ({
    bool snippetsChanged,
    bool forwardsChanged,
    bool remoteDesktopsChanged,
    bool bmcTargetsChanged,
    bool containerChanged,
    bool serversChanged,
  })
  _mergeServerDependentsStage({
    required RestoredServerGraph restored,
    required Set<String> appliedServerIds,
    required Set<String> resolvedTables,
    required bool force,
  }) {
    final snippetsChanged =
        Stores.snippet.merge(
          snippetsWithRestoredServerIds(snippets, restored.serverIds),
          force: force,
          notify: false,
        ) ||
        resolvedTables.contains(Stores.snippet.table);
    final forwardsChanged =
        Stores.portForward.merge(
          portForwardsWithRestoredServerIds(portForwards, restored.serverIds),
          force: force,
          notify: false,
        ) ||
        resolvedTables.contains(Stores.portForward.table);
    final remoteDesktopsChanged =
        Stores.remoteDesktop.merge(
          remoteDesktopsWithRestoredServerIds(
            remoteDesktopProfiles,
            restored.serverIds,
          ),
          force: force,
          notify: false,
        ) ||
        resolvedTables.contains(Stores.remoteDesktop.table);
    final (:data, :liftedServerIds) = bmcTargetsToRestore(
      carriesBmcTargetsSection: carriesBmcTargetsSection,
      bmcTargets: bmcTargets,
      restoredServers: restored.servers,
      appliedServerIds: appliedServerIds,
      serverIds: restored.serverIds,
      credIds: restored.credIds,
    );
    var bmcTargetsChanged =
        (data != null &&
            Stores.bmcTarget.merge(
              data,
              force: force,
              notify: false,
            )) ||
        resolvedTables.contains(Stores.bmcTarget.table);
    // A forced restore from a pre-v44 backup speaks for every applied server:
    // any locally linked BMC for a server that had no BMC in that backup is
    // cleared, while standalone (unlinked) BMCs remain untouched.
    if (force && !carriesBmcTargetsSection && bmcTargets.isEmpty) {
      for (final serverId in appliedServerIds) {
        if (liftedServerIds.contains(serverId)) continue;
        final existing = Stores.bmcTarget.forServer(serverId);
        if (existing != null) {
          Stores.bmcTarget.deleteById(existing.id, notify: false);
          bmcTargetsChanged = true;
        }
      }
    }

    final restoredContainer = containerWithRestoredServerIds(
      container,
      restored.serverIds,
    );
    var containerChanged = false;
    var serversChanged = false;
    final containerIds = <String>{
      for (final key in restored.servers.keys)
        if (!isInternalStoreKey(key)) key,
      for (final key in restoredContainer.keys)
        if (!isInternalStoreKey(key)) key,
    };
    for (final serverId in containerIds) {
      // A container host is a child of its server and carries no timestamp
      // of its own — editing one stamps the parent. So the backup speaks for
      // it exactly where it spoke for the parent. Applied to every server
      // instead, this deleted a host configured here after the backup was
      // taken, on a server `merge` had just correctly decided to keep.
      if (!appliedServerIds.contains(serverId)) continue;
      if (Stores.container.restoreOne(
        serverId,
        restoredContainer[serverId] ?? const <String, Object?>{},
        notify: false,
      )) {
        containerChanged = true;
        serversChanged = true;
      }
    }

    // Same rule as the container host just above: a child of its server,
    // restored exactly where the server was — and only as far as the file
    // can speak for it, see [pveToRestore].
    final restoredPve = pveWithRestoredServerIds(pve, restored.serverIds);
    for (final serverId in containerIds.union(restoredPve.keys.toSet())) {
      if (!appliedServerIds.contains(serverId)) continue;
      final value = pveToRestore(
        serverId,
        restoredPve,
        carriesPveSection: carriesPveSection,
        force: force,
      );
      if (value == null) continue;
      if (Stores.pve.restoreOne(serverId, value, notify: false)) {
        serversChanged = true;
      }
    }

    return (
      snippetsChanged: snippetsChanged,
      forwardsChanged: forwardsChanged,
      remoteDesktopsChanged: remoteDesktopsChanged,
      bmcTargetsChanged: bmcTargetsChanged,
      containerChanged: containerChanged,
      serversChanged: serversChanged,
    );
  }

  ({
    Set<String> history,
    Set<String> settings,
    Map<SqliteStore, Set<String>> stores,
  })
  _mergeKvAndSettingsStage({
    required Map<String, String> serverIds,
    required bool force,
  }) {
    final historyNotifications = mergeSqliteStore(
      Stores.history,
      mergeDataForKvStore(
        Stores.history,
        historyWithRestoredServerIds(history, serverIds),
      ),
      force: force,
    );
    var effectiveSettings = settingsWithRestoredServerIds(
      settings,
      serverIds,
    );
    if (!carriesRoutesSection) {
      effectiveSettings = settingsWithRemappedKnownHosts(
        effectiveSettings,
        serverIds,
      );
    }
    final settingNotifications = effectiveSettings.isEmpty
        ? const <String>{}
        : mergeSqliteStore(
            Stores.setting,
            mergeDataForKvStore(Stores.setting, effectiveSettings),
            force: force,
          );
    final storeNotifications = <SqliteStore, Set<String>>{
      for (final MapEntry(key: name, value: store) in syncedKvStores.entries)
        // Not kept by a device that keeps none.
        if (stores.containsKey(name) &&
            (store != Stores.keyPassphrase ||
                Stores.setting.rememberKeyPassphrase.fetch()))
          store: mergeSqliteStore(
            store,
            mergeDataForKvStore(
              store,
              store == Stores.sudoPassword
                  ? remapStoreServerIds(_storeRows(name), serverIds)
                  : _storeRows(name),
            ),
            force: force,
          ),
    };
    // Restoring does not run the schema migrator. Convert legacy setting
    // shapes in version order before this transaction can commit, so a
    // failed conversion rolls the entire restore back with it.
    if (settings.isNotEmpty) {
      for (final step in restoreSettingsMigrationsFor(version)) {
        step.applySync();
      }
      if (Stores.setting.migrateLegacyServerSort()) {
        settingNotifications.add(Stores.setting.serverListSort.key);
      }
    }
    return (
      history: historyNotifications,
      settings: settingNotifications,
      stores: storeNotifications,
    );
  }
}

bool _hasLegacyServerRecords(Map<String, Object?> servers) {
  for (final entry in servers.entries) {
    if (isInternalStoreKey(entry.key)) continue;
    final raw = entry.value;
    if (raw is! Map) continue;
    final rawRoutes = raw['routes'];
    if (rawRoutes is List && rawRoutes.isNotEmpty) continue;
    try {
      final json = Map<String, dynamic>.from(raw);
      json.putIfAbsent('id', () => entry.key);
      if (LegacySpiData.fromJson(json).hasLegacyConnectionFields) {
        return true;
      }
    } catch (_) {
      // Conservatively route ambiguous/malformed entries through `mergeLegacy`,
      // which skips them instead of letting `merge` overwrite existing routes.
      return true;
    }
  }
  return false;
}
