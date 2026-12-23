import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/file/backend/shell_file_ops.dart';
import 'package:server_box/data/model/admin/sudo_error.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/src/rust/api/files.dart' as files;
import 'package:server_box/src/rust/api/script.dart' as script_ffi;

final class SftpSudoHelper {
  final Spi spi;

  /// Command transport used to pipe scripts on stdin via `cat | sh`.
  final CommandExec exec;

  /// Asks for the sudo password; null when the user declines.
  final Future<String?> Function() askPassword;

  /// Returns an already-known (session or saved) sudo password, if any.
  final String? Function()? knownPassword;

  /// Remembers a user-entered sudo password for the session.
  final void Function(String password)? rememberPassword;

  /// Forgets a rejected session sudo password.
  final void Function()? forgetPassword;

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
    this.connectedUser,
  });

  bool get enabled {
    final user = connectedUser?.trim();
    if (user != null && user.isNotEmpty) return user != 'root';
    return !SpiRouteQuery.isRootUserOf(spi);
  }

  Future<String?> ensurePassword({bool force = false}) async {
    if (!enabled) return '';

    if (force) {
      forgetPassword?.call();
    } else if (knownPassword?.call() case final known? when known.isNotEmpty) {
      return known;
    }

    final pwd = await askPassword();
    if (pwd == null || pwd.isEmpty) return null;
    rememberPassword?.call(pwd);
    return pwd;
  }

  /// Runs [command] as root and answers what it printed.
  ///
  /// The general form of everything below, for callers holding a command
  /// rather than an intention — [SftpEscalation], whose whole contract is that
  /// the backend says what to run and this side decides how to get the rights
  /// to run it.
  Future<String> runAsRoot(String command) => _runAndRead(command);

  /// Whether this user, without sudo, may create files in [dir].
  Future<bool> canWrite(String dir) async =>
      (await _runStdinScript(files.filesWritableCommand(dir: dir))).exitCode == 0;

  Future<int> getFileSize(
    String remotePath, {
    String? password,
    void Function(String password)? onPasswordAccepted,
  }) async {
    final output = await _runAndRead(
      files.filesSizeCommand(path: remotePath),
      password: password,
      onPasswordAccepted: onPasswordAccepted,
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
    String? password,
    void Function(String password)? onPasswordAccepted,
  }) async {
    final output = await _runAndRead(
      files.filesSudoStatCommand(path: remotePath, followLinks: followLinks),
      password: password,
      onPasswordAccepted: onPasswordAccepted,
    );
    return parseShellSudoStat(output);
  }

  Future<String> resolvePath(
    String remotePath, {
    String? password,
    void Function(String password)? onPasswordAccepted,
  }) async {
    final output = await _runAndRead(
      files.filesResolvePathCommand(path: remotePath),
      password: password,
      onPasswordAccepted: onPasswordAccepted,
    );
    return parseShellResolvedPath(output);
  }

  /// Framed binary-safe read as root bounded by [maxBytes], staged onto
  /// [localPath] without decoding through UTF-8 so non-text files are caught by
  /// the editor rather than corrupted with replacement characters.
  Future<void> downloadFile(
    String remotePath,
    String localPath, {
    required int maxBytes,
    String? password,
    void Function(String password)? onPasswordAccepted,
    void Function(int bytes)? onProgress,
    bool Function()? cancelled,
    Future<void>? cancelSignal,
    void Function()? onBeforeCommit,
  }) async {
    if (cancelled?.call() ?? false) throw const FileStageCancelled();
    final tracker = onProgress == null
        ? null
        : _SudoBase64ProgressTracker(onProgress);
    final output = await _runAndRead(
      files.filesSudoReadCommand(path: remotePath, maxBytes: maxBytes),
      password: password,
      onPasswordAccepted: onPasswordAccepted,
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

  /// Atomic staged write as root. Sends the whole script over stdin to
  /// `cat | sh`, keeping the base64 payload out of
  /// both the remote login shell's and `sudo`'s `argv` (`MAX_ARG_STRLEN`),
  /// resolving symlinks (failing when symlink resolution fails or the target's
  /// parent directory does not exist; creating the target file and keeping the
  /// symlink when its parent directory exists), and preserving ownership and
  /// mode.
  ///
  /// Returns metadata measured on the exclusive staged file immediately before
  /// `mv` (or null when the host could not stat it), so callers can baseline
  /// against their own upload rather than racing a post-rename `stat`.
  Future<FileEntry?> uploadFile(
    String localPath,
    String remotePath, {
    String? password,
    void Function(String password)? onPasswordAccepted,
  }) async {
    final bytes = await File(localPath).readAsBytes();
    final data = base64Encode(bytes);
    final output = await _runScript(
      (pwd) => files.filesSudoAtomicWriteScript(
        path: remotePath,
        data: data,
        password: pwd,
      ),
      password: password,
      onPasswordAccepted: onPasswordAccepted,
    );
    try {
      return parseShellSudoStat(output);
    } catch (e, s) {
      Loggers.app.warning('Sudo upload stat parse failed for $remotePath', e, s);
      return null;
    }
  }

  Future<void> rename(
    String oldPath,
    String newPath, {
    String? password,
    bool replace = true,
  }) async {
    // Refusing a destination that is a directory, as every other rename in
    // the browser does: a plain `mv` filed the source away inside it.
    await _runAndRead(
      files.filesRenameCommand(from: oldPath, to: newPath, replace: replace),
      password: password,
    );
  }

  Future<void> delete(
    String remotePath, {
    required bool isDir,
    required bool recursive,
    String? password,
  }) async {
    await _runAndRead(
      files.filesRemoveCommand(
        path: remotePath,
        isDir: isDir,
        recursive: recursive,
        force: false,
      ),
      password: password,
    );
  }

  static const _stagingDirBegin = '__sb_upload_dir__';
  static const _stagingDirEnd = '__sb_upload_dir_end__';
  static final _stagingLeafPattern = RegExp(r'^sb-upload\.[A-Za-z0-9._-]+$');

  static bool _isValidUploadStagingDir(String dir) {
    if (dir.isEmpty ||
        !dir.startsWith('/') ||
        dir == '/' ||
        dir.contains('\x00') ||
        dir.contains('\n') ||
        dir.contains('\r')) {
      return false;
    }
    final segments = dir.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return false;
    if (segments.any((s) => s == '.' || s == '..')) return false;
    return _stagingLeafPattern.hasMatch(segments.last);
  }

  /// Creates a private (`0700`) remote staging directory under `$TMPDIR` or
  /// `/tmp` for a sudo upload so the staged file is never world-readable and
  /// never uses a predictable path.
  Future<String?> prepareUploadStagingDir() async {
    try {
      final result = await _runStdinScript(
        'base="\${TMPDIR:-/tmp}"; base="\${base%/}"; [ -n "\$base" ] || base=/tmp; '
        'd=\$(mktemp -d "\$base/sb-upload.XXXXXX") && chmod 700 "\$d" '
        '&& printf "$_stagingDirBegin%s$_stagingDirEnd" "\$d"',
      );
      if (result.exitCode != 0) return null;
      final out = result.stdout;
      final start = out.indexOf(_stagingDirBegin);
      if (start < 0) return null;
      final bodyStart = start + _stagingDirBegin.length;
      final end = out.indexOf(_stagingDirEnd, bodyStart);
      if (end < 0) return null;
      final dir = out.substring(bodyStart, end);
      if (!_isValidUploadStagingDir(dir)) return null;
      return dir;
    } catch (e, s) {
      Loggers.app.warning('SFTP sudo: failed to create upload staging dir', e, s);
      return null;
    }
  }

  /// Removes a private upload staging directory created by
  /// [prepareUploadStagingDir] without asking for sudo.
  Future<void> discardUploadStagingDir(String stagingDir) async {
    if (!_isValidUploadStagingDir(stagingDir)) return;
    try {
      final result = await _runStdinScript(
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
    String? password,
  }) async {
    try {
      // Renaming after a failed or cancelled transfer would put a partial
      // file, or nothing at all, over the destination as root.
      if (await staged) {
        await _installStagedAsRoot(
          staging,
          remote,
          password: password,
          replace: replace,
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

  /// Copies [staging] into a root-owned temp file beside [remote], preserves
  /// existing ownership/mode (or applies root's default umask for new files),
  /// and atomically installs it onto [remote] rather than `mv`-ing a
  /// user-owned file straight into a privileged directory.
  Future<void> _installStagedAsRoot(
    String staging,
    String remote, {
    required bool replace,
    String? password,
  }) async {
    final safeStaging = staging.startsWith('-') ? './$staging' : staging;
    final safeRemote = remote.startsWith('-') ? './$remote' : remote;
    final qStaging = _shellQuote(safeStaging);
    final qRemote = _shellQuote(safeRemote);
    final replaceGuard = replace
        ? ''
        : 'if [ -e "\$p" ] || [ -L "\$p" ]; then printf "%s: exists\\n" "\$p" >&2; exit 1; fi; ';
    final commitCmd = replace
        ? 'ino=\$(ls -di -- "\$tmp") || exit 1; '
            'ino=\${ino#"\${ino%%[! ]*}"}; ino=\${ino%% *}; '
            'base=\${tmp##*/}; inside="\${p%/}/\$base"; '
            'if mv -f -T -- "\$tmp" "\$p" 2>/dev/null; then :; '
            'elif [ -d "\$p" ]; then printf "%s: is a directory\\n" "\$p" >&2; exit 1; '
            'else mv -f -- "\$tmp" "\$p" || exit 1; '
            'ins=\$(ls -di -- "\$inside" 2>/dev/null) || ins=; '
            'ins=\${ins#"\${ins%%[! ]*}"}; ins=\${ins%% *}; '
            'if [ -d "\$p" ] && { [ -e "\$inside" ] || { [ -n "\$ino" ] && [ "\$ins" = "\$ino" ]; }; }; then '
            'rm -f -- "\$inside" 2>/dev/null || :; printf "%s: is a directory\\n" "\$p" >&2; exit 1; fi; fi'
        : 'ino=\$(ls -di -- "\$tmp") || exit 1; '
            'ino=\${ino#"\${ino%%[! ]*}"}; ino=\${ino%% *}; '
            'base=\${tmp##*/}; inside="\${p%/}/\$base"; linked=; '
            'if ln -- "\$tmp" "\$p" 2>/dev/null; then linked=1; '
            'elif [ -d "\$p" ]; then printf "%s: is a directory\\n" "\$p" >&2; exit 1; '
            'elif [ -e "\$p" ] || [ -L "\$p" ]; then printf "%s: exists\\n" "\$p" >&2; exit 1; '
            'else mv -n -- "\$tmp" "\$p" || { if [ -e "\$p" ] || [ -L "\$p" ]; then printf "%s: exists\\n" "\$p" >&2; exit 1; fi; mv -- "\$tmp" "\$p" || exit 1; }; fi; '
            'ins=\$(ls -di -- "\$inside" 2>/dev/null) || ins=; '
            'ins=\${ins#"\${ins%%[! ]*}"}; ins=\${ins%% *}; '
            'if [ -d "\$p" ] && { [ -e "\$inside" ] || { [ -n "\$ino" ] && [ "\$ins" = "\$ino" ]; }; }; then '
            'rm -f -- "\$inside" 2>/dev/null || :; printf "%s: is a directory\\n" "\$p" >&2; exit 1; fi; '
            'if [ -n "\$linked" ]; then rm -f -- "\$tmp" || exit 1; '
            'elif [ -e "\$tmp" ]; then printf "%s: exists\\n" "\$p" >&2; exit 1; fi';
    final inner =
        'set -e; s=$qStaging; p=$qRemote; '
        'sdir=\${s%/*}; [ "\$sdir" = "\$s" ] && sdir=.; [ -z "\$sdir" ] && sdir=/; '
        'if [ -L "\$sdir" ] || [ -L "\$s" ] || [ ! -f "\$s" ]; then printf "%s: invalid staging file\\n" "\$s" >&2; exit 1; fi; '
        'if [ -d "\$p" ]; then printf "%s: is a directory\\n" "\$p" >&2; exit 1; fi; '
        '$replaceGuard'
        'pdir=\${p%/*}; [ "\$pdir" = "\$p" ] && pdir=.; [ -z "\$pdir" ] && pdir=/; '
        // Quarantine the user-controlled staging entry into a root-private
        // 0700 directory inside a known root-owned sticky temp root (`/tmp` or
        // `/var/tmp`) so user-controlled ancestor symlinks can never redirect
        // root operations.
        'sparent=\${sdir%/*}; [ "\$sparent" = "\$sdir" ] && sparent=.; [ -z "\$sparent" ] && sparent=/; '
        'if { [ "\$sparent" = "/tmp" ] || [ "\$sparent" = "/var/tmp" ]; } && [ -k "\$sparent" ] && [ ! -L "\$sparent" ]; then '
        'rdir=\$(umask 077; mktemp -d "\$sparent/.sb-root.XXXXXX"); '
        'else rdir=\$(umask 077; mktemp -d "/tmp/.sb-root.XXXXXX"); fi; '
        'tdir=; '
        'trap \'rm -rf -- "\$rdir" 2>/dev/null || :; if [ -n "\$tdir" ]; then rm -rf -- "\$tdir" 2>/dev/null || :; fi\' EXIT; '
        'trap \'exit 129\' HUP; trap \'exit 130\' INT; trap \'exit 143\' TERM; '
        'mv -f -- "\$s" "\$rdir/src"; '
        'if [ -L "\$rdir/src" ] || [ ! -f "\$rdir/src" ]; then printf "%s: invalid staging file\\n" "\$s" >&2; exit 1; fi; '
        // Stage the root-owned copy with a unique random basename inside a
        // 0700 dir the SSH user cannot unlink or redirect via ancestor links:
        // inside `$pdir` only when `$pdir` is canonical, root-owned, and
        // non-writable (or sticky); otherwise inside `$rdir` in `/tmp`.
        'pdir_real=\$(cd -P -- "\$pdir" 2>/dev/null && pwd -P) || pdir_real=; '
        'p_owner=\$(stat -c %u "\$pdir" 2>/dev/null || stat -f %u "\$pdir" 2>/dev/null) || p_owner=; '
        'p_mode=\$(stat -c %a "\$pdir" 2>/dev/null || stat -f %Lp "\$pdir" 2>/dev/null) || p_mode=; '
        'pdir_safe=0; '
        'if [ -n "\$pdir_real" ] && [ "\$pdir_real" = "\$pdir" ] && [ "\$p_owner" = "0" ] && [ ! -L "\$pdir" ]; then '
        'if [ -k "\$pdir" ]; then pdir_safe=1; '
        'else case "\$p_mode" in \'\'|*[!0-7]*) ;; *) if [ \$(( 0\$p_mode & 022 )) -eq 0 ]; then pdir_safe=1; fi ;; esac; fi; '
        'fi; '
        'if [ "\$pdir_safe" = "1" ]; then '
        'tdir=\$(umask 077; mktemp -d "\${pdir%/}/.sb-up.XXXXXX"); tmp="\$tdir/\${tdir##*/}"; '
        'else tmp="\$rdir/\${rdir##*/}"; fi; '
        '(umask 077; cp -- "\$rdir/src" "\$tmp"); '
        'rm -f -- "\$rdir/src" 2>/dev/null || :; '
        'owner=; mode=; '
        'if [ -f "\$p" ] && [ ! -L "\$p" ]; then '
        'mode=\$(stat -c %a "\$p" 2>/dev/null || stat -f "%Mp%Lp" "\$p" 2>/dev/null) || mode=; '
        'owner=\$(stat -c %u:%g "\$p" 2>/dev/null || stat -f %u:%g "\$p" 2>/dev/null) || owner=; '
        'if [ -z "\$owner" ] || [ -z "\$mode" ]; then printf "warn: could not read owner/mode of %s\\n" "\$p"; fi; '
        'else mode=\$(printf "%o" \$(( 0666 & ~0\$(umask) ))) || mode=; fi; '
        'if [ -n "\$owner" ]; then chown -- "\$owner" "\$tmp" 2>/dev/null || printf "warn: chown %s failed\\n" "\$owner"; fi; '
        'if [ -n "\$mode" ]; then chmod -- "\$mode" "\$tmp" 2>/dev/null || printf "warn: chmod %s failed\\n" "\$mode"; fi; '
        '$commitCmd; '
        'trap - EXIT HUP INT TERM; '
        'rm -rf -- "\$rdir" 2>/dev/null || :; '
        'if [ -n "\$tdir" ]; then rm -rf -- "\$tdir" 2>/dev/null || :; fi; '
        'rm -f -- "\$s" 2>/dev/null || :';
    final out = await _runAndRead(inner, password: password);
    final warnings = out.trim();
    if (warnings.isNotEmpty) {
      Loggers.app.warning('SFTP sudo: install $remote: $warnings');
    }
  }

  static String _shellQuote(String s) => "'${s.replaceAll("'", "'\\''")}'";

  /// The staging copy is this user's own, so no sudo: a cleanup never asks
  /// for a password.
  Future<void> _discard(String staging) async {
    try {
      final result = await _runStdinScript(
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

  Future<String> _runAndRead(
    String innerCommand, {
    String? password,
    void Function(String password)? onPasswordAccepted,
    OnExecOutput? onStdout,
    bool Function()? cancelled,
    Future<void>? cancelSignal,
  }) => _runScript(
    (pwd) => _buildSudoCommand(innerCommand, pwd),
    password: password,
    onPasswordAccepted: onPasswordAccepted,
    onStdout: onStdout,
    cancelled: cancelled,
    cancelSignal: cancelSignal,
  );

  Future<String> _runScript(
    String Function(String password) scriptFor, {
    String? password,
    void Function(String password)? onPasswordAccepted,
    OnExecOutput? onStdout,
    bool Function()? cancelled,
    Future<void>? cancelSignal,
  }) async {
    if (cancelled?.call() ?? false) throw const FileStageCancelled();
    final pwd = password ?? await ensurePassword();
    if (cancelled?.call() ?? false) throw const FileStageCancelled();
    if (pwd == null) throw const SudoCancelled();

    var acceptedPassword = pwd;
    var result = await _runStdinScript(
      scriptFor(pwd),
      onStdout: onStdout,
      cancel: cancelSignal,
    );
    if (cancelled?.call() ?? false) throw const FileStageCancelled();
    if (result.rejected) {
      forgetPassword?.call();
      final retryPwd = await ensurePassword(force: true);
      if (cancelled?.call() ?? false) throw const FileStageCancelled();
      if (retryPwd == null) throw const SudoCancelled();
      acceptedPassword = retryPwd;
      result = await _runStdinScript(
        scriptFor(retryPwd),
        onStdout: onStdout,
        cancel: cancelSignal,
      );
      if (cancelled?.call() ?? false) throw const FileStageCancelled();
      if (result.rejected) {
        forgetPassword?.call();
        throw const SudoRejected();
      }
    }
    onPasswordAccepted?.call(acceptedPassword);
    if (result.exitCode != 0) {
      final output = result.stdout.trim();
      throw SftpSudoFailed(output.isEmpty ? null : output);
    }
    return result.stdout;
  }

  Future<SudoExecResult> _runStdinScript(
    String script, {
    OnExecOutput? onStdout,
    Future<void>? cancel,
  }) async {
    final result = await exec.run(
      script,
      entry: 'cat | sh',
      onStdout: onStdout,
      cancel: cancel,
    );
    return SudoExecResult(
      result,
      rejected: script_ffi.sudoPasswordRejected(stderr: result.stderr),
    );
  }

  static String _buildSudoCommand(String command, String password) =>
      files.filesSudoCommand(inner: command, password: password);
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
