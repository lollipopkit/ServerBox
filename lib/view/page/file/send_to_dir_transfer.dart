import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/data/file/backend/monitor.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/model/file/browse_path.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/data/provider/plugin/plugin_guards.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi_plugin;
import 'package:server_box/view/page/file/file_workspace_scope.dart';
import 'package:server_box/view/page/file/send_to_conflicts.dart';
import 'package:server_box/view/page/file/send_to_rules.dart';
import 'package:server_box/view/page/file/transfer_announce.dart';

/// Refuses, with a toast, what would destroy or nest [source].
bool canSendEntry(
  FileRef source,
  FileRef destination, {
  required bool isDir,
  ConflictErrorReporter? onError,
}) {
  // Copying a file onto itself truncates it to nothing: the write opens the
  // destination before the read has finished with it.
  //
  // And a directory into its own descendant copies the tree inside itself.
  // `planCopy` walks before it copies, so this does not run away — it just
  // leaves a nested duplicate of everything under a folder the user was
  // putting something *into*, which nobody means to ask for.
  //
  // Nor onto a directory the source is inside: replacing it takes the source.
  if (!canTransferEntry(source, destination, isDir: isDir)) {
    (onError ?? Toast.error)(libL10n.fail);
    return false;
  }
  return true;
}

/// Whether [error] is a cross-device rename error (POSIX EXDEV = 18,
/// Windows ERROR_NOT_SAME_DEVICE = 17), where copy-then-delete is the right
/// fallback. All other rename errors (existing target, permission denied,
/// cancelled sudo, network failure) must surface rather than silently
/// downloading, overwriting, and deleting.
@visibleForTesting
bool isCrossDeviceRenameError(Object error) {
  if (error is! FileSystemException) return false;
  final code = error.osError?.errorCode;
  return code == 18 || code == 17;
}

/// Copies or moves [entries] from [sourceBackend]/[sourceRefOf] into
/// [targetDir] on [targetBackend]/[targetRefOf].
///
/// A name already taken in [targetDir] goes through [settleTakenNames]. For
/// same-filesystem moves, attempts an atomic [FileBackend.rename] first (one
/// that refuses a name taken since) and falls back to a native [FileTransfer]
/// move on cross-device link errors or a confirmed replacement. Cross-host
/// moves run natively inside [FileTransfer] so source deletion does not depend
/// on the originating pane staying mounted.
Future<void> transferEntriesToDirectory(
  BuildContext context,
  WidgetRef ref, {
  required List<FileDragEntry> entries,
  required FileRef Function(String path) sourceRefOf,
  required FileBackend sourceBackend,
  required VoidCallback refreshSource,
  required FileBackend targetBackend,
  required FileRef Function(String path) targetRefOf,
  required String targetDir,
  required VoidCallback refreshTarget,
  required bool move,
  bool samePane = false,
}) async {
  if (entries.isEmpty) return;
  // Before any await: the pane that asked may be gone once the stats or the
  // sheet return.
  final queue = ref.read(fileTransferProvider.notifier);
  final container = ProviderScope.containerOf(context, listen: false);
  final sourceServerId = sourceRefOf(entries.first.fullPath).serverId;
  final targetServerId = targetRefOf(targetDir).serverId;
  await transferEntriesToDirectoryWith(
    entries: entries,
    sourceRefOf: sourceRefOf,
    sourceBackend: sourceBackend,
    refreshSource: refreshSource,
    targetBackend: targetBackend,
    targetRefOf: targetRefOf,
    targetDir: targetDir,
    refreshTarget: refreshTarget,
    move: move,
    samePane: samePane,
    enqueueTransfer: queue.add,
    isMounted: () => context.mounted,
    confirmReplace: (taken) => confirmReplaceEntriesSheet(context, taken),
    checkReplaceRefusal: targetServerId == null
        ? null
        : (paths) => guardRefusal(
            container,
            targetServerId,
            ffi_plugin.PluginGuardedAction.fileDelete(paths: paths),
          ),
    checkMoveSourceRefusal: !move || sourceServerId == null
        ? null
        : (paths) => guardRefusal(
            container,
            sourceServerId,
            ffi_plugin.PluginGuardedAction.fileDelete(paths: paths),
          ),
    onRefusal: (refusal) {
      if (context.mounted) {
        unawaited(context.showSheet(title: libL10n.error, child: Text(refusal)));
      }
    },
    onQueued: (ids) => announceQueued(context, ref, ids),
  );
}

