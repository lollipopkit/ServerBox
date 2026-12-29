import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/file/backend/monitor.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/store/server.dart';
import 'package:server_box/data/store/stores.dart';

/// One entry about to be sent: its name, its kind, and where it would land.
typedef OutgoingEntry = ({String name, bool isDir, String path});

/// What [settleTakenNames] answers.
typedef SettledNames = ({Set<String> go, Map<String, FileEntry> replacing});

/// The server a destination names was edited to point somewhere else after
/// the ref was built: what is checked here and what the transfer would reach
/// are no longer the same machine.
final class StaleDestinationException implements Exception {
  const StaleDestinationException(this.name);

  final String name;

  @override
  String toString() => 'Destination changed: $name';
}

/// Whether [error] from `target.stat()` represents a transport/connection
/// failure that should fall back to an alternate server transport rather than
/// being swallowed as a per-entry toast.
bool isStatTransportFailure(Object error) {
  if (isTransportFailoverBlocked(error)) return false;
  if (isSftpTransportFailure(error)) return true;
  return switch (error) {
    SocketException() ||
    TimeoutException() ||
    SSHError() ||
    SSHErr() ||
    ProcessException() => true,
    MonitorHttpErr(:final type) => switch (type) {
      MonitorHttpErrType.net ||
      MonitorHttpErrType.loginFailed ||
      MonitorHttpErrType.auth ||
      MonitorHttpErrType.invalidResponse ||
      MonitorHttpErrType.notGranted ||
      MonitorHttpErrType.agentTooOld ||
      MonitorHttpErrType.clientTooOld ||
      MonitorHttpErrType.unknown => true,
      _ => false,
    },
    _ => false,
  };
}

/// Which of [items] may go to their `path` on [target] (`go`), and which of
/// those replace what is there (`replacing`, with the entry seen there, which
/// a tree's transfer replaces only while it is unchanged). Null when the page
/// asking is gone.
///
/// A name already taken there is replaced only after one question for the
/// batch, and only by the same kind: a file cannot be written over a
/// directory, nor the reverse. Nothing is removed here; the transfer replaces
/// it once its copy is complete, and every other name is committed without
/// replacing, so one taken while this asked is not overwritten.
Future<SettledNames?> settleTakenNames(
  BuildContext context,
  FileBackend target,
  List<OutgoingEntry> items, {
  bool rethrowTransportErrors = false,
}) async => (await settleTakenNamesPinned(
  context,
  target,
  items,
  rethrowTransportErrors: rethrowTransportErrors,
)).settled;

/// [settleTakenNames] that also pins all Monitor `stat` checks onto a single
/// agent connection, verifies the answering route configuration did not change
/// while the replacement sheet was open, and returns the exact answering
/// `pinnedNodeId` and frozen `pinnedGraph` snapshot for queueing.
Future<({SettledNames? settled, String? pinnedNodeId, RouteGraph? pinnedGraph})>
settleTakenNamesPinned(
  BuildContext context,
  FileBackend target,
  List<OutgoingEntry> items, {
  bool rethrowTransportErrors = false,
}) async {
  final go = <String>{};
  final taken = <(OutgoingEntry, FileEntry)>[];
  String? pinnedNodeId;
  RouteGraph? pinnedGraph;
  String? pinnedRouteSignature;
  final targetSpi = target is MonitorFileBackend ? target.serverSpi : null;

  Future<void> statAll(FileBackend backend) async {
    if (backend is MonitorFileBackend) {
      pinnedNodeId = backend.activeNodeId;
      pinnedGraph = backend.activeRouteGraph;
      pinnedRouteSignature = backend.activeRouteSignature;
    }
    for (final item in items) {
      try {
        final existing = await backend.stat(item.path);
        if (existing == null) {
          go.add(item.path);
        } else if (existing.isDir != item.isDir) {
          Toast.error(l10n.nameAlreadyExistsFmt(item.name));
        } else {
          taken.add((item, existing));
        }
      } catch (e) {
        if (rethrowTransportErrors && isStatTransportFailure(e)) rethrow;
        Toast.error(libL10n.fail, body: '$e');
      }
    }
  }

  if (target is MonitorFileBackend && items.isNotEmpty) {
    try {
      await target.runPinned(statAll);
    } catch (e) {
      if (rethrowTransportErrors && isStatTransportFailure(e)) rethrow;
      Toast.error(libL10n.fail, body: '$e');
    }
  } else {
    await statAll(target);
  }

  if (taken.isEmpty) {
    return (
      settled: (go: go, replacing: const <String, FileEntry>{}),
      pinnedNodeId: pinnedNodeId,
      pinnedGraph: pinnedGraph,
    );
  }
  if (!context.mounted) {
    return (settled: null, pinnedNodeId: pinnedNodeId, pinnedGraph: pinnedGraph);
  }
  final replace = await context.showSheet<bool>(
    title: libL10n.replace,
    child: Text(
      taken.map((e) => l10n.nameAlreadyExistsFmt(e.$1.name)).join('\n'),
    ),
    actions: Btnx.cancelRedOk,
  );
  if (replace != true) {
    return (
      settled: (go: go, replacing: const <String, FileEntry>{}),
      pinnedNodeId: pinnedNodeId,
      pinnedGraph: pinnedGraph,
    );
  }
  // Reject replacement approval if the answering Monitor node's URL, hop, or
  // credential changed in place while the confirmation sheet was open.
  if (targetSpi != null &&
      pinnedNodeId != null &&
      pinnedRouteSignature != null) {
    final liveSpi = getIt.isRegistered<ServerStore>()
        ? Stores.server.fetchOneRaw(targetSpi.id)
        : targetSpi;
    final liveSig = liveSpi == null
        ? null
        : RouteDialService.routeChainSignatureFor(
            RouteDialService.snapshotGraph(liveSpi),
            pinnedNodeId!,
          );
    if (liveSig != pinnedRouteSignature) {
      Toast.error(
        libL10n.fail,
        body: '${StaleDestinationException(targetSpi.name)}',
      );
      return (settled: null, pinnedNodeId: null, pinnedGraph: null);
    }
  }
  final replacing = {for (final (item, seen) in taken) item.path: seen};
  return (
    settled: (go: {...go, ...replacing.keys}, replacing: replacing),
    pinnedNodeId: pinnedNodeId,
    pinnedGraph: pinnedGraph,
  );
}
