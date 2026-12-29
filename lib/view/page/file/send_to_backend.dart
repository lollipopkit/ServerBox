import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/file/backend/monitor.dart';
import 'package:server_box/data/file/backend/sftp_timeout.dart';
import 'package:server_box/data/file/backend/ssh.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/file/send_to_conflicts.dart';
import 'package:server_box/view/page/file/send_to_rules.dart';

/// [settleTakenNames] at [destination]'s end, over a backend opened for it.
///
/// Also returns the resolved [FileRef] matching the transport that actually
/// opened and checked the destination, so the queued transfer uses the same
/// transport that checked taken names (even after open-time or stat-time
/// failover). [filterItems] / [validateResolved] re-check transfer safety once
/// the resolved transport is known (e.g. Monitor failing over to SSH on the
/// source server), before prompting to replace or queueing.
Future<({SettledNames settled, FileRef resolvedRef})?> settleTakenAt(
  BuildContext context,
  WidgetRef ref,
  FileRef destination,
  List<OutgoingEntry> items, {
  bool allowTransportFallback = true,
  bool Function(FileRef resolvedRef)? validateResolved,
  List<OutgoingEntry> Function(FileRef resolvedRef)? filterItems,
  VoidCallback? onResetLast,
}) async {
  Future<({SettledNames settled, FileRef resolvedRef})?> runOn(
    ({FileBackend backend, FileRef resolvedRef}) opened, {
    required bool raiseTransportErrors,
  }) async {
    try {
      if (!context.mounted) return null;
      if (validateResolved != null && !validateResolved(opened.resolvedRef)) {
        return null;
      }
      final effectiveItems = filterItems != null
          ? filterItems(opened.resolvedRef)
          : items;
      if (effectiveItems.isEmpty) {
        return (
          settled: (go: <String>{}, replacing: const <String, FileEntry>{}),
          resolvedRef: opened.resolvedRef,
        );
      }
      final (:settled, :pinnedNodeId, :pinnedGraph) =
          await settleTakenNamesPinned(
            context,
            opened.backend,
            effectiveItems,
            rethrowTransportErrors: raiseTransportErrors,
          );
      if (settled == null) return null;
      final resolvedRef =
          opened.resolvedRef is MonitorFileRef && pinnedNodeId != null
          ? (opened.resolvedRef as MonitorFileRef).withPinnedNode(
              pinnedNodeId,
              routeGraph: pinnedGraph,
            )
          : opened.resolvedRef;
      return (settled: settled, resolvedRef: resolvedRef);
    } finally {
      unawaited(opened.backend.close().catchError((_) {}));
    }
  }

  final destinationEndpointKey = switch (destination) {
    LocalFileRef() => null,
    MonitorFileRef() => destination.effectiveRouteGraph.endpointKey,
    SshFileRef(:final creds) => creds.routeGraph.endpointKey,
  };
  final ({FileBackend backend, FileRef resolvedRef}) opened;
  try {
    opened = await _openBackend(
      ref,
      destination,
      allowFallback: allowTransportFallback,
    );
  } catch (e) {
    if (e is StaleDestinationException || !allowTransportFallback) {
      onResetLast?.call();
    }
    Toast.error(libL10n.fail, body: '$e');
    return null;
  }

  final fallbackDigest = allowTransportFallback
      ? _alternateEndpointDigest(
          ref,
          opened.resolvedRef,
          expectedEndpointKey: destinationEndpointKey,
        )
      : null;
  final hasFallback = fallbackDigest != null;
  try {
    // A pinned destination's transport failure is the whole destination's,
    // not one entry's: raised so the catch below forgets it.
    return await runOn(
      opened,
      raiseTransportErrors: hasFallback || !allowTransportFallback,
    );
  } catch (e, s) {
    if (!hasFallback || !isStatTransportFailure(e) || !context.mounted) {
      if (!allowTransportFallback) onResetLast?.call();
      Toast.error(libL10n.fail, body: '$e');
      return null;
    }
    final FileRef? fallbackRef;
    try {
      fallbackRef = _alternateTransportRef(
        ref,
        opened.resolvedRef,
        expectedDigest: fallbackDigest,
        expectedEndpointKey: destinationEndpointKey,
      );
    } catch (fallbackErr) {
      if (fallbackErr is StaleDestinationException) onResetLast?.call();
      Toast.error(libL10n.fail, body: '$e');
      return null;
    }
    if (fallbackRef == null) {
      Toast.error(libL10n.fail, body: '$e');
      return null;
    }
    Loggers.app.info(
      'Destination stat over ${opened.resolvedRef.runtimeType} failed, '
      'retrying over ${fallbackRef.runtimeType}',
      e,
      s,
    );
    final ({FileBackend backend, FileRef resolvedRef}) fallbackOpened;
    try {
      fallbackOpened = await _openBackend(
        ref,
        fallbackRef,
        allowFallback: false,
        isFallbackRetry: true,
      );
    } catch (fallbackErr) {
      if (fallbackErr is StaleDestinationException) onResetLast?.call();
      Toast.error(libL10n.fail, body: '$e');
      return null;
    }
    return runOn(fallbackOpened, raiseTransportErrors: false);
  }
}

