import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/file/file_transport_coordinator.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/file/transfer_refs.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/view/page/file/args.dart';
import 'package:server_box/view/page/file/send_to_backend.dart';
import 'package:server_box/view/page/file/send_to_conflicts.dart';
import 'package:server_box/view/page/file/send_to_dir_transfer.dart';
import 'package:server_box/view/page/file/send_to_rules.dart';
import 'package:server_box/view/page/file/transfer_announce.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/widget/server_picker.dart';

export 'package:server_box/view/page/file/send_to_conflicts.dart'
    show OutgoingEntry, SettledNames, settleTakenNames, settleTakenNamesPinned;
export 'package:server_box/view/page/file/send_to_dir_transfer.dart'
    show transferEntriesToDirectory;
export 'package:server_box/view/page/file/send_to_rules.dart'
    show
        canTransferEntry,
        canTransferTo,
        sameFileSystem,
        serverFileRef,
        serverFilesUseAgent;

/// Ask where [source] should go, and queue the transfer.
///
/// [isDir] because a directory is a whole tree, and the two fast single-file
/// paths cannot carry one — the browser knows which it is, having listed it.
///
/// One flow for every pair. It used to be two half-flows that between them
/// could only express a server and this device: the local page's "upload"
/// picked a server, and the SFTP page's "download" picked nothing at all
/// because there was only one place a download could land. Neither could name
/// two servers, and neither could name this device twice.
Future<void> sendTo(
  BuildContext context,
  WidgetRef ref, {
  required FileRef source,
  required bool isDir,
  bool reuseDestination = false,
}) async {
  final chosen = await _askDestination(context, ref, reuse: reuseDestination);
  if (chosen == null || !context.mounted) return;
  final destination = _destinationOf(ref, chosen, source);
  if (destination == null) {
    _last = null;
    Toast.error(libL10n.fail);
    return;
  }
  if (!canSendEntry(source, destination, isDir: isDir)) return;

  final queue = ref.read(fileTransferProvider.notifier);
  final settledResult = await settleTakenAt(
    context,
    ref,
    destination,
    [(name: source.name, isDir: isDir, path: destination.path)],
    // When the user explicitly picked this directory in a specific transport's
    // file browser, do not silently substitute the other transport's filesystem
    // (which may have a different chroot or root layout); clear `_last` on
    // failure so the user can re-pick on an available transport.
    allowTransportFallback: chosen.transport == null,
    validateResolved: (resolvedDest) =>
        canSendEntry(source, resolvedDest, isDir: isDir),
    onResetLast: () => _last = null,
  );
  if (settledResult == null ||
      settledResult.settled.go.isEmpty ||
      !context.mounted) {
    return;
  }
  final resolvedDestination = settledResult.resolvedRef;
  final settled = settledResult.settled;

  final id = queue.add(
    FileTransfer(
      from: source,
      to: resolvedDestination,
      isDir: isDir,
      replace: settled.replacing.containsKey(resolvedDestination.path),
      approved: settled.replacing[resolvedDestination.path],
    ),
  );
  await announceQueued(context, ref, [id]);
}

/// Ask once where every one of [sources] (files, not directories) should go,
/// and queue them all.
///
/// Answers each transfer's end — whether it finished — or null when nothing
/// was queued because the user backed out of a question.
Future<List<Future<bool>>?> sendFilesTo(
  BuildContext context,
  WidgetRef ref, {
  required List<FileRef> sources,
}) async {
  if (sources.isEmpty) return const [];
  final chosen = await _askDestination(context, ref);
  if (chosen == null || !context.mounted) return null;

  final queue = ref.read(fileTransferProvider.notifier);
  final pairs = <({FileRef source, FileRef destination})>[];
  for (final source in sources) {
    final destination = _destinationOf(ref, chosen, source);
    if (destination == null) {
      _last = null;
      Toast.error(libL10n.fail);
      return null;
    }
    if (canSendEntry(source, destination, isDir: false)) {
      pairs.add((source: source, destination: destination));
    }
  }
  if (pairs.isEmpty) return const [];
  final validPairs = <({FileRef source, FileRef destination})>[];
  final settledResult = await settleTakenAt(
    context,
    ref,
    pairs.first.destination,
    [
      for (final p in pairs)
        (name: p.source.name, isDir: false, path: p.destination.path),
    ],
    allowTransportFallback: chosen.transport == null,
    onResetLast: () => _last = null,
    filterItems: (resolvedTemplate) {
      validPairs.clear();
      final seenPaths = <String>{};
      final filtered = <OutgoingEntry>[];
      for (final (:source, :destination) in pairs) {
        final resolvedDest = applyResolvedTransport(
          destination,
          resolvedTemplate,
        );
        if (!canSendEntry(source, resolvedDest, isDir: false)) continue;
        // Two incoming files sharing the same basename cannot both land at the
        // same destination path without clobbering each other; report the
        // collision explicitly instead of silently overwriting a map entry.
        if (!seenPaths.add(resolvedDest.path)) {
          Toast.error(l10n.nameAlreadyExistsFmt(source.name));
          continue;
        }
        validPairs.add((source: source, destination: resolvedDest));
        filtered.add(
          (name: source.name, isDir: false, path: resolvedDest.path),
        );
      }
      return filtered;
    },
  );
  if (settledResult == null || !context.mounted) return null;
  final settled = settledResult.settled;

  final ids = <int>[];
  final ends = <Future<bool>>[];
  for (final (:source, destination: resolvedDestination) in validPairs) {
    if (!settled.go.contains(resolvedDestination.path)) continue;
    final pinnedDest = applyResolvedTransport(
      resolvedDestination,
      settledResult.resolvedRef,
    );
    final end = Completer<bool>();
    ids.add(
      queue.add(
        FileTransfer(
          from: source,
          to: pinnedDest,
          replace: settled.replacing.containsKey(pinnedDest.path),
          approved: settled.replacing[pinnedDest.path],
        ),
        completer: end,
      ),
    );
    ends.add(end.future);
  }
  if (context.mounted) await announceQueued(context, ref, ids);
  return ends;
}

