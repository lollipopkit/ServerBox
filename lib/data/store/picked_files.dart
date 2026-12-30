import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/theme.dart';
import 'package:path/path.dart' as p;
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/store/store_hooks.dart';
import 'package:server_box/data/store/stores.dart';

/// A file the person picked, and the setting that points at it.
final class _Role {
  const _Role(this.path, this.dir, this.prefix, {this.applied});

  /// The device-local path key: each device keeps its own copy.
  final SqlitePropDefault<String> Function() path;
  final String Function() dir;

  /// What a copy written here is named after, as the page that picks it
  /// names its own; null keeps the file's name (a terminal font's family).
  final String? prefix;

  /// After a copy came in, or the file went.
  final FutureOr<void> Function(String path)? applied;
}

/// The files the settings point at, synced as records of their own (`file`,
/// by role): fonts and background images. A send stamps a role whose file
/// changed here ([stamp]); one that came in is written beside the others and
/// pointed at ([install]).
abstract final class PickedFiles {
  static const c = 'file';

  static final _roles = <String, _Role>{
    'terminalFont': _Role(
      () => Stores.setting.fontPath,
      () => Paths.font,
      null,
      applied: (path) => StoreHooks.loadTerminalFont?.call(path),
    ),
    'terminalBackground': _Role(() => Stores.setting.sshBgImage, () => Paths.img, 'ssh_bg_'),
    'appBackground': _Role(
      () => ThemeHost.settings.appCustomBackgroundPath,
      () => Paths.img,
      'app_bg_',
      applied: _reselectBackground,
    ),
    'appFont': _Role(
      () => ThemeHost.settings.appImportedFontPath,
      () => Paths.font,
      'app_ui_',
      applied: (_) => AppFont.loadStored(),
    ),
  };

  /// `path|size|ms`; null for a file that is not there.
  static String? _fingerprint(String path) {
    if (path.isEmpty) return null;
    final stat = File(path).statSync();
    if (stat.type != FileSystemEntityType.file) return null;
    return '$path|${stat.size}|${stat.modified.millisecondsSinceEpoch}';
  }

  /// Public wrapper around [_fingerprint] for path-migration callers.
  static String? fingerprintOf(String path) => _fingerprint(path);

  /// Updates `seen:file:<role>` in place when a local migration relocated the
  /// same file from [fromFingerprint] to [toPath], so the next sync does not
  /// mistake the relocation for a user edit and overwrite a newer remote copy.
  ///
  /// Leaves `sync_state` untouched when no prior matching record exists.
  static void rebaseSeen(
    String role, {
    required String fromFingerprint,
    required String toPath,
  }) {
    if (!SqliteDb.isOpen) return;
    final key = 'seen:$c:$role';
    final row = SqliteDb.instance
        .select('SELECT v FROM sync_state WHERE k = ? LIMIT 1;', [key])
        .firstOrNull;
    if (row?['v'] != fromFingerprint) return;
    final next = _fingerprint(toPath);
    if (next == null) return;
    SyncRecorder.see(c, role, next);
  }

  /// Whether [a] and [b] refer to the same file on disk (handling
  /// case-insensitive filesystems such as APFS and symlinks).
  static Future<bool> isSameFile(String a, String b) async {
    if (a.isEmpty || b.isEmpty) return false;
    try {
      return await FileSystemEntity.identical(a, b);
    } on FileSystemException {
      return false;
    } on ArgumentError {
      return false;
    }
  }

