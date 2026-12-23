import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:meta/meta.dart';

/// What [SandboxImport.run] found, so the UI can say so afterwards.
enum SandboxImportResult {
  /// Nothing to do: not macOS, a build signed sandboxed, an install that
  /// already has data of its own, or the import already happened.
  skipped,

  /// No sandboxed install to take data from.
  notFound,

  /// macOS would not let this process read the other build's container.
  denied,

  /// The container's boxes are encrypted with a key this build cannot read, so
  /// copying them would produce data nothing can open.
  noKey,

  /// The data was copied in.
  imported,

  /// The copy failed. The next launch tries again from scratch.
  failed;

  /// Whether the user is looking at an empty app that did not have to be one.
  bool get needsExplaining => this == denied || this == noKey || this == failed;
}

/// Taking over the data of the sandboxed build, once.
///
/// macOS shipped two builds of this app: the App Store one, sandboxed, and the
/// DMG one, not. The App Store build is no longer made; this is how someone
/// still on it moves to the DMG without losing anything.
///
/// TODO(migration): remove, with `SandboxImportNotice` and its strings, once
/// nobody can still be moving off the App Store build (its last release was
/// before November 2026).
///
/// The sandbox is also a separate data directory: everything installed to date
/// — App Store, and the DMGs that were still sandboxed — keeps its data in
/// `~/Library/Containers/<bundle id>/Data/Documents`, while this build's is
/// `~/Library/Application Support/ServerBox`. Someone who switches would
/// otherwise open an app with no servers in it and no way to tell why.
///
/// So this build copies that container in, once, on the first launch that
/// finds one — before any box is opened, since it rewrites the files those
/// boxes are made of.
abstract final class SandboxImport {
  /// Shared by both builds: they are the same app, signed two ways.
  ///
  /// Written down rather than asked of the running app, because the point is
  /// the *other* build's container. `integration_test/sandbox_import_test`
  /// checks it against the bundle it is running in, so a rename cannot leave
  /// this pointing at a directory nothing writes to.
  static const bundleId = 'com.lollipopkit.toolbox';

  /// Written when the copy finished. Its presence is the whole memory of this
  /// having happened — an install that has since been used must never be
  /// overwritten by a container that has since gone stale.
  static const doneMarker = '.imported_from_sandbox';

  /// Written right before mutating [dest] and atomically renamed to [doneMarker]
  /// after commit completes. Left behind, it says the last commit died halfway
  /// and what is in [dest] may be a torn mixture that must be cleared on retry.
  static const busyMarker = '.importing_from_sandbox';

  /// Hidden staging directory under [dest] where the copy is assembled and
  /// validated before [busyMarker] is written or [dest] is mutated, so a failed
  /// staging attempt leaves [dest] clean and never wipes data saved afterwards.
  static const _stageDirName = '.sandbox_import_stage';

  /// fl_lib's pre-keychain home for the box encryption key. Still read as a
  /// fallback (`_HiveEnc._encryptionKey`), so an install old enough to have it
  /// there can be taken over even if the keychain is not shared.
  static const _legacyHiveKeys = ['hive_key', 'flutter.hive_key'];

  /// The preferences worth carrying over, and how to read each one.
  ///
  /// Named one at a time rather than copied wholesale: the container's plist
  /// also holds this app's pre-Hive settings and macOS's own window state, and
  /// restoring those would be restoring the wrong thing.
  static const _prefKeys = <String, Type>{
    'bak_pwd': String,
    'ime_suggestions': bool,
    'webdav_url': String,
    'webdav_user': String,
    'webdav_pwd': String,
    'webdav_sync': bool,
    'icloud_sync': bool,
    'sync_app_settings': bool,
    'last_ver': int,
  };

  static SandboxImportResult? _result;

  /// What the last [run] concluded, or null before it ran.
  static SandboxImportResult? get result => _result;

  /// The sandboxed build's container, or null off macOS. Its data is under
  /// `Documents`, and its preferences under `Library/Preferences`.
  static String? get containerData {
    final home = Pfs.homeDir;
    if (!isMacOS || home == null) return null;
    return home
        .joinPath('Library')
        .joinPath('Containers')
        .joinPath(bundleId)
        .joinPath('Data');
  }

