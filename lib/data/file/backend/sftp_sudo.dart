import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/privileged_exec.dart';
import 'package:server_box/data/file/backend/shell_file_ops.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/src/rust/api/files.dart' as files;

/// Verified sudo authentication state carried across a multi-step flow (such as
/// file edit open/save or staged upload) so subsequent privileged commands
/// skip redundant `sudo -n` probes and password prompts.
///
/// A null [password] means root or verified passwordless `sudo -n`.
final class SudoAuthToken {
  const SudoAuthToken({this.password});

  final String? password;
}

/// Retry hook matching `SudoPassword.retry` (`null` -> known -> ask), injectable
/// from the UI layer with a `BuildContext` or defaulted to [SftpSudoHelper]'s
/// callback-based implementation for headless callers and unit tests.
typedef SftpSudoRetry =
    Future<T?> Function<T>({
      required Future<T?> Function(String? password) attempt,
      required bool Function(T result) rejected,
    });

final class SftpSudoHelper {
  final Spi spi;

  /// Command transport used to run privileged scripts via [PrivilegedExec].
  final CommandExec exec;

  /// Asks for the sudo password; null when the user declines.
  final Future<String?> Function() askPassword;

  /// Returns an already-known (session or saved) sudo password, if any.
  final String? Function()? knownPassword;

  /// Remembers a user-entered sudo password for the session.
  final void Function(String password)? rememberPassword;

  /// Forgets a rejected session sudo password. When [onlyIf] is supplied, drops
  /// the stored password only if it still matches [onlyIf].
  final void Function({String? onlyIf})? forgetPassword;

  /// Optional UI-backed retry coordinator (`SudoPassword.retry`).
  final SftpSudoRetry? retrySudo;

  /// Authenticated username of the active SSH connection, when known.
  /// Prefer this over [SpiRouteQuery.isRootUserOf] so fallback routes with
  /// different accounts enable or disable sudo according to the live session.
  final String? connectedUser;

  SftpSudoHelper({
    required this.spi,
    required this.exec,
    required this.askPassword,
    this.knownPassword,
    this.rememberPassword,
    this.forgetPassword,
    this.retrySudo,
    this.connectedUser,
  });

  bool get enabled {
    final user = connectedUser?.trim();
    if (user != null && user.isNotEmpty) return user != 'root';
    return !SpiRouteQuery.isRootUserOf(spi);
  }

  /// Verifies root access (probing passwordless `sudo -n` before checking
  /// [knownPassword] or prompting via [askPassword]).
  ///
  /// Returns null when the user cancels the password prompt; throws
  /// [SudoRejected] if the entered password is also rejected.
  Future<SudoAuthToken?> verifySudo({
    bool Function()? cancelled,
    Future<void>? cancelSignal,
  }) async {
    if (cancelled?.call() ?? false) throw const FileStageCancelled();
    if (!enabled) return const SudoAuthToken();
    try {
      SudoAuthToken? accepted;
      await _runPrivileged(
        'true',
        onAuthAccepted: (auth) => accepted = auth,
        cancelled: cancelled,
        cancelSignal: cancelSignal,
      );
      return accepted ?? const SudoAuthToken();
    } on SudoCancelled {
      return null;
    }
  }

  /// Runs [command] as root and answers what it printed.
  ///
  /// The general form of everything below, for callers holding a command
  /// rather than an intention — [SftpEscalation], whose whole contract is that
  /// the backend says what to run and this side decides how to get the rights
  /// to run it.
  Future<String> runAsRoot(String command) => _runPrivileged(command);

  /// Whether this user, without sudo, may create files in [dir].
  Future<bool> canWrite(String dir) async =>
      (await _runUnprivileged(files.filesWritableCommand(dir: dir))).exitCode ==
      0;

  Future<int> getFileSize(
    String remotePath, {
    SudoAuthToken? auth,
    void Function(SudoAuthToken auth)? onAuthAccepted,
  }) async {
    final output = await _runPrivileged(
      files.filesSizeCommand(path: remotePath),
      auth: auth,
      onAuthAccepted: onAuthAccepted,
    );
    final size = files.filesParseSize(output: output);
    if (size == null) {
      final printed = output.trim();
      throw SftpSudoFailed(printed.isEmpty ? null : printed);
    }
    return size;
  }

