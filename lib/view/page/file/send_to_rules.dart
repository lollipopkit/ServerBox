import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/core/route/hop_pool.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/server_capabilities.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/file/transfer_refs.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/server/single.dart';

/// Whether a server's files come from its agent rather than over SFTP.
///
/// `ServerFilePage` builds the browser and `send_to` chooses the transfer ref
/// with the same rule, so browsing and queueing a transfer agree on which
/// filesystem is addressed.
///
/// The transport the user put first decides, unless [activeTransport] reports
/// that the status poller has already failed over to the agent. When only one
/// of the two can serve files at all there is nothing to order: the agent alone
/// answers with its file API, and SSH alone with SFTP.
///
/// [granted] rather than `ServerCapabilities.files`: the capabilities of a
/// both-transports server are the union, and SFTP is files, so that question
/// answers true for every such server whatever the agent allows. What is being
/// asked here is whether the *agent* can serve them.
bool serverFilesUseAgent(
  Spi spi,
  MonitorAccess? granted, {
  ServerTransport? activeTransport,
}) {
  if (!SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor) ||
      granted?.ok != true) {
    return false;
  }
  if (activeTransport == ServerTransport.monitorHttp) return true;
  if (activeTransport == ServerTransport.ssh &&
      SpiRouteQuery.hasEnabledKind(spi, NodeKind.ssh)) {
    return false;
  }
  return SpiCapabilities.filesViaAgent(spi);
}

/// Whether [a] and [b] reach the same files the same way: the same server,
/// route topology, dial mode, and file transport.
bool sameFileEndpoint(Spi a, Spi b) =>
    a.id == b.id &&
    listEquals(a.routes, b.routes) &&
    a.dialMode == b.dialMode &&
    (a.sshUsage?.fileTransport ?? SshFileTransport.sftp) ==
        (b.sshUsage?.fileTransport ?? SshFileTransport.sftp);

/// Captures the full enabled route graph (destinations, upstream hops,
/// credentials, dial mode, and file transport) so in-place store edits that
/// leave `Spi.routes` IDs unchanged still invalidate browsers and stale
/// destination checks.
String fileEndpointRouteDigest(Spi spi) {
  final fileTransport = spi.sshUsage?.fileTransport.name ?? '';
  final monDigest = SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor)
      ? RouteDialService.monitorConfigDigest(spi)
      : '';
  final graph = RouteDialService.snapshotGraph(spi);
  final buf = StringBuffer()
    ..write(fileTransport)
    ..write('#')
    ..write(spi.dialMode?.name ?? '')
    ..write('#')
    ..write(monDigest);
  for (final r in graph.routes) {
    if (!r.enabled) continue;
    final dest = graph.nodes[r.nodeId];
    if (dest == null) {
      buf.write('|r:${r.nodeId}:missing');
      continue;
    }
    buf
      ..write('|r:${r.nodeId}:')
      ..write(
        jsonEncode(
          routeChainPayload(
            dest,
            nodesById: graph.nodes,
            credentialsById: graph.credentials,
            tailscaleAccountsById: graph.tailscaleAccounts,
            pendingNodeVias: graph.pendingNodeVias,
            pendingNodeCreds: graph.pendingNodeCreds,
          ),
        ),
      );
  }
  return buf.toString();
}

/// Pure validation of whether [source] can be copied or moved to [destination]
/// without clobbering itself or nesting a directory inside its own descendant.
bool canTransferEntry(
  FileRef source,
  FileRef destination, {
  required bool isDir,
}) {
  // Where the paths are on disk: a local path through a symlinked directory
  // names the same place as the one it points at.
  final from = _physical(source);
  final to = _physical(destination);
  if (to == from) return false;
  if (isDir && _isInside(to, from)) return false;
  // Replacing a directory that holds the source would remove the source.
  if (_isInside(from, to)) return false;
  return true;
}