  /// Call after `PrefStore.shared.init()` and before any store opens a box.
  static Future<SandboxImportResult> run() async {
    // A build signed sandboxed would find its own container here.
    if (!isMacOS || Pfs.isMacSandboxed) {
      return _result = SandboxImportResult.skipped;
    }
    final container = containerData;
    if (container == null) return _result = SandboxImportResult.skipped;

    final result = await importFrom(
      src: Directory(container.joinPath('Documents')),
      dest: Directory(Paths.doc),
      importPrefs: () => importPrefs(
        container
            .joinPath('Library')
            .joinPath('Preferences')
            .joinPath(bundleId),
      ),
      hasKey: hasBoxKey,
    );
    Loggers.app.info('Sandbox import: ${result.name}');
    return _result = result;
  }

  /// Whether this build can decrypt what the sandboxed one wrote.
  ///
  /// The keychain item is the answer for anything recent. Both builds carry
  /// the same team and bundle id, so the data protection keychain should hand
  /// them the same item — but "should" is not a thing to copy data on, and a
  /// missing key is cheap to check and decisive: the sandboxed build cannot
  /// have written an encrypted box without writing one.
  static Future<bool> hasBoxKey() async {
    try {
      if (await SecureStoreProps.hivePwd.read() != null) return true;
    } catch (e) {
      Loggers.app.warning('Read hive key', e);
    }
    return _legacyHiveKeys.any((e) => PrefStore.shared.get<String>(e) != null);
  }

