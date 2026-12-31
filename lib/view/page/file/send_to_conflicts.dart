import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/file/backend/monitor.dart';
import 'package:server_box/data/file/file_transport_coordinator.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/plugin/plugin_guards.dart';
import 'package:server_box/data/store/server.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi_plugin;

export 'package:server_box/data/file/file_transport_coordinator.dart'
    show StaleDestinationException;

/// One entry about to be sent: its name, its kind, and where it would land.
typedef OutgoingEntry = ({String name, bool isDir, String path});

/// What [settleTakenNames] answers.
typedef SettledNames = ({Set<String> go, Map<String, FileEntry> replacing});

/// Prompts the user to confirm replacing already-taken entries.
typedef ConfirmReplaceEntries =
    Future<bool?> Function(List<(OutgoingEntry, FileEntry)> taken);

/// Checks whether plugin guards refuse overwriting/deleting [paths] on a server.
typedef ReplaceRefusalChecker = Future<String?> Function(List<String> paths);

/// Reports a non-fatal conflict or transport error (defaults to `Toast.error`).
typedef ConflictErrorReporter = void Function(String title, {String? body});

/// Reads the live canonical Monitor route-chain signature for [nodeId] on
/// [spi] after replacement approval (for TOCTOU verification).
typedef MonitorRouteSignatureReader =
    String? Function(Spi spi, String nodeId);

/// Standard bottom sheet asking the user whether to replace [taken] entries.
Future<bool?> confirmReplaceEntriesSheet(
  BuildContext context,
  List<(OutgoingEntry, FileEntry)> taken,
) => context.showSheet<bool>(
  title: libL10n.replace,
  child: Text(
    taken.map((e) => l10n.nameAlreadyExistsFmt(e.$1.name)).join('\n'),
  ),
  actions: Btnx.cancelRedOk,
);

String? readDefaultMonitorRouteSignature(Spi targetSpi, String pinnedNodeId) {
  final liveSpi = getIt.isRegistered<ServerStore>()
      ? Stores.server.fetchOneRaw(targetSpi.id)
      : targetSpi;
  if (liveSpi == null) return null;
  return RouteDialService.routeChainSignatureFor(
    RouteDialService.snapshotGraph(liveSpi),
    pinnedNodeId,
  );
}

/// Whether [error] from `target.stat()` represents a transport/connection
/// failure that should fall back to an alternate server transport rather than
/// being swallowed as a per-entry toast.
bool isStatTransportFailure(Object error) {
  if (isTransportFailoverBlocked(error)) return false;
  if (isSftpTransportFailure(error)) return true;
  if (isMonitorFileTransportFailure(error)) return true;
  return switch (error) {
    SocketException() ||
    TimeoutException() ||
    SSHError() ||
    SSHErr() ||
    ProcessException() => true,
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
  String? targetServerId,
  bool rethrowTransportErrors = false,
}) async => (await settleTakenNamesPinned(
  context,
  target,
  items,
  targetServerId: targetServerId,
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
  String? targetServerId,
  bool rethrowTransportErrors = false,
}) {
  final container = targetServerId == null
      ? null
      : ProviderScope.containerOf(context, listen: false);
  return settleTakenNamesPinnedWith(
    target,
    items,
    isMounted: () => context.mounted,
    confirmReplace: (taken) => confirmReplaceEntriesSheet(context, taken),
    checkReplaceRefusal: targetServerId == null || container == null
        ? null
        : (paths) => guardRefusal(
            container,
            targetServerId,
            ffi_plugin.PluginGuardedAction.fileDelete(paths: paths),
          ),
    onRefusal: (refusal) {
      if (context.mounted) {
        unawaited(context.showSheet(title: libL10n.error, child: Text(refusal)));
      }
    },
    rethrowTransportErrors: rethrowTransportErrors,
  );
}

/// Context-free core of [settleTakenNamesPinned], decoupling confirmation
/// sheets, toasts, and live Monitor route-signature reads via callbacks.
Future<({SettledNames? settled, String? pinnedNodeId, RouteGraph? pinnedGraph})>
settleTakenNamesPinnedWith(
  FileBackend target,
  List<OutgoingEntry> items, {
  required ConfirmReplaceEntries confirmReplace,
  ReplaceRefusalChecker? checkReplaceRefusal,
  void Function(String refusal)? onRefusal,
  bool Function()? isMounted,
  ConflictErrorReporter? onError,
  MonitorRouteSignatureReader? readLiveMonitorRouteSignature,
  bool rethrowTransportErrors = false,
}) async {
  final reportError = onError ?? Toast.error;
  final readSignature =
      readLiveMonitorRouteSignature ?? readDefaultMonitorRouteSignature;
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
          reportError(l10n.nameAlreadyExistsFmt(item.name));
        } else {
          taken.add((item, existing));
        }
      } catch (e) {
        if (rethrowTransportErrors && isStatTransportFailure(e)) rethrow;
        reportError(libL10n.fail, body: '$e');
      }
    }
  }

  if (items.isNotEmpty) {
    try {
      await target.runPinned(statAll);
    } catch (e) {
      if (rethrowTransportErrors && isStatTransportFailure(e)) rethrow;
      reportError(libL10n.fail, body: '$e');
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
  if (isMounted != null && !isMounted()) {
    return (settled: null, pinnedNodeId: pinnedNodeId, pinnedGraph: pinnedGraph);
  }
  final replace = await confirmReplace(taken);
  if (replace != true) {
    return (
      settled: (go: go, replacing: const <String, FileEntry>{}),
      pinnedNodeId: pinnedNodeId,
      pinnedGraph: pinnedGraph,
    );
  }
  // Reject replacement approval if the answering Monitor node's URL, hop, or
  // credential changed in place while the confirmation sheet was open.
  bool routeStale() {
    if (targetSpi == null ||
        pinnedNodeId == null ||
        pinnedRouteSignature == null) {
      return false;
    }
    return readSignature(targetSpi, pinnedNodeId!) != pinnedRouteSignature;
  }

  if (routeStale()) {
    reportError(
      libL10n.fail,
      body: '${StaleDestinationException(targetSpi!.name)}',
    );
    return (settled: null, pinnedNodeId: null, pinnedGraph: null);
  }
  if (checkReplaceRefusal != null) {
    final refusal = await checkReplaceRefusal([
      for (final (item, _) in taken) item.path,
    ]);
    if (isMounted != null && !isMounted()) {
      return (
        settled: null,
        pinnedNodeId: pinnedNodeId,
        pinnedGraph: pinnedGraph,
      );
    }
    // Re-verify after awaiting guards (up to 10s) before returning either a
    // refusal settlement (`settled.go`) or replacement approval so an in-place
    // Monitor route edit cannot proceed with a stale `pinnedGraph`.
    if (routeStale()) {
      reportError(
        libL10n.fail,
        body: '${StaleDestinationException(targetSpi!.name)}',
      );
      return (settled: null, pinnedNodeId: null, pinnedGraph: null);
    }
    if (refusal != null) {
      if (onRefusal != null) {
        onRefusal(refusal);
      } else {
        reportError(libL10n.error, body: refusal);
      }
      return (
        settled: (go: go, replacing: const <String, FileEntry>{}),
        pinnedNodeId: pinnedNodeId,
        pinnedGraph: pinnedGraph,
      );
    }
  }
  final replacing = {for (final (item, seen) in taken) item.path: seen};
  return (
    settled: (go: {...go, ...replacing.keys}, replacing: replacing),
    pinnedNodeId: pinnedNodeId,
    pinnedGraph: pinnedGraph,
  );
}