  /// Whether [path] sits directly inside the managed font directory ([dir], or
  /// [Paths.font] by default).
  ///
  /// Rejects relative paths, `..` traversal segments, and symlink escapes when
  /// the paths exist on disk.
  static bool isManaged(String path, {String? dir}) {
    if (path.isEmpty || !p.isAbsolute(path)) return false;
    if (p.split(path).contains('..')) return false;
    final targetDir = dir ?? Paths.font;
    final parentPath = p.dirname(path);
    final normalizedDir = p.normalize(p.absolute(targetDir));
    if (!p.equals(p.normalize(p.absolute(parentPath)), normalizedDir)) {
      // Allow alias differences such as /var vs /private/var when both exist,
      // then fall through to the file-level symlink escape check below.
      try {
        final resolvedParent = Directory(parentPath).resolveSymbolicLinksSync();
        final resolvedTarget = Directory(targetDir).resolveSymbolicLinksSync();
        if (!p.equals(resolvedParent, resolvedTarget)) return false;
      } on FileSystemException {
        return false;
      }
    }
    try {
      if (Directory(parentPath).existsSync() &&
          Directory(targetDir).existsSync()) {
        final resolvedParent = Directory(parentPath).resolveSymbolicLinksSync();
        final resolvedTarget = Directory(targetDir).resolveSymbolicLinksSync();
        if (!p.equals(resolvedParent, resolvedTarget)) return false;
      }
      final file = File(path);
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.link) {
        final resolvedParent = p.dirname(file.resolveSymbolicLinksSync());
        final resolvedTarget = Directory(targetDir).resolveSymbolicLinksSync();
        if (!p.equals(resolvedParent, resolvedTarget)) return false;
      }
    } on FileSystemException {
      return false;
    }
    return true;
  }

  /// Whether [path] is a managed terminal font that may be deleted on replace
  /// or clear.
  ///
  /// Excludes `app_ui_*` files owned by [AppFont], which share [Paths.font].
  static bool canDeleteManaged(String path, {String? dir}) =>
      isManaged(path, dir: dir) && !p.basename(path).startsWith('app_ui_');

  /// Sanitizes a picked or synced filename so it stays inside its target
  /// directory, avoids Windows normalization/reserved-name traps, stays
  /// idempotent across repeated `persistFile`/sync cycles, and keeps distinct
  /// Windows-invalid names separate while preserving any valid extension.
  static String safeFileName(String name, {String fallback = 'font'}) {
    final match = extPattern.firstMatch(name);
    final ext = (match != null && match.start > 0) ? match.group(0)! : '';
    if (!plainNamePattern.hasMatch(name)) {
      return '$fallback$ext';
    }
    if (isValidWindowsFileEntryName(name)) {
      return name;
    }
    final rawStem = ext.isNotEmpty
        ? name.substring(0, name.length - ext.length)
        : name;
    var stem = rawStem
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'^[ .]+|[ .]+$'), '');
    if (stem.isEmpty) stem = fallback;
    if (!isValidWindowsFileEntryName('$stem$ext')) {
      stem = '_$stem';
    }
    // Budget UTF-8 bytes (not UTF-16 code units) with headroom for `-<7-char>`,
    // the extension, and `.part` temp suffixes used during atomic writes.
    final maxStemBytes = (96 - ext.length).clamp(1, 96);
    stem = _truncateUtf8(stem, maxStemBytes).replaceAll(RegExp(r'[ .]+$'), '');
    if (stem.isEmpty) stem = fallback;
    return '$stem-${_nameTag(name)}$ext';
  }

  static String _truncateUtf8(String text, int maxBytes) {
    if (utf8.encode(text).length <= maxBytes) return text;
    final buf = StringBuffer();
    var used = 0;
    for (final rune in text.runes) {
      final ch = String.fromCharCode(rune);
      final len = utf8.encode(ch).length;
      if (used + len > maxBytes) break;
      buf.write(ch);
      used += len;
    }
    return buf.toString();
  }

  static String _nameTag(String name) {
    var hash = 0x811c9dc5;
    for (final unit in name.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(36).padLeft(7, '0');
  }

  /// Stamps each role whose file changed here since it was last seen. One
  /// is gone only once its setting is cleared: a file missing under a path
  /// still set says nothing to the others.
  static void stamp() {
    final now = <String, String>{};
    final unknown = <String>{};
    for (final MapEntry(key: role, value: r) in _roles.entries) {
      final path = r.path().fetch();
      if (path.isEmpty) continue;
      if (_fingerprint(path) case final fingerprint?) {
        now[role] = fingerprint;
      } else {
        unknown.add(role);
      }
    }
    SyncRecorder.stampChanged(c, now, unknown: unknown);
  }

  /// [role]'s file as an op carries it, null when none is picked;
  /// [SyncRecords.silent] when one is picked and its file is not there, as
  /// [stamp] reads it: that says nothing to the others.
  static Future<Object?> read(String role) async {
    final r = _roles[role];
    if (r == null) return null;
    final path = r.path().fetch();
    if (path.isEmpty) return null;
    final file = File(path);
    if (!await file.exists()) return SyncRecords.silent;
    // A font or an image of several megabytes: read and encoded off this
    // isolate, which draws frames.
    return {'name': path.getFileName(), 'data': await _readBase64(path)};
  }

  /// Writes the files [ops] carry and points the settings at them; a null
  /// op removes the role's file. Each recorded at its op's stamp.
  static Future<void> install(List<({String c, String id, String h, Object? d})> ops) async {
    for (final op in ops) {
      final r = _roles[op.id];
      if (r == null) continue;
      try {
        final prop = r.path();
        final old = prop.fetch();
        var path = '';
        if (op.d case {'name': final String name, 'data': final String data}) {
          final ext = extPattern.firstMatch(name)?.group(0) ?? '';
          final fileName = switch (r.prefix) {
            final prefix? => '$prefix${DateTime.now().microsecondsSinceEpoch}$ext',
            null => safeFileName(name),
          };
          path = r.dir().joinPath(fileName);
          await Directory(r.dir()).create(recursive: true);
          final part = '$path.${pid}_${DateTime.now().microsecondsSinceEpoch}.part';
          await _writeBase64(part, data);
          await File(part).rename(path);
        }
        prop.store.set(prop.key, path, updateLastUpdateTsOnSet: false);
        SyncRecorder.see(c, op.id, _fingerprint(path));
        SyncRecorder.receiving(op.h, () => SyncRecorder.record(c, op.id));
        final canDeleteOld = switch (op.id) {
          'terminalFont' => canDeleteManaged(old, dir: r.dir()),
          _ => old.isNotEmpty && File(old).parent.path == r.dir(),
        };
        if (canDeleteOld && !(await isSameFile(old, path))) {
          await File(old).delete().catchError((Object _) => File(old));
        }
        await r.applied?.call(path);
      } catch (e, s) {
        Loggers.app.warning('Sync skipped file ${op.id}', e, s);
      }
    }
    if (ops.isNotEmpty) await RNodes.app.notify();
  }

  /// What a name another device sent may give a file here: nothing that
  /// leaves the directory.
  static final extPattern = RegExp(r'\.[A-Za-z0-9]{1,8}$');
  static final plainNamePattern = RegExp(r'^[^/\\\x00.][^/\\\x00]{0,127}$');

  /// The custom theme draws the custom background: pointed at the new copy
  /// while it is the one selected.
  static void _reselectBackground(String path) {
    final settings = ThemeHost.settings;
    if (settings.appThemePreset.fetch() != ThemePackages.customPreset) return;
    settings.set(settings.appBackgroundPath.key, path, updateLastUpdateTsOnSet: false);
  }
}

// Top-level, so the closure sent to the isolate captures its arguments and
// nothing of the caller's scope.
Future<String> _readBase64(String path) =>
    Isolate.run(() async => base64Encode(await File(path).readAsBytes()));

Future<void> _writeBase64(String path, String data) => Isolate.run(
  () async {
    await File(path).writeAsBytes(base64Decode(data), flush: true);
  },
);