  /// The copy itself, with every outside dependency passed in so a test can
  /// run it against two temporary directories.
  @visibleForTesting
  static Future<SandboxImportResult> importFrom({
    required Directory src,
    required Directory dest,
    required Future<void> Function() importPrefs,
    required Future<bool> Function() hasKey,
  }) async {
    final destDonePath = dest.path.joinPath(doneMarker);
    final destBusyPath = dest.path.joinPath(busyMarker);
    final destStagePath = dest.path.joinPath(_stageDirName);
    if (FileSystemEntity.typeSync(destDonePath, followLinks: false) ==
            FileSystemEntityType.link ||
        FileSystemEntity.typeSync(destBusyPath, followLinks: false) ==
            FileSystemEntityType.link ||
        FileSystemEntity.typeSync(destStagePath, followLinks: false) ==
            FileSystemEntityType.link) {
      return SandboxImportResult.failed;
    }
    final destNames = await _names(dest) ?? const <String>[];
    if (destNames.contains(doneMarker)) return SandboxImportResult.skipped;
    final resuming = destNames.contains(busyMarker);
    if (!resuming && destNames.any(_isData)) return SandboxImportResult.skipped;

    final List<String> srcNames;
    final bool hasLinkedData;
    try {
      final entities = await src.list(followLinks: false).toList();
      srcNames = [
        for (final e in entities)
          if (e is File) _basename(e.path),
      ];
      hasLinkedData = entities.any((e) {
        if (e is! Link) return false;
        final name = _basename(e.path);
        return _isData(name) || name == '${SqliteDb.fileName}-wal';
      });
    } on PathNotFoundException {
      return SandboxImportResult.notFound;
    } on PathAccessException {
      return SandboxImportResult.denied;
    } on FileSystemException catch (e, s) {
      // EPERM / EACCES. Since Sonoma, one app reading another's container is
      // the user's decision, and the answer may have been no.
      const refused = [1, 13];
      if (refused.contains(e.osError?.errorCode)) {
        return SandboxImportResult.denied;
      }
      Loggers.app.warning('List sandbox container', e, s);
      return SandboxImportResult.notFound;
    }

    if (hasLinkedData) return SandboxImportResult.failed;
    if (!srcNames.any(_isData)) return SandboxImportResult.notFound;

    // Before deciding whether the boxes are readable: an old enough install
    // keeps the key here, and that copy is as good as the keychain's.
    await importPrefs();

    if (srcNames.any((e) => e.endsWith('_enc.hive')) && !await hasKey()) {
      return SandboxImportResult.noKey;
    }

    final stage = Directory(destStagePath);
    var committing = false;
    try {
      final stageType = FileSystemEntity.typeSync(
        destStagePath,
        followLinks: false,
      );
      if (stageType == FileSystemEntityType.directory) {
        await stage.delete(recursive: true);
      } else if (stageType == FileSystemEntityType.file) {
        await File(destStagePath).delete();
      } else if (stageType != FileSystemEntityType.notFound) {
        throw FileSystemException(
          'Refusing non-directory staging entry',
          destStagePath,
        );
      }
      await stage.create(recursive: true);
      _copiedBytes = 0;
      _leftBehind = null;
      final watch = Stopwatch()..start();
      await _copyInto(src: src, dest: stage);
      // Verify every destination path before mutating `dest` so a symlink in
      // `dest` aborts cleanly without writing `busyMarker` or wiping user data.
      await _validateCommitTargets(stage: stage, dest: dest);
      // Only write `busyMarker` once staging & validation succeed and we are
      // actually about to mutate `dest`.
      await File(destBusyPath).writeAsString(src.path);
      committing = true;
      if (resuming && !await _clear(dest)) {
        throw FileSystemException(
          'Failed to clear destination before resuming import',
          dest.path,
        );
      }
      await _commitStage(stage: stage, dest: dest);
      Loggers.app.info(
        'Sandbox import: ${_copiedBytes ~/ 1024}KiB in ${watch.elapsedMilliseconds}ms',
      );
      // Publish `doneMarker` by atomically renaming `busyMarker` (which already
      // holds `src.path`) before best-effort removing the now-empty staging dir.
      await File(destBusyPath).rename(destDonePath);
      try {
        await stage.delete(recursive: true);
      } catch (e, s) {
        Loggers.app.warning('Sandbox import stage cleanup', e, s);
      }
      return SandboxImportResult.imported;
    } catch (e, s) {
      Loggers.app.warning('Sandbox import', e, s);
      // Only clear `dest` if commit already started mutating it; once torn
      // data files are cleared (or if writing `busyMarker` itself partially
      // failed on a fresh import), drop `busyMarker` so subsequent user edits
      // in `dest` are never wiped.
      var dropBusyMarker = !committing && !resuming;
      if (committing) {
        try {
          dropBusyMarker = await _clear(dest);
        } catch (ce, cs) {
          Loggers.app.warning('Sandbox import rollback', ce, cs);
        }
      }
      if (dropBusyMarker) {
        try {
          if (FileSystemEntity.typeSync(destBusyPath, followLinks: false) ==
              FileSystemEntityType.file) {
            await File(destBusyPath).delete();
          }
        } catch (ce, cs) {
          Loggers.app.warning('Sandbox import marker cleanup', ce, cs);
        }
      }
      try {
        if (FileSystemEntity.typeSync(destStagePath, followLinks: false) ==
            FileSystemEntityType.directory) {
          await stage.delete(recursive: true);
        }
      } catch (ce, cs) {
        Loggers.app.warning('Sandbox import stage cleanup', ce, cs);
      }
      return SandboxImportResult.failed;
    }
  }

  /// Read the named preferences out of the sandboxed build's plist.
  ///
  /// `defaults` rather than reading the file: preferences are a daemon's to
  /// own, the file is a binary plist, and it holds types (dates, data) that no
  /// converter here would keep straight. Only the keys in [_prefKeys] and the
  /// legacy box key are asked for, and only where this install has nothing of
  /// its own to lose.
  static Future<void> importPrefs(String plistPathWithoutExt) async {
    if (!isMacOS) return;
    if (!await File('$plistPathWithoutExt.plist').exists()) return;

    final existing = PrefStore.shared.keys(includeInternalKeys: true);
    for (final entry in {
      ..._prefKeys,
      for (final key in _legacyHiveKeys) key: String,
    }.entries) {
      final key = entry.key;
      if (existing.contains(key)) continue;
      final raw = await _defaultsRead(plistPathWithoutExt, key);
      if (raw == null) continue;
      final value = parsePref(raw, entry.value);
      if (value == null) continue;
      await PrefStore.shared.set(key, value);
    }
  }

