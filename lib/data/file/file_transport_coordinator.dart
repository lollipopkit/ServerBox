import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/core/route/hop_pool.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/server_capabilities.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/file/backend/monitor.dart';
import 'package:server_box/data/file/backend/sftp_timeout.dart';
import 'package:server_box/data/file/backend/ssh.dart';
import 'package:server_box/data/file/transfer_refs.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/capabilities.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/stores.dart';

/// Resolved browsing route for a server's file view.
enum FileBrowserRoute { local, monitor, sftp, probing, unavailable }

/// Current route decision plus whether initial open/list failures may fail over
/// to the alternate transport.
typedef FileBrowserResolution = ({
  FileBrowserRoute route,
  int gen,
  bool allowSftpFallback,
  bool allowMonitorFallback,
});

/// Snapshot of a server's live state needed by [FileTransportCoordinator].
typedef FileServerSnapshot = ({
  Spi spi,
  MonitorAccess? agentAccess,
  ServerTransport? activeTransport,
  String? activeRouteNodeId,
  ServerCapabilities capabilities,
});

/// Outcome of probing a Monitor agent's capabilities for file operations.
typedef MonitorFileProbeResult = ({
  MonitorCapabilities? caps,
  String? nodeId,
  RouteGraph? graph,
  Object? error,
});

/// Probes a Monitor agent's capabilities along with its winning route node and
/// frozen route graph snapshot.
typedef MonitorCapabilitiesWithNodeProbe =
    Future<({MonitorCapabilities caps, String? nodeId, RouteGraph? graph})>
    Function(Spi spi, {String? preferNodeId, String? onlyNodeId});

/// Opens an [SSHClient] for [spi].
typedef SshFileClientOpener = Future<SSHClient> Function(Spi spi);

/// Opens an SSH-backed [FileBackend] (SFTP or SCP) on an established [client].
typedef SshFileBackendOpener =
    Future<FileBackend> Function(
      SSHClient client, {
      required SshFileTransport transport,
      required Duration timeout,
    });

/// Constructs a Monitor-backed [FileBackend] for [ref].
typedef MonitorFileBackendOpener = FileBackend Function(MonitorFileRef ref);

/// The server a destination names was edited to point somewhere else after
/// the ref was built: what is checked here and what the transfer would reach
/// are no longer the same machine.
final class StaleDestinationException implements Exception {
  const StaleDestinationException(this.name);

  final String name;

  @override
  String toString() => 'Destination changed: $name';
}

/// Whether [error] indicates the Monitor transport itself cannot serve files
/// (unreachable, auth failure, access refused) rather than a path-level error
/// such as `forbidden` (which offers reachable root chips) or `notFound`.
bool isMonitorFileTransportFailure(Object error) {
  if (isTransportFailoverBlocked(error)) return false;
  return switch (error) {
    MonitorHttpErr(:final type) => switch (type) {
      MonitorHttpErrType.net ||
      MonitorHttpErrType.loginFailed ||
      MonitorHttpErrType.auth ||
      MonitorHttpErrType.invalidResponse ||
      MonitorHttpErrType.notGranted ||
      MonitorHttpErrType.agentTooOld ||
      MonitorHttpErrType.clientTooOld ||
      MonitorHttpErrType.unknown => true,
      MonitorHttpErrType.certUnconfirmed ||
      MonitorHttpErrType.certChanged ||
      MonitorHttpErrType.cancelled ||
      MonitorHttpErrType.forbidden ||
      MonitorHttpErrType.reauth ||
      MonitorHttpErrType.conflict ||
      MonitorHttpErrType.modified ||
      MonitorHttpErrType.notFound ||
      MonitorHttpErrType.badRequest ||
      MonitorHttpErrType.sudoRefused ||
      MonitorHttpErrType.targetUnreachable ||
      MonitorHttpErrType.relayForbidden => false,
    },
    _ => false,
  };
}

/// Whether [a] and [b] reach the same files the same way: the same server,
/// route topology, dial mode, and file transport.
bool isSameFileEndpoint(Spi a, Spi b) =>
    a.id == b.id &&
    listEquals(a.routes, b.routes) &&
    a.dialMode == b.dialMode &&
    (a.sshUsage?.fileTransport ?? SshFileTransport.sftp) ==
        (b.sshUsage?.fileTransport ?? SshFileTransport.sftp);

