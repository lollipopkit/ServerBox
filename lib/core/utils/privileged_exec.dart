import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_tty/fl_tty.dart' show LocalExec;
import 'package:server_box/core/monitor/detached_run.dart' show DetachedRunUnavailable;
import 'package:server_box/core/monitor/exec.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/exec.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/src/rust/api/exec_session.dart' show SudoEntry, sudoEntry;

abstract final class PrivilegedExec {
  static const _passwordlessProbe = 'true';
  static const _streamDrainTimeout = Duration(seconds: 5);
  static const _identityProbeTimeout = Duration(seconds: 5);
  static final _validPosixUserRe = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$');
  static final Expando<Future<({bool isRoot, String? user})?>>
  _execIdentityCache = Expando<Future<({bool isRoot, String? user})?>>(
    'privilegedExecIdentity',
  );
  static Future<({bool isRoot, String? user})?>? _localIdentityCache;
  // Matches `sbm_parser::sudo::SudoEntry::LOCALE_PREFIX`.
  static const _sudoLocalePrefix = 'env LC_ALL= LC_MESSAGES=C LANGUAGE=';
  static const _maxStdinExecScriptB64Bytes = 65536;

  // The shell the script is fed to, in each of the ways into root
  // (`sbm_parser::sudo`).
  static final _direct = sudoEntry(entry: SudoEntry.direct, body: 'sh');
  static final _withPassword = sudoEntry(entry: SudoEntry.sudoPassword, body: 'sh');
  static final _passwordless = sudoEntry(entry: SudoEntry.sudoNoPassword, body: 'sh');

  /// Resolves the live OS identity (`uid == 0` and username) for [exec] rather
  /// than assuming an unrelated SSH route's username.
  ///
  /// - [SshExec]: reads the live authenticated `SSHClient.username`.
  /// - [MonitorExec] / [LocalExec]: probes `id -u` / `id -un` via POSIX `sh`
  ///   once per exec instance (or once per process for non-rootfs local shells),
  ///   caching only successful probes so transient failures recover.
  static Future<({bool isRoot, String? user})> resolveIdentity(
    CommandExec exec, {
    Spi? spi,
    Future<void>? cancel,
    Duration? probeTimeout,
  }) async {
    if (exec is SshExec) {
      final liveUser = exec.client.username.trim();
      final user = liveUser.isNotEmpty
          ? liveUser
          : (spi != null ? SpiRouteQuery.primarySshUserOf(spi)?.trim() : null);
      final normalized =
          (user != null && _validPosixUserRe.hasMatch(user)) ? user : null;
      return (isRoot: normalized == 'root', user: normalized);
    }
    final isLocal = exec is LocalExec;
    final skipCache = isLocal && exec.inRootfs;
    final cacheLocal = isLocal && !exec.inRootfs;
    if (isLocal && Platform.isWindows) {
      final raw = Platform.environment['USERNAME']?.trim();
      final normalized =
          (raw != null && _validPosixUserRe.hasMatch(raw)) ? raw : null;
      return (isRoot: false, user: normalized);
    }

    Future<({bool isRoot, String? user})?> future;
    final cached = skipCache
        ? null
        : (cacheLocal ? _localIdentityCache : _execIdentityCache[exec]);
    if (cached != null) {
      future = cached;
    } else {
      future = _probePosixIdentity(
        exec,
        timeout: probeTimeout ?? _identityProbeTimeout,
      );
      if (!skipCache) {
        if (cacheLocal) {
          _localIdentityCache = future;
        } else {
          _execIdentityCache[exec] = future;
        }
        unawaited(
          future.then((res) {
            if (res != null) return;
            if (cacheLocal) {
              if (identical(_localIdentityCache, future)) {
                _localIdentityCache = null;
              }
            } else if (identical(_execIdentityCache[exec], future)) {
              _execIdentityCache[exec] = null;
            }
          }),
        );
      }
    }

    final probed = cancel == null
        ? await future
        : await Future.any<({bool isRoot, String? user})?>([
            future,
            cancel.then((_) => null),
          ]);
    return probed ?? (isRoot: false, user: null);
  }

  static Future<({bool isRoot, String? user})?> _probePosixIdentity(
    CommandExec exec, {
    required Duration timeout,
  }) async {
    final probeCancel = Completer<void>();
    final timer = Timer(timeout, () {
      if (!probeCancel.isCompleted) probeCancel.complete();
    });
    try {
      const cmd = 'id -u 2>/dev/null && (id -un 2>/dev/null || true)';
      final res = await (Platform.isIOS && exec is LocalExec
              ? exec.run(cmd, cancel: probeCancel.future)
              : exec.run(cmd, entry: 'sh', cancel: probeCancel.future))
          .timeout(timeout);
      if (!res.succeeded) return null;
      final lines = const LineSplitter()
          .convert(res.stdout)
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList(growable: false);
      if (lines.isEmpty) return null;
      final uid = int.tryParse(lines.first);
      if (uid == null || uid < 0) return null;
      final rawUser = lines.length > 1 ? lines[1] : (uid == 0 ? 'root' : null);
      final user =
          (rawUser != null && _validPosixUserRe.hasMatch(rawUser))
          ? rawUser
          : null;
      return (isRoot: uid == 0, user: user);
    } catch (_) {
      if (!probeCancel.isCompleted) probeCancel.complete();
      return null;
    } finally {
      timer.cancel();
    }
  }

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
    return exec.runWithSudo(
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
    return exec.runWithSudo(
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
  /// password line is read from stdin and delivered through a private `0600`
  /// FIFO and `SUDO_ASKPASS` (`sudo -A -k -p ''`), leaving the remaining bytes
  /// on the command's stdin.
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