  Future<FileEntry?> statFile(
    String remotePath, {
    bool followLinks = false,
    SudoAuthToken? auth,
    void Function(SudoAuthToken auth)? onAuthAccepted,
  }) async {
    final output = await _runPrivileged(
      files.filesSudoStatCommand(path: remotePath, followLinks: followLinks),
      auth: auth,
      onAuthAccepted: onAuthAccepted,
    );
    return parseShellSudoStat(output);
  }

  /// Framed binary-safe read as root bounded by [maxBytes], staged onto
  /// [localPath] without decoding through UTF-8 so non-text files are caught by
  /// the editor rather than corrupted with replacement characters.
  Future<void> downloadFile(
    String remotePath,
    String localPath, {
    required int maxBytes,
    SudoAuthToken? auth,
    void Function(SudoAuthToken auth)? onAuthAccepted,
    void Function(int bytes)? onProgress,
    bool Function()? cancelled,
    Future<void>? cancelSignal,
    void Function()? onBeforeCommit,
  }) async {
    if (cancelled?.call() ?? false) throw const FileStageCancelled();
    final tracker = onProgress == null
        ? null
        : _SudoBase64ProgressTracker(onProgress);
    final output = await _runPrivileged(
      files.filesSudoReadCommand(path: remotePath, maxBytes: maxBytes),
      auth: auth,
      onAuthAccepted: onAuthAccepted,
      onStdout: tracker?.addChunk,
      cancelled: cancelled,
      cancelSignal: cancelSignal,
    );
    if (cancelled?.call() ?? false) throw const FileStageCancelled();
    final read = parseShellSudoRead(output, maxBytes: maxBytes);
    if (read.size > maxBytes) {
      throw FileTooLargeException(read.size);
    }
    onProgress?.call(read.bytes.length);
    await stageStreamToLocalFile(
      Stream<List<int>>.value(read.bytes),
      localPath,
      cancelled: cancelled,
      cancelSignal: cancelSignal,
      onBeforeCommit: onBeforeCommit,
    );
  }

  /// Atomic staged write as root without password interpolation.
  ///
  /// Stages the payload unprivileged into a private `0700` directory via stdin,
  /// resolves symlinks so targets are replaced while keeping links intact,
  /// installs atomically as root via [PrivilegedExec] (passing any sudo
  /// password strictly on stdin), and returns metadata for baselining.
  Future<FileEntry?> uploadFile(
    String localPath,
    String remotePath, {
    SudoAuthToken? auth,
    void Function(SudoAuthToken auth)? onAuthAccepted,
  }) async {
    final bytes = await File(localPath).readAsBytes();
    final data = base64Encode(bytes);
    // Run as one root-privileged atomic write over stdin (heredoc payload,
    // fail-closed symlink following, pre-rename stat on the exclusive temp
    // file, works identically for direct root and password/NOPASSWD sudo).
    final out = await _runPrivileged(
      files.filesRootAtomicWriteScript(path: remotePath, data: data),
      auth: auth,
      onAuthAccepted: onAuthAccepted,
    );
    try {
      return parseShellSudoStat(out);
    } catch (e, s) {
      Loggers.app.warning(
        'Sudo upload stat parse failed for $remotePath',
        e,
        s,
      );
      return null;
    }
  }

  /// Creates a private (`0700`) remote staging directory under `$TMPDIR` or
  /// `/tmp` for a sudo upload so the staged file is never world-readable and
  /// never uses a predictable path.
  Future<String?> prepareUploadStagingDir() async {
    try {
      final result = await _runUnprivileged(
        files.filesUploadStagingDirCommand(),
      );
      if (result.exitCode != 0) return null;
      return files.filesParseUploadStagingDir(output: result.stdout);
    } catch (e, s) {
      Loggers.app.warning(
        'SFTP sudo: failed to create upload staging dir',
        e,
        s,
      );
      return null;
    }
  }

  /// Removes a private upload staging directory created by
  /// [prepareUploadStagingDir] without asking for sudo.
  Future<void> discardUploadStagingDir(String stagingDir) async {
    try {
      final result = await _runUnprivileged(
        files.filesRemoveCommand(
          path: stagingDir,
          isDir: true,
          recursive: true,
          force: true,
        ),
      );
      if (result.exitCode != 0) throw SftpSudoFailed(result.stdout.trim());
    } catch (e) {
      Loggers.app.warning('SFTP sudo: staging dir $stagingDir left behind', e);
    }
  }

