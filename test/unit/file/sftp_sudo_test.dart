import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/file/backend/sftp_sudo.dart';
import 'package:server_box/data/model/admin/sudo_error.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

/// Sudo as the server would run it: [good] is the password it accepts, and a
/// script carrying it prints [stdout] and exits with [exitCode].
final class _Server implements CommandExec {
  _Server({this.stdout = '', this.exitCode = 0});

  static const good = 'good';
  final String stdout;
  final int exitCode;
  final scripts = <String>[];

  @override
  Future<ExecResult> run(
    String script, {
    String? entry,
    Map<String, String>? env,
    String? stdin,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) async {
    scripts.add(script);
    final accepted = script.contains(good);
    return ExecResult(
      exitCode: accepted ? exitCode : 1,
      stdout: accepted ? stdout : '',
      stderr: accepted ? '' : 'Sorry, try again.',
    );
  }
}

/// Executes generated scripts in a real `/bin/sh` with controlled `PATH` stubs
/// so privilege-drop branches can be verified behaviorally without real root.
final class _ShellServer implements CommandExec {
  _ShellServer(this.env);

  final Map<String, String> env;

  @override
  Future<ExecResult> run(
    String script, {
    String? entry,
    Map<String, String>? env,
    String? stdin,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) async {
    final proc = await Process.start(
      '/bin/sh',
      const [],
      environment: {...Platform.environment, ...this.env, ...?env},
    );
    proc.stdin.write(script);
    await proc.stdin.close();
    final stdoutFuture = proc.stdout.transform(utf8.decoder).join();
    final stderrFuture = proc.stderr.transform(utf8.decoder).join();
    final exitCode = await proc.exitCode;
    return ExecResult(
      exitCode: exitCode,
      stdout: await stdoutFuture,
      stderr: await stderrFuture,
    );
  }
}

void main() {
  setUpAll(initRustLibForTest);

  late _Server server;
  late Spi spi;
  late List<String?> answers;
  late int asked;
  var remember = false;
  String? stored;

  SftpSudoHelper helper() => SftpSudoHelper(
    spi: spi,
    exec: server,
    askPassword: () async {
      asked++;
      return answers.isEmpty ? null : answers.removeAt(0);
    },
    knownPassword: () => remember ? stored : null,
    rememberPassword: (pwd) {
      if (remember) stored = pwd;
    },
    forgetPassword: () => stored = null,
  );

  setUp(() async {
    await openTestDb();
    spi = seedSshServer(name: 'box', id: 'box', host: '10.0.0.1', user: 'alice');
    server = _Server(stdout: 'ok\n');
    answers = [];
    asked = 0;
    remember = false;
    stored = null;
  });

  tearDown(closeTestDb);

  test('a password accepted the first time runs the command once', () async {
    answers = ['good'];

    expect(await helper().runAsRoot('true'), 'ok\n');
    expect(asked, 1);
    expect(server.scripts, hasLength(1));
  });

  test('a refused password is asked for again, not reused', () async {
    remember = true;
    answers = ['bad', 'good'];
    final h = helper();

    expect(await h.runAsRoot('true'), 'ok\n');
    expect(asked, 2);
    expect(server.scripts, hasLength(2));
    // The accepted one is what is remembered.
    await h.runAsRoot('true');
    expect(asked, 2);
    expect(server.scripts.last, contains('good'));
  });

  test('refused twice is SudoRejected, and nothing is remembered', () async {
    remember = true;
    answers = ['bad', 'worse', 'good'];
    final h = helper();

    await expectLater(h.runAsRoot('true'), throwsA(isA<SudoRejected>()));
    expect(asked, 2);
    expect(stored, isNull);
    await h.runAsRoot('true');
    expect(asked, 3);
  });

  test('a cancelled prompt is SudoCancelled and runs nothing', () async {
    await expectLater(helper().runAsRoot('true'), throwsA(isA<SudoCancelled>()));
    expect(server.scripts, isEmpty);
  });

  test('a command that fails as root is SftpSudoFailed with its output', () async {
    server = _Server(stdout: 'mv: cannot move\n', exitCode: 1);
    answers = ['good'];

    await expectLater(
      helper().runAsRoot('mv a b'),
      throwsA(
        isA<SftpSudoFailed>().having((e) => e.output, 'output', 'mv: cannot move'),
      ),
    );
  });

  test('a size it cannot read is a failure, never 0', () async {
    server = _Server(stdout: 'stat: weird\n');
    answers = ['good'];

    await expectLater(
      helper().getFileSize('/etc/shadow'),
      throwsA(isA<SftpSudoFailed>()),
    );
  });

  test('a size it can read is the size', () async {
    server = _Server(stdout: '1234\n');
    answers = ['good'];

    expect(await helper().getFileSize('/etc/shadow'), 1234);
  });

  test('the password is kept only when remembering is on', () async {
    answers = ['good', 'good'];
    final h = helper();

    await h.runAsRoot('true');
    await h.runAsRoot('true');
    expect(asked, 2);

    remember = true;
    answers = ['good'];
    asked = 0;
    final kept = helper();
    await kept.runAsRoot('true');
    await kept.runAsRoot('true');
    expect(asked, 1);
  });

  group('finishUploadAsRoot', () {
    test('moves the staged file into place', () async {
      final moved = await helper().finishUploadAsRoot(
        '/tmp/staged',
        '/etc/x',
        replace: true,
        staged: Future.value(true),
        password: 'good',
      );

      expect(moved, isTrue);
      final script = server.scripts.single;
      expect(script, contains('/etc/x'));
      expect(script, contains('mktemp'));
      expect(script, contains('chown'));
      expect(script, contains('exec </dev/null'));
      expect(script, contains('pdir_safe'));
      expect(script, contains('cannot drop privileges'));
      expect(script, contains('runuser'));
    });

    test('a cancelled transfer moves nothing and removes the staging copy', () async {
      final moved = await helper().finishUploadAsRoot(
        '/tmp/staged',
        '/etc/x',
        replace: true,
        staged: Future.value(false),
        password: 'good',
      );

      expect(moved, isFalse);
      expect(server.scripts.single, isNot(contains('/etc/x')));
      expect(server.scripts.single, contains('/tmp/staged'));
    });

    test('removing the staging copy never asks for a password', () async {
      // The copy is this user's own; a cleanup that prompted would put a
      // password dialog after a cancelled upload.
      final moved = await helper().finishUploadAsRoot(
        '/tmp/staged',
        '/etc/x',
        replace: true,
        staged: Future.value(false),
      );

      expect(moved, isFalse);
      expect(asked, 0);
      expect(server.scripts.single, contains('/tmp/staged'));
      expect(server.scripts.single, isNot(contains('sudo')));
    });

    test('a failed transfer is rethrown after removing the staging copy', () async {
      await expectLater(
        helper().finishUploadAsRoot(
          '/tmp/staged',
          '/etc/x',
          replace: true,
          staged: Future.error(StateError('dropped')),
          password: 'good',
        ),
        throwsA(isA<StateError>()),
      );
      expect(server.scripts.single, isNot(contains('/etc/x')));
    });

    group('shell-level privilege drop', () {
      Future<({Directory root, Directory fakeBin, File logFile, String realPath})>
      createFixture() async {
        final root = await Directory.systemTemp.createTemp('sftp-sudo-sh-');
        addTearDown(() => root.delete(recursive: true));
        final fakeBin = await Directory('${root.path}/bin').create();
        final logFile = File('${root.path}/calls.log');
        final realPath = Platform.environment['PATH'] ?? '/usr/bin:/bin';

        Future<void> writeStub(String name, String body) async {
          final f = File('${fakeBin.path}/$name');
          await f.writeAsString('#!/bin/sh\n$body');
          final res = await Process.run('chmod', ['755', f.path]);
          expect(res.exitCode, 0);
        }

        await writeStub('sudo', r'''
if [ "$1" = "-S" ]; then
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -p) shift 2 ;;
      --) shift; break ;;
      *) break ;;
    esac
  done
  IFS= read -r _pw || true
  export SUDO_UID="${FAKE_SUDO_UID:-1000}"
  export SUDO_USER="${FAKE_SUDO_USER:-alice}"
  exec "$@"
fi
if [ "$1" = "-n" ] && [ "$2" = "-u" ]; then
  target="$3"
  shift 3
  [ "$1" = "--" ] && shift
  if [ "${FAKE_DROP_MODE:-}" = "sudo" ]; then
    printf 'sudo:%s:%s\n' "$target" "$*" >> "$FAKE_LOG"
    FAKE_IDENTITY="$target" exec "$@"
  fi
  exit 1
fi
exit 1
''');
        await writeStub('runuser', 'exit 1\n');
        await writeStub('su', 'exit 1\n');
        await writeStub('cat', r'''
printf 'cat:%s:%s\n' "${FAKE_IDENTITY:-root}" "$*" >> "$FAKE_LOG"
PATH="$REAL_PATH" exec cat "$@"
''');
        await writeStub('cp', r'''
printf 'cp:%s:%s\n' "${FAKE_IDENTITY:-root}" "$*" >> "$FAKE_LOG"
PATH="$REAL_PATH" exec cp "$@"
''');

        return (root: root, fakeBin: fakeBin, logFile: logFile, realPath: realPath);
      }

      test('reads and removes staging through the selected dropped identity', () async {
        final f = await createFixture();
        final staging = File('${f.root.path}/staged.bin');
        final dest = File('${f.root.path}/dest.bin');
        await staging.writeAsString('new-payload');
        await dest.writeAsString('old-payload');

        final shellExec = _ShellServer({
          'PATH': '${f.fakeBin.path}:${f.realPath}',
          'REAL_PATH': f.realPath,
          'FAKE_LOG': f.logFile.path,
          'FAKE_DROP_MODE': 'sudo',
          'FAKE_SUDO_UID': '1000',
          'FAKE_SUDO_USER': 'alice',
        });
        final h = SftpSudoHelper(
          spi: spi,
          exec: shellExec,
          askPassword: () async => 'good',
        );

        final moved = await h.finishUploadAsRoot(
          staging.path,
          dest.path,
          replace: true,
          staged: Future.value(true),
          password: 'good',
        );

        expect(moved, isTrue);
        expect(await dest.readAsString(), 'new-payload');
        expect(staging.existsSync(), isFalse);
        final log = await f.logFile.readAsString();
        expect(log, contains('cat:#1000:-- ${staging.path}'));
        expect(log, isNot(contains('cat:root:')));
        expect(log, isNot(contains('cp:')));
        expect(log, contains('sudo:#1000:rm -f -- ${staging.path}'));
      }, skip: Platform.isWindows);

      test('fails closed and leaves destination unchanged when all drop probes fail', () async {
        final f = await createFixture();
        final staging = File('${f.root.path}/staged.bin');
        final dest = File('${f.root.path}/dest.bin');
        await staging.writeAsString('new-payload');
        await dest.writeAsString('old-payload');

        final shellExec = _ShellServer({
          'PATH': '${f.fakeBin.path}:${f.realPath}',
          'REAL_PATH': f.realPath,
          'FAKE_LOG': f.logFile.path,
          'FAKE_DROP_MODE': 'none',
          'FAKE_SUDO_UID': '1000',
          'FAKE_SUDO_USER': 'alice',
        });
        final h = SftpSudoHelper(
          spi: spi,
          exec: shellExec,
          askPassword: () async => 'good',
        );

        await expectLater(
          h.finishUploadAsRoot(
            staging.path,
            dest.path,
            replace: true,
            staged: Future.value(true),
            password: 'good',
          ),
          throwsA(
            isA<SftpSudoFailed>().having(
              (e) => e.output,
              'output',
              contains('cannot drop privileges'),
            ),
          ),
        );

        expect(await dest.readAsString(), 'old-payload');
        expect(staging.existsSync(), isFalse);
        final log = f.logFile.existsSync() ? await f.logFile.readAsString() : '';
        expect(log, isNot(contains('cat:')));
        expect(log, isNot(contains('cp:')));
      }, skip: Platform.isWindows);
    });
  });
}
