import 'dart:async';
import 'dart:convert';

import 'package:server_box/core/monitor/detached_run.dart' show DetachedRunUnavailable;
import 'package:server_box/core/monitor/exec.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/src/rust/api/exec_session.dart' show SudoEntry, sudoEntry;

abstract final class PrivilegedExec {
  static const _passwordlessProbe = 'true';
  static const _streamDrainTimeout = Duration(seconds: 5);
  // Matches `sbm_parser::sudo::SudoEntry::LOCALE_PREFIX`.
  static const _sudoLocalePrefix = 'env LC_ALL= LC_MESSAGES=C LANGUAGE=';
  static const _maxStdinExecScriptB64Bytes = 65536;

  // The shell the script is fed to, in each of the ways into root
  // (`sbm_parser::sudo`).
  static final _direct = sudoEntry(entry: SudoEntry.direct, body: 'sh');
  static final _withPassword = sudoEntry(entry: SudoEntry.sudoPassword, body: 'sh');
  static final _passwordless = sudoEntry(entry: SudoEntry.sudoNoPassword, body: 'sh');

  /// Runs [script] as root without ever offering the script itself to sudo as
  /// a possible password.
  ///
  /// A passwordless probe has to happen first. Passing [script] to `sudo sh`
  /// on the first attempt would put its first line on sudo's stdin; a machine
  /// that needs a password could consume that line before rejecting it. Once
  /// the probe succeeds, `sudo -n` is safe. When a password is supplied it is
  /// written before the script and sudo consumes exactly that first line.
  static Future<ExecResult> run(
    CommandExec exec,
    String script, {
    required bool isRoot,
    String? password,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) async {
    if (isRoot) {
      return exec.run(
        script,
        entry: _direct,
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    if (password != null) {
      return exec.runWithSudo(
        script,
        password: password,
        entry: _withPassword,
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }

    final probe = await exec.runWithSudo(
      _passwordlessProbe,
      entry: _passwordless,
      cancel: cancel,
    );
    if (!probe.succeeded) return probe;
    return exec.run(
      script,
      entry: _passwordless,
      onStdout: onStdout,
      onStderr: onStderr,
      cancel: cancel,
    );
  }

  /// Runs [script] as root after the caller has already verified either
  /// passwordless sudo (`password == null`) or [password], avoiding redundant
  /// `true` probes on the hot path.
  static Future<ExecResult> runVerified(
    CommandExec exec,
    String script, {
    required bool isRoot,
    String? password,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) {
    if (isRoot) {
      return exec.run(
        script,
        entry: _direct,
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    if (password != null) {
      return exec.runWithSudo(
        script,
        password: password,
        entry: _withPassword,
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    return exec.run(
      script,
      entry: _passwordless,
      onStdout: onStdout,
      onStderr: onStderr,
      cancel: cancel,
    );
  }

  /// Runs [script] as root while delivering [stdinText] to the command's stdin
  /// instead of embedding it inside [script].
  ///
  /// The caller must have already verified either passwordless sudo
  /// (`password == null`) or [password]. For password-authenticated sudo, the
  /// password line is consumed by `sudo -S -k -p ''` and the remaining bytes
  /// stay on the command's stdin.
  static Future<ExecResult> runVerifiedWithStdin(
    CommandExec exec,
    String script, {
    required bool isRoot,
    required String stdinText,
    String? password,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) {
    final b64 = base64Encode(utf8.encode(script));
    if (b64.length > _maxStdinExecScriptB64Bytes) {
      throw ArgumentError('scriptTooLargeForStdinExec');
    }
    final inner = 'sh -c \'eval "\$(printf %s "\$1" | base64 -d)"\' _ $b64';
    if (isRoot) {
      return exec.run(
        inner,
        stdin: stdinText,
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    if (password != null) {
      if (password.contains('\n') ||
          password.contains('\r') ||
          password.contains('\x00')) {
        throw ArgumentError('invalidSudoPassword');
      }
      // Deliver the password through a private `0600` FIFO and `SUDO_ASKPASS`
      // (`0700` dir, removed on exit/INT/TERM) so neither TOCTOU NOPASSWD nor
      // partial `NOPASSWD: /bin/sh` can ever pass the password to command stdin,
      // and `$b64` appears once to stay well under Linux's 128 KiB ARG_MAX.
      final cmd =
          '_sbm_d=""; '
          'for _sbm_base in "\${TMPDIR:-/tmp}" /var/tmp; do '
          '_sbm_cand=\$(mktemp -d "\$_sbm_base/sbm-ask.XXXXXX" 2>/dev/null) || continue; '
          'chmod 700 "\$_sbm_cand" || { rm -rf "\$_sbm_cand"; continue; }; '
          'printf \'%s\\n\' \'#!/bin/sh\' \'exit 0\' > "\$_sbm_cand/t" && chmod 700 "\$_sbm_cand/t" && "\$_sbm_cand/t" 2>/dev/null || { rm -rf "\$_sbm_cand"; continue; }; '
          'rm -f "\$_sbm_cand/t"; _sbm_d="\$_sbm_cand"; break; '
          'done; '
          '[ -n "\$_sbm_d" ] || exit 1; '
          '_sbm_f="\$_sbm_d/p"; _sbm_a="\$_sbm_d/a"; '
          'trap \'rm -rf "\$_sbm_d"\' EXIT INT TERM; '
          'mkfifo -m 600 "\$_sbm_f" || exit 1; '
          'printf \'%s\\n\' \'#!/bin/sh\' \'exec 3< "\${0%/*}/p" && rm -f -- "\$0" "\${0%/*}/p" && exec cat <&3\' > "\$_sbm_a" || exit 1; '
          'chmod 700 "\$_sbm_a" || exit 1; '
          'IFS= read -r _sbm_pw; '
          '(printf \'%s\\n\' "\$_sbm_pw" > "\$_sbm_f") </dev/null >/dev/null 2>&1 & '
          '_sbm_wpid=\$!; unset _sbm_pw; '
          '$_sudoLocalePrefix SUDO_ASKPASS="\$_sbm_a" sudo -A -k -p \'\' -- $inner; '
          '_sbm_rc=\$?; '
          'kill "\$_sbm_wpid" 2>/dev/null || true; '
          'wait "\$_sbm_wpid" 2>/dev/null || true; '
          'exit "\$_sbm_rc"';
      return exec.run(
        cmd,
        stdin: '$password\n$stdinText',
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    return exec.run(
      '$_sudoLocalePrefix sudo -n -- $inner',
      stdin: stdinText,
      onStdout: onStdout,
      onStderr: onStderr,
      cancel: cancel,
    );
  }

  /// Streams [script] as root without retaining full stdout/stderr in memory
  /// when [exec] supports [CommandByteExec], and for as long as it takes on a
  /// [MonitorExec], falling back to [runVerified] otherwise. Returns the exit
  /// code (or null when killed/cancelled).
  static Future<int?> streamVerified(
    CommandExec exec,
    String script, {
    required bool isRoot,
    String? password,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) async {
    if (exec is CommandByteExec) {
      final entry = isRoot
          ? _direct
          : (password != null ? _withPassword : _passwordless);
      final stdinPayload = (!isRoot && password != null)
          ? '$password\n$script\n'
          : '$script\n';
      return streamSession(
        exec,
        entry,
        stdin: stdinPayload,
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    if (exec is MonitorExec) {
      try {
        return await exec.runLong(
          script,
          entry: isRoot
              ? SudoEntry.direct
              : (password != null ? SudoEntry.sudoPassword : SudoEntry.sudoNoPassword),
          password: password,
          onOutput: onStdout,
          cancel: cancel,
        );
      } on DetachedRunUnavailable {
        // Nothing was run: as one command, as long as the agent lets it.
      }
    }
    final res = await runVerified(
      exec,
      script,
      isRoot: isRoot,
      password: password,
      onStdout: onStdout,
      onStderr: onStderr,
      cancel: cancel,
    );
    return res.exitCode;
  }

  /// Runs [command] over a streaming [CommandByteExec] session without
  /// buffering full stdout/stderr in memory.
  static Future<int?> streamSession(
    CommandByteExec exec,
    String command, {
    String? stdin,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) async {
    final session = await exec.start(command);
    var finished = false;
    var completed = false;
    unawaited(
      cancel?.then((_) {
        if (!finished) {
          try {
            session.kill();
          } catch (_) {}
        }
      }),
    );
    final outSub = session.stdout.listen(
      (chunk) => onStdout?.call(chunk),
      onError: (_) {},
    );
    final errSub = session.stderr.listen(
      (chunk) => onStderr?.call(chunk),
      onError: (_) {},
    );
    try {
      if (stdin != null && stdin.isNotEmpty) {
        await session.write(utf8.encode(stdin));
      }
      await session.closeStdin();
      final exitCode = await session.done;
      await Future.wait([
        outSub.asFuture<void>().catchError((_) {}),
        errSub.asFuture<void>().catchError((_) {}),
      ]).timeout(_streamDrainTimeout, onTimeout: () => const <void>[]);
      completed = true;
      return exitCode;
    } finally {
      finished = true;
      if (!completed) {
        try {
          session.kill();
        } catch (_) {}
      }
      await outSub.cancel();
      await errSub.cancel();
    }
  }
}