  /// Moves an upload staged at [staging] (somewhere this user can write) into
  /// [remote] as root once [staged] says the transfer finished. Answers whether
  /// [remote] now holds it; whatever else happens, the staging copy is removed.
  Future<bool> finishUploadAsRoot(
    String staging,
    String remote, {
    required Future<bool> staged,
    required bool replace,
    SudoAuthToken? auth,
    void Function(SudoAuthToken auth)? onAuthAccepted,
  }) async {
    try {
      // Renaming after a failed or cancelled transfer would put a partial
      // file, or nothing at all, over the destination as root.
      if (await staged) {
        await _installStagedAsRoot(
          staging,
          remote,
          replace: replace,
          auth: auth,
          onAuthAccepted: onAuthAccepted,
        );
        return true;
      }
    } catch (_) {
      await _discard(staging);
      rethrow;
    }
    await _discard(staging);
    return false;
  }

  Future<void> _installStagedAsRoot(
    String staging,
    String remote, {
    required bool replace,
    SudoAuthToken? auth,
    void Function(SudoAuthToken auth)? onAuthAccepted,
  }) async {
    final out = await _runPrivileged(
      files.filesInstallStagedCommand(
        staging: staging,
        path: remote,
        replace: replace,
      ),
      auth: auth,
      onAuthAccepted: onAuthAccepted,
    );
    final warnings = out.trim();
    if (warnings.isNotEmpty) {
      Loggers.app.warning('SFTP sudo: install $remote: $warnings');
    }
  }

  /// The staging copy is this user's own, so no sudo: a cleanup never asks
  /// for a password.
  Future<void> _discard(String staging) async {
    try {
      final result = await _runUnprivileged(
        files.filesRemoveCommand(
          path: staging,
          isDir: false,
          recursive: false,
          force: true,
        ),
      );
      if (result.exitCode != 0) throw SftpSudoFailed(result.stdout.trim());
    } catch (e) {
      // A leftover in `/tmp` is not worth a second error over the first.
      Loggers.app.warning('SFTP sudo: staging $staging left behind', e);
    }
  }

  Future<String> _runPrivileged(
    String innerCommand, {
    SudoAuthToken? auth,
    void Function(SudoAuthToken auth)? onAuthAccepted,
    OnExecOutput? onStdout,
    bool Function()? cancelled,
    Future<void>? cancelSignal,
  }) async {
    if (cancelled?.call() ?? false) throw const FileStageCancelled();

    // Isolate commands inside a POSIX subshell with stdin closed so outer `sh`
    // reading from stdin parses the full body before line 1 executes (critical
    // for scripts containing `exec </dev/null`, e.g. `filesInstallStagedCommand`).
    final script = innerCommand.trim() == 'true'
        ? innerCommand
        : '(\n$innerCommand\n) </dev/null';

    if (!enabled) {
      final direct = await PrivilegedExec.run(
        exec,
        script,
        isRoot: true,
        onStdout: onStdout,
        cancel: cancelSignal,
      );
      if (cancelled?.call() ?? false) throw const FileStageCancelled();
      onAuthAccepted?.call(const SudoAuthToken());
      return _unwrapResult(direct);
    }

    // Fast path when the caller already verified NOPASSWD or a password in this
    // multi-step operation: skip re-probing `true` unless sudo rejects it.
    if (auth != null) {
      final fast = await PrivilegedExec.runVerified(
        exec,
        script,
        isRoot: false,
        password: auth.password,
        onStdout: onStdout,
        cancel: cancelSignal,
      );
      if (cancelled?.call() ?? false) throw const FileStageCancelled();
      if (!fast.sudoRejected) {
        onAuthAccepted?.call(auth);
        return _unwrapResult(fast);
      }
      if (auth.password case final rejectedPwd?) {
        forgetPassword?.call(onlyIf: rejectedPwd);
      }
    }

    ({ExecResult result, String? password})? outcome;
    Future<({ExecResult result, String? password})?> attempt(
      String? password,
    ) async {
      if (cancelled?.call() ?? false) throw const FileStageCancelled();
      final res = await PrivilegedExec.run(
        exec,
        script,
        isRoot: false,
        password: password,
        onStdout: onStdout,
        cancel: cancelSignal,
      );
      if (cancelled?.call() ?? false) throw const FileStageCancelled();
      return (result: res, password: password);
    }

    if (retrySudo case final retry?) {
      outcome = await retry<({ExecResult result, String? password})>(
        attempt: attempt,
        rejected: (o) => o.result.sudoRejected,
      );
    } else {
      outcome = await _defaultRetry(
        attempt: attempt,
        rejected: (o) => o.result.sudoRejected,
      );
    }

    if (cancelled?.call() ?? false) throw const FileStageCancelled();
    if (outcome == null) throw const SudoCancelled();
    if (outcome.result.sudoRejected) throw const SudoRejected();
    onAuthAccepted?.call(SudoAuthToken(password: outcome.password));
    return _unwrapResult(outcome.result);
  }