/// Reads the live [Spi] for [id], or null if the server has been deleted.
///
/// Checks [ServerNotifier.isDeleted] so a provider kept alive by watchers after
/// deletion does not masquerade as an existing server, while also catching
/// [StateError] when the provider was already disposed after deletion.
Spi? _currentServerSpi(WidgetRef ref, String id) {
  try {
    final notifier = ref.read(serverProvider(id).notifier);
    if (notifier.isDeleted) return null;
    return ref.read(serverProvider(id)).spi;
  } on StateError {
    return null;
  }
}

/// Re-reads [spi] from [ref] and throws [StaleDestinationException] if the
/// server was deleted, edited to another endpoint, or lost [requiredKind].
Spi _requireLiveEndpoint(
  WidgetRef ref,
  Spi spi, {
  String? expectedDigest,
  NodeKind? requiredKind,
  String? expectedEndpointKey,
}) {
  final current = _currentServerSpi(ref, spi.id);
  if (current == null ||
      (requiredKind != null &&
          !SpiRouteQuery.hasEnabledKind(current, requiredKind)) ||
      !sameFileEndpoint(current, spi) ||
      (expectedDigest != null &&
          fileEndpointRouteDigest(current) != expectedDigest) ||
      (expectedEndpointKey != null &&
          RouteDialService.snapshotGraph(current).endpointKey !=
              expectedEndpointKey)) {
    throw StaleDestinationException(spi.name);
  }
  return current;
}

/// Returns the server's current endpoint digest when [currentRef] still has
/// another enabled transport available for stat-time failover without eagerly
/// constructing its transfer credentials, or null otherwise.
String? _alternateEndpointDigest(
  WidgetRef ref,
  FileRef currentRef, {
  String? expectedEndpointKey,
}) {
  final (spi, alternateKind) = switch (currentRef) {
    LocalFileRef() => (null, null),
    MonitorFileRef(:final spi) => (spi, NodeKind.ssh),
    SshFileRef(:final spi) => (spi, NodeKind.monitor),
  };
  if (spi == null || alternateKind == null) return null;
  final current = _currentServerSpi(ref, spi.id);
  if (current == null ||
      !sameFileEndpoint(current, spi) ||
      !SpiRouteQuery.hasEnabledKind(current, alternateKind)) {
    return null;
  }
  if (expectedEndpointKey != null &&
      RouteDialService.snapshotGraph(current).endpointKey !=
          expectedEndpointKey) {
    return null;
  }
  return fileEndpointRouteDigest(current);
}

/// Alternate server [FileRef] for stat-time failover, or null when the server
/// has no other enabled transport. Throws [StaleDestinationException] if the
/// server endpoint changed since the destination was opened or the stat began.
FileRef? _alternateTransportRef(
  WidgetRef ref,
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
  final current = _requireLiveEndpoint(
    ref,
    spi,
    expectedDigest: expectedDigest,
    expectedEndpointKey: expectedEndpointKey,
  );
  if (!SpiRouteQuery.hasEnabledKind(current, alternateKind)) return null;
  return alternateKind == NodeKind.ssh
      ? SshFileRef.forServer(current, path)
      : MonitorFileRef.forServer(current, path);
}

/// A backend for [file]'s end, the way its browser opens one, over the same
/// endpoint the ref names: the server's connection is the current one, and a
/// ref built before an edit would be checked on a host its transfer never
/// reaches.
Future<({FileBackend backend, FileRef resolvedRef})> _openBackend(
  WidgetRef ref,
  FileRef file, {
  bool allowFallback = true,
  bool isFallbackRetry = false,
}) => switch (file) {
  LocalFileRef() => Future.value((
    backend: const LocalFileBackend(),
    resolvedRef: file,
  )),
  MonitorFileRef() => _openMonitorBackend(
    ref,
    file,
    allowFallback: allowFallback,
    isFallbackRetry: isFallbackRetry,
  ),
  SshFileRef() => _openSshBackend(
    ref,
    file,
    allowFallback: allowFallback,
    isFallbackRetry: isFallbackRetry,
  ),
};

