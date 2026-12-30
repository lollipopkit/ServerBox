import 'package:server_box/data/model/file/file_backend.dart';

/// One entry of the agent's files API, as its `EntryView` describes it: what
/// the file browser shows, and the `version` a conditional write names.
final class MonitorFsEntry {
  const MonitorFsEntry(this.entry, {this.version});

  factory MonitorFsEntry.fromJson(Map<String, dynamic> json) {
    final name = json['name'];
    final size = json['size'];
    final modified = json['modified'];
    final mode = json['mode'];
    final linkTarget = json['link_target'];
    final version = json['version'];
    return MonitorFsEntry(
      FileEntry(
        name: name is String ? name : '',
        kind: switch (json['kind']) {
          'dir' => FileKind.dir,
          'file' => FileKind.file,
          'link' => FileKind.link,
          _ => FileKind.other,
        },
        size: size is num && size.isFinite ? size.toInt() : null,
        // Seconds on the wire, as SFTP reports them, so both remote backends
        // speak one unit.
        modified: modified is num && modified.isFinite
            ? DateTime.fromMillisecondsSinceEpoch(modified.toInt() * 1000)
            : null,
        mode: mode is num && mode.isFinite ? mode.toInt() : null,
        linkTarget: linkTarget is String ? linkTarget : null,
      ),
      version: version is String ? version : null,
    );
  }

  final FileEntry entry;

  /// Null from an agent that does not report one.
  final String? version;
}
