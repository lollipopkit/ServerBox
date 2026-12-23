import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:server_box/data/res/terminal.dart';
import 'package:server_box/data/store/picked_files.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/test_db.dart';

void main() {
  group('TerminalFont.load', () {
    test('a missing file is reported as failed', () async {
      await TerminalFont.load('/no/such/dir/font.ttf');
      expect(TerminalFont.failed.value, isTrue);
    });

    test('no file chosen is not a failure', () async {
      TerminalFont.failed.value = true;
      await TerminalFont.load('');
      expect(TerminalFont.failed.value, isFalse);
    });

    test('a load that finishes after a later one does not report', () async {
      // The startup load of a broken file, still running when the user clears
      // the font: what the settings show is about the font chosen now.
      final stale = TerminalFont.load('/no/such/dir/font.ttf');
      await TerminalFont.load('');
      await stale;
      expect(TerminalFont.failed.value, isFalse);
    });
  });

  group('TerminalFont persistence', () {
    late Directory tempRoot;
    late String managedDir;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('terminal_font_test_');
      managedDir = p.join(tempRoot.path, 'font');
      await Directory(managedDir).create(recursive: true);
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('isManaged checks directory boundaries, traversal, and symlinks', () async {
      expect(TerminalFont.isManaged('', dir: managedDir), isFalse);
      expect(TerminalFont.isManaged('Meslo.ttf', dir: managedDir), isFalse);
      expect(TerminalFont.isManaged(managedDir, dir: managedDir), isFalse);
      expect(
        TerminalFont.isManaged(
          '$managedDir${Platform.pathSeparator}',
          dir: managedDir,
        ),
        isFalse,
      );
      expect(
        TerminalFont.isManaged(p.join(managedDir, 'Meslo.ttf'), dir: managedDir),
        isTrue,
      );
      expect(
        TerminalFont.isManaged(
          p.join(managedDir, 'sub', 'Meslo.ttf'),
          dir: managedDir,
        ),
        isFalse,
      );
      expect(
        TerminalFont.isManaged(
          p.join(managedDir, 'sub', '..', 'Meslo.ttf'),
          dir: managedDir,
        ),
        isFalse,
      );
      expect(
        TerminalFont.isManaged(
          p.join('${managedDir}_extra', 'Meslo.ttf'),
          dir: managedDir,
        ),
        isFalse,
      );
      expect(
        TerminalFont.isManaged(
          p.join(managedDir, 'Meslo.ttf'),
          dir: '$managedDir${Platform.pathSeparator}',
        ),
        isTrue,
      );

      final outside = File(p.join(tempRoot.path, 'outside.ttf'));
      await outside.writeAsString('ext');
      final linkPath = p.join(managedDir, 'escape.ttf');
      await Link(linkPath).create(outside.path);
      expect(TerminalFont.isManaged(linkPath, dir: managedDir), isFalse);
    });

    test('canDeleteManaged protects AppFont app_ui_ files', () {
      expect(
        TerminalFont.canDeleteManaged(
          p.join(managedDir, 'Meslo.ttf'),
          dir: managedDir,
        ),
        isTrue,
      );
      expect(
        TerminalFont.canDeleteManaged(
          p.join(managedDir, 'app_ui_12345.ttf'),
          dir: managedDir,
        ),
        isFalse,
      );
    });

    test('persistFile copies atomically into managed dir and handles same path', () async {
      final pickerDir = await Directory(
        p.join(tempRoot.path, 'tmp', 'flutter_file_picker', 'uuid'),
      ).create(recursive: true);
      final source = File(p.join(pickerDir.path, 'MesloLGS NF Regular.ttf'));
      await source.writeAsString('font-v1');

      final stored = await TerminalFont.persistFile(source.path, dir: managedDir);
      expect(stored, p.join(managedDir, 'MesloLGS NF Regular.ttf'));
      expect(await File(stored).readAsString(), 'font-v1');
      expect(
        Directory(managedDir).listSync().where((e) => e.path.endsWith('.part')),
        isEmpty,
      );

      // Re-selecting the already stored path is a no-op.
      expect(
        await TerminalFont.persistFile(stored, dir: managedDir),
        stored,
      );
      expect(await File(stored).readAsString(), 'font-v1');

      // Case-variant alias on case-insensitive filesystems is recognized.
      final alias = p.join(managedDir, 'meslolgs nf regular.ttf');
      if (await File(alias).exists()) {
        expect(await TerminalFont.isSameFile(stored, alias), isTrue);
      }

      // Overwriting with a new source file replaces contents atomically.
      await source.writeAsString('font-v2');
      await TerminalFont.persistFile(source.path, dir: managedDir);
      expect(await File(stored).readAsString(), 'font-v2');

      // Concurrent writes do not collide on temp part filenames.
      await Future.wait([
        TerminalFont.persistFile(source.path, dir: managedDir),
        TerminalFont.persistFile(source.path, dir: managedDir),
      ]);
      expect(await File(stored).readAsString(), 'font-v2');
      expect(
        Directory(managedDir).listSync().where((e) => e.path.endsWith('.part')),
        isEmpty,
      );

      // Missing source throws without destroying existing managed font.
      await expectLater(
        TerminalFont.persistFile(
          p.join(pickerDir.path, 'MesloLGS NF Regular-missing.ttf'),
          dir: managedDir,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await File(stored).readAsString(), 'font-v2');
    });

    test('persistFile sanitizes unsafe filenames while keeping extensions', () async {
      final dotOnly = File(p.join(tempRoot.path, '.hidden'));
      await dotOnly.writeAsString('hidden-font');
      expect(
        await TerminalFont.persistFile(dotOnly.path, dir: managedDir),
        p.join(managedDir, 'font'),
      );

      final dotOtf = File(p.join(tempRoot.path, '.hidden.otf'));
      await dotOtf.writeAsString('hidden-otf');
      expect(
        await TerminalFont.persistFile(dotOtf.path, dir: managedDir),
        p.join(managedDir, 'font.otf'),
      );

      final longOtf = File(p.join(tempRoot.path, '${'a' * 140}.otf'));
      await longOtf.writeAsString('long-otf');
      expect(
        await TerminalFont.persistFile(longOtf.path, dir: managedDir),
        p.join(managedDir, 'font.otf'),
      );
    });
  });

  group('TerminalFont.migrateIfExternal', () {
    late Directory tempRoot;
    late String managedDir;

    setUp(() async {
      await openTestDb();
      tempRoot = await Directory.systemTemp.createTemp('terminal_font_mig_');
      managedDir = p.join(tempRoot.path, 'font');
    });

    tearDown(() async {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
      await closeTestDb();
    });

    test('migrates existing external path without updating lastUpdateTs and rebases matching seen', () async {
      final pickerDir = await Directory(
        p.join(tempRoot.path, 'tmp', 'flutter_file_picker', 'uuid'),
      ).create(recursive: true);
      final source = File(p.join(pickerDir.path, 'Meslo.ttf'));
      await source.writeAsString('font-data');

      final prop = Stores.setting.fontPath;
      prop.store.set(prop.key, source.path, updateLastUpdateTsOnSet: false);
      final oldFp = PickedFiles.fingerprintOf(source.path)!;
      SyncRecorder.see(PickedFiles.c, 'terminalFont', oldFp);
      final tsBefore = prop.store.lastUpdateTs;

      final result = await TerminalFont.migrateIfExternal(prop, dir: managedDir);
      final expected = p.join(managedDir, 'Meslo.ttf');

      expect(result, expected);
      expect(prop.fetch(), expected);
      expect(await File(expected).readAsString(), 'font-data');
      expect(await source.exists(), isTrue);
      expect(prop.store.lastUpdateTs, tsBefore);

      final newSeen = SqliteDb.instance
          .select('SELECT v FROM sync_state WHERE k = ?;', [
            'seen:${PickedFiles.c}:terminalFont',
          ])
          .first['v'];
      expect(newSeen, PickedFiles.fingerprintOf(expected));
    });

    test('rebaseSeen leaves sync_state alone when absent or mismatched', () async {
      final source = File(p.join(tempRoot.path, 'A.ttf'));
      final dest = File(p.join(tempRoot.path, 'B.ttf'));
      await source.writeAsString('a');
      await dest.writeAsString('b');

      final srcFp = PickedFiles.fingerprintOf(source.path)!;
      PickedFiles.rebaseSeen(
        'terminalFont',
        fromFingerprint: srcFp,
        toPath: dest.path,
      );
      expect(
        SqliteDb.instance.select('SELECT v FROM sync_state WHERE k = ?;', [
          'seen:${PickedFiles.c}:terminalFont',
        ]),
        isEmpty,
      );

      SyncRecorder.see(PickedFiles.c, 'terminalFont', 'other|1|2');
      PickedFiles.rebaseSeen(
        'terminalFont',
        fromFingerprint: srcFp,
        toPath: dest.path,
      );
      expect(
        SqliteDb.instance
            .select('SELECT v FROM sync_state WHERE k = ?;', [
              'seen:${PickedFiles.c}:terminalFont',
            ])
            .first['v'],
        'other|1|2',
      );
    });

    test('keeps missing external path unchanged for failure reporting', () async {
      final missing = p.join(tempRoot.path, 'tmp', 'missing.ttf');
      final prop = Stores.setting.fontPath;
      prop.store.set(prop.key, missing, updateLastUpdateTsOnSet: false);

      final result = await TerminalFont.migrateIfExternal(prop, dir: managedDir);
      expect(result, missing);
      expect(prop.fetch(), missing);
    });

    test('swallows malformed paths instead of throwing at startup', () async {
      const bad = '/invalid\x00path/font.ttf';
      final prop = Stores.setting.fontPath;
      prop.store.set(prop.key, bad, updateLastUpdateTsOnSet: false);

      final result = await TerminalFont.migrateIfExternal(prop, dir: managedDir);
      expect(result, bad);
      expect(prop.fetch(), bad);
    });

    test('leaves already managed path untouched', () async {
      await Directory(managedDir).create(recursive: true);
      final managed = p.join(managedDir, 'Already.ttf');
      await File(managed).writeAsString('ok');

      final prop = Stores.setting.fontPath;
      prop.store.set(prop.key, managed, updateLastUpdateTsOnSet: false);

      final result = await TerminalFont.migrateIfExternal(prop, dir: managedDir);
      expect(result, managed);
      expect(prop.fetch(), managed);
    });

    test('safeFileName keeps Windows-reserved font names distinct and idempotent', () {
      final con = PickedFiles.safeFileName('CON.ttf');
      final nul = PickedFiles.safeFileName('NUL.ttf');
      expect(con, endsWith('.ttf'));
      expect(nul, endsWith('.ttf'));
      expect(con, isNot(nul));
      expect(con, isNot('font.ttf'));
      expect(nul, isNot('font.ttf'));
      // Idempotent across repeated persistFile/sync cycles.
      expect(PickedFiles.safeFileName(con), con);
      expect(PickedFiles.safeFileName(nul), nul);
      // Common font names including 7-char `-Regular` suffixes stay untouched.
      expect(
        PickedFiles.safeFileName('JetBrainsMono-Regular.ttf'),
        'JetBrainsMono-Regular.ttf',
      );
    });
  });
}