/// Context- and Riverpod-free core of [transferEntriesToDirectory], decoupling
/// confirmation sheets, toasts, queue submission, and pinned Monitor backend
/// creation via callbacks.
Future<void> transferEntriesToDirectoryWith({
  required List<FileDragEntry> entries,
  required FileRef Function(String path) sourceRefOf,
  required FileBackend sourceBackend,
  required VoidCallback refreshSource,
  required FileBackend targetBackend,
  required FileRef Function(String path) targetRefOf,
  required String targetDir,
  required VoidCallback refreshTarget,
  required bool move,
  required int Function(FileTransfer transfer) enqueueTransfer,
  required ConfirmReplaceEntries confirmReplace,
  ReplaceRefusalChecker? checkReplaceRefusal,
  ReplaceRefusalChecker? checkMoveSourceRefusal,
  void Function(String refusal)? onRefusal,
  bool samePane = false,
  bool Function()? isMounted,
  ConflictErrorReporter? onError,
  void Function(String message)? onSuccess,
  Future<void> Function(List<int> queuedIds)? onQueued,
  MonitorFileBackend Function(MonitorFileRef ref)? openMonitorBackend,
  MonitorRouteSignatureReader? readLiveMonitorRouteSignature,
}) async {
  if (entries.isEmpty) return;
  bool alive() => isMounted?.call() ?? true;
  final reportError = onError ?? Toast.error;
  final reportSuccess = onSuccess ?? Toast.success;
  void reportRefusal(String refusal) {
    if (onRefusal != null) {
      onRefusal(refusal);
    } else {
      reportError(libL10n.error, body: refusal);
    }
  }
  final openMonitor = openMonitorBackend ?? MonitorFileBackend.forRef;

  final windowsDest = targetBackend.traits.windowsPaths;
  var skippedInvalid = false;
  final validEntries = <FileDragEntry>[];
  for (final entry in entries) {
    if (!isValidFileEntryNameForTarget(entry.name, windows: windowsDest)) {
      skippedInvalid = true;
      continue;
    }
    validEntries.add(entry);
  }
  if (skippedInvalid) {
    reportError(libL10n.invalid);
  }
  final planned = [
    for (final entry in validEntries)
      (
        entry: entry,
        from: sourceRefOf(entry.fullPath),
        to: targetRefOf(BrowsePath.join(targetDir, entry.name)),
      ),
  ].where(
    (p) => canSendEntry(
      p.from,
      p.to,
      isDir: p.entry.isDir,
      onError: reportError,
    ),
  ).toList();
  if (planned.isEmpty) return;

  // For route-backed Monitor targets, preflight strictly on the route captured
  // by the target pane rather than the live browser backend so a failover
  // cannot check filenames or queue writes on a different agent.
  MonitorFileBackend? pinnedPreflightBackend;
  FileBackend preflightTarget = targetBackend;
  if (targetBackend is MonitorFileBackend &&
      targetBackend.serverSpi != null &&
      planned.first.to is MonitorFileRef) {
    final targetRef = planned.first.to as MonitorFileRef;
    if (targetRef.pinnedNodeId == null) {
      reportError(libL10n.fail);
      return;
    }
    pinnedPreflightBackend = openMonitor(targetRef);
    preflightTarget = pinnedPreflightBackend;
  }

  final ({SettledNames? settled, String? pinnedNodeId, RouteGraph? pinnedGraph})
  preflight;
  try {
    preflight = await settleTakenNamesPinnedWith(
      preflightTarget,
      [
        for (final p in planned)
          (name: p.entry.name, isDir: p.entry.isDir, path: p.to.path),
      ],
      isMounted: alive,
      confirmReplace: confirmReplace,
      checkReplaceRefusal: checkReplaceRefusal,
      onRefusal: onRefusal,
      onError: reportError,
      readLiveMonitorRouteSignature: readLiveMonitorRouteSignature,
    );
  } finally {
    if (pinnedPreflightBackend != null) {
      unawaited(pinnedPreflightBackend.close().catchError((_) {}));
    }
  }
  final (:settled, :pinnedNodeId, :pinnedGraph) = preflight;
  if (settled == null) return;

  final queuedIds = <int>[];
  var renamedAny = false;
  MonitorFileBackend? pinnedRenameBackend;

  bool sameVerifiedMonitorRoute(MonitorFileRef a, MonitorFileRef b) {
    if (a.spi.id != b.spi.id || a.pinnedNodeId == null) return false;
    if (a.pinnedNodeId != b.pinnedNodeId) return false;
    final graphA = a.effectiveRouteGraph;
    final graphB = b.effectiveRouteGraph;
    final sigA = RouteDialService.routeChainSignatureFor(
      graphA,
      a.pinnedNodeId!,
    );
    final sigB = RouteDialService.routeChainSignatureFor(
      graphB,
      b.pinnedNodeId!,
    );
    return sigA != null && sigA == sigB;
  }

  bool canDirectMoveEntry(
    FileRef from,
    FileRef effectiveTo, {
    required bool replace,
  }) =>
      move &&
      !replace &&
      sameFileSystem(from, effectiveTo) &&
      (from is! MonitorFileRef ||
          effectiveTo is! MonitorFileRef ||
          sameVerifiedMonitorRoute(from, effectiveTo));

  FileRef resolveEffectiveTo(FileRef to) =>
      to is MonitorFileRef &&
          pinnedNodeId != null &&
          (to.pinnedNodeId == null || to.pinnedNodeId == pinnedNodeId)
      ? to.withPinnedNode(pinnedNodeId, routeGraph: pinnedGraph)
      : to;

  final readSignature =
      readLiveMonitorRouteSignature ?? readDefaultMonitorRouteSignature;
  final targetSpi = targetBackend is MonitorFileBackend
      ? targetBackend.serverSpi
      : null;
  final pinnedRouteSignature =
      pinnedNodeId != null && pinnedGraph != null
      ? RouteDialService.routeChainSignatureFor(pinnedGraph, pinnedNodeId)
      : null;
  bool monitorRouteStale() {
    if (targetSpi == null ||
        pinnedNodeId == null ||
        pinnedRouteSignature == null) {
      return false;
    }
    return readSignature(targetSpi, pinnedNodeId) != pinnedRouteSignature;
  }

  var queuedMoveRefused = false;
  if (move && checkMoveSourceRefusal != null) {
    final nonDirectMovePaths = [
      for (final (:entry, :from, :to) in planned)
        if (settled.go.contains(to.path) &&
            !canDirectMoveEntry(
              from,
              resolveEffectiveTo(to),
              replace: settled.replacing.containsKey(to.path),
            ))
          entry.fullPath,
    ];
    if (nonDirectMovePaths.isNotEmpty) {
      final refusal = await checkMoveSourceRefusal(nonDirectMovePaths);
      if (!alive()) return;
      if (refusal != null) {
        reportRefusal(refusal);
        queuedMoveRefused = true;
      }
      if (monitorRouteStale()) {
        reportError(
          libL10n.fail,
          body: '${StaleDestinationException(targetSpi!.name)}',
        );
        return;
      }
    }
  }

  final exdevRefusals = <String>{};
  try {
    for (final (:entry, :from, :to) in planned) {
      if (!settled.go.contains(to.path)) continue;
      final approved = settled.replacing[to.path];
      final replace = approved != null;
      final effectiveTo = resolveEffectiveTo(to);
      // A replacement goes through the transfer, which keeps what is there
      // until the copy can take its place. For Monitor moves, only take the
      // direct rename fast path when source and preflight destination match
      // the exact same pinned Monitor route, and execute rename through a
      // backend restricted to that route.
      final canDirectMove = canDirectMoveEntry(
        from,
        effectiveTo,
        replace: replace,
      );
      if (canDirectMove) {
        try {
          final renameBackend = effectiveTo is MonitorFileRef
              ? (pinnedRenameBackend ??= openMonitor(effectiveTo))
              : sourceBackend;
          await renameBackend.rename(
            entry.fullPath,
            effectiveTo.path,
            replace: false,
          );
          renamedAny = true;
          continue;
        } on DestinationExistsException {
          reportError(l10n.nameAlreadyExistsFmt(entry.name));
          continue;
        } catch (e) {
          if (!isCrossDeviceRenameError(e)) {
            reportError(libL10n.fail, body: '$e');
            continue;
          }
          // Falling back from EXDEV rename to copy-then-delete removes the
          // source on the origin server, so enforce file-delete guards first.
          if (checkMoveSourceRefusal != null) {
            final refusal = await checkMoveSourceRefusal([entry.fullPath]);
            if (!alive()) break;
            if (refusal != null) {
              exdevRefusals.add(refusal);
              continue;
            }
            if (monitorRouteStale()) {
              reportError(
                libL10n.fail,
                body: '${StaleDestinationException(targetSpi!.name)}',
              );
              break;
            }
          }
        }
      } else if (queuedMoveRefused) {
        continue;
      }

      queuedIds.add(
        enqueueTransfer(
          FileTransfer(
            from: from,
            to: effectiveTo,
            isDir: entry.isDir,
            move: move,
            replace: replace,
            approved: approved,
          ),
        ),
      );
    }
  } finally {
    await pinnedRenameBackend?.close();
  }

  if (exdevRefusals.isNotEmpty && alive()) {
    reportRefusal(exdevRefusals.join('\n'));
  }

  if (renamedAny) {
    refreshSource();
    if (!samePane) refreshTarget();
    if (queuedIds.isEmpty) reportSuccess(libL10n.success);
  }
  if (queuedIds.isNotEmpty && alive() && onQueued != null) {
    await onQueued(queuedIds);
  }
}