/// Verifies [file]'s captured Monitor route snapshot still matches [current]'s
/// live route graph before probing, so an in-place node edit made between
/// picking and opening never silently probes a different agent.
void _verifyMonitorSnapshotRoutes(Spi current, MonitorFileRef file) {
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

Future<({FileBackend backend, FileRef resolvedRef})?> _probeAndOpenMonitor(
  WidgetRef ref,
  Spi spi,
  Spi liveSpi,
  String path, {
  required String expectedDigest,
  required ServerNotifier notifier,
  required bool recordActiveTransport,
  String? preferNodeId,
  String? onlyNodeId,
}) async {
  final (:caps, :nodeId, :graph) =
      await RouteDialService.probeMonitorCapabilitiesWithNode(
        liveSpi,
        preferNodeId: preferNodeId,
        onlyNodeId: onlyNodeId,
      );
  final afterProbe = _requireLiveEndpoint(
    ref,
    spi,
    requiredKind: NodeKind.monitor,
    expectedDigest: expectedDigest,
  );
  notifier.recordAgentCapabilities(afterProbe, caps);
  if (!caps.access.ok) return null;
  if (recordActiveTransport) {
    notifier.recordActiveTransport(
      afterProbe,
      ServerTransport.monitorHttp,
      primaryFailed: true,
    );
  }
  final snapshotRef = graph != null
      ? MonitorFileRef.fromGraph(
          afterProbe,
          path,
          routeGraph: graph,
          pinnedNodeId: nodeId,
        )
      : MonitorFileRef.forServer(afterProbe, path, pinnedNodeId: nodeId);
  return (
    backend: MonitorFileBackend.forRef(snapshotRef),
    resolvedRef: snapshotRef,
  );
}

Future<({FileBackend backend, Spi afterDial})> _dialSshChecked(
  WidgetRef ref,
  Spi spi, {
  required ServerNotifier notifier,
  required SshFileTransport transport,
  required String expectedDigest,
  required bool recordActiveTransport,
}) async {
  final backend = await openSshFileBackend(
    await notifier.ensureShellClient(),
    transport: transport,
    timeout: sftpOperationTimeout(Stores.setting.timeout.fetch()),
  );
  final Spi afterDial;
  try {
    afterDial = _requireLiveEndpoint(ref, spi, expectedDigest: expectedDigest);
  } on StaleDestinationException {
    unawaited(backend.close().catchError((_) {}));
    rethrow;
  }
  if (recordActiveTransport) {
    notifier.recordActiveTransport(
      afterDial,
      ServerTransport.ssh,
      primaryFailed: true,
    );
  }
  return (backend: backend, afterDial: afterDial);
}

Future<({FileBackend backend, FileRef resolvedRef})> _openMonitorBackend(
  WidgetRef ref,
  MonitorFileRef file, {
  required bool allowFallback,
  required bool isFallbackRetry,
}) async {
  final spi = file.spi;
  final pinnedNodeId = file.pinnedNodeId;
  final current = _requireLiveEndpoint(ref, spi, requiredKind: NodeKind.monitor);
  _verifyMonitorSnapshotRoutes(current, file);
  final beforeDigest = fileEndpointRouteDigest(current);
  final notifier = ref.read(serverProvider(spi.id).notifier);
  final activeNodeId = ref.read(serverProvider(spi.id)).activeRouteNodeId;
  try {
    final opened = await _probeAndOpenMonitor(
      ref,
      spi,
      current,
      file.path,
      expectedDigest: beforeDigest,
      notifier: notifier,
      recordActiveTransport: isFallbackRetry,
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
    final latest = _requireLiveEndpoint(ref, spi, expectedDigest: beforeDigest);
    if (!SpiRouteQuery.hasEnabledKind(latest, NodeKind.ssh)) rethrow;
    Loggers.app.info(
      'Destination check over monitorHttp for ${latest.name} failed, '
      'falling back to ssh',
      e,
      s,
    );
    final opened = await _dialSshChecked(
      ref,
      spi,
      notifier: notifier,
      transport: latest.sshUsage?.fileTransport ?? SshFileTransport.sftp,
      expectedDigest: beforeDigest,
      recordActiveTransport: true,
    );
    return (
      backend: opened.backend,
      resolvedRef: SshFileRef.forServer(opened.afterDial, file.path),
    );
  }
}

Future<({FileBackend backend, FileRef resolvedRef})> _openSshBackend(
  WidgetRef ref,
  SshFileRef file, {
  required bool allowFallback,
  required bool isFallbackRetry,
}) async {
  final spi = file.spi;
  final current = _requireLiveEndpoint(
    ref,
    spi,
    expectedEndpointKey: file.creds.routeGraph.endpointKey,
  );
  final beforeDigest = fileEndpointRouteDigest(current);
  final notifier = ref.read(serverProvider(spi.id).notifier);
  try {
    final opened = await _dialSshChecked(
      ref,
      spi,
      notifier: notifier,
      transport: file.transport,
      expectedDigest: beforeDigest,
      recordActiveTransport: isFallbackRetry,
    );
    return (backend: opened.backend, resolvedRef: file);
  } catch (e, s) {
    if (!allowFallback || isTransportFailoverBlocked(e)) rethrow;
    final latest = _requireLiveEndpoint(ref, spi, expectedDigest: beforeDigest);
    if (!SpiRouteQuery.hasEnabledKind(latest, NodeKind.monitor)) rethrow;
    Loggers.app.info(
      'Destination check over ssh for ${latest.name} failed, '
      'falling back to monitorHttp',
      e,
      s,
    );
    final activeNodeId = ref.read(serverProvider(spi.id)).activeRouteNodeId;
    final beforeFallbackDigest = fileEndpointRouteDigest(latest);
    try {
      final opened = await _probeAndOpenMonitor(
        ref,
        spi,
        latest,
        file.path,
        expectedDigest: beforeFallbackDigest,
        notifier: notifier,
        recordActiveTransport: true,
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