/// Captures the full enabled route graph (destinations, upstream hops,
/// credentials, dial mode, and file transport) so in-place store edits that
/// leave `Spi.routes` IDs unchanged still invalidate browsers and stale
/// destination checks.
String computeFileEndpointRouteDigest(Spi spi) {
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

/// Verifies [file]'s captured Monitor route snapshot still matches [current]'s
/// live route graph before probing, so an in-place node edit made between
/// picking and opening never silently probes a different agent.
void verifyMonitorSnapshotRoutes(Spi current, MonitorFileRef file) {
  final capturedGraph = file.effectiveRouteGraph;
  final liveGraph = RouteDialService.snapshotGraph(current);
  final pinnedNodeId = file.pinnedNodeId;
  if (pinnedNodeId != null) {
    final capturedSig = RouteDialService.routeChainSignatureFor(
      capturedGraph,
      pinnedNodeId,
    );
    final liveSig = RouteDialService.routeChainSignatureFor(
      liveGraph,
      pinnedNodeId,
    );
    if (capturedSig == null || capturedSig != liveSig) {
      throw StaleDestinationException(file.spi.name);
    }
    return;
  }
  List<String> signaturesOf(RouteGraph graph) => [
    for (final r in graph.routes)
      if (r.enabled && graph.nodes[r.nodeId] is MonitorNode)
        '${r.nodeId}:${RouteDialService.routeChainSignatureFor(graph, r.nodeId)}',
  ];
  if (!listEquals(signaturesOf(capturedGraph), signaturesOf(liveGraph))) {
    throw StaleDestinationException(file.spi.name);
  }
}

Future<({MonitorCapabilities caps, String? nodeId, RouteGraph? graph})>
_defaultProbeMonitorCapabilities(
  Spi spi, {
  String? preferNodeId,
  String? onlyNodeId,
}) => RouteDialService.probeMonitorCapabilitiesWithNode(
  spi,
  preferNodeId: preferNodeId,
  onlyNodeId: onlyNodeId,
);

Future<FileBackend> _defaultOpenSshBackend(
  SSHClient client, {
  required SshFileTransport transport,
  required Duration timeout,
}) => openSshFileBackend(client, transport: transport, timeout: timeout);

/// Shared dual-transport file-backend opener and bidirectional SSH <-> Monitor
/// failover coordinator used by `ServerFilePage`, `SftpPage`, and `send_to`.
///
/// All runtime dependencies are injectable via callbacks so unit tests can
/// exercise Monitor capability probing, route-digest staleness checks, and
/// bidirectional failover directly without widget scaffolding.
final class FileTransportCoordinator {
  FileTransportCoordinator({
    required this.readServer,
    required this.ensureSshClient,
    this.recordAgentCapabilities,
    this.recordActiveTransport,
    MonitorCapabilitiesWithNodeProbe? probeMonitorCapabilities,
    SshFileBackendOpener? openSshBackend,
    MonitorFileBackendOpener? openMonitorBackend,
    Duration Function()? operationTimeout,
    String Function(Spi spi)? routeDigest,
    String Function(Spi spi)? endpointKeyOf,
  }) : _probeMonitorCapabilities =
           probeMonitorCapabilities ?? _defaultProbeMonitorCapabilities,
       _openSshBackend = openSshBackend ?? _defaultOpenSshBackend,
       _openMonitorBackend = openMonitorBackend ?? MonitorFileBackend.forRef,
       _operationTimeout =
           operationTimeout ??
           (() => sftpOperationTimeout(Stores.setting.timeout.fetch())),
       _routeDigest = routeDigest ?? computeFileEndpointRouteDigest,
       _endpointKeyOf =
           endpointKeyOf ??
           ((spi) => RouteDialService.snapshotGraph(spi).endpointKey);

  /// Builds a coordinator backed by Riverpod's `serverProvider`.
  factory FileTransportCoordinator.fromRef(
    WidgetRef ref, {
    bool Function()? isMounted,
    MonitorCapabilitiesWithNodeProbe? probeMonitorCapabilities,
  }) {
    bool alive() => isMounted?.call() ?? true;

    FileServerSnapshot? readServer(String id) {
      try {
        final notifier = ref.read(serverProvider(id).notifier);
        if (notifier.isDeleted) return null;
        final state = ref.read(serverProvider(id));
        return (
          spi: state.spi,
          agentAccess: state.agentAccess,
          activeTransport: state.activeTransport,
          activeRouteNodeId: state.activeRouteNodeId,
          capabilities: state.capabilities,
        );
      } catch (_) {
        return null;
      }
    }

    return FileTransportCoordinator(
      readServer: readServer,
      ensureSshClient: (spi) =>
          ref.read(serverProvider(spi.id).notifier).ensureShellClient(),
      recordAgentCapabilities: (spi, caps) {
        if (!alive()) return;
        try {
          ref
              .read(serverProvider(spi.id).notifier)
              .recordAgentCapabilities(spi, caps);
        } catch (_) {}
      },
      recordActiveTransport: (spi, transport, {primaryFailed = false}) {
        if (!alive()) return;
        try {
          ref
              .read(serverProvider(spi.id).notifier)
              .recordActiveTransport(
                spi,
                transport,
                primaryFailed: primaryFailed,
              );
        } catch (_) {}
      },
      probeMonitorCapabilities: probeMonitorCapabilities,
    );
  }

  final FileServerSnapshot? Function(String serverId) readServer;
  final SshFileClientOpener ensureSshClient;
  final void Function(Spi spi, MonitorCapabilities caps)?
  recordAgentCapabilities;
  final void Function(
    Spi spi,
    ServerTransport transport, {
    bool primaryFailed,
  })?
  recordActiveTransport;
  final MonitorCapabilitiesWithNodeProbe _probeMonitorCapabilities;
  final SshFileBackendOpener _openSshBackend;
  final MonitorFileBackendOpener _openMonitorBackend;
  final Duration Function() _operationTimeout;
  final String Function(Spi spi) _routeDigest;
  final String Function(Spi spi) _endpointKeyOf;

  /// Returns the live [Spi] for [serverId], or null if deleted or unavailable.
  Spi? readLiveSpi(String serverId) => readServer(serverId)?.spi;

  /// Whether [next] still matches the endpoint and route digest recorded when
  /// [opened] was connected.
  bool isSameOpenedEndpoint(Spi opened, String? openedDigest, Spi next) {
    if (!isSameFileEndpoint(opened, next)) return false;
    return openedDigest == null || _routeDigest(next) == openedDigest;
  }

  /// Re-reads [spi] and throws [StaleDestinationException] if the server was
  /// deleted, edited to another endpoint, or lost [requiredKind].
  Spi requireLiveEndpoint(
    Spi spi, {
    String? expectedDigest,
    NodeKind? requiredKind,
    String? expectedEndpointKey,
  }) {
    final current = readLiveSpi(spi.id);
    if (current == null ||
        (requiredKind != null &&
            !SpiRouteQuery.hasEnabledKind(current, requiredKind)) ||
        !isSameFileEndpoint(current, spi) ||
        (expectedDigest != null && _routeDigest(current) != expectedDigest) ||
        (expectedEndpointKey != null &&
            _endpointKeyOf(current) != expectedEndpointKey)) {
      throw StaleDestinationException(spi.name);
    }
    return current;
  }

  /// Dials the live SSH client for [fallbackSpi] and returns the snapshot and
  /// route digest it was opened on.
  Future<({SSHClient client, Spi spi, String routeDigest})> openSshClient(
    Spi fallbackSpi,
  ) async {
    final spi = readLiveSpi(fallbackSpi.id) ?? fallbackSpi;
    final client = await ensureSshClient(spi);
    return (client: client, spi: spi, routeDigest: _routeDigest(spi));
  }

  /// Probes Monitor capabilities for [spi], recording them only while
  /// [isCurrent] holds and the server's route digest still matches
  /// [expectedDigest].
  Future<MonitorFileProbeResult> probeMonitor(
    Spi spi, {
    String? expectedDigest,
    bool Function()? isCurrent,
    String? preferNodeId,
    String? onlyNodeId,
  }) async {
    try {
      final (:caps, :nodeId, :graph) = await _probeMonitorCapabilities(
        spi,
        preferNodeId: preferNodeId,
        onlyNodeId: onlyNodeId,
      );
      final stillCurrent = isCurrent?.call() ?? true;
      final liveSpi = readLiveSpi(spi.id) ?? spi;
      if (stillCurrent &&
          (expectedDigest == null || _routeDigest(liveSpi) == expectedDigest)) {
        recordAgentCapabilities?.call(spi, caps);
      }
      return (caps: caps, nodeId: nodeId, graph: graph, error: null);
    } catch (e, s) {
      Loggers.app.warning('Probe monitor files for ${spi.name} failed', e, s);
      return (caps: null, nodeId: null, graph: null, error: e);
    }
  }

  /// Resolves which file browser route to open for [fallbackSpi], invoking
  /// [onResolution] synchronously for immediate routes (local, SSH-only,
  /// cached grant, dual-transport preferring SSH) or with `probing` followed
  /// by the probed outcome once Monitor capabilities resolve.
  ///
  /// Returns null when superseded while probing (as reported by [isCurrent] or
  /// a changed route digest).
  Future<FileBrowserResolution?> resolveBrowserRoute(
    Spi fallbackSpi, {
    required int gen,
    bool forceLead = false,
    required bool Function() isCurrent,
    void Function(FileBrowserResolution resolution)? onResolution,
  }) {
    FileBrowserResolution emit(FileBrowserResolution res) {
      if (isCurrent()) onResolution?.call(res);
      return res;
    }

    final server = readServer(fallbackSpi.id);
    final spi = server?.spi ?? fallbackSpi;
    final expectedDigest = _routeDigest(spi);
    final granted = server?.agentAccess;
    final activeTransport = server?.activeTransport;
    final caps =
        server?.capabilities ?? SpiCapabilities.ofSpi(spi, granted: granted);

    if (SpiRouteQuery.isLocalServer(spi)) {
      return Future.value(
        emit((
          route: caps.files
              ? FileBrowserRoute.local
              : FileBrowserRoute.unavailable,
          gen: gen,
          allowSftpFallback: false,
          allowMonitorFallback: false,
        )),
      );
    }

    final hasSsh = SpiRouteQuery.hasEnabledKind(spi, NodeKind.ssh);
    final hasMonitor = SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor);

    if (!hasMonitor) {
      return Future.value(
        emit((
          route: hasSsh ? FileBrowserRoute.sftp : FileBrowserRoute.unavailable,
          gen: gen,
          allowSftpFallback: false,
          allowMonitorFallback: false,
        )),
      );
    }

    if (!hasSsh) {
      if (!forceLead && granted?.ok == true) {
        return Future.value(
          emit((
            route: FileBrowserRoute.monitor,
            gen: gen,
            allowSftpFallback: false,
            allowMonitorFallback: false,
          )),
        );
      }
      emit((
        route: FileBrowserRoute.probing,
        gen: gen,
        allowSftpFallback: false,
        allowMonitorFallback: false,
      ));
      return _probeBrowserMonitorRoute(
        fallbackSpi: fallbackSpi,
        spi: spi,
        gen: gen,
        expectedDigest: expectedDigest,
        hasSshFallback: false,
        isCurrent: isCurrent,
        onResolution: onResolution,
      );
    }

    // Dual-transport server: follow active failover unless retrying from the
    // configured lead transport.
    final primaryIsMonitor =
        SpiRouteQuery.primaryTransportOf(spi) == ServerTransport.monitorHttp;
    final preferMonitor = forceLead
        ? primaryIsMonitor
        : activeTransport == ServerTransport.monitorHttp ||
              (activeTransport == null && primaryIsMonitor);

    if (preferMonitor) {
      if (!forceLead &&
          activeTransport == ServerTransport.monitorHttp &&
          granted?.ok == true) {
        return Future.value(
          emit((
            route: FileBrowserRoute.monitor,
            gen: gen,
            allowSftpFallback: false,
            allowMonitorFallback: true,
          )),
        );
      }
      emit((
        route: FileBrowserRoute.probing,
        gen: gen,
        allowSftpFallback: false,
        allowMonitorFallback: false,
      ));
      return _probeBrowserMonitorRoute(
        fallbackSpi: fallbackSpi,
        spi: spi,
        gen: gen,
        expectedDigest: expectedDigest,
        hasSshFallback: true,
        isCurrent: isCurrent,
        onResolution: onResolution,
      );
    }

    return Future.value(
      emit((
        route: FileBrowserRoute.sftp,
        gen: gen,
        allowSftpFallback: true,
        allowMonitorFallback: false,
      )),
    );
  }

  Future<FileBrowserResolution?> _probeBrowserMonitorRoute({
    required Spi fallbackSpi,
    required Spi spi,
    required int gen,
    required String expectedDigest,
    required bool hasSshFallback,
    required bool Function() isCurrent,
    void Function(FileBrowserResolution resolution)? onResolution,
  }) async {
    final probed = await probeMonitor(
      spi,
      expectedDigest: expectedDigest,
      isCurrent: isCurrent,
    );
    if (!isCurrent() ||
        _routeDigest(readLiveSpi(spi.id) ?? fallbackSpi) != expectedDigest) {
      return null;
    }

    FileBrowserResolution emit(FileBrowserResolution res) {
      onResolution?.call(res);
      return res;
    }

    if (probed.caps?.access.ok == true) {
      if (hasSshFallback) {
        recordActiveTransport?.call(spi, ServerTransport.monitorHttp);
      }
      return emit((
        route: FileBrowserRoute.monitor,
        gen: gen,
        allowSftpFallback: false,
        allowMonitorFallback: hasSshFallback,
      ));
    }
    // Certificate errors and other failover-blocked errors must surface
    // inside the Monitor browser rather than silently moving to SSH.
    if (probed.error != null && isTransportFailoverBlocked(probed.error!)) {
      return emit((
        route: FileBrowserRoute.monitor,
        gen: gen,
        allowSftpFallback: false,
        allowMonitorFallback: false,
      ));
    }
    if (hasSshFallback) {
      Loggers.app.info(
        'Files over monitorHttp for ${spi.name} unavailable, '
        'falling back to ssh',
      );
      return emit((
        route: FileBrowserRoute.sftp,
        gen: gen,
        allowSftpFallback: false,
        allowMonitorFallback: false,
      ));
    }
    return emit((
      route: FileBrowserRoute.unavailable,
      gen: gen,
      allowSftpFallback: false,
      allowMonitorFallback: false,
    ));
  }

  /// Attempts SSH-to-Monitor failover for the file browser after an SSH open
  /// failure, returning true if Monitor grants file access and the caller
  /// should switch to Monitor.
  Future<bool> fallbackBrowserSshToMonitor(
    Spi fallbackSpi, {
    required Object error,
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent() || isTransportFailoverBlocked(error)) return false;
    final spi = readLiveSpi(fallbackSpi.id) ?? fallbackSpi;
    if (!SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor)) return false;
    Loggers.app.info(
      'Files over ssh for ${spi.name} failed, falling back to monitorHttp',
      error,
    );
    final expectedDigest = _routeDigest(spi);
    final probed = await probeMonitor(
      spi,
      expectedDigest: expectedDigest,
      isCurrent: isCurrent,
    );
    if (!isCurrent() ||
        _routeDigest(readLiveSpi(spi.id) ?? fallbackSpi) != expectedDigest) {
      return false;
    }
    if (probed.caps?.access.ok == true) {
      recordActiveTransport?.call(
        spi,
        ServerTransport.monitorHttp,
        primaryFailed: true,
      );
      return true;
    }
    return false;
  }

  /// Returns the server's current endpoint digest when [currentRef] still has
  /// another enabled transport available for stat-time failover without eagerly
  /// constructing its transfer credentials, or null otherwise.
  String? alternateEndpointDigest(
    FileRef currentRef, {
    String? expectedEndpointKey,
  }) {
    final (spi, alternateKind) = switch (currentRef) {
      LocalFileRef() => (null, null),
      MonitorFileRef(:final spi) => (spi, NodeKind.ssh),
      SshFileRef(:final spi) => (spi, NodeKind.monitor),
    };
    if (spi == null || alternateKind == null) return null;
    final current = readLiveSpi(spi.id);
    if (current == null ||
        !isSameFileEndpoint(current, spi) ||
        !SpiRouteQuery.hasEnabledKind(current, alternateKind)) {
      return null;
    }
    if (expectedEndpointKey != null &&
        _endpointKeyOf(current) != expectedEndpointKey) {
      return null;
    }
    return _routeDigest(current);
  }

  /// Alternate server [FileRef] for stat-time failover, or null when the server
  /// has no other enabled transport. Throws [StaleDestinationException] if the
  /// server endpoint changed since the destination was opened or the stat began.
  FileRef? alternateTransportRef(
    FileRef currentRef, {
    required String expectedDigest,
    String? expectedEndpointKey,
  }) {
    final (spi, path, alternateKind) = switch (currentRef) {
      LocalFileRef() => (null, null, null),
      MonitorFileRef(:final spi, :final path) => (spi, path, NodeKind.ssh),
      SshFileRef(:final spi, :final path) => (spi, path, NodeKind.monitor),
    };
    if (spi == null || path == null || alternateKind == null) return null;
    final current = requireLiveEndpoint(
      spi,
      expectedDigest: expectedDigest,
      expectedEndpointKey: expectedEndpointKey,
    );
    if (!SpiRouteQuery.hasEnabledKind(current, alternateKind)) return null;
    return alternateKind == NodeKind.ssh
        ? TransferRefs.sshForServer(current, path)
        : TransferRefs.monitorForServer(current, path);
  }

  /// Opens a [FileBackend] for destination conflict checks over [file],
  /// verifying endpoint freshness and failing over bidirectionally across
  /// SSH and Monitor when [allowFallback] is true.
  Future<({FileBackend backend, FileRef resolvedRef})> openDestinationBackend(
    FileRef file, {
    bool allowFallback = true,
    bool isFallbackRetry = false,
  }) => switch (file) {
    LocalFileRef() => Future.value((
      backend: const LocalFileBackend(),
      resolvedRef: file,
    )),
    MonitorFileRef() => _openMonitorDestination(
      file,
      allowFallback: allowFallback,
      isFallbackRetry: isFallbackRetry,
    ),
    SshFileRef() => _openSshDestination(
      file,
      allowFallback: allowFallback,
      isFallbackRetry: isFallbackRetry,
    ),
  };

  Future<({FileBackend backend, FileRef resolvedRef})?> _probeAndOpenMonitor(
    Spi spi,
    Spi liveSpi,
    String path, {
    required String expectedDigest,
    required bool recordTransport,
    String? preferNodeId,
    String? onlyNodeId,
  }) async {
    final (:caps, :nodeId, :graph) = await _probeMonitorCapabilities(
      liveSpi,
      preferNodeId: preferNodeId,
      onlyNodeId: onlyNodeId,
    );
    final afterProbe = requireLiveEndpoint(
      spi,
      requiredKind: NodeKind.monitor,
      expectedDigest: expectedDigest,
    );
    recordAgentCapabilities?.call(afterProbe, caps);
    if (!caps.access.ok) return null;
    if (recordTransport) {
      recordActiveTransport?.call(
        afterProbe,
        ServerTransport.monitorHttp,
        primaryFailed: true,
      );
    }
    final snapshotRef = graph != null
        ? TransferRefs.monitorFromGraph(
            afterProbe,
            path,
            routeGraph: graph,
            pinnedNodeId: nodeId,
          )
        : TransferRefs.monitorForServer(afterProbe, path, pinnedNodeId: nodeId);
    return (
      backend: _openMonitorBackend(snapshotRef),
      resolvedRef: snapshotRef,
    );
  }

  Future<({FileBackend backend, Spi afterDial})> _dialSshChecked(
    Spi spi,
    Spi liveSpi, {
    required SshFileTransport transport,
    required String expectedDigest,
    required bool recordTransport,
  }) async {
    final backend = await _openSshBackend(
      await ensureSshClient(liveSpi),
      transport: transport,
      timeout: _operationTimeout(),
    );
    final Spi afterDial;
    try {
      afterDial = requireLiveEndpoint(spi, expectedDigest: expectedDigest);
    } on StaleDestinationException {
      unawaited(backend.close().catchError((_) {}));
      rethrow;
    }
    if (recordTransport) {
      recordActiveTransport?.call(
        afterDial,
        ServerTransport.ssh,
        primaryFailed: true,
      );
    }
    return (backend: backend, afterDial: afterDial);
  }

  Future<({FileBackend backend, FileRef resolvedRef})> _openMonitorDestination(
    MonitorFileRef file, {
    required bool allowFallback,
    required bool isFallbackRetry,
  }) async {
    final spi = file.spi;
    final pinnedNodeId = file.pinnedNodeId;
    final current = requireLiveEndpoint(spi, requiredKind: NodeKind.monitor);
    verifyMonitorSnapshotRoutes(current, file);
    final beforeDigest = _routeDigest(current);
    final activeNodeId = readServer(spi.id)?.activeRouteNodeId;
    try {
      final opened = await _probeAndOpenMonitor(
        spi,
        current,
        file.path,
        expectedDigest: beforeDigest,
        recordTransport: isFallbackRetry,
        preferNodeId: pinnedNodeId ?? activeNodeId,
        onlyNodeId: pinnedNodeId,
      );
      if (opened != null) return opened;
      throw const MonitorHttpErr(
        type: MonitorHttpErrType.notGranted,
        message: 'Monitor agent refused file access',
      );
    } catch (e, s) {
      if (!allowFallback || isTransportFailoverBlocked(e)) rethrow;
      // Re-read after the probe await: if the server was edited to another
      // host or deleted while the probe ran, reject instead of dialling the
      // new host with a ref built for the old one.
      final latest = requireLiveEndpoint(spi, expectedDigest: beforeDigest);
      if (!SpiRouteQuery.hasEnabledKind(latest, NodeKind.ssh)) rethrow;
      Loggers.app.info(
        'Destination check over monitorHttp for ${latest.name} failed, '
        'falling back to ssh',
        e,
        s,
      );
      final opened = await _dialSshChecked(
        spi,
        latest,
        transport: latest.sshUsage?.fileTransport ?? SshFileTransport.sftp,
        expectedDigest: beforeDigest,
        recordTransport: true,
      );
      return (
        backend: opened.backend,
        resolvedRef: TransferRefs.sshForServer(opened.afterDial, file.path),
      );
    }
  }

  Future<({FileBackend backend, FileRef resolvedRef})> _openSshDestination(
    SshFileRef file, {
    required bool allowFallback,
    required bool isFallbackRetry,
  }) async {
    final spi = file.spi;
    final current = requireLiveEndpoint(
      spi,
      expectedEndpointKey: file.creds.routeGraph.endpointKey,
    );
    final beforeDigest = _routeDigest(current);
    try {
      final opened = await _dialSshChecked(
        spi,
        current,
        transport: file.transport,
        expectedDigest: beforeDigest,
        recordTransport: isFallbackRetry,
      );
      return (backend: opened.backend, resolvedRef: file);
    } catch (e, s) {
      if (!allowFallback || isTransportFailoverBlocked(e)) rethrow;
      final latest = requireLiveEndpoint(spi, expectedDigest: beforeDigest);
      if (!SpiRouteQuery.hasEnabledKind(latest, NodeKind.monitor)) rethrow;
      Loggers.app.info(
        'Destination check over ssh for ${latest.name} failed, '
        'falling back to monitorHttp',
        e,
        s,
      );
      final activeNodeId = readServer(spi.id)?.activeRouteNodeId;
      final beforeFallbackDigest = _routeDigest(latest);
      try {
        final opened = await _probeAndOpenMonitor(
          spi,
          latest,
          file.path,
          expectedDigest: beforeFallbackDigest,
          recordTransport: true,
          preferNodeId: activeNodeId,
        );
        if (opened != null) return opened;
      } on StaleDestinationException {
        rethrow;
      } catch (_) {
        // Preserve the primary SSH error when fallback also fails.
      }
      rethrow;
    }
  }
}