  /// Undo an import whose data turned out not to open.
  ///
  /// The container is only ever read, so nothing is lost by dropping the copy
  /// — and starting empty beats not starting. The marker stays: a second
  /// attempt would fail the same way, and the user is told to bring a backup
  /// file across instead.
  static Future<void> undo() async {
    await _clear(Directory(Paths.doc));
    _result = SandboxImportResult.failed;
  }

  static Object? parsePref(String raw, Type type) {
    final val = raw.trim();
    return switch (type) {
      const (bool) => val == '1' || val.toLowerCase() == 'true',
      const (int) => int.tryParse(val),
      _ => val.isEmpty ? null : val,
    };
  }

  static Future<String?> _defaultsRead(String plist, String key) async {
    try {
      final res = await Process.run('defaults', ['read', plist, key]);
      if (res.exitCode != 0) return null;
      final out = res.stdout;
      return out is String ? out : null;
    } catch (e) {
      Loggers.app.warning('defaults read $key', e);
      return null;
    }
  }

  static Future<List<String>?> _names(Directory dir) async {
    try {
      final entities = await dir.list(followLinks: false).toList();
      return [for (final e in entities) _basename(e.path)];
    } catch (_) {
      return null;
    }
  }

  /// Whether [name] is a file this app keeps its data in.
  ///
  /// Both engines, because an install can be on either: a Hive box until it has
  /// launched the build that migrates, the SQLite database afterwards. Deciding
  /// "this install already has data" or "the container has data" on `.hive`
  /// alone stopped being true the moment anything shipped on SQLite, and
  /// `_clear` skipping the database is what made the recovery in `main.dart`
  /// reopen the very file that had just failed to open.
  static bool _isData(String name) =>
      name.endsWith('.hive') || name == SqliteDb.fileName;

  /// [_isData], plus the files SQLite keeps beside the database.
  ///
  /// Only for deleting. A `-wal` on its own is not data, but leaving one behind
  /// next to a database that was removed is worse than removing both.
  static bool _isDataOrSidecar(String name) =>
      _isData(name) || name.startsWith('${SqliteDb.fileName}-');

  static String _parentOf(String path) {
    final parts = path.split(Pfs.seperator)..removeLast();
    return parts.join(Pfs.seperator);
  }

  static String _basename(String path) => path.split(Pfs.seperator).last;

  /// Everything this app wrote into [dir], and nothing a user put there.
  /// Returns `true` when every matching file was removed cleanly.
  static Future<bool> _clear(Directory dir) async {
    final entities = await _names(dir);
    if (entities == null) return false;
    var ok = true;
    for (final name in entities) {
      if (!_isDataOrSidecar(name) && !name.endsWith('.lock')) continue;
      try {
        await File(dir.path.joinPath(name)).delete();
      } catch (e) {
        ok = false;
        Loggers.app.warning('Clear $name', e);
      }
    }
    return ok;
  }

  /// How much the last copy moved, so a slow first launch is explicable.
  static int _copiedBytes = 0;

  /// Directories that are not copied.
  ///
  /// `cache` is rebuilt on demand. The rest is what the app downloaded into —
  /// SFTP transfers land in `file`, under a directory per server — and it is
  /// unbounded: a first launch that copies it is a first launch that appears
  /// to hang, with no window up yet to say why.
  ///
  /// Left where they are rather than deleted, and said so afterwards, which is
  /// the difference between leaving files behind and losing them. [leftBehind]
  /// is what the notice reads.
  ///
  /// `font` and `img` are *not* here: they are small and the settings point
  /// straight into them, so a build without them has a font path and a
  /// terminal background that name files it does not have.
  static const _skipDirs = {'cache', 'file', 'dl', 'video', 'audio'};

  /// Where the user's downloaded files stayed, or null when there were none.
  static String? _leftBehind;

  /// The directory the copy did not bring across, for the notice to name.
  static String? get leftBehind => _leftBehind;

  static const _maxCopyDepth = 64;

