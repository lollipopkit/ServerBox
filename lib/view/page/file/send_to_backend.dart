import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/file/file_transport_coordinator.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/provider/plugin/plugin_guards.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi_plugin;
import 'package:server_box/view/page/file/send_to_conflicts.dart';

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
}) {
  final targetServerId = destination.serverId;
  final container = targetServerId == null
      ? null
      : ProviderScope.containerOf(context, listen: false);
  return settleTakenAtWith(
    coordinator: FileTransportCoordinator.fromRef(
      ref,
      isMounted: () => context.mounted,
    ),
    destination: destination,
    items: items,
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
    allowTransportFallback: allowTransportFallback,
    validateResolved: validateResolved,
    filterItems: filterItems,
    onResetLast: onResetLast,
  );
}

/// Context- and Riverpod-free core of [settleTakenAt], accepting an injected
/// [FileTransportCoordinator] and UI callbacks so open-time and stat-time
/// dual-transport failover can be unit-tested directly.
Future<({SettledNames settled, FileRef resolvedRef})?> settleTakenAtWith({
  required FileTransportCoordinator coordinator,
  required FileRef destination,
  required List<OutgoingEntry> items,
  required ConfirmReplaceEntries confirmReplace,
  ReplaceRefusalChecker? checkReplaceRefusal,
  void Function(String refusal)? onRefusal,
  bool Function()? isMounted,
  ConflictErrorReporter? onError,
  MonitorRouteSignatureReader? readLiveMonitorRouteSignature,
  bool allowTransportFallback = true,
  bool Function(FileRef resolvedRef)? validateResolved,
  List<OutgoingEntry> Function(FileRef resolvedRef)? filterItems,
  VoidCallback? onResetLast,
}) async {
  bool alive() => isMounted?.call() ?? true;
  final reportError = onError ?? Toast.error;

  Future<({SettledNames settled, FileRef resolvedRef})?> runOn(
    ({FileBackend backend, FileRef resolvedRef}) opened, {
    required bool raiseTransportErrors,
  }) async {
    try {
      if (!alive()) return null;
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
          await settleTakenNamesPinnedWith(
            opened.backend,
            effectiveItems,
            isMounted: alive,
            confirmReplace: confirmReplace,
            checkReplaceRefusal: checkReplaceRefusal,
            onRefusal: onRefusal,
            onError: reportError,
            readLiveMonitorRouteSignature: readLiveMonitorRouteSignature,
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
    opened = await coordinator.openDestinationBackend(
      destination,
      allowFallback: allowTransportFallback,
    );
  } catch (e) {
    if (e is StaleDestinationException || !allowTransportFallback) {
      onResetLast?.call();
    }
    reportError(libL10n.fail, body: '$e');
    return null;
  }

  final fallbackDigest = allowTransportFallback
      ? coordinator.alternateEndpointDigest(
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
    if (!hasFallback || !isStatTransportFailure(e) || !alive()) {
      if (!allowTransportFallback) onResetLast?.call();
      reportError(libL10n.fail, body: '$e');
      return null;
    }
    final FileRef? fallbackRef;
    try {
      fallbackRef = coordinator.alternateTransportRef(
        opened.resolvedRef,
        expectedDigest: fallbackDigest,
        expectedEndpointKey: destinationEndpointKey,
      );
    } catch (fallbackErr) {
      if (fallbackErr is StaleDestinationException) onResetLast?.call();
      reportError(libL10n.fail, body: '$e');
      return null;
    }
    if (fallbackRef == null) {
      reportError(libL10n.fail, body: '$e');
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
      fallbackOpened = await coordinator.openDestinationBackend(
        fallbackRef,
        allowFallback: false,
        isFallbackRetry: true,
      );
    } catch (fallbackErr) {
      if (fallbackErr is StaleDestinationException) onResetLast?.call();
      reportError(libL10n.fail, body: '$e');
      return null;
    }
    return runOn(fallbackOpened, raiseTransportErrors: false);
  }
}
