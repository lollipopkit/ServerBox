import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/route/route_query.dart';
import 'package:server_box/data/model/server/host_cert_authority.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';

/// One end of a transfer: somewhere files live, and a path in it.
///
/// Serializable, because a transfer runs in an isolate and a live `SSHClient`
/// does not cross one. What travels is everything needed to *build* the
/// backend on the other side, which is why [SshFileRef] carries a whole
/// credential bundle rather than a connection.
///
/// The counterpart of `FileBackend`: that one is a connection somebody already
/// has, this one is a description of how to get it.
sealed class FileRef {
  const FileRef();

  String get path;

  /// The last component. What a transfer list calls the job.
  String get name {
    final trimmed = this is LocalFileRef
        ? normalizeLocalPath(path)
        : _trimPosixTrailing(path);
    // The root has no last component but is still somewhere; without this it
    // would name itself the empty string.
    if (trimmed == '/') return '/';
    final slash = trimmed.lastIndexOf('/');
    return slash < 0 ? trimmed : trimmed.substring(slash + 1);
  }

  /// A path inside this one, for naming a destination after its source.
  FileRef child(String name);

  /// The server it is on, or null for this device.
  String? get serverId => switch (this) {
    LocalFileRef(:final guardServerId) => guardServerId,
    SshFileRef(:final spi) || MonitorFileRef(:final spi) => spi.id,
  };
}

/// This device.
final class LocalFileRef extends FileRef {
  const LocalFileRef(this.path, {this.guardServerId});

  @override
  final String path;

  /// Server ID when this local path is accessed via a configured local server
  /// (`Spi`), so `file-delete` guards apply uniformly to Delete, Replace, and
  /// Move without affecting filesystem path equality.
  final String? guardServerId;

  /// Normalized path for equality and [child]: on Windows, `\` is folded to `/`
  /// so a ref built with `Pfs.seperator` and one built by [child] (`/`) read as
  /// the same place; on POSIX, `\` is a valid filename character and stays
  /// unchanged.
  String get _normalizedPath => normalizeLocalPath(path);

  @override
  LocalFileRef child(String name) {
    final dir = _normalizedPath;
    return LocalFileRef(
      dir.endsWith('/') ? '$dir$name' : '$dir/$name',
      guardServerId: guardServerId,
    );
  }

  /// The directory it is in, whichever separator [path] is written with.
  String get parentPath => splitFilePath(_normalizedPath).$1;

  @override
  bool operator ==(Object other) =>
      other is LocalFileRef && other._normalizedPath == _normalizedPath;

  @override
  int get hashCode => Object.hash(LocalFileRef, _normalizedPath);

  @override
  String toString() => 'LocalFileRef($path)';
}

