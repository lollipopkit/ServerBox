import 'package:server_box/data/store/connection_stats.dart';
import 'package:server_box/data/store/store_hooks.dart';
import 'package:server_box/data/store/store_reload.dart';
import 'package:server_box/data/store/stores.dart';

export 'package:server_box/data/store/store_reload.dart'
    show StoreBeforeSnapshot;

/// Stores that may be invalidated after a backup restore or incoming log sync.
enum InvalidatedStore {
  servers,
  serverOrder,
  routeCredentials,
  nodes,
  keys,
  tailscaleAccounts,
  bmcCredentials,
  bmcTargets,
  snippets,
  portForwards,
  remoteDesktops,
  containers,
}

/// Post-commit store cache invalidation, SSH key cache clearing, and provider
/// reload shared by backup restore and incoming log sync.
abstract final class StoreInvalidation {
  static void after(
    Set<InvalidatedStore> invalidated, {
    StoreBeforeSnapshot? before,
    bool fromSync = false,
    bool cascadeServerDependents = true,
  }) {
    final servers = invalidated.contains(InvalidatedStore.servers);
    final serverOrder = invalidated.contains(InvalidatedStore.serverOrder);
    final routeCredentials = invalidated.contains(
      InvalidatedStore.routeCredentials,
    );
    final nodes = invalidated.contains(InvalidatedStore.nodes);
    final keys = invalidated.contains(InvalidatedStore.keys);
    final tailscale = invalidated.contains(InvalidatedStore.tailscaleAccounts);
    final bmcCredentials = invalidated.contains(
      InvalidatedStore.bmcCredentials,
    );
    final bmcTargets = invalidated.contains(InvalidatedStore.bmcTargets);
    final snippets = invalidated.contains(InvalidatedStore.snippets);
    final portForwards = invalidated.contains(InvalidatedStore.portForwards);
    final remoteDesktops = invalidated.contains(
      InvalidatedStore.remoteDesktops,
    );
    final containers = invalidated.contains(InvalidatedStore.containers);

    if (keys) {
      Stores.key.invalidate(fromSync: fromSync);
      if (!routeCredentials && !servers) {
        Stores.credential.invalidate(fromSync: fromSync);
      }
      final keysBefore = before?.keys;
      StoreHooks.onKeysInvalidated?.call(
        keysBefore: keysBefore,
        keysAfter: keysBefore == null
            ? null
            : Stores.key.fetch().map((e) => e.key),
      );
    }
    if (routeCredentials) Stores.credential.invalidate(fromSync: fromSync);
    if (nodes) Stores.node.invalidate(fromSync: fromSync);
    if (tailscale) Stores.tailscaleAccount.invalidate(fromSync: fromSync);
    if (bmcCredentials) Stores.bmcCredential.invalidate(fromSync: fromSync);
    final cascadedDependents = servers && cascadeServerDependents;
    if (servers) {
      Stores.server.invalidate(fromSync: fromSync);
      if (!routeCredentials) Stores.credential.invalidate(fromSync: fromSync);
      if (!nodes) Stores.node.invalidate(fromSync: fromSync);
      if (cascadedDependents) {
        // A server delete cascades or unlinks these rows even when their own
        // pass had no separate write.
        Stores.portForward.invalidate(fromSync: fromSync);
        Stores.remoteDesktop.invalidate(fromSync: fromSync);
        Stores.snippet.invalidate(fromSync: fromSync);
        Stores.pve.invalidate();
        Stores.bmcTarget.invalidate(fromSync: fromSync);
        Stores.serverDist.invalidate();
        ConnectionStatsStore.invalidateCache();
      }
    } else if (keys || tailscale || routeCredentials || nodes) {
      Stores.server.invalidate(fromSync: fromSync);
    }
    if ((bmcTargets || bmcCredentials) && !cascadedDependents) {
      Stores.bmcTarget.invalidate(fromSync: fromSync);
    }
    if (snippets && !cascadedDependents) {
      Stores.snippet.invalidate(fromSync: fromSync);
    }
    if (portForwards && !cascadedDependents) {
      Stores.portForward.invalidate(fromSync: fromSync);
    }
    if (remoteDesktops && !cascadedDependents) {
      Stores.remoteDesktop.invalidate(fromSync: fromSync);
    }

    StoreReload.after(
      {
        if (servers || keys || tailscale || routeCredentials || nodes)
          ReloadedStore.servers,
        if (serverOrder) ReloadedStore.serverOrder,
        if (routeCredentials || servers || keys) ReloadedStore.credentials,
        if (nodes || servers || tailscale) ReloadedStore.nodes,
        if (keys) ReloadedStore.keys,
        if (tailscale) ReloadedStore.tailscaleAccounts,
        if (bmcCredentials) ReloadedStore.bmcCredentials,
        if (bmcTargets || (servers && cascadeServerDependents) || bmcCredentials)
          ReloadedStore.bmcTargets,
        if (containers) ReloadedStore.containers,
      },
      before: before,
      serverRecordsRewritten: servers || keys || tailscale,
    );
  }
}