  Future<T?> _defaultRetry<T>({
    required Future<T?> Function(String? password) attempt,
    required bool Function(T result) rejected,
  }) async {
    var result = await attempt(null);
    if (result == null || !rejected(result)) return result;

    if (knownPassword?.call() case final pwd? when pwd.isNotEmpty) {
      result = await attempt(pwd);
      if (result == null || !rejected(result)) return result;
      forgetPassword?.call(onlyIf: pwd);
    }

    final pwd = await askPassword();
    if (pwd == null || pwd.isEmpty) return null;
    rememberPassword?.call(pwd);
    result = await attempt(pwd);
    if (result != null && rejected(result)) {
      forgetPassword?.call(onlyIf: pwd);
    }
    return result;
  }

  static String _unwrapResult(ExecResult result) {
    if (result.exitCode != 0) {
      final output = result.combined.trim();
      throw SftpSudoFailed(output.isEmpty ? null : output);
    }
    return result.stdout;
  }

  Future<ExecResult> _runUnprivileged(
    String script, {
    OnExecOutput? onStdout,
    Future<void>? cancel,
  }) => exec.run(
    script,
    entry: 'sh',
    onStdout: onStdout,
    cancel: cancel,
  );
}

/// Estimates cumulative decoded file bytes as framed `sudo_read_command`
/// base64 stdout arrives (`__sb_out__<size>\n<base64>__sb_ok__`).
final class _SudoBase64ProgressTracker {
  _SudoBase64ProgressTracker(this._onProgress);

  static const _outMark = '__sb_out__';
  static const _okMark = '__sb_ok__';

  final void Function(int bytes) _onProgress;
  final _headerBuf = StringBuffer();
  var _inBody = false;
  var _done = false;
  int? _reportedSize;
  var _pendingTail = '';
  var _b64DataChars = 0;
  var _lastReported = -1;

  void addChunk(String chunk) {
    if (_done || chunk.isEmpty) return;
    var bodyChunk = chunk;
    if (!_inBody) {
      _headerBuf.write(chunk);
      final bufStr = _headerBuf.toString();
      final outIdx = bufStr.indexOf(_outMark);
      if (outIdx < 0) return;
      final afterOut = outIdx + _outMark.length;
      final nl = bufStr.indexOf('\n', afterOut);
      if (nl < 0) return;
      _reportedSize = int.tryParse(bufStr.substring(afterOut, nl).trim());
      _inBody = true;
      bodyChunk = bufStr.substring(nl + 1);
      _headerBuf.clear();
    }

    final combined = '$_pendingTail$bodyChunk';
    final okIdx = combined.indexOf(_okMark);
    final String safePart;
    if (okIdx >= 0) {
      safePart = combined.substring(0, okIdx);
      _pendingTail = '';
      _done = true;
    } else if (combined.length > _okMark.length) {
      final split = combined.length - _okMark.length;
      safePart = combined.substring(0, split);
      _pendingTail = combined.substring(split);
    } else {
      _pendingTail = combined;
      return;
    }

    for (var i = 0; i < safePart.length; i++) {
      final c = safePart.codeUnitAt(i);
      final isB64 =
          (c >= 0x41 && c <= 0x5A) ||
          (c >= 0x61 && c <= 0x7A) ||
          (c >= 0x30 && c <= 0x39) ||
          c == 0x2B ||
          c == 0x2F;
      if (isB64) _b64DataChars++;
    }

    var decoded = (_b64DataChars * 3) ~/ 4;
    if (_reportedSize != null && decoded > _reportedSize!) {
      decoded = _reportedSize!;
    }
    if (decoded > _lastReported) {
      _lastReported = decoded;
      _onProgress(decoded);
    }
  }
}

/// The command ran as root and failed; [output] is what it printed.
final class SftpSudoFailed implements Exception {
  const SftpSudoFailed(this.output);

  final String? output;

  @override
  String toString() => output ?? libL10n.fail;
}
