import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/core/local/files.dart';
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/view/page/file/file_edit.dart';
import 'package:server_box/view/page/file/send_to_conflicts.dart';

/// Queues [source], the file [name] at [remotePath] on the server [serverId],
/// into this device's files, asking first when something is there already: the
/// copy may have been edited since, and is the user's to give up.
Future<void> queueServerDownload(
  BuildContext context,
  WidgetRef ref, {
  required String serverId,
  required String name,
  required String remotePath,
  required FileRef source,
}) async {
  // The transfer worker creates the destination itself, but it runs in an
  // isolate, and on desktop the first write into [Paths.file] is what raises
  // the documents-folder prompt. Here a refusal is answered in front of the
  // user who just asked.
  try {
    await LocalFiles.ensure();
  } catch (e, s) {
    Loggers.app.warning('Prepare ${Paths.file}', e, s);
    if (context.mounted) context.showErrSheet(e, s);
    return;
  }
  if (!context.mounted) return;
  final path = serverLocalPath(serverId, remotePath);
  final settled = await settleTakenNames(context, const LocalFileBackend(), [
    (name: name, isDir: false, path: path),
  ]);
  if (settled == null || settled.go.isEmpty || !context.mounted) return;
  ref.read(fileTransferProvider.notifier).add(
    FileTransfer(
      from: source,
      to: LocalFileRef(path),
      replace: settled.replacing.containsKey(path),
      approved: settled.replacing[path],
    ),
  );
  Toast.show(libL10n.download);
}
