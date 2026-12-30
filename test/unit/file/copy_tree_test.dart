import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/file/copy_tree.dart';
import 'package:server_box/data/model/file/file_backend.dart';

import '../../helpers/rust_lib_helper.dart';

void main() {
  late Directory tempDir;
  const backend = LocalFileBackend();

  String at(String relative) => '${tempDir.path}/$relative';

  // A commit without replacing is the native no-replace rename.
  setUpAll(initRustLibForTest);

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('server-box-copy-tree-');
  });

  tearDown(() => tempDir.delete(recursive: true));

  test('a single file is a plan of one, sized', () async {
    await File(at('a.txt')).writeAsString('0123456789');

    final plan = await planCopy(
      backend,
      at('a.txt'),
      at('b.txt'),
      isDir: false,
    );

    expect(plan.items, hasLength(1));
    expect(plan.dirs, isEmpty);
    expect(plan.totalBytes, 10);
  });

  test('a tree is walked before anything is moved', () async {
    // So progress has a denominator from the first byte, rather than a total
    // that keeps growing as the copy discovers more work.
    await Directory(at('src/deep')).create(recursive: true);
    await File(at('src/one.txt')).writeAsString('aaa');
    await File(at('src/deep/two.txt')).writeAsString('bbbb');

    final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);

    expect(plan.totalBytes, 7);
    // Staged beside the destination, which it takes once all of it is there.
    final staging = plan.staged!.staging;
    expect(plan.staged!.target, at('dst'));
    expect(p.dirname(staging), tempDir.path);
    expect(
      plan.items.map((e) => e.to),
      containsAll(['$staging/one.txt', '$staging/deep/two.txt']),
    );
    expect(plan.dirs, containsAll([staging, '$staging/deep']));
  });

  test('copying a tree reproduces it, contents and all', () async {
    await Directory(at('src/deep')).create(recursive: true);
    await File(at('src/one.txt')).writeAsString('hello');
    await File(at('src/deep/two.txt')).writeAsString('world');

    final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);
    final progress = <int>[];
    await runCopy(plan, backend, backend, onProgress: progress.add);

    expect(File(at('dst/one.txt')).readAsStringSync(), 'hello');
    expect(File(at('dst/deep/two.txt')).readAsStringSync(), 'world');
    // Running total, not per-chunk deltas: the last one is everything.
    expect(progress.last, 10);
    expect(progress, orderedEquals(List.of(progress)..sort()));
  });

  group('links in a tree', () {
    Future<CopyPlan> plan() =>
        planCopy(backend, at('src'), at('dst'), isDir: true);

    test('are copied as what they point at', () async {
      await Directory(at('src/lib')).create(recursive: true);
      await File(at('src/lib/a.txt')).writeAsString('hello');
      await Directory(at('outside')).create();
      await File(at('outside/b.txt')).writeAsString('world!');
      await Link(at('src/lib64')).create('lib');
      await Link(at('src/release')).create(at('outside'));
      await Link(at('src/a.txt')).create('lib/a.txt');

      final found = await plan();
      expect(found.totalBytes, 5 + 5 + 5 + 6);
      expect(found.skipped, isEmpty);
      await runCopy(found, backend, backend, onProgress: (_) {});

      expect(File(at('dst/lib64/a.txt')).readAsStringSync(), 'hello');
      expect(File(at('dst/release/b.txt')).readAsStringSync(), 'world!');
      expect(File(at('dst/a.txt')).readAsStringSync(), 'hello');
      expect(FileSystemEntity.isLinkSync(at('dst/lib64')), isFalse);
    });

    test('back into a directory they are in are not walked', () async {
      await Directory(at('src/deep')).create(recursive: true);
      await File(at('src/one.txt')).writeAsString('x');
      await Link(at('src/deep/up')).create('..');
      await Link(at('src/self')).create('.');
      // Through another directory, and from there back.
      await Directory(at('outside')).create();
      await Link(at('outside/back')).create(at('src'));
      await Link(at('src/out')).create(at('outside'));

      final found = await plan();
      final staging = found.staged!.staging;
      expect(found.items.map((e) => e.to), ['$staging/one.txt']);
      expect(
        found.dirs,
        unorderedEquals([staging, '$staging/deep', '$staging/out']),
      );
      expect(
        found.skipped,
        unorderedEquals([
          at('src/deep/up'),
          at('src/self'),
          at('src/out/back'),
        ]),
      );
      expect(found.requireWhole, throwsA(isA<FileSystemException>()));
    });

    test('to a directory around the tree are not walked', () async {
      await Directory(at('src')).create();
      await File(at('beside.txt')).writeAsString('x');
      await Link(at('src/up')).create('..');
      await Link(at('src/root')).create('/');

      final found = await plan();
      expect(found.items, isEmpty);
      expect(found.skipped, unorderedEquals([at('src/up'), at('src/root')]));
    }, skip: Platform.isWindows);

    test('to nothing are left out, and not of a move', () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('x');
      await Link(at('src/gone')).create('nowhere');

      final found = await plan();
      expect(found.items, hasLength(1));
      expect(found.skipped, [at('src/gone')]);
      expect(found.requireWhole, throwsA(isA<FileSystemException>()));
    });

    test('a pipe is left out rather than read', () async {
      await Directory(at('src')).create();
      await Process.run('mkfifo', [at('src/pipe')]);

      final found = await plan();
      expect(found.items, isEmpty);
      expect(found.skipped, [at('src/pipe')]);
    }, skip: Platform.isWindows);

    test('what cannot be read fails the copy', () async {
      // Listed, but nothing in it can be stat'ed.
      final dir = await Directory(at('src/closed')).create(recursive: true);
      await File('${dir.path}/a.txt').writeAsString('x');
      Future<void> chmod(String mode) => Process.run('chmod', [mode, dir.path]);
      await chmod('600');
      addTearDown(() => chmod('700'));
      if (await FileStat.stat('${dir.path}/a.txt') case final stat
          when stat.type != FileSystemEntityType.notFound) {
        markTestSkipped('root reads everything');
        return;
      }

      await expectLater(plan(), throwsA(isA<FileSystemException>()));
    }, skip: Platform.isWindows);

    test('nor is what an agent could not read left out', () async {
      final source = _AgentTreeBackend({
        '/srv/app': [const FileEntry(name: 'a', kind: FileKind.other)],
      }, links: const {});

      await expectLater(
        planCopy(source, '/srv/app', at('dst'), isDir: true),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('a cancelled walk ends', () async {
      await Directory(at('src/deep')).create(recursive: true);
      var asked = 0;

      await expectLater(
        planCopy(
          backend,
          at('src'),
          at('dst'),
          isDir: true,
          cancelled: () => ++asked > 1,
        ),
        throwsA(isA<CopyCancelled>()),
      );
    });

    test('are followed by what is written in them through an agent', () async {
      // Its `stat` resolves a path without saying to where.
      final source = _AgentTreeBackend({
        '/srv/app': [
          const FileEntry(name: 'now', kind: FileKind.link, linkTarget: 'releases/2'),
          const FileEntry(name: 'releases', kind: FileKind.dir),
        ],
        '/srv/app/releases': [
          const FileEntry(name: '2', kind: FileKind.dir),
        ],
        '/srv/app/releases/2': [
          const FileEntry(name: 'app', kind: FileKind.link, linkTarget: '../../'),
          const FileEntry(name: 'main.js', kind: FileKind.file, size: 3),
        ],
      }, links: {
        '/srv/app/now': '/srv/app/releases/2',
        '/srv/app/now/app': '/srv/app',
        '/srv/app/releases/2/app': '/srv/app',
      });

      final found = await planCopy(source, '/srv/app', at('dst'), isDir: true);
      final staging = found.staged!.staging;
      expect(found.items.map((e) => e.to), [
        '$staging/now/main.js',
        '$staging/releases/2/main.js',
      ]);
    });

    test('windows agent absolute symlinks back to an ancestor are detected', () async {
      final source = _AgentTreeBackend({
        'C:/Users/a/src': [
          const FileEntry(name: 'back', kind: FileKind.link, linkTarget: 'C:/Users/a'),
          const FileEntry(name: 'file.txt', kind: FileKind.file, size: 2),
        ],
        'C:/Users/a': [
          const FileEntry(name: 'src', kind: FileKind.dir),
        ],
      }, links: {
        'C:/Users/a/src/back': 'C:/Users/a',
      });

      final found = await planCopy(source, 'C:/Users/a/src', at('dst'), isDir: true);
      expect(found.items.map((e) => e.from), ['C:/Users/a/src/file.txt']);
      expect(found.skipped, ['C:/Users/a/src/back']);
    });

    test('chained sibling symlinks through an agent detect cycles', () async {
      final source = _AgentTreeBackend({
        '/srv/app': [
          const FileEntry(name: 'a', kind: FileKind.link, linkTarget: 'b'),
          const FileEntry(name: 'b', kind: FileKind.link, linkTarget: '/srv/app'),
          const FileEntry(name: 'ok.txt', kind: FileKind.file, size: 1),
        ],
      }, links: {
        '/srv/app/a': '/srv/app',
        '/srv/app/b': '/srv/app',
      });

      final found = await planCopy(source, '/srv/app', at('dst'), isDir: true);
      expect(found.items.map((e) => e.from), ['/srv/app/ok.txt']);
      expect(found.skipped, unorderedEquals(['/srv/app/a', '/srv/app/b']));
    });

    test('local resolvePath strips trailing slash on dangling link and bounds loops', () async {
      await Directory(at('dir')).create();
      await Link(at('dir/dangling')).create('missing.txt');
      final resolved = await backend.resolvePath('${at('dir/dangling')}/');
      expect(resolved, endsWith('/dir/missing.txt'));

      await Link(at('dir/loop_a')).create('loop_b');
      await Link(at('dir/loop_b')).create('loop_a');
      await expectLater(
        backend.resolvePath(at('dir/loop_a')),
        throwsA(isA<FileSystemException>()),
      );
    }, skip: Platform.isWindows);
  });

  test('an empty directory is still created', () async {
    await Directory(at('src/empty')).create(recursive: true);

    final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);
    await runCopy(plan, backend, backend, onProgress: (_) {});

    expect(Directory(at('dst/empty')).existsSync(), isTrue);
    expect(plan.items, isEmpty);
  });

  test(
    'a confirmed destination directory is replaced',
    () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('x');
      await Directory(at('dst')).create();

      final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);
      await runCopy(
        plan,
        backend,
        backend,
        onProgress: (_) {},
        replace: true,
      );

      expect(File(at('dst/one.txt')).readAsStringSync(), 'x');
    },
  );

  test(
    'a file that dies halfway leaves nothing under its final name',
    () async {
      // What `write` promises, inherited by every copy that goes through it.
      await File(at('dest.txt')).writeAsString('the good one');

      await expectLater(
        backend.write(
          at('dest.txt'),
          () => Stream<List<int>>.fromIterable([
            utf8.encode('partial'),
          ]).followedBy(Stream.error(StateError('link died'))),
        ),
        throwsA(isA<StateError>()),
      );

      expect(File(at('dest.txt')).readAsStringSync(), 'the good one');
      expect(
        Directory(tempDir.path).listSync().map((e) => p.basename(e.path)),
        ['dest.txt'],
      );
    },
  );

  group('removeMovedSource', () {
    Future<SourceTreeSnapshot> tree() async {
      await Directory(at('src/deep')).create(recursive: true);
      await Directory(at('src/other')).create();
      await File(at('src/one.txt')).writeAsString('one');
      await File(at('src/deep/two.txt')).writeAsString('two');
      await File(at('src/other/three.txt')).writeAsString('three');
      return snapshotSourceTree(backend, at('src'));
    }

    test('an unchanged tree is removed', () async {
      final snapshot = await tree();

      await removeMovedSource(backend, at('src'), snapshot: snapshot);

      expect(Directory(at('src')).existsSync(), isFalse);
    });

    test('a tree holding a link is removed', () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('one');
      await Link(at('src/link')).create(at('src/one.txt'));
      final snapshot = await snapshotSourceTree(backend, at('src'));

      await removeMovedSource(backend, at('src'), snapshot: snapshot);

      expect(Directory(at('src')).existsSync(), isFalse);
    });

    test('a link to a directory is removed, never walked into', () async {
      await Directory(at('outside')).create();
      await File(at('outside/keep.txt')).writeAsString('keep');
      await Directory(at('src')).create();
      await Link(at('src/link')).create(at('outside'));
      final snapshot = await snapshotSourceTree(backend, at('src'));

      expect(snapshot.dirChildren.keys, [at('src')]);
      await removeMovedSource(backend, at('src'), snapshot: snapshot);

      expect(Directory(at('src')).existsSync(), isFalse);
      expect(File(at('outside/keep.txt')).readAsStringSync(), 'keep');
    });

    test('a dangling link is removed', () async {
      await Directory(at('src')).create();
      await Link(at('src/dangling')).create(at('nowhere'));
      final snapshot = await snapshotSourceTree(backend, at('src'));

      await removeMovedSource(backend, at('src'), snapshot: snapshot);

      expect(Directory(at('src')).existsSync(), isFalse);
    });

    test('a directory swapped for a link is not descended into', () async {
      final snapshot = await tree();
      await Directory(at('outside')).create();
      await File(at('outside/three.txt')).writeAsString('three');
      await Directory(at('src/other')).delete(recursive: true);
      await Link(at('src/other')).create(at('outside'));

      await expectLater(
        removeMovedSource(backend, at('src'), snapshot: snapshot),
        throwsA(isA<MoveConflictException>()),
      );
      expect(File(at('outside/three.txt')).existsSync(), isTrue);
    });

    test('a change anywhere keeps the whole tree', () async {
      // So a retry finds every entry where it was.
      final snapshot = await tree();
      await File(
        at('src/deep/two.txt'),
      ).writeAsString(' appended', mode: FileMode.append);
      await File(at('src/other/new.txt')).writeAsString('new');

      await expectLater(
        removeMovedSource(backend, at('src'), snapshot: snapshot),
        throwsA(isA<MoveConflictException>()),
      );

      expect(File(at('src/one.txt')).existsSync(), isTrue);
      expect(File(at('src/other/three.txt')).existsSync(), isTrue);
      expect(File(at('src/deep/two.txt')).readAsStringSync(), 'two appended');
      expect(File(at('src/other/new.txt')).existsSync(), isTrue);
    });

    test('a parent that can be searched but not read is enough', () async {
      // Home directories are often 0711.
      // The immediate parent, so listing it instead of a `stat` would fail.
      await Directory(at('home/me')).create(recursive: true);
      await File(at('home/me/a.txt')).writeAsString('a');
      final chmod = Process.runSync('chmod', ['711', at('home/me')]);
      expect(chmod.exitCode, 0);
      addTearDown(() => Process.runSync('chmod', ['755', at('home/me')]));

      final snapshot = await snapshotSourceTree(backend, at('home/me/a.txt'));
      await removeMovedSource(backend, at('home/me/a.txt'), snapshot: snapshot);

      expect(File(at('home/me/a.txt')).existsSync(), isFalse);
    }, skip: Platform.isWindows);

    test('a changed single file is kept', () async {
      await File(at('a.txt')).writeAsString('a');
      final snapshot = await snapshotSourceTree(backend, at('a.txt'));
      await File(at('a.txt')).writeAsString('ab');

      await expectLater(
        removeMovedSource(backend, at('a.txt'), snapshot: snapshot),
        throwsA(isA<MoveConflictException>()),
      );
      expect(File(at('a.txt')).readAsStringSync(), 'ab');
    });

    test('a cancelled move removes nothing', () async {
      final snapshot = await tree();

      await expectLater(
        removeMovedSource(
          backend,
          at('src'),
          snapshot: snapshot,
          cancelled: () => true,
        ),
        throwsA(isA<CopyCancelled>()),
      );
      expect(File(at('src/one.txt')).existsSync(), isTrue);
      expect(File(at('src/deep/two.txt')).existsSync(), isTrue);
    });
  });

  group('committing without replacing', () {
    test('a file taken since is not overwritten', () async {
      await File(at('a.txt')).writeAsString('mine');
      await File(at('b.txt')).writeAsString('theirs');
      final plan = await planCopy(
        backend,
        at('a.txt'),
        at('b.txt'),
        isDir: false,
      );

      await expectLater(
        runCopy(plan, backend, backend, onProgress: (_) {}),
        throwsA(isA<DestinationExistsException>()),
      );
      expect(File(at('b.txt')).readAsStringSync(), 'theirs');
      expect(Directory(tempDir.path).listSync(), hasLength(2));
    });

    test('a tree onto a directory taken since is refused', () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('mine');
      await Directory(at('dst')).create();
      await File(at('dst/one.txt')).writeAsString('theirs');
      final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);

      await expectLater(
        runCopy(plan, backend, backend, onProgress: (_) {}),
        throwsA(anything),
      );
      expect(File(at('dst/one.txt')).readAsStringSync(), 'theirs');
      // The staged tree is gone with the failure.
      expect(
        Directory(tempDir.path).listSync().map((e) => p.basename(e.path)),
        unorderedEquals(['src', 'dst']),
      );
    });

    test('a confirmed replacement swaps the whole tree', () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('new');
      await Directory(at('dst')).create();
      await File(at('dst/old.txt')).writeAsString('old');
      final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);

      await runCopy(plan, backend, backend, onProgress: (_) {}, replace: true);

      expect(File(at('dst/one.txt')).readAsStringSync(), 'new');
      expect(File(at('dst/old.txt')).existsSync(), isFalse);
      expect(
        Directory(tempDir.path).listSync().map((e) => p.basename(e.path)),
        unorderedEquals(['src', 'dst']),
      );
    });

    test('a failed copy leaves the replaced tree in place', () async {
      await Directory(at('dst')).create();
      await File(at('dst/old.txt')).writeAsString('old');
      final plan = CopyPlan(
        items: [CopyItem(from: at('missing.txt'), to: '${at('dst')}.staged/x')],
        dirs: ['${at('dst')}.staged'],
        totalBytes: 0,
        staged: (staging: '${at('dst')}.staged', target: at('dst')),
      );

      await expectLater(
        runCopy(plan, backend, backend, onProgress: (_) {}, replace: true),
        throwsA(anything),
      );
      expect(File(at('dst/old.txt')).readAsStringSync(), 'old');
      expect(Directory('${at('dst')}.staged').existsSync(), isFalse);
    });

    test('a rename that only changes letter case goes through', () async {
      await File(at('readme.md')).writeAsString('mine');

      await backend.rename(at('readme.md'), at('README.md'), replace: false);

      expect(
        Directory(tempDir.path).listSync().map((e) => p.basename(e.path)),
        ['README.md'],
      );
      expect(File(at('README.md')).readAsStringSync(), 'mine');
    });

    test('a replacement reports the old tree while it is aside', () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('new');
      await Directory(at('dst')).create();
      final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);
      final asides = <(String, String)>[];
      final staged = <String>[];

      await runCopy(
        plan,
        backend,
        backend,
        onProgress: (_) {},
        replace: true,
        onStaging: staged.add,
        onAside: (aside, target) async {
          asides.add((aside, target));
          return true;
        },
      );

      expect(asides, hasLength(2));
      expect(asides.first.$2, at('dst'));
      expect(asides.last, ('', ''));
      expect(staged, [plan.staged!.staging, '']);
    });

    test('a tree changed since it was approved is not replaced', () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('new');
      await Directory(at('dst')).create();
      final approved = await backend.stat(at('dst'));
      final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);
      // Directory times are second-grained on some filesystems.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await File(at('dst/theirs.txt')).writeAsString('theirs');

      await expectLater(
        runCopy(
          plan,
          backend,
          backend,
          onProgress: (_) {},
          replace: true,
          approved: approved,
        ),
        throwsA(isA<DestinationExistsException>()),
      );
      expect(File(at('dst/theirs.txt')).readAsStringSync(), 'theirs');
      expect(File(at('dst/one.txt')).existsSync(), isFalse);
    });

    test('an unchanged approved tree is replaced', () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('new');
      await Directory(at('dst')).create();
      await File(at('dst/old.txt')).writeAsString('old');
      final approved = await backend.stat(at('dst'));
      final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);

      await runCopy(
        plan,
        backend,
        backend,
        onProgress: (_) {},
        replace: true,
        approved: approved,
      );
      expect(File(at('dst/one.txt')).readAsStringSync(), 'new');
      expect(File(at('dst/old.txt')).existsSync(), isFalse);
    });

    test('a refused move aside leaves the old tree in place', () async {
      await Directory(at('src')).create();
      await File(at('src/one.txt')).writeAsString('new');
      await Directory(at('dst')).create();
      await File(at('dst/old.txt')).writeAsString('old');
      final plan = await planCopy(backend, at('src'), at('dst'), isDir: true);

      await expectLater(
        runCopy(
          plan,
          backend,
          backend,
          onProgress: (_) {},
          replace: true,
          onAside: (_, _) async => false,
        ),
        throwsA(isA<CopyCancelled>()),
      );
      expect(File(at('dst/old.txt')).readAsStringSync(), 'old');
      expect(
        Directory(tempDir.path).listSync().map((e) => p.basename(e.path)),
        unorderedEquals(['src', 'dst']),
      );
    });

    test(
      'commitStagedTree restores aside and refuses commit if moved tree no longer matches approved',
      () async {
        final approved = FileEntry(
          name: 'dst',
          kind: FileKind.dir,
          modified: DateTime.utc(2026, 1, 1, 0, 0, 1),
          mode: 0x1ed,
        );
        final changed = FileEntry(
          name: 'dst',
          kind: FileKind.dir,
          modified: DateTime.utc(2026, 1, 1, 0, 0, 2),
          mode: 0x1ed,
        );
        final dest = _MutatingAsideBackend(
          initialTarget: approved,
          asideAfterMove: changed,
        );
        final asides = <(String, String)>[];

        await expectLater(
          commitStagedTree(
            dest,
            (staging: '/parent/dst.sb-part-1', target: '/parent/dst'),
            replace: true,
            approved: approved,
            onAside: (aside, target) async {
              asides.add((aside, target));
              return true;
            },
          ),
          throwsA(isA<DestinationExistsException>()),
        );

        expect(dest.renames, [
          (from: '/parent/dst', to: asides.first.$1, replace: false),
          (from: asides.first.$1, to: '/parent/dst', replace: false),
        ]);
        expect(dest.removed, isEmpty);
        expect(asides, hasLength(2));
        expect(asides.last, ('', ''));
      },
    );

    test(
      'commitStagedTree inspects aside without following symlinks on statFollowsLinks backends',
      () async {
        final approved = FileEntry(
          name: 'dst',
          kind: FileKind.dir,
          modified: DateTime.utc(2026, 1, 1, 0, 0, 1),
          mode: 0x1ed,
        );
        final danglingLink = FileEntry(
          name: 'placeholder',
          kind: FileKind.link,
          modified: DateTime.utc(2026, 1, 1, 0, 0, 1),
          mode: 0x1ed,
          linkTarget: '/nowhere',
        );
        final dest = _FollowLinksAsideBackend(
          initialTarget: approved,
          asideEntryInListing: danglingLink,
        );
        final asides = <(String, String)>[];

        await expectLater(
          commitStagedTree(
            dest,
            (staging: '/parent/dst.sb-part-1', target: '/parent/dst'),
            replace: true,
            approved: approved,
            onAside: (aside, target) async {
              asides.add((aside, target));
              return true;
            },
          ),
          throwsA(isA<DestinationExistsException>()),
        );

        // Must restore the dangling link back to target instead of dropping it
        // because stat(aside) returned null.
        expect(dest.renames, [
          (from: '/parent/dst', to: asides.first.$1, replace: false),
          (from: asides.first.$1, to: '/parent/dst', replace: false),
        ]);
        expect(asides.last, ('', ''));
      },
    );

    test('a rename onto a name taken since is refused', () async {
      await File(at('a.txt')).writeAsString('mine');
      await File(at('b.txt')).writeAsString('theirs');

      await expectLater(
        backend.rename(at('a.txt'), at('b.txt'), replace: false),
        throwsA(isA<DestinationExistsException>()),
      );
      expect(File(at('a.txt')).readAsStringSync(), 'mine');
      expect(File(at('b.txt')).readAsStringSync(), 'theirs');

      await backend.rename(at('a.txt'), at('c.txt'), replace: false);
      expect(File(at('c.txt')).readAsStringSync(), 'mine');
    });
  });

  test(
    'a replay reopens the source without double-counting progress',
    () async {
      final source = _ReplaySource();
      final dest = _ReplayDestination();
      final progress = <int>[];
      const plan = CopyPlan(
        items: [CopyItem(from: '/from', to: '/to', size: 6)],
        dirs: [],
        totalBytes: 6,
      );

      await runCopy(plan, source, dest, onProgress: progress.add);

      expect(source.reads, 2);
      expect(dest.attempts, [
        [1, 2, 3, 4, 5, 6],
        [1, 2, 3, 4, 5, 6],
      ]);
      expect(progress, [1, 3, 6]);
    },
  );

  group('path traversal and depth defenses', () {
    const badNames = [
      '../../../home/dev/.bashrc',
      r'..\..\Users\me\Startup\evil.bat',
      'sub/file.txt',
      r'sub\file.txt',
      '..',
      '.',
      '',
      'evil\x00.txt',
    ];

    test('planCopy refuses every listing entry that is not a valid filename', () async {
      for (final bad in badNames) {
        final source = _MapSourceBackend({
          '/srv/project': [
            const FileEntry(name: 'README.md', kind: FileKind.file, size: 5),
            FileEntry(name: bad, kind: FileKind.file, size: 10),
          ],
        });

        await expectLater(
          planCopy(source, '/srv/project', at('dst'), isDir: true),
          throwsA(isA<FileSystemException>()),
          reason: 'planCopy must refuse entry name: $bad',
        );
      }
    });

    test('planCopy refuses malicious entry names inside nested subdirectories', () async {
      final source = _MapSourceBackend({
        '/srv/project': [
          const FileEntry(name: 'sub', kind: FileKind.dir),
        ],
        '/srv/project/sub': [
          const FileEntry(name: '../../.bashrc', kind: FileKind.file, size: 10),
        ],
      });

      await expectLater(
        planCopy(source, '/srv/project', at('dst'), isDir: true),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('planCopy refuses directories nested deeper than kMaxFileTreeDepth', () async {
      final source = _InfiniteDirBackend();

      await expectLater(
        planCopy(source, '/srv/loop', at('dst'), isDir: true),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('snapshotSourceTree refuses traversal entries and excessive depth', () async {
      for (final bad in badNames) {
        final source = _MapSourceBackend(
          {
            '/srv/project': [
              FileEntry(name: bad, kind: FileKind.file, size: 1),
            ],
          },
          stats: {
            '/srv/project': const FileEntry(
              name: 'project',
              kind: FileKind.dir,
            ),
          },
        );

        await expectLater(
          snapshotSourceTree(source, '/srv/project'),
          throwsA(isA<FileSystemException>()),
          reason: 'snapshotSourceTree must refuse entry name: $bad',
        );
      }

      final loopSource = _InfiniteDirBackend();
      await expectLater(
        snapshotSourceTree(loopSource, '/srv/loop'),
        throwsA(isA<FileSystemException>()),
      );
    });

    test(
      'removeMovedSource refuses traversal entries injected after snapshot',
      () async {
        var stage = 0;
        final removed = <String>[];
        final source = _SwitchingListingBackend(
          statHandler: (path) => path == '/srv/project'
              ? const FileEntry(name: 'project', kind: FileKind.dir)
              : null,
          listHandler: (path) {
            if (stage == 0) {
              return const [
                FileEntry(name: 'ok.txt', kind: FileKind.file, size: 1),
              ];
            }
            return const [
              FileEntry(name: '../../victim', kind: FileKind.file, size: 1),
            ];
          },
          onRemove: removed.add,
        );

        final snapshot = await snapshotSourceTree(source, '/srv/project');
        stage = 1;

        await expectLater(
          removeMovedSource(source, '/srv/project', snapshot: snapshot),
          throwsA(isA<FileSystemException>()),
        );
        expect(removed, isEmpty);
      },
    );

    test(
      'runCopy refuses hand-crafted CopyPlan paths escaping staging root',
      () async {
        final staging = at('.sb-part-test-0');
        final escapedPlans = [
          CopyPlan(
            staged: (staging: staging, target: at('dst')),
            dirs: [staging, '$staging/../../outside'],
            items: const [],
            totalBytes: 0,
          ),
          CopyPlan(
            staged: (staging: staging, target: at('dst')),
            dirs: [staging],
            items: [
              CopyItem(from: '/src/a', to: '$staging/../../.bashrc', size: 1),
            ],
            totalBytes: 1,
          ),
          CopyPlan(
            staged: (staging: staging, target: at('dst')),
            dirs: [staging],
            items: [
              CopyItem(
                from: '/src/a',
                to: '$staging/${r'..\..\evil.bat'}',
                size: 1,
              ),
            ],
            totalBytes: 1,
          ),
          CopyPlan(
            staged: (staging: staging, target: at('dst')),
            dirs: [staging],
            items: [
              CopyItem(from: '/src/a', to: '$staging-sibling/evil', size: 1),
            ],
            totalBytes: 1,
          ),
          CopyPlan(
            staged: (staging: staging, target: at('dst')),
            dirs: [staging],
            items: [CopyItem(from: '/src/a', to: staging, size: 1)],
            totalBytes: 1,
          ),
          CopyPlan(
            staged: (staging: '', target: at('dst')),
            dirs: const [''],
            items: const [CopyItem(from: '/src/a', to: '/etc/passwd', size: 1)],
            totalBytes: 1,
          ),
          CopyPlan(
            staged: (staging: '/', target: '/dst'),
            dirs: const ['/'],
            items: const [CopyItem(from: '/src/a', to: '/etc/passwd', size: 1)],
            totalBytes: 1,
          ),
          CopyPlan(
            staged: (staging: '${at('sub')}/../.sb-part-test-0', target: at('dst')),
            dirs: ['${at('sub')}/../.sb-part-test-0'],
            items: const [],
            totalBytes: 0,
          ),
          CopyPlan(
            staged: (staging: staging, target: '${at('other')}/dst'),
            dirs: [staging],
            items: const [],
            totalBytes: 0,
          ),
          CopyPlan(
            staged: (staging: at('dst'), target: at('dst')),
            dirs: [at('dst')],
            items: const [],
            totalBytes: 0,
          ),
        ];

        for (final plan in escapedPlans) {
          final dest = _RecordingDestBackend();
          await expectLater(
            runCopy(
              plan,
              _MapSourceBackend(const {}),
              dest,
              onProgress: (_) {},
            ),
            throwsA(isA<FileSystemException>()),
          );
          expect(dest.mkdirs, isEmpty);
          expect(dest.writes, isEmpty);
          expect(dest.removed, isEmpty);
        }
      },
    );

    test(
      'Windows destination refuses trailing dots/spaces, colons, ADS, control chars, and DOS devices while POSIX allows colons',
      () async {
        const windowsBadNames = [
          '.. ',
          '. ',
          '...',
          'file.txt ',
          'file.txt.',
          '..:evil.exe',
          '.:ads',
          'C:evil.txt',
          'file:Zone.Identifier',
          'CON',
          'CON .txt',
          'nul.txt',
          'NUL  .log',
          'COM1',
          'lpt9.log',
          'bad<name',
          'bad\x01name',
        ];

        for (final bad in windowsBadNames) {
          final source = _MapSourceBackend({
            '/srv/project': [
              FileEntry(name: bad, kind: FileKind.file, size: 4),
            ],
          });
          await expectLater(
            planCopy(
              source,
              '/srv/project',
              'C:/Users/me/Downloads/project',
              isDir: true,
              windowsDest: true,
            ),
            throwsA(isA<FileSystemException>()),
            reason: 'Windows planCopy must refuse: $bad',
          );

          // Defense-in-depth at runCopy when destination declares windowsPaths.
          final dest = _RecordingDestBackend(windowsPaths: true);
          const staging = 'C:/Users/me/Downloads/.sb-part-win-0';
          final plan = CopyPlan(
            staged: (staging: staging, target: 'C:/Users/me/Downloads/project'),
            dirs: const [staging],
            items: [CopyItem(from: '/srv/project/$bad', to: '$staging/$bad', size: 4)],
            totalBytes: 4,
          );
          await expectLater(
            runCopy(plan, source, dest, onProgress: (_) {}),
            throwsA(isA<FileSystemException>()),
            reason: 'Windows runCopy must refuse: $bad',
          );
          expect(dest.mkdirs, isEmpty);
          expect(dest.writes, isEmpty);
        }

        // Windows destination also refuses malicious top-level target names
        // (e.g. "C:/Users/me/Downloads/.. " which Win32 normalizes to parent).
        final winDest = _RecordingDestBackend(windowsPaths: true);
        await expectLater(
          runCopy(
            const CopyPlan(
              staged: (
                staging: 'C:/Users/me/Downloads/.sb-part-win-1',
                target: 'C:/Users/me/Downloads/.. ',
              ),
              dirs: ['C:/Users/me/Downloads/.sb-part-win-1'],
              items: [],
              totalBytes: 0,
            ),
            _MapSourceBackend(const {}),
            winDest,
            onProgress: (_) {},
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(winDest.mkdirs, isEmpty);

        // Single-file plan to a Windows destination rejects reserved/trailing-space names
        // and intermediate traversal segments.
        for (final badDest in [
          'C:/Users/me/Downloads/CON',
          r'C:\Users\me\Downloads\..\..\Startup\evil.bat',
        ]) {
          await expectLater(
            runCopy(
              CopyPlan(
                items: [CopyItem(from: '/srv/f', to: badDest, size: 1)],
                dirs: const [],
                totalBytes: 1,
              ),
              _MapSourceBackend(const {}),
              winDest,
              onProgress: (_) {},
            ),
            throwsA(isA<FileSystemException>()),
            reason: 'Windows single-file runCopy must refuse: $badDest',
          );
        }

        // POSIX single-file plan rejects intermediate `..`, NUL, and final-segment backslashes.
        final posixDest = _RecordingDestBackend();
        for (final badDest in [
          '/tmp/dst/../../etc/passwd',
          r'/tmp/dst/..\evil',
          '/tmp/dst/evil\x00.txt',
        ]) {
          await expectLater(
            runCopy(
              CopyPlan(
                items: [CopyItem(from: '/srv/f', to: badDest, size: 1)],
                dirs: const [],
                totalBytes: 1,
              ),
              _MapSourceBackend(const {}),
              posixDest,
              onProgress: (_) {},
            ),
            throwsA(isA<FileSystemException>()),
            reason: 'POSIX single-file runCopy must refuse: $badDest',
          );
        }

        // Legitimate POSIX filenames containing colons remain accepted for POSIX targets.
        final posixSource = _MapSourceBackend({
          '/srv/logs': [
            const FileEntry(
              name: 'backup-2026-12-23T12:00:00.log',
              kind: FileKind.file,
              size: 5,
            ),
          ],
        });
        final posixPlan = await planCopy(
          posixSource,
          '/srv/logs',
          at('logs-copy'),
          isDir: true,
          windowsDest: false,
        );
        expect(posixPlan.items, hasLength(1));

        // Literal backslashes in an existing POSIX parent directory stay intact
        // during staging validation (not normalized into `..` separators).
        final bsDest = _RecordingDestBackend(windowsPaths: false);
        const bsStaging = '/tmp/..\\archive/.sb-part-bs-0';
        const bsTarget = '/tmp/..\\archive/copy';
        final bsPlan = CopyPlan(
          dirs: const [bsStaging],
          items: const [
            CopyItem(
              from: '/srv/logs/CON.txt',
              to: '$bsStaging/CON.txt',
              size: 4,
            ),
          ],
          totalBytes: 4,
          staged: (staging: bsStaging, target: bsTarget),
        );
        await runCopy(
          bsPlan,
          posixSource,
          bsDest,
          onProgress: (_) {},
          replace: true,
        );
        expect(bsDest.mkdirs, [bsStaging]);
        expect(bsDest.writes, ['$bsStaging/CON.txt']);
      },
    );

    test(
      'removeMovedSource refuses traversal injected during remove phase and excessive depth',
      () async {
        var listCalls = 0;
        final removed = <String>[];
        final source = _SwitchingListingBackend(
          statHandler: (path) => path == '/srv/project'
              ? const FileEntry(name: 'project', kind: FileKind.dir)
              : null,
          listHandler: (path) {
            listCalls++;
            // Call 1: snapshotSourceTree, Call 2: intact() check — both clean.
            // Call 3: remove() pass — server injects a backslash traversal name.
            if (listCalls <= 2) {
              return const [
                FileEntry(name: 'ok.txt', kind: FileKind.file, size: 1),
              ];
            }
            return const [
              FileEntry(name: r'..\..\victim', kind: FileKind.file, size: 1),
            ];
          },
          onRemove: removed.add,
        );

        final snapshot = await snapshotSourceTree(source, '/srv/project');
        await expectLater(
          removeMovedSource(source, '/srv/project', snapshot: snapshot),
          throwsA(isA<FileSystemException>()),
        );
        expect(removed, isEmpty);

        // Excessive depth during intact check must also fail closed.
        final deepEntries = <String, SourceEntrySig>{};
        var cursor = '/srv/loop';
        deepEntries[cursor] = (
          kind: FileKind.dir,
          size: null,
          modified: null,
          mode: null,
        );
        for (var i = 0; i <= kMaxFileTreeDepth + 2; i++) {
          cursor = '$cursor/a';
          deepEntries[cursor] = (
            kind: FileKind.dir,
            size: null,
            modified: null,
            mode: null,
          );
        }
        await expectLater(
          removeMovedSource(
            _InfiniteDirBackend(),
            '/srv/loop',
            snapshot: SourceTreeSnapshot(
              entries: deepEntries,
              dirChildren: const {},
            ),
          ),
          throwsA(isA<FileSystemException>()),
        );
      },
    );

    test('stagingNameFor trims trailing separators to stay a sibling', () {
      final posixStaging = stagingNameFor('/tmp/dst/');
      expect(p.posix.dirname(posixStaging), '/tmp');
      expect(p.posix.basename(posixStaging), startsWith(kStagingPrefix));

      final winStaging = stagingNameFor(r'C:\Users\me\dst\');
      expect(winStaging.startsWith(r'C:\Users\me\.sb-part-'), isTrue);
    });

    test(
      'files inside a directory at exact kMaxFileTreeDepth succeed through snapshot, plan, and removeMovedSource',
      () async {
        final listings = <String, List<FileEntry>>{};
        final stats = <String, FileEntry>{};
        var dir = '/srv/deep';
        stats[dir] = const FileEntry(name: 'deep', kind: FileKind.dir);
        for (var i = 0; i < kMaxFileTreeDepth; i++) {
          final next = '$dir/d';
          listings[dir] = const [FileEntry(name: 'd', kind: FileKind.dir)];
          stats[next] = const FileEntry(name: 'd', kind: FileKind.dir);
          dir = next;
        }
        listings[dir] = const [
          FileEntry(name: 'leaf.txt', kind: FileKind.file, size: 3),
        ];
        final removed = <String>[];
        final source = _SwitchingListingBackend(
          statHandler: (path) => stats[path],
          listHandler: (path) => listings[path] ?? const [],
          onRemove: (path) {
            removed.add(path);
            listings.remove(path);
            final parent = p.posix.dirname(path);
            final name = p.posix.basename(path);
            listings[parent] = [
              for (final e in listings[parent] ?? const <FileEntry>[])
                if (e.name != name) e,
            ];
          },
        );

        final snapshot = await snapshotSourceTree(source, '/srv/deep');
        final plan = await planCopy(source, '/srv/deep', at('deep-dst'), isDir: true);
        expect(plan.items.single.from, '$dir/leaf.txt');

        await removeMovedSource(source, '/srv/deep', snapshot: snapshot);
        expect(removed.first, '$dir/leaf.txt');
        expect(removed.last, '/srv/deep');
      },
    );
  });

  group('FileBackend.runPinned', () {
    test('default implementation invokes action with this directly', () async {
      final backend = _PinTrackingBackend(delegate: const LocalFileBackend());
      FileBackend? seen;
      final res = await const LocalFileBackend().runPinned((pinned) async {
        seen = pinned;
        return 42;
      });
      expect(res, 42);
      expect(seen, isA<LocalFileBackend>());
      expect(backend.pinCalls, 0);
    });

    test('runCopy and commitStagedTree route operations through overridden runPinned', () async {
      final srcDir = Directory(at('pin-src'))..createSync();
      File('${srcDir.path}/a.txt').writeAsStringSync('hello-pinned');
      final dstPath = at('pin-dst');

      final src = _PinTrackingBackend(delegate: const LocalFileBackend());
      final dst = _PinTrackingBackend(delegate: const LocalFileBackend());

      final plan = await planCopy(src, srcDir.path, dstPath, isDir: true);
      await runCopy(plan, src, dst, onProgress: (_) {});

      expect(src.pinCalls, 1);
      // Once for runCopy and once for commitStagedTree on the pinned handle.
      expect(dst.pinCalls, greaterThanOrEqualTo(1));
      expect(src.readsOnPinned, 1);
      expect(dst.writesOnPinned, 1);
      expect(File('$dstPath/a.txt').readAsStringSync(), 'hello-pinned');

      // When source and dest are the same backend instance, runCopy pins once
      // and passes the single pinned handle to both sides.
      final same = _PinTrackingBackend(delegate: const LocalFileBackend());
      final dstSame = at('pin-same');
      final samePlan = await planCopy(same, srcDir.path, dstSame, isDir: true);
      await runCopy(samePlan, same, same, onProgress: (_) {});
      expect(same.pinCalls, 1);
      expect(File('$dstSame/a.txt').readAsStringSync(), 'hello-pinned');
    });
  });
}

final class _PinTrackingBackend extends _TestBackend {
  _PinTrackingBackend({
    required this.delegate,
    this.isPinned = false,
    this.root,
  });

  final FileBackend delegate;
  final bool isPinned;
  final _PinTrackingBackend? root;
  int pinCalls = 0;
  int readsOnPinned = 0;
  int writesOnPinned = 0;

  _PinTrackingBackend get _owner => root ?? this;

  @override
  FileBackendTraits get traits => delegate.traits;

  @override
  Future<T> runPinned<T>(Future<T> Function(FileBackend pinned) action) {
    if (isPinned) return action(this);
    _owner.pinCalls++;
    return action(
      _PinTrackingBackend(delegate: delegate, isPinned: true, root: _owner),
    );
  }

  @override
  Future<List<FileEntry>> list(String path) => delegate.list(path);

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) =>
      delegate.stat(path, followLinks: followLinks);

  @override
  Future<void> mkdir(String path) => delegate.mkdir(path);

  @override
  Future<void> remove(String path, {bool recursive = false}) =>
      delegate.remove(path, recursive: recursive);

  @override
  Future<void> rename(String from, String to, {bool replace = true}) =>
      delegate.rename(from, to, replace: replace);

  @override
  Stream<List<int>> read(String path, {int offset = 0}) {
    if (isPinned) _owner.readsOnPinned++;
    return delegate.read(path, offset: offset);
  }

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) {
    if (isPinned) _owner.writesOnPinned++;
    return delegate.write(
      path,
      open,
      size: size,
      onStaging: onStaging,
      onWrittenEntry: onWrittenEntry,
      replace: replace,
    );
  }
}

extension _Follow<T> on Stream<T> {
  Stream<T> followedBy(Stream<T> other) async* {
    yield* this;
    yield* other;
  }
}

abstract class _TestBackend extends FileBackend {
  @override
  FileBackendTraits get traits => const FileBackendTraits();

  @override
  Future<void> chmod(String path, int mode) async {}

  @override
  Future<void> close() async {}

  @override
  Future<List<FileEntry>> list(String path) async => const [];

  @override
  Future<void> mkdir(String path) async {}

  @override
  Future<List<String>> reachableRoots() async => const [];

  @override
  Future<void> remove(String path, {bool recursive = false}) async {}

  @override
  Future<void> rename(String from, String to, {bool replace = true}) async {}

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async =>
      null;

  @override
  Future<String> resolvePath(String path) async => path;

  @override
  FileBackend withoutEscalation() => this;
}

/// An agent's tree: listed by whatever path leads there, and `stat` follows.
final class _AgentTreeBackend extends _TestBackend {
  _AgentTreeBackend(this.tree, {required this.links});

  final Map<String, List<FileEntry>> tree;
  final Map<String, String> links;

  String _real(String path) => links[path] ?? path;

  @override
  FileBackendTraits get traits =>
      const FileBackendTraits(statFollowsLinks: true);

  @override
  Future<List<FileEntry>> list(String path) async => tree[_real(path)]!;

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async =>
      tree.containsKey(_real(path))
      ? FileEntry(name: p.basename(_real(path)), kind: FileKind.dir)
      : null;

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      throw UnsupportedError('planned only');

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) => throw UnsupportedError('source only');
}

final class _ReplaySource extends _TestBackend {
  int reads = 0;

  @override
  Stream<List<int>> read(String path, {int offset = 0}) async* {
    reads++;
    yield const [1];
    yield const [2, 3];
    yield const [4, 5, 6];
  }

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) => throw UnsupportedError('source only');
}

final class _ReplayDestination extends _TestBackend {
  final attempts = <List<int>>[];

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      throw UnsupportedError('destination only');

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) async {
    attempts.add(await open().expand((chunk) => chunk).toList());
    attempts.add(await open().expand((chunk) => chunk).toList());
  }
}

final class _MutatingAsideBackend extends _TestBackend {
  _MutatingAsideBackend({
    required this.initialTarget,
    required this.asideAfterMove,
  });

  final FileEntry initialTarget;
  final FileEntry asideAfterMove;
  final renames = <({String from, String to, bool replace})>[];
  final removed = <String>[];
  String? _asidePath;

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async {
    if (path == '/parent/dst' && _asidePath == null) return initialTarget;
    if (path == _asidePath) return asideAfterMove;
    return null;
  }

  @override
  Future<void> rename(String from, String to, {bool replace = true}) async {
    renames.add((from: from, to: to, replace: replace));
    if (from == '/parent/dst') {
      _asidePath = to;
    } else if (from == _asidePath && to == '/parent/dst') {
      _asidePath = null;
    }
  }

  @override
  Future<void> remove(String path, {bool recursive = false}) async {
    removed.add(path);
  }

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      throw UnsupportedError('unused');

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) => throw UnsupportedError('unused');
}

final class _FollowLinksAsideBackend extends _TestBackend {
  _FollowLinksAsideBackend({
    required this.initialTarget,
    required this.asideEntryInListing,
  });

  final FileEntry initialTarget;
  final FileEntry asideEntryInListing;
  final renames = <({String from, String to, bool replace})>[];
  String? _asidePath;

  @override
  FileBackendTraits get traits =>
      const FileBackendTraits(statFollowsLinks: true);

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async {
    // Dangling symlinks vanish from a following stat().
    if (path == _asidePath) return null;
    if (path == '/parent/dst' && _asidePath == null) return initialTarget;
    return null;
  }

  @override
  Future<List<FileEntry>> list(String path) async {
    if (path != '/parent') return const [];
    if (_asidePath case final aside?) {
      return [
        FileEntry(
          name: p.basename(aside),
          kind: asideEntryInListing.kind,
          modified: asideEntryInListing.modified,
          mode: asideEntryInListing.mode,
          linkTarget: asideEntryInListing.linkTarget,
        ),
      ];
    }
    return [initialTarget];
  }

  @override
  Future<void> rename(String from, String to, {bool replace = true}) async {
    renames.add((from: from, to: to, replace: replace));
    if (from == '/parent/dst') {
      _asidePath = to;
    } else if (from == _asidePath && to == '/parent/dst') {
      _asidePath = null;
    }
  }

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      throw UnsupportedError('unused');

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) => throw UnsupportedError('unused');
}

final class _MapSourceBackend extends _TestBackend {
  _MapSourceBackend(this._listings, {this.stats = const {}});

  final Map<String, List<FileEntry>> _listings;
  final Map<String, FileEntry> stats;

  @override
  Future<List<FileEntry>> list(String path) async => _listings[path] ?? const [];

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async =>
      stats[path];

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      Stream.value(const [1]);

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) => throw UnsupportedError('unused');
}