/// [_last] when [reuse] and there is one; otherwise asked, and remembered.
///
/// A directory is picked on the server as it was when the picker opened; one
/// edited to reach elsewhere meanwhile is asked about again, since that path
/// was chosen on the other endpoint.
Future<_Destination?> _askDestination(
  BuildContext context,
  WidgetRef ref, {
  bool reuse = false,
}) async {
  if (reuse && _last != null) {
    final remembered = _last!;
    var routeValid = true;
    if (remembered.transport == ServerTransport.monitorHttp) {
      final spi = _serverOf(ref, remembered.place);
      final nodeId = remembered.monitorNodeId;
      final expectedSig = remembered.monitorRouteSignature;
      if (spi == null ||
          !SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor) ||
          nodeId == null ||
          expectedSig == null) {
        routeValid = false;
      } else {
        final liveSig = RouteDialService.routeChainSignatureFor(
          RouteDialService.snapshotGraph(spi),
          nodeId,
        );
        if (liveSig != expectedSig) routeValid = false;
      }
    }
    if (routeValid) return remembered;
    _last = null;
  }
  final place = await _pickPlace(context);
  if (place == null || !context.mounted) return null;
  while (true) {
    final before = _serverOf(ref, place);
    final beforeDigest = before == null
        ? null
        : computeFileEndpointRouteDigest(before);
    final picked = await _pickDir(context, ref, place);
    if (picked == null || !context.mounted) return null;
    final after = _serverOf(ref, place);
    if (before == null || after == null) {
      if (place is _Device) return _last = _Destination(place, picked.dir);
      Toast.error(libL10n.fail);
      return null;
    }
    if (isSameFileEndpoint(before, after) &&
        beforeDigest == computeFileEndpointRouteDigest(after)) {
      return _last = _Destination(
        place,
        picked.dir,
        transport: picked.transport,
        monitorNodeId: picked.monitorNodeId,
        monitorRouteSignature: picked.monitorRouteSignature,
      );
    }
  }
}

/// The server [place] names, as it is now; null for this device or a server
/// gone since.
Spi? _serverOf(WidgetRef ref, _Place place) => switch (place) {
  _Device() => null,
  _Server(:final spiId) => ref.read(serversProvider).servers[spiId],
};

/// Null when the chosen server is gone since, or [source]'s name is not a
/// valid single entry name for the chosen destination.
FileRef? _destinationOf(WidgetRef ref, _Destination chosen, FileRef source) {
  FileRef? targetDir;
  switch (chosen.place) {
    case _Device():
      targetDir = LocalFileRef(chosen.dir);
    case _Server(:final spiId):
      // As the server is now, not as it was when picked: a remembered
      // destination outlives an edit of its host.
      final spi = ref.read(serversProvider).servers[spiId];
      if (spi == null) return null;
      // Preserve the exact transport the user browsed in the directory picker
      // so a concurrent background transport switch cannot resolve the picked
      // path onto a different filesystem (e.g. a chrooted SFTP root).
      if (chosen.transport case final picked?) {
        targetDir = switch (picked) {
          ServerTransport.local => SpiRouteQuery.isLocalServer(spi)
              ? LocalFileRef(chosen.dir, guardServerId: spi.id)
              : null,
          ServerTransport.monitorHttp =>
            SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor)
                ? TransferRefs.monitorForServer(
                    spi,
                    chosen.dir,
                    pinnedNodeId: chosen.monitorNodeId,
                  )
                : null,
          ServerTransport.ssh =>
            SpiRouteQuery.hasEnabledKind(spi, NodeKind.ssh)
                ? TransferRefs.sshForServer(spi, chosen.dir)
                : null,
        };
      } else {
        // The same order `ServerFilePage` browses in, so what a file is sent
        // over is what the browser showed it over.
        targetDir = serverFileRef(ref, spi, chosen.dir);
      }
  }
  if (targetDir == null) return null;
  final windowsDest = targetDir is LocalFileRef && Platform.isWindows;
  if (!isValidFileEntryNameForTarget(source.name, windows: windowsDest)) {
    return null;
  }
  return targetDir.child(source.name);
}

