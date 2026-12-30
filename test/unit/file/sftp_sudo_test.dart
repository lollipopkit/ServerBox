import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/file/backend/sftp_sudo.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

typedef _RecordedCall = ({String script, String? entry, String? stdin});

/// Sudo as the server would run it via [PrivilegedExec]:
/// - `sudo -n` succeeds only when [nopasswd] is true; otherwise prints
///   `sudo: a password is required` to stderr.
/// - `sudo -S` checks the first line of [stdin] against [good] (never reading
///   passwords from [script]).
/// - Unprivileged `cat | sh` runs directly.
final class _Server implements CommandExec {
  _Server({
    this.stdout = '',
    this.exitCode = 0,
    this.nopasswd = false,
    this.onCall,
  });

  static const good = 'good';
  final String stdout;
  final int exitCode;
  final bool nopasswd;
  final ExecResult? Function(_RecordedCall call)? onCall;

  final calls = <_RecordedCall>[];
  List<String> get scripts => [for (final c in calls) c.script];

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
    final call = (script: script, entry: entry, stdin: stdin);
    calls.add(call);
    if (onCall?.call(call) case final custom?) return custom;

    final e = entry ?? '';
    if (e.contains('sudo -n')) {
      if (nopasswd) {
        return ExecResult(
          exitCode: script.trim() == 'true' ? 0 : exitCode,
          stdout: script.trim() == 'true' ? '' : stdout,
          stderr: '',
        );
      }
      return const ExecResult(
        exitCode: 1,
        stdout: '',
        stderr: 'sudo: a password is required',
      );
    }
    if (e.contains('sudo -S')) {
      final pw = stdin?.split('\n').first;
      final accepted = pw == good;
      return ExecResult(
        exitCode: accepted ? exitCode : 1,
        stdout: accepted ? stdout : '',
        stderr: accepted ? '' : 'Sorry, try again.',
      );
    }
    // Unprivileged or direct root command.
    return ExecResult(exitCode: exitCode, stdout: stdout, stderr: '');
  }
}