/// A local path as it compares: on Windows `\` is folded to `/`, while on
/// POSIX platforms `\` is preserved as a literal filename character. Duplicate
/// `/` are collapsed and trailing `/` stripped — except the root `/`.
@visibleForTesting
String normalizeLocalPath(String path, {bool? windows}) {
  var out = (windows ?? isWindows) ? path.replaceAll(r'\', '/') : path;
  while (out.contains('//')) {
    out = out.replaceAll('//', '/');
  }
  if (out.length > 1 && out.endsWith('/')) {
    out = out.substring(0, out.length - 1);
  }
  return out;
}

String _trimPosixTrailing(String dir) {
  var base = dir;
  while (base.length > 1 && base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  return base;
}

String _joinPosixChild(String dir, String name) {
  final base = _trimPosixTrailing(dir);
  return base.endsWith('/') ? '$base$name' : '$base/$name';
}

/// A server, over its SSH connection.
///
/// Which protocol runs on top of that connection — SFTP or `scp` — is the
/// server's own answer and travels inside [creds], so this is one kind of end
/// and not two. A transfer that had to be told is a transfer that could be told
/// something the server disagrees with.
final class SshFileRef extends FileRef {
  const SshFileRef({required this.creds, required this.path});

  final SshTransferCreds creds;

  @override
  final String path;

  Spi get spi => creds.spi;

  /// What this server said it speaks. SFTP for a server carrying no SSH
  /// credential at all, which cannot happen for a ref that exists — the
  /// fallback is there so callers need no `?`.
  SshFileTransport get transport =>
      spi.sshUsage?.fileTransport ?? SshFileTransport.sftp;

  /// Always `/`: the far side is a Linux-like system, whatever this device is.
  /// A root (`/`) joining a name is the name inside the root, not a doubled
  /// slash — same answer `BrowsePath.join` gives a browser.
  @override
  SshFileRef child(String name) =>
      SshFileRef(creds: creds, path: _joinPosixChild(path, name));

  // Compare the full [Spi] plus the captured route endpoint key, not just the
  // server id: a queued transfer names where it is going, and an id outlives
  // an edit that moved a route's host, hop, or credential somewhere else.
  @override
  bool operator ==(Object other) =>
      other is SshFileRef &&
      other.path == path &&
      other.spi == spi &&
      other.creds.routeGraph.endpointKey == creds.routeGraph.endpointKey;

  @override
  int get hashCode =>
      Object.hash(SshFileRef, spi, path, creds.routeGraph.endpointKey);

  @override
  String toString() => 'SshFileRef(${spi.id}:$path)';
}

/// Prepared Tailscale credentials and state root carried across isolates for
/// [MonitorFileRef] transfers.
final class MonitorTransferTailscale {
  MonitorTransferTailscale({required this.account, this.stateRoot});

  final TailscaleAccount account;
  String? stateRoot;
}

/// Mutable isolate-preparation holder for [MonitorFileRef] (e.g. Tailscale
/// state root and unlocked SSH jump keys resolved on the main isolate before
/// crossing to a worker).
final class MonitorTransferState {
  MonitorTransferState({
    this.tailscaleStateRoot,
    this.privateKeysByKeyId,
    this.preparedRouteGraph,
  });

  String? tailscaleStateRoot;
  Map<String, String>? privateKeysByKeyId;
  RouteGraph? preparedRouteGraph;
}

/// Tailscale account IDs referenced by enabled routes in [graph] whose
/// destination matches [kind] (optionally restricted to [onlyNodeId]).
Set<String> tailscaleAccountIdsForRouteKind(
  RouteGraph graph,
  NodeKind kind, {
  String? onlyNodeId,
}) => RouteQuery.tailscaleAccountIdsForRouteKind(
  graph,
  kind,
  onlyNodeId: onlyNodeId,
);

/// A server, through its `monitor` agent's file API.
final class MonitorFileRef extends FileRef {
  MonitorFileRef({
    required this.spi,
    required this.path,
    required this.routeGraph,
    this.dialMode,
    this.tailscale,
    this.hostCertAuthorities = const [],
    this.pinnedNodeId,
    MonitorTransferState? transferState,
  }) : transferState = transferState ?? MonitorTransferState();

  final Spi spi;

  /// Self-contained route snapshot for worker-isolate dialing via
  /// `RouteDialService.dialGraph`.
  final RouteGraph routeGraph;

  /// Resolved dial mode captured on the main isolate.
  final DialMode? dialMode;

  final MonitorTransferTailscale? tailscale;
  final List<HostCertAuthority> hostCertAuthorities;

  /// When non-null, binds this transfer endpoint to a specific Monitor route
  /// node (e.g. the node approved during replacement preflight).
  final String? pinnedNodeId;

  final MonitorTransferState transferState;

  String? get tailscaleStateRoot =>
      transferState.tailscaleStateRoot ?? tailscale?.stateRoot;

  Map<String, String>? get privateKeysByKeyId =>
      transferState.privateKeysByKeyId;

  RouteGraph get effectiveRouteGraph =>
      transferState.preparedRouteGraph ?? routeGraph;

  /// All Tailscale account IDs referenced by this ref's Monitor routes.
  Set<String> get tailscaleAccountIds => tailscaleAccountIdsForRouteKind(
    routeGraph,
    NodeKind.monitor,
    onlyNodeId: pinnedNodeId,
  );

  @override
  final String path;

  /// Returns a copy of this ref bound to [nodeId] while preserving the
  /// captured [routeGraph] snapshot (or replacing it with [routeGraph] if
  /// supplied), so approval/transfer pinning never silently reloads live
  /// store edits made after the answering node was inspected.
  MonitorFileRef withPinnedNode(String nodeId, {RouteGraph? routeGraph}) {
    final effectiveGraph = routeGraph ?? this.routeGraph;
    final graphChanged =
        routeGraph != null && !identical(routeGraph, this.routeGraph);
    final tsIds = tailscaleAccountIdsForRouteKind(
      effectiveGraph,
      NodeKind.monitor,
      onlyNodeId: nodeId,
    );
    final tsAccount = tsIds.isEmpty
        ? null
        : effectiveGraph.tailscaleAccounts[tsIds.first];
    final pinnedTs = tsAccount == null
        ? null
        : MonitorTransferTailscale(
            account: tsAccount,
            stateRoot: tailscaleStateRoot,
          );
    final nextState = graphChanged
        ? MonitorTransferState(tailscaleStateRoot: tailscaleStateRoot)
        : transferState;
    return MonitorFileRef(
      spi: spi,
      path: path,
      routeGraph: effectiveGraph,
      dialMode: dialMode,
      tailscale: pinnedTs,
      hostCertAuthorities: hostCertAuthorities,
      pinnedNodeId: nodeId,
      transferState: nextState,
    );
  }

  /// Always `/`: the agent describes a POSIX-shaped filesystem whatever it is
  /// running on. A root (`/`) joining a name is the name inside the root, not
  /// a doubled slash — same answer `BrowsePath.join` gives a browser.
  @override
  MonitorFileRef child(String name) => MonitorFileRef(
    spi: spi,
    path: _joinPosixChild(path, name),
    routeGraph: routeGraph,
    dialMode: dialMode,
    tailscale: tailscale,
    hostCertAuthorities: hostCertAuthorities,
    pinnedNodeId: pinnedNodeId,
    transferState: transferState,
  );

  @override
  bool operator ==(Object other) =>
      other is MonitorFileRef &&
      other.path == path &&
      other.spi == spi &&
      other.pinnedNodeId == pinnedNodeId &&
      other.routeGraph.endpointKey == routeGraph.endpointKey;

  @override
  int get hashCode => Object.hash(
    MonitorFileRef,
    spi,
    path,
    pinnedNodeId,
    routeGraph.endpointKey,
  );

  @override
  String toString() => 'MonitorFileRef(${spi.id}:$path)';
}

/// Everything needed to open an SSH connection somewhere else.
///
/// Built on the main isolate via `TransferRefs.sshCredsForServer` and sent
/// across to background transfer isolates that have no access to stores.
class SshTransferCreds {
  SshTransferCreds({
    required this.spi,
    required this.routeGraph,
    this.dialMode,
    this.tailscaleStateRoot,
    this.privateKeysByKeyId,
    this.hostCertAuthorities,
    this.primaryKeyRefs = const {},
    this.primaryHasFallback = false,
    this.singleEnabledSshRoute = true,
  });

  final Spi spi;
  String? tailscaleStateRoot;
  Map<String, String>? privateKeysByKeyId;

  List<HostCertAuthority>? hostCertAuthorities;

  /// Self-contained route snapshot for isolate dialing via `RouteDialService.dialGraph`.
  RouteGraph routeGraph;

  /// Resolved dial mode captured on the main isolate (where `SettingStore` lives).
  DialMode? dialMode;

  final Set<String> primaryKeyRefs;
  final bool primaryHasFallback;
  final bool singleEnabledSshRoute;

  /// All Tailscale account IDs referenced by this SSH transfer's enabled SSH
  /// routes.
  Set<String> get tailscaleAccountIds =>
      tailscaleAccountIdsForRouteKind(routeGraph, NodeKind.ssh);
}