/// [ref] with its parent directory resolved, for a path on this device; the
/// last component stays, since the entry itself may be a link being moved.
FileRef _physical(FileRef ref) {
  if (ref is! LocalFileRef) return ref;
  final (parent, name) = splitFilePath(ref.path.replaceAll(r'\', '/'));
  try {
    final dir = Directory(
      LocalFileBackend.nativePath(parent),
    ).resolveSymbolicLinksSync().replaceAll(r'\', '/');
    if (name.isEmpty) return LocalFileRef(dir);
    return LocalFileRef(dir.endsWith('/') ? '$dir$name' : '$dir/$name');
  } on FileSystemException {
    return ref;
  }
}

/// Whether [a] and [b] live on the same underlying filesystem: this device, or
/// one server over the same transport. How the server is reached (routes,
/// credentials) does not change whose filesystem it is, so containment checks
/// keep holding across such edits.
bool sameFileSystem(FileRef a, FileRef b) => switch ((a, b)) {
  (LocalFileRef(), LocalFileRef()) => true,
  (SshFileRef(spi: final x), SshFileRef(spi: final y)) => x == y,
  (
    MonitorFileRef(spi: final x, pinnedNodeId: final px),
    MonitorFileRef(spi: final y, pinnedNodeId: final py),
  ) =>
    x == y && px == py,
  _ => false,
};

/// Whether [inner] names somewhere at or under [outer], on the same filesystem.
///
/// Two refs on different ends are never inside one another however their paths
/// compare: `/etc` on this device and `/etc` on a server are two directories
/// that happen to be spelled the same.
bool _isInside(FileRef inner, FileRef outer) {
  if (!sameFileSystem(inner, outer)) return false;

  String normalize(String path) {
    final slashed = path.replaceAll(r'\', '/');
    return slashed.endsWith('/') && slashed.length > 1
        ? slashed.substring(0, slashed.length - 1)
        : slashed;
  }

  final parent = normalize(outer.path);
  final child = normalize(inner.path);
  if (child == parent) return true;
  // The separator matters: `/data2` is not inside `/data`.
  return child.startsWith(parent == '/' ? '/' : '$parent/');
}

/// How to name a path on [spi], by whichever way its files are reached.
///
/// One place, so the browser and the transfer engine cannot disagree about
/// what a server's files are — a file browsed over SFTP and then sent over the
/// agent's API would be two different filesystems on hosts where the roots do
/// not line up.
FileRef serverFileRef(WidgetRef ref, Spi spi, String path) {
  if (SpiRouteQuery.isLocalServer(spi)) {
    return LocalFileRef(path, guardServerId: spi.id);
  }
  final server = ref.read(serverProvider(spi.id));
  if (serverFilesUseAgent(
    spi,
    server.agentAccess,
    activeTransport: server.activeTransport,
  )) {
    return TransferRefs.monitorForServer(spi, path);
  }
  return server.capabilities.byteStream
      ? TransferRefs.sshForServer(spi, path)
      : TransferRefs.monitorForServer(spi, path);
}

/// Rewrites [destination] to use the transport represented by [template] while
/// keeping [destination.path].
FileRef applyResolvedTransport(FileRef destination, FileRef template) =>
    switch (template) {
      LocalFileRef() => destination,
      MonitorFileRef(
        :final spi,
        :final routeGraph,
        :final dialMode,
        :final tailscale,
        :final hostCertAuthorities,
        :final pinnedNodeId,
      ) =>
        MonitorFileRef(
          spi: spi,
          path: destination.path,
          routeGraph: routeGraph,
          dialMode: dialMode,
          tailscale: tailscale,
          hostCertAuthorities: hostCertAuthorities,
          pinnedNodeId: pinnedNodeId,
        ),
      SshFileRef(:final spi) => TransferRefs.sshForServer(spi, destination.path),
    };

/// Whether a server's files can be reached at all.
///
/// The same question the file tab asks before listing a server, asked here so
/// a destination that could never be written to is not offered.
///
/// Takes a [ref] because the answer is partly the agent's: a monitor server's
/// file API is a grant it reports on `/capabilities`, and building the
/// capabilities without it defaults every agent to "grants nothing" — which
/// silently hid every monitor-backed server from the picker, the rail and this
/// list, and made the file API unreachable from the app entirely.
bool canTransferTo(WidgetRef ref, Spi spi) => ref.watch(
  serverProvider(spi.id).select((state) => state.capabilities.files),
);