  /// Read-only pre-flight check verifying no path under [dest] corresponding
  /// to [stage] is a symbolic link before [dest] is modified.
  static Future<void> _validateCommitTargets({
    required Directory stage,
    required Directory dest,
  }) async {
    await for (final entity in stage.list(followLinks: false)) {
      final name = _basename(entity.path);
      final targetPath = dest.path.joinPath(name);
      final targetType = FileSystemEntity.typeSync(
        targetPath,
        followLinks: false,
      );
      if (targetType == FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing to write through destination symlink',
          targetPath,
        );
      }
      if (entity is Directory && targetType == FileSystemEntityType.directory) {
        await _validateCommitTargets(
          stage: entity,
          dest: Directory(targetPath),
        );
      }
    }
  }

  /// Moves completed files and subdirectories from [stage] into [dest],
  /// refusing to write through any symbolic link present in [dest].
  static Future<void> _commitStage({
    required Directory stage,
    required Directory dest,
  }) async {
    await for (final entity in stage.list(followLinks: false)) {
      final name = _basename(entity.path);
      final targetPath = dest.path.joinPath(name);
      final targetType = FileSystemEntity.typeSync(
        targetPath,
        followLinks: false,
      );
      if (targetType == FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing to write through destination symlink',
          targetPath,
        );
      }
      if (entity is Directory) {
        if (targetType == FileSystemEntityType.notFound) {
          await entity.rename(targetPath);
        } else if (targetType == FileSystemEntityType.directory) {
          await _commitStage(stage: entity, dest: Directory(targetPath));
        } else {
          await File(targetPath).delete();
          await entity.rename(targetPath);
        }
      } else if (entity is File) {
        if (targetType == FileSystemEntityType.directory) {
          await Directory(targetPath).delete(recursive: true);
        }
        await entity.rename(targetPath);
      }
    }
  }

  static Future<void> _copyInto({
    required Directory src,
    required Directory dest,
    int depth = 0,
  }) async {
    if (depth > _maxCopyDepth) {
      throw FileSystemException(
        'Sandbox import exceeded maximum directory depth ($_maxCopyDepth)',
        src.path,
      );
    }
    await for (final entity in src.list(followLinks: false)) {
      if (entity is Link) continue;
      final name = _basename(entity.path);
      if (name.isEmpty ||
          name == '.' ||
          name == '..' ||
          name.contains('/') ||
          name.contains('\x00')) {
        continue;
      }

      // Markers, `.DS_Store`, and whatever else is not the app's.
      if (name.startsWith('.')) continue;

      // A lock belongs to the process that holds it, not to the data.
      if (name.endsWith('.lock')) continue;

      if (entity is Directory) {
        if (_skipDirs.contains(name)) {
          // Only what the user would look for. An empty downloads directory is
          // not something to tell anyone about.
          if (name != 'cache' &&
              await entity.list(followLinks: false).isEmpty == false) {
            _leftBehind ??= _parentOf(entity.path);
          }
          continue;
        }
        final childPath = dest.path.joinPath(name);
        if (FileSystemEntity.typeSync(childPath, followLinks: false) ==
            FileSystemEntityType.link) {
          throw FileSystemException(
            'Refusing to write through destination symlink',
            childPath,
          );
        }
        final child = Directory(childPath);
        await child.create(recursive: true);
        await _copyInto(src: entity, dest: child, depth: depth + 1);
        continue;
      }

      if (entity is File) {
        // sqlite's shared-memory file belongs to the processes that had the
        // database open, not to the database. Carried across it describes a
        // WAL index that no longer exists, and sqlite either rebuilds it or
        // refuses — the first is wasted, the second is a broken app. It is
        // rebuilt from the `-wal`, which does come across.
        //
        // By exact name, not by suffix: a file of the user's own that happens
        // to end in `-shm` is theirs and should come across.
        if (name == '${SqliteDb.fileName}-shm') continue;

        final outPath = dest.path.joinPath(name);
        if (FileSystemEntity.typeSync(outPath, followLinks: false) ==
            FileSystemEntityType.link) {
          throw FileSystemException(
            'Refusing to write through destination symlink',
            outPath,
          );
        }
        await entity.copy(outPath);
        _copiedBytes += await entity.length();
      }
    }
  }
}