/// Executes generated scripts in a real `/bin/sh` with controlled `PATH` stubs
/// so privilege-drop branches and `sudo -S`/`sudo -n` stdin delivery can be
/// verified behaviorally without real root.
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
    final args = entry == null ? const <String>[] : ['-c', entry];
    final proc = await Process.start(
      '/bin/sh',
      args,
      environment: {...Platform.environment, ...this.env, ...?env},
    );
    final payload = composeExecStdin(
      script: script,
      entry: entry,
      stdin: stdin,
    );
    if (payload != null) {
      proc.stdin.write(payload);
    } else if (entry == null) {
      proc.stdin.write(script);
    }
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
  final forgottenOnlyIf = <String?>[];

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
    forgetPassword: ({onlyIf}) {
      forgottenOnlyIf.add(onlyIf);
      if (onlyIf == null || stored == onlyIf) {
        stored = null;
      }
    },
  );

  setUp(() async {
    await openTestDb();
    spi = seedSshServer(name: 'box', id: 'box', host: '10.0.0.1', user: 'alice');
    server = _Server(stdout: 'ok\n');
    answers = [];
    asked = 0;
    remember = false;
    stored = null;
    forgottenOnlyIf.clear();
  });

  tearDown(closeTestDb);

  test('probes passwordless sudo -n before prompting and succeeds without asking on NOPASSWD', () async {
    server = _Server(stdout: 'root-ok\n', nopasswd: true);

    expect(await helper().runAsRoot('id'), 'root-ok\n');
    expect(asked, 0);
    expect(server.calls.first.entry, contains('sudo -n'));
    expect(server.calls.first.script.trim(), 'true');
    expect(server.calls.last.entry, contains('sudo -n'));
    expect(server.calls.last.script, contains('id'));
    expect(server.calls.last.stdin, isNull);
  });

  test('verifySudo accepts NOPASSWD without prompting and returns null auth token', () async {
    server = _Server(stdout: '', nopasswd: true);

    final auth = await helper().verifySudo();
    expect(auth, isNotNull);
    expect(auth!.password, isNull);
    expect(asked, 0);
  });

  test('a password accepted the first time passes strictly on stdin and never in script', () async {
    answers = ['good'];

    expect(await helper().runAsRoot('id'), 'ok\n');
    expect(asked, 1);
    // First call probes sudo -n; second call runs with sudo -S + stdin password.
    expect(server.calls, hasLength(2));
    expect(server.calls[0].entry, contains('sudo -n'));
    expect(server.calls[1].entry, contains('sudo -S'));
    expect(server.calls[1].stdin, 'good\n');
    expect(server.calls[1].script, isNot(contains('good')));
  });

  test('a refused known password is forgotten with onlyIf guard and re-prompted', () async {
    remember = true;
    stored = 'stale-bad';
    answers = ['good'];
    final h = helper();

    expect(await h.runAsRoot('id'), 'ok\n');
    expect(asked, 1);
    expect(forgottenOnlyIf, ['stale-bad']);
    expect(stored, 'good');

    // Subsequent call uses remembered password without re-asking.
    await h.runAsRoot('id');
    expect(asked, 1);
    expect(server.calls.last.stdin, 'good\n');
  });

  test('forgetPassword onlyIf guard does not erase a newer concurrent session password', () async {
    remember = true;
    stored = 'old-pwd';
    server = _Server(
      onCall: (call) {
        if (call.entry?.contains('sudo -S') == true &&
            call.stdin == 'old-pwd\n') {
          // Simulate another concurrent tab updating the stored session password
          // while this stale attempt was in flight.
          stored = 'newer-good';
          return const ExecResult(
            exitCode: 1,
            stdout: '',
            stderr: 'Sorry, try again.',
          );
        }
        return null;
      },
    );
    answers = []; // Decline follow-up prompt so we inspect `stored`.

    await expectLater(helper().runAsRoot('id'), throwsA(isA<SudoCancelled>()));
    expect(forgottenOnlyIf, ['old-pwd']);
    expect(
      stored,
      'newer-good',
      reason: 'onlyIf guard must preserve a newer session password',
    );
  });

  test('refused known + refused asked password throws SudoRejected and forgets both with onlyIf', () async {
    remember = true;
    stored = 'bad';
    answers = ['worse', 'good'];
    final h = helper();

    await expectLater(h.runAsRoot('id'), throwsA(isA<SudoRejected>()));
    expect(asked, 1);
    expect(forgottenOnlyIf, ['bad', 'worse']);
    expect(stored, isNull);

    expect(await h.runAsRoot('id'), 'ok\n');
    expect(asked, 2);
  });

  test('a cancelled prompt after failed sudo -n probe is SudoCancelled', () async {
    await expectLater(helper().runAsRoot('id'), throwsA(isA<SudoCancelled>()));
    // Only the sudo -n probe ran; the command itself never executed.
    expect(server.calls, hasLength(1));
    expect(server.calls.single.entry, contains('sudo -n'));
    expect(server.calls.single.script.trim(), 'true');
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

    await h.runAsRoot('id');
    await h.runAsRoot('id');
    expect(asked, 2);

    remember = true;
    answers = ['good'];
    asked = 0;
    final kept = helper();
    await kept.runAsRoot('id');
    await kept.runAsRoot('id');
    expect(asked, 1);
  });

  test('uploadFile runs root atomic write over PrivilegedExec stdin without password interpolation', () async {
    final tmp = await Directory.systemTemp.createTemp('sftp-sudo-up-');
    addTearDown(() => tmp.delete(recursive: true));
    final local = File('${tmp.path}/sample.txt')..writeAsStringSync('payload-1');

    server = _Server(
      onCall: (call) {
        if (call.entry?.contains('sudo -S') == true &&
            call.stdin == 'good\n' &&
            call.script.contains('__SB_SUDO_B64_EOF__')) {
          return const ExecResult(
            exitCode: 0,
            stdout:
                '__sb_out__sample.txt\x00644\x00f\x009\x001700000000\x00__sb_ok__',
            stderr: '',
          );
        }
        return null;
      },
    );
    answers = ['good'];

    final entry = await helper().uploadFile(local.path, '/etc/sample.txt');

    expect(entry, isNotNull);
    expect(entry!.size, 9);
    expect(asked, 1);
    final writeCall = server.calls.last;
    expect(writeCall.entry, contains('sudo -S'));
    expect(writeCall.stdin, 'good\n');
    expect(writeCall.script, contains('__SB_SUDO_B64_EOF__'));
    expect(writeCall.script, contains(base64Encode(utf8.encode('payload-1'))));
    expect(writeCall.script, contains('stat -c'));
    for (final call in server.calls) {
      expect(
        call.script,
        isNot(contains('good')),
        reason: 'password must never be interpolated into any shell script',
      );
    }
  });

  test('expired passwordless SudoAuthToken falls back to password retry via runVerified', () async {
    // Cached passwordless auth token fails sudo -n; _runPrivileged must detect
    // fast.sudoRejected and prompt for a password instead of throwing immediately.
    answers = ['good'];
    final moved = await helper().finishUploadAsRoot(
      '/tmp/staged',
      '/etc/x',
      replace: true,
      staged: Future.value(true),
      auth: const SudoAuthToken(),
    );

    expect(moved, isTrue);
    expect(asked, 1);
    expect(server.calls.first.entry, contains('sudo -n'));
    expect(server.calls.last.entry, contains('sudo -S'));
    expect(server.calls.last.stdin, 'good\n');
  });

  group('finishUploadAsRoot', () {
    test('moves the staged file into place', () async {
      final moved = await helper().finishUploadAsRoot(
        '/tmp/staged',
        '/etc/x',
        replace: true,
        staged: Future.value(true),
        auth: const SudoAuthToken(password: 'good'),
      );

      expect(moved, isTrue);
      final call = server.calls.single;
      expect(call.entry, contains('sudo -S'));
      expect(call.stdin, 'good\n');
      expect(call.script, isNot(contains('good')));
      expect(call.script, contains('/etc/x'));
      expect(call.script, contains('mktemp'));
      expect(call.script, contains('chown'));
      expect(call.script, contains('exec </dev/null'));
      expect(call.script, contains('pdir_safe'));
      expect(call.script, contains('cannot drop privileges'));
      expect(call.script, contains('runuser'));
    });

    test('a cancelled transfer moves nothing and removes the staging copy', () async {
      final moved = await helper().finishUploadAsRoot(
        '/tmp/staged',
        '/etc/x',
        replace: true,
        staged: Future.value(false),
        auth: const SudoAuthToken(password: 'good'),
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
          auth: const SudoAuthToken(password: 'good'),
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
          auth: const SudoAuthToken(password: 'good'),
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
            auth: const SudoAuthToken(password: 'good'),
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