final class _InfiniteDirBackend extends _TestBackend {
  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async =>
      const FileEntry(name: 'loop', kind: FileKind.dir);

  @override
  Future<List<FileEntry>> list(String path) async => const [
    FileEntry(name: 'a', kind: FileKind.dir),
  ];

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      throw UnsupportedError('unused');

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) => throw UnsupportedError('unused');
}

final class _SwitchingListingBackend extends _TestBackend {
  _SwitchingListingBackend({
    required this.statHandler,
    required this.listHandler,
    required this.onRemove,
  });

  final FileEntry? Function(String path) statHandler;
  final List<FileEntry> Function(String path) listHandler;
  final void Function(String path) onRemove;

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async =>
      statHandler(path);

  @override
  Future<List<FileEntry>> list(String path) async => listHandler(path);

  @override
  Future<void> remove(String path, {bool recursive = false}) async {
    onRemove(path);
  }

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      throw UnsupportedError('unused');

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) => throw UnsupportedError('unused');
}

final class _RecordingDestBackend extends _TestBackend {
  _RecordingDestBackend({this.windowsPaths = false});

  final bool windowsPaths;
  final mkdirs = <String>[];
  final writes = <String>[];
  final removed = <String>[];

  @override
  FileBackendTraits get traits => FileBackendTraits(windowsPaths: windowsPaths);

  @override
  Future<void> mkdir(String path) async {
    mkdirs.add(path);
  }

  @override
  Future<void> remove(String path, {bool recursive = false}) async {
    removed.add(path);
  }

  @override
  Stream<List<int>> read(String path, {int offset = 0}) =>
      throw UnsupportedError('unused');

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) async {
    writes.add(path);
  }
}