/// Where the last send went, so a batch asks once rather than once per file.
///
/// Deliberately not remembered across a batch's end: "the same place as last
/// time" is a guess, and a guess about where a file lands is the wrong thing
/// to be confident about.
_Destination? _last;

class _Destination {
  const _Destination(
    this.place,
    this.dir, {
    this.transport,
    this.monitorNodeId,
    this.monitorRouteSignature,
  });
  final _Place place;
  final String dir;

  /// The transport the user actually browsed when picking [dir], or null for
  /// local device destinations.
  final ServerTransport? transport;

  /// The exact Monitor route node ID that answered while picking [dir], if
  /// browsed over Monitor.
  final String? monitorNodeId;

  /// Canonical route-chain signature of [monitorNodeId] when picked, so
  /// in-place URL/hop edits invalidate remembered-destination reuse.
  final String? monitorRouteSignature;
}

/// Somewhere files can be put.
sealed class _Place {
  const _Place();
}

final class _Device extends _Place {
  const _Device();
}

final class _Server extends _Place {
  const _Server(this.spiId);
  final String spiId;
}

/// This device, or one of the servers that can carry files.
///
/// A picker rather than the file tab's own list, because this is a question
/// about one file and answering it should not disturb what is open.
Future<_Place?> _pickPlace(BuildContext context) async {
  final pick = await pickServerOr<_Place>(
    context,
    title: libL10n.select,
    where: canTransferTo,
    extras: [
      ServerPickerExtra(
        icon: Icons.smartphone,
        title: libL10n.device,
        value: const _Device(),
      ),
    ],
  );
  return switch (pick) {
    null => null,
    PickedServer(:final spi) => _Server(spi.id),
    PickedExtra(:final value) => value,
  };
}

/// Which directory there, in that place's own browser, paired with the
/// transport, answering Monitor node, and route-chain signature that served it.
Future<
  ({
    String dir,
    ServerTransport? transport,
    String? monitorNodeId,
    String? monitorRouteSignature,
  })?
>
_pickDir(
  BuildContext context,
  WidgetRef ref,
  _Place place,
) async {
  switch (place) {
    case _Device():
      final dir = await AppRoutes.openLocalFiles(
        context,
        const LocalFilePageArgs(isPickDir: true),
      );
      return dir == null
          ? null
          : (
              dir: dir,
              transport: null,
              monitorNodeId: null,
              monitorRouteSignature: null,
            );
    // The resolving page, not the SFTP one: a destination reached through its
    // agent's file API is still a place a file can be sent to.
    case _Server(:final spiId):
      final spi = ref.read(serversProvider).servers[spiId];
      if (spi == null) return null;
      ServerTransport? pickedTransport;
      String? pickedMonitorPath;
      String? pickedMonitorNodeId;
      String? pickedMonitorSig;
      final dir = await AppRoutes.openServerFiles(
        context,
        ServerFilePageArgs(
          spi: spi,
          isSelect: true,
          onTransportChanged: (t) => pickedTransport = t,
          onMonitorNodeChanged: (path, nodeId, sig) {
            pickedMonitorPath = path;
            pickedMonitorNodeId = nodeId;
            pickedMonitorSig = sig;
          },
        ),
      );
      if (dir == null) return null;
      if (pickedTransport == ServerTransport.monitorHttp) {
        final hasConfirmedListing =
            pickedMonitorPath == dir &&
            pickedMonitorNodeId != null &&
            pickedMonitorSig != null;
        if (!hasConfirmedListing) {
          Toast.error(libL10n.fail);
          return null;
        }
        return (
          dir: dir,
          transport: pickedTransport,
          monitorNodeId: pickedMonitorNodeId,
          monitorRouteSignature: pickedMonitorSig,
        );
      }
      return (
        dir: dir,
        transport: pickedTransport,
        monitorNodeId: null,
        monitorRouteSignature: null,
      );
  }
}
