import 'package:fl_lib/fl_lib.dart';
import 'package:meta/meta.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';

/// A store a restore or a sync rewrites, whose providers then read it again.
enum ReloadedStore {
  servers,
  serverOrder,
  credentials,
  nodes,
  keys,
  tailscaleAccounts,
  bmcCredentials,
  bmcTargets,
  containers,
}

/// Immutable pre-mutation store snapshots shared across log sync, backup
/// restore, invalidation, and provider reload so callers can diff removed
/// keys, Tailscale accounts, and route topology without active UI handles.
@immutable
final class StoreBeforeSnapshot {
  const StoreBeforeSnapshot({
    this.keys,
    this.tailscaleAccounts,
    this.credentials,
    this.nodes,
    this.pendingNodeVias,
    this.pendingNodeCreds,
  });

  final List<String>? keys;
  final List<TailscaleAccount>? tailscaleAccounts;
  final List<route.Credential>? credentials;
  final List<Node>? nodes;
  final Map<String, String>? pendingNodeVias;
  final Map<String, String>? pendingNodeCreds;
}

/// Tells whoever reads the stores a restore or a sync just rewrote to read
/// them again.
///
/// Said by the layer that wrote them; done by the providers, which install
/// [reload] at start (`installStoreReload`), so a store never imports them.
abstract final class StoreReload {
  static void Function(
    Set<ReloadedStore> rewritten, {
    StoreBeforeSnapshot? before,
    bool serverRecordsRewritten,
  })?
  reload;

  static void after(
    Set<ReloadedStore> rewritten, {
    StoreBeforeSnapshot? before,
    bool serverRecordsRewritten = true,
  }) {
    if (rewritten.isEmpty) return;
    final reload = StoreReload.reload;
    if (reload == null) {
      Loggers.app.warning(
        'Stores rewritten before installStoreReload: $rewritten',
      );
      return;
    }
    reload(
      rewritten,
      before: before,
      serverRecordsRewritten: serverRecordsRewritten,
    );
  }
}
