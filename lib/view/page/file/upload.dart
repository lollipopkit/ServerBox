import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/model/file/browse_path.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/view/page/file/args.dart';
import 'package:server_box/view/page/file/send_to.dart';
import 'package:server_box/view/page/file/transfer_announce.dart';
import 'package:server_box/view/page/routes.dart';

/// One file of this device's, from the system's picker or from this app's own
/// files, or null when none was picked.
Future<String?> pickLocalFile(BuildContext context) async {
  final from = await context.showSheet<int>(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Btn.tile(
          icon: const Icon(Icons.open_in_new),
          text: libL10n.system,
          onTap: () => context.popSheet(1),
        ),
        Btn.tile(
          icon: const Icon(Icons.folder),
          text: libL10n.inner,
          onTap: () => context.popSheet(0),
        ),
      ],
    ),
  );
  if (!context.mounted) return null;
  return switch (from) {
    0 => await AppRoutes.openLocalFiles(
      context,
      const LocalFilePageArgs(isPickFile: true),
    ),
    1 => await Pfs.pickFilePath(),
    _ => null,
  };
}

/// Queues this device's files at [paths] into [dir] of [backend], asking about
/// the names already taken there. Answers how each queued transfer ends.
///
/// Through a Monitor, what was asked about is where the files go: the
/// transfers are pinned to the agent that answered.
Future<List<Future<bool>>> queueUploads(
  BuildContext context,
  WidgetRef ref, {
  required FileBackend backend,
  required String dir,
  required FileRef Function(String path) refOf,
  required List<String> paths,
}) async {
  final queue = ref.read(fileTransferProvider.notifier);
  final outgoing = <({FileRef source, FileRef destination, bool isDir})>[];
  final windowsDest = backend.traits.windowsPaths;
  var skippedInvalid = false;
  for (final path in paths) {
    final source = LocalFileRef(isWindows ? path.replaceAll(r'\', '/') : path);
    if (!isValidFileEntryNameForTarget(source.name, windows: windowsDest)) {
      skippedInvalid = true;
      continue;
    }
    final destination = refOf(BrowsePath.join(dir, source.name));
    final isDir = await FileSystemEntity.isDirectory(path);
    if (!canTransferEntry(source, destination, isDir: isDir)) continue;
    outgoing.add((source: source, destination: destination, isDir: isDir));
  }
  if (skippedInvalid) Toast.error(libL10n.invalid);
  if (outgoing.isEmpty || !context.mounted) return const [];

  final (:settled, :pinnedNodeId, :pinnedGraph) = await settleTakenNamesPinned(
    context,
    backend,
    [
      for (final o in outgoing)
        (name: o.source.name, isDir: o.isDir, path: o.destination.path),
    ],
  );
  if (settled == null) return const [];
  final queued = <int>[];
  final ends = <Future<bool>>[];
  for (final (:source, :destination, :isDir) in outgoing) {
    if (!settled.go.contains(destination.path)) continue;
    final end = Completer<bool>();
    ends.add(end.future);
    queued.add(
      queue.add(
        FileTransfer(
          from: source,
          to: destination is MonitorFileRef && pinnedNodeId != null
              ? destination.withPinnedNode(pinnedNodeId, routeGraph: pinnedGraph)
              : destination,
          isDir: isDir,
          replace: settled.replacing.containsKey(destination.path),
          approved: settled.replacing[destination.path],
        ),
        completer: end,
      ),
    );
  }
  if (context.mounted) await announceQueued(context, ref, queued);
  return ends;
}
