import 'dart:async';
import 'dart:io';
import 'dart:math' show Random;

import 'package:dartssh2/dartssh2.dart' show SSHStateError, SftpStatusError;
import 'package:fl_lib/fl_lib.dart' show Loggers;
import 'package:flutter/foundation.dart'
    show Uint8List, VoidCallback, visibleForTesting;
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/mosh.dart';
import 'package:server_box/core/ssh/shell_backend.dart';
import 'package:server_box/data/file/backend/monitor.dart';
import 'package:server_box/data/file/backend/scp.dart' show ScpShellException;
import 'package:server_box/data/file/backend/ssh.dart';
import 'package:server_box/data/model/app/error.dart'
    show MonitorHttpErr, MonitorHttpErrType;
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_issue.dart';
import 'package:server_box/data/model/route/server_route.dart';
import 'package:server_box/data/model/terminal/shell_backend.dart';
import 'package:server_box/data/terminal/monitor_terminal.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/data/terminal/tmux/tmux_ids.dart';
import 'package:server_box/src/rust/api/clipboard.dart';
import 'package:server_box/src/rust/frb_generated.dart';

@visibleForTesting
Future<bool> Function()? debugClipboardHasImageOverride;

@visibleForTesting
Future<Uint8List?> Function()? debugClipboardReadImagePngOverride;

@visibleForTesting
Directory? debugClipboardImageParentDirOverride;

@visibleForTesting
Future<FileBackend?> Function(TerminalSession session)?
debugOpenRemoteFileBackendOverride;

@visibleForTesting
Duration? debugRemotePasteTimeoutOverride;

@visibleForTesting
Duration? debugRemotePruneTimeoutOverride;

@visibleForTesting
Duration? debugRemotePasteToastDelayOverride;

/// Whether [source] runs directly on this host OS (not a proot rootfs or
/// remote SSH/Monitor host), so foreground TUIs share the local OS clipboard
/// and can read local temp files.
bool isLocalHostTerminalSource(TerminalSource source) => switch (source) {
  LocalSource(rootfs: false) => true,
  ServerSource(:final spi) => SpiRouteQuery.isLocalServer(spi),
  _ => false,
};

const _pasteTempPrefix = 'serverbox-paste-';
const _pasteTempTtl = Duration(hours: 24);
const _remotePasteTimeout = Duration(seconds: 20);
const _remotePruneTimeout = Duration(seconds: 3);
const _remotePasteToastDelay = Duration(milliseconds: 250);
const _maxRemotePruneCount = 10;
const _maxRemotePasteImageBytes = 16 * 1024 * 1024;
final _safeBarePosixPathRe = RegExp(r'^[A-Za-z0-9_./:-]+$');
final _safeBareWindowsPathRe = RegExp(r'^[A-Za-z0-9_./:\\-]+$');
final _asciiControlRe = RegExp(r'[\x00-\x1F\x7F]');
final _strictRemotePasteDirNameRe = RegExp(r'^serverbox-paste-[0-9a-f]{32}$');
final _leadingSlashWindowsDriveRe = RegExp(r'^/[A-Za-z]:(/|$)');
final _bareWindowsDriveRe = RegExp(r'^[A-Za-z]:[\\/]');
final _windowsUncPathRe = RegExp(r'^//[^/]+/[^/]+(/|$)');
final _secureRandom = Random.secure();
// PowerShell lexes ASCII `'` and Unicode single-quote variants as identical
// verbatim string delimiters.
final _psSingleQuoteRe = RegExp("['\u2018\u2019\u201A\u201B]");

Future<bool> checkClipboardHasImage() async {
  final override = debugClipboardHasImageOverride;
  if (override != null) return override();
  if (!RustLib.instance.initialized) return false;
  try {
    return await clipboardHasImage();
  } catch (_) {
    return false;
  }
}

Future<Uint8List?> readClipboardImagePng() async {
  final override = debugClipboardReadImagePngOverride;
  if (override != null) return override();
  if (!RustLib.instance.initialized) return null;
  try {
    return await clipboardReadImagePng();
  } catch (_) {
    return null;
  }
}

Future<String?> writeTempClipboardImage(Uint8List pngBytes) async {
  try {
    final parent = debugClipboardImageParentDirOverride ?? Directory.systemTemp;
    unawaited(_pruneStalePasteDirs(parent));
    // `createTemp` uses OS mkdtemp (0700 on Unix), avoiding shared-/tmp symlink
    // races.
    final dir = await parent.createTemp(_pasteTempPrefix);
    final file = File('${dir.path}${Platform.pathSeparator}image.png');
    await file.writeAsBytes(pngBytes, flush: true);
    return file.path;
  } catch (_) {
    return null;
  }
}

Future<void> _pruneStalePasteDirs(Directory parent) async {
  try {
    final cutoff = DateTime.now().subtract(_pasteTempTtl);
    await for (final entity in parent.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = entity.uri.pathSegments
          .where((segment) => segment.isNotEmpty)
          .lastOrNull;
      if (name == null || !name.startsWith(_pasteTempPrefix)) continue;
      try {
        final stat = await entity.stat();
        if (stat.modified.isBefore(cutoff)) {
          await entity.delete(recursive: true);
        }
      } catch (_) {}
    }
  } catch (_) {}
}

enum _LocalShellKind { posix, fish, powershell, cmd }

String _shellBasename(String shellPath) {
  final trimmed = shellPath.trim();
  if (trimmed.isEmpty) return '';
  final lastSlash = trimmed.lastIndexOf('/');
  final lastBackslash = trimmed.lastIndexOf(r'\');
  final sep = lastSlash > lastBackslash ? lastSlash : lastBackslash;
  var name = (sep >= 0 ? trimmed.substring(sep + 1) : trimmed).toLowerCase();
  if (name.endsWith('.exe')) {
    name = name.substring(0, name.length - 4);
  }
  return name;
}

_LocalShellKind _resolveLocalShellKind({
  required bool isWindows,
  String? shellPath,
}) {
  final name = shellPath == null ? '' : _shellBasename(shellPath);
  return switch (name) {
    'pwsh' || 'powershell' => _LocalShellKind.powershell,
    'cmd' => _LocalShellKind.cmd,
    'fish' => _LocalShellKind.fish,
    'sh' ||
    'bash' ||
    'zsh' ||
    'dash' ||
    'ash' ||
    'ksh' ||
    'mksh' => _LocalShellKind.posix,
    _ => isWindows ? _LocalShellKind.cmd : _LocalShellKind.posix,
  };
}

String _quoteForCmd(String path) {
  // Win32 CommandLineToArgvW doubles backslashes immediately preceding `"` or
  // the closing quote. Interactive cmd.exe still expands `%VAR%` inside double
  // quotes because cmd.exe has no universal literal-string delimiter.
  final buf = StringBuffer('"');
  var backslashes = 0;
  for (var i = 0; i < path.length; i++) {
    final ch = path[i];
    if (ch == r'\') {
      backslashes++;
    } else if (ch == '"') {
      buf
        ..write(r'\' * (backslashes * 2 + 1))
        ..write('"');
      backslashes = 0;
    } else {
      if (backslashes > 0) {
        buf.write(r'\' * backslashes);
        backslashes = 0;
      }
      buf.write(ch);
    }
  }
  if (backslashes > 0) {
    buf.write(r'\' * (backslashes * 2));
  }
  buf.write('"');
  return buf.toString();
}

/// Quotes [path] using literal quoting for the active local shell so spaces,
/// quotes, and shell metacharacters (such as PowerShell `$var` and backticks)
/// survive intact while ordinary bare paths remain unquoted. Note that
/// interactive `cmd.exe` has no literal quote delimiter that suppresses `%VAR%`.
String quotePathForLocalShell(
  String path, {
  String? shellPath,
  bool? isWindows,
}) {
  final windows = isWindows ?? Platform.isWindows;
  final kind = _resolveLocalShellKind(isWindows: windows, shellPath: shellPath);
  final safeRe = switch (kind) {
    _LocalShellKind.cmd => _safeBareWindowsPathRe,
    _LocalShellKind.powershell =>
      windows ? _safeBareWindowsPathRe : _safeBarePosixPathRe,
    _LocalShellKind.posix || _LocalShellKind.fish => _safeBarePosixPathRe,
  };
  if (safeRe.hasMatch(path)) return path;
  return switch (kind) {
    _LocalShellKind.powershell =>
      "'${path.replaceAllMapped(_psSingleQuoteRe, (m) => '${m[0]}${m[0]}')}'",
    _LocalShellKind.cmd => _quoteForCmd(path),
    _LocalShellKind.fish =>
      "'${path.replaceAll(r'\', r'\\').replaceAll("'", r"\'")}'",
    _LocalShellKind.posix => "'${path.replaceAll("'", r"'\''")}'",
  };
}

bool hasControlChars(String value) => _asciiControlRe.hasMatch(value);

bool _isWindowsRemotePath(String path) =>
    _leadingSlashWindowsDriveRe.hasMatch(path) ||
    _bareWindowsDriveRe.hasMatch(path) ||
    _windowsUncPathRe.hasMatch(path);

/// Validates and normalizes a remote POSIX candidate base directory before
/// creating any files or pasting into a terminal.
///
/// Rejects control characters (`[\x00-\x1F\x7F]`), relative paths, `..`
/// traversal segments, and Windows drive/UNC paths (which cannot be restricted
/// with POSIX `0700`/`0600` permissions). Preserves valid POSIX trailing spaces
/// verbatim.
String? _validateRemoteBaseDir(String raw, {required bool windowsPaths}) {
  if (raw.isEmpty || hasControlChars(raw)) return null;
  if (windowsPaths || _isWindowsRemotePath(raw)) return null;

  final norm = _normalizeRemoteDir(raw);
  if (norm.isEmpty || !norm.startsWith('/')) return null;
  for (final seg in norm.split('/')) {
    if (seg == '..') return null;
  }
  return norm;
}

/// Formats a remote uploaded POSIX image path for pasting into the remote
/// terminal (bare when safe, POSIX single-quoted otherwise).
///
/// Returns `null` if [remotePath] contains control characters or is a Windows
/// drive/UNC path.
@visibleForTesting
String? formatRemoteImagePastePath(
  String remotePath, {
  bool windowsPaths = false,
}) {
  if (remotePath.isEmpty || hasControlChars(remotePath)) return null;
  if (windowsPaths || _isWindowsRemotePath(remotePath)) return null;
  return quotePathForLocalShell(
    remotePath,
    shellPath: '/bin/sh',
    isWindows: false,
  );
}

String _randomPasteToken() {
  final buf = StringBuffer();
  for (var i = 0; i < 16; i++) {
    buf.write(_secureRandom.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}

String _normalizeRemoteDir(String path) {
  if (path == '/') return '/';
  var end = path.length;
  while (end > 1 && path.codeUnitAt(end - 1) == 0x2f /* / */ ) {
    end--;
  }
  return path.substring(0, end);
}

String _joinRemotePosix(String dir, String child) {
  final norm = _normalizeRemoteDir(dir);
  return norm.endsWith('/') ? '$norm$child' : '$norm/$child';
}

bool _isPathWithinRoot(String path, String root) {
  final normRoot = _normalizeRemoteDir(root);
  final normPath = _normalizeRemoteDir(path);
  if (normRoot == '/') return normPath.startsWith('/');
  return normPath == normRoot || normPath.startsWith('$normRoot/');
}

bool _isVirtualFsRoot(String root) {
  final norm = _normalizeRemoteDir(root);
  return norm == '/proc' ||
      norm.startsWith('/proc/') ||
      norm == '/sys' ||
      norm.startsWith('/sys/') ||
      norm == '/dev' ||
      norm.startsWith('/dev/');
}

bool _isSharedTempDir(String dir) {
  final norm = _normalizeRemoteDir(dir);
  return norm == '/tmp' ||
      norm.startsWith('/tmp/') ||
      norm == '/private/tmp' ||
      norm.startsWith('/private/tmp/') ||
      norm == '/var/tmp' ||
      norm.startsWith('/var/tmp/');
}

bool _isRetryableMkdirDirError(Object error) {
  if (error is TimeoutException ||
      error is SocketException ||
      error is SSHStateError) {
    return false;
  }
  if (error is MonitorHttpErr) {
    return error.type == MonitorHttpErrType.forbidden ||
        error.type == MonitorHttpErrType.notGranted ||
        error.type == MonitorHttpErrType.unknown;
  }
  if (error is SftpStatusError) {
    // SFTP status codes: 2 = noSuchFile, 3 = permissionDenied, 4 = failure,
    // 8 = opUnsupported (e.g. read-only mount or restricted root).
    return error.code == 2 ||
        error.code == 3 ||
        error.code == 4 ||
        error.code == 8;
  }
  if (error is FileSystemException || error is ScpShellException) {
    return true;
  }
  return false;
}

final class _PasteUploadCancelled implements Exception {
  const _PasteUploadCancelled();
}

Future<T> _awaitWithTimeout<T>(
  Future<T> future,
  Duration timeout, {
  Future<void>? cancelSignal,
  Future<void> Function(T value)? onLateValue,
}) {
  final completer = Completer<T>();
  var settled = false;

  void handleLate() {
    unawaited(
      future.then(
        (late) async {
          if (onLateValue != null) {
            try {
              await onLateValue(late);
            } catch (_) {}
          }
        },
        onError: (_) {},
      ),
    );
  }

  final timer = Timer(timeout, () {
    if (settled) return;
    settled = true;
    handleLate();
    completer.completeError(
      TimeoutException('Remote clipboard image operation timed out'),
    );
  });

  if (cancelSignal != null) {
    unawaited(
      cancelSignal.then((_) {
        if (settled) return;
        settled = true;
        timer.cancel();
        handleLate();
        completer.completeError(const _PasteUploadCancelled());
      }),
    );
  }

  unawaited(
    future.then(
      (value) {
        if (settled) return;
        settled = true;
        timer.cancel();
        completer.complete(value);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (settled) return;
        settled = true;
        timer.cancel();
        completer.completeError(error, stackTrace);
      },
    ),
  );

  return completer.future;
}

Future<bool> _isRemoteDirectory(FileBackend backend, String path) async {
  try {
    final entry = await backend.stat(path, followLinks: true);
    return entry?.kind == FileKind.dir;
  } catch (_) {
    return false;
  }
}

Future<({List<String> candidates, bool unconfined})>
_remotePasteBaseDirCandidates(FileBackend backend) async {
  final List<String> roots;
  try {
    roots = await backend.reachableRoots();
  } catch (_) {
    // Do not treat a failing `reachableRoots()` (e.g. 403/network error on a
    // Monitor agent) as unconfined; fail fast instead of probing extra paths.
    return (candidates: const <String>[], unconfined: false);
  }

  final candidates = <String>[];
  void addCandidate(String? raw) {
    if (raw == null) return;
    final valid = _validateRemoteBaseDir(
      raw,
      windowsPaths: backend.traits.windowsPaths,
    );
    if (valid != null && !candidates.contains(valid)) {
      candidates.add(valid);
    }
  }

  if (roots.isEmpty) {
    if (!backend.traits.windowsPaths) {
      addCandidate('/tmp');
    }
    return (candidates: candidates, unconfined: true);
  }

  if (!backend.traits.windowsPaths &&
      roots.any((r) => _isPathWithinRoot('/tmp', r))) {
    addCandidate('/tmp');
  }
  for (final root in roots) {
    if (_isVirtualFsRoot(root)) continue;
    addCandidate(root);
  }
  return (candidates: candidates, unconfined: false);
}

Future<void> _pruneRemotePasteDirs(
  FileBackend backend,
  String baseDir, {
  required String keepDirName,
  DateTime? referenceNow,
  Duration? timeout,
}) async {
  final normBase = _normalizeRemoteDir(baseDir);
  // Shared temp directories are cleaned by the remote OS and can hold many
  // entries owned by other users; only prune fallback directories.
  if (_isSharedTempDir(normBase)) return;
  final stepTimeout =
      timeout ?? debugRemotePruneTimeoutOverride ?? _remotePruneTimeout;
  final deadline = Stopwatch()..start();
  try {
    final cutoff = (referenceNow ?? DateTime.now()).subtract(_pasteTempTtl);
    final entries = await _awaitWithTimeout(
      backend.list(normBase),
      stepTimeout,
    );
    var pruned = 0;
    for (final entry in entries) {
      if (pruned >= _maxRemotePruneCount || deadline.elapsed >= stepTimeout) {
        break;
      }
      if (entry.kind != FileKind.dir) continue;
      if (!_strictRemotePasteDirNameRe.hasMatch(entry.name)) continue;
      if (entry.name == keepDirName) continue;
      final modified = entry.modified;
      if (modified == null || !modified.isBefore(cutoff)) continue;
      final remaining = stepTimeout - deadline.elapsed;
      if (remaining <= Duration.zero) break;
      try {
        await _awaitWithTimeout(
          backend.remove(_joinRemotePosix(normBase, entry.name), recursive: true),
          remaining,
        );
        pruned++;
      } catch (_) {}
    }
  } catch (_) {}
}

bool canAttemptRemoteImagePaste(TerminalSession session) {
  if (debugOpenRemoteFileBackendOverride != null) return true;
  if (session.isClosed || session.foreground == null) return false;
  final source = session.source;
  if (source is! ServerSource) return false;
  if (SpiRouteQuery.isLocalServer(source.spi)) return false;
  final backend = session.backend;
  if (backend == null || backend.isClosed) return false;
  return switch (backend) {
    SshShellBackend(:final client) => !client.isClosed,
    MoshShellBackend(:final client) => !client.isClosed,
    MonitorShellBackend() => true,
    _ => false,
  };
}

Future<FileBackend?> _openRemoteFileBackendForSession(
  TerminalSession session, {
  required Duration timeout,
}) async {
  final override = debugOpenRemoteFileBackendOverride;
  if (override != null) return override(session);
  if (!canAttemptRemoteImagePaste(session)) return null;
  final source = session.source as ServerSource;
  final backend = session.backend!;
  final transport =
      source.spi.sshUsage?.fileTransport ?? SshFileTransport.sftp;
  return switch (backend) {
    SshShellBackend(:final client) when !client.isClosed => openSshFileBackend(
      client,
      transport: transport,
      timeout: timeout,
    ),
    MoshShellBackend(:final client) when !client.isClosed => openSshFileBackend(
      client,
      transport: transport,
      timeout: timeout,
    ),
    MonitorShellBackend() => backend.openFileBackend(permissions: true),
    _ => null,
  };
}

/// Cancellation and artifact tracker for [uploadRemoteClipboardImage].
@visibleForTesting
final class RemoteImageUploadCancel {
  bool cancelled = false;
  String? createdDirPath;
}

/// Uploads [pngBytes] into a newly created private temporary directory on
/// [backend] and returns the remote paths for pasting and cleanup.
///
/// The directory uses a 128-bit random suffix (`mkdir` + `0700` + atomic
/// no-replace `write` + `0600`) so shared `/tmp` symlink races cannot redirect
/// the write. On POSIX paths, `chmod` failures abort and clean up instead of
/// writing screenshots into a world-readable directory. If a candidate base
/// directory is read-only or refuses `mkdir`, the next permitted candidate is
/// tried. Partial state is removed on failure or cancellation.
@visibleForTesting
Future<
  ({
    String baseDir,
    String dirName,
    String dirPath,
    String pastedPath,
    DateTime? remoteNow,
  })?
>
uploadRemoteClipboardImage(
  FileBackend backend,
  Uint8List pngBytes, {
  RemoteImageUploadCancel? cancel,
}) async {
  // Refuse remote hosts that cannot enforce private POSIX permissions
  // (e.g. native Windows OpenSSH/Monitor without NTFS ACL support). Linux,
  // WSL, macOS, and BSD hosts expose POSIX paths with `permissions: true`.
  if (cancel?.cancelled == true) return null;
  if (!backend.traits.permissions || backend.traits.windowsPaths) return null;

  final (:candidates, :unconfined) = await _remotePasteBaseDirCandidates(
    backend,
  );
  if (cancel?.cancelled == true) return null;

  ({String baseDir, String dirName, String dirPath})? chosen;
  Object? lastDirError;

  Future<({String baseDir, String dirName, String dirPath})?> tryBaseDir(
    String baseDir,
  ) async {
    if (cancel?.cancelled == true) return null;
    if (!await _isRemoteDirectory(backend, baseDir)) return null;
    if (cancel?.cancelled == true) return null;
    final dirName = '$_pasteTempPrefix${_randomPasteToken()}';
    final dirPath = _joinRemotePosix(baseDir, dirName);
    // Record before the RPC so cancellation/timeout while `mkdir` is in flight
    // still attempts bounded cleanup before the backend is closed.
    cancel?.createdDirPath = dirPath;
    try {
      await backend.mkdir(dirPath);
      if (cancel?.cancelled == true) {
        if (cancel?.createdDirPath == dirPath) {
          cancel?.createdDirPath = null;
        }
        try {
          await backend.remove(dirPath, recursive: true);
        } catch (_) {}
        return null;
      }
      return (baseDir: baseDir, dirName: dirName, dirPath: dirPath);
    } catch (e) {
      if (cancel?.createdDirPath == dirPath) {
        cancel?.createdDirPath = null;
      }
      if (_isRetryableMkdirDirError(e)) {
        lastDirError = e;
        return null;
      }
      rethrow;
    }
  }

  for (final baseDir in candidates) {
    chosen = await tryBaseDir(baseDir);
    if (chosen != null || cancel?.cancelled == true) break;
  }

  // Lazy home fallback for unconfined backends (e.g. Windows OpenSSH without
  // `/tmp`, or a read-only `/tmp`) so the common `/tmp` path pays no extra RTT.
  if (chosen == null && unconfined && cancel?.cancelled != true) {
    try {
      final rawHome = await backend.resolvePath('.');
      final validHome = _validateRemoteBaseDir(
        rawHome,
        windowsPaths: backend.traits.windowsPaths,
      );
      if (validHome != null && !candidates.contains(validHome)) {
        chosen = await tryBaseDir(validHome);
      }
    } catch (_) {}
  }

  if (chosen == null) {
    if (cancel?.cancelled == true) return null;
    final err = lastDirError;
    if (err != null) throw err;
    return null;
  }

  final (:baseDir, :dirName, :dirPath) = chosen;
  final filePath = '$dirPath/image.png';
  final pastedPath = formatRemoteImagePastePath(
    filePath,
    windowsPaths: backend.traits.windowsPaths,
  );
  if (pastedPath == null) {
    try {
      await backend.remove(dirPath, recursive: true);
    } catch (_) {}
    cancel?.createdDirPath = null;
    return null;
  }

  var dirRemovedByInner = false;
  Future<void> removeCreatedDir() async {
    if (dirRemovedByInner) return;
    dirRemovedByInner = true;
    if (cancel?.createdDirPath == dirPath) {
      cancel?.createdDirPath = null;
    }
    try {
      await backend.remove(dirPath, recursive: true);
    } catch (_) {}
  }

  Future<bool> abortIfCancelled() async {
    if (cancel?.cancelled != true) return false;
    await removeCreatedDir();
    return true;
  }

  try {
    if (await abortIfCancelled()) return null;
    await backend.chmod(dirPath, 0x1C0); // 0700
    if (await abortIfCancelled()) return null;
    await backend.write(
      filePath,
      () => Stream<List<int>>.value(pngBytes),
      size: pngBytes.length,
      replace: false,
    );
    if (await abortIfCancelled()) return null;
    await backend.chmod(filePath, 0x180); // 0600
    if (await abortIfCancelled()) return null;
  } catch (_) {
    await removeCreatedDir();
    rethrow;
  }

  DateTime? remoteNow;
  if (!_isSharedTempDir(baseDir)) {
    try {
      remoteNow = (await backend.stat(dirPath))?.modified;
    } catch (_) {}
    if (await abortIfCancelled()) return null;
  }

  return (
    baseDir: baseDir,
    dirName: dirName,
    dirPath: dirPath,
    pastedPath: pastedPath,
    remoteNow: remoteNow,
  );
}

enum _RemotePastePhase {
  running,
  progressToastShown,
  succeeded,
  cancelled,
  failedWithErrorToast,
  ended,
}

/// Coordinates reading a clipboard PNG, uploading it to a remote host over the
/// active [TerminalSession]'s file backend, and pasting the resulting remote
/// path back via narrow UI callbacks.
final class RemoteImagePasteCoordinator {
  RemoteImagePasteCoordinator({
    required this.session,
    required this.isTargetLive,
    required this.isErrorToastLive,
    required this.onPastePath,
    required this.onTooLarge,
    required this.onShowProgressToast,
    required this.onDismissToast,
    required this.onUploadError,
  }) : _expectedBackend = session.backend,
       _expectedForeground = session.foreground,
       _expectedTmuxPaneId = session.tmux.activePane?.id,
       _totalTimeout = debugRemotePasteTimeoutOverride ?? _remotePasteTimeout,
       _pruneTimeout = debugRemotePruneTimeoutOverride ?? _remotePruneTimeout,
       _toastDelay =
           debugRemotePasteToastDelayOverride ?? _remotePasteToastDelay;

  final TerminalSession session;
  final bool Function() isTargetLive;
  final bool Function() isErrorToastLive;
  final void Function(String pastedPath) onPastePath;
  final void Function(int maxMegabytes) onTooLarge;
  final void Function(VoidCallback onCancel) onShowProgressToast;
  final VoidCallback onDismissToast;
  final void Function(bool isTimeout) onUploadError;

  final ShellBackend? _expectedBackend;
  final ShellSession? _expectedForeground;
  final TmuxPaneId? _expectedTmuxPaneId;
  final Duration _totalTimeout;
  final Duration _pruneTimeout;
  final Duration _toastDelay;

  final _elapsed = Stopwatch();
  final _cancel = RemoteImageUploadCancel();
  final _userCancelled = Completer<void>();
  final _dialCancelled = Completer<void>();

  FileBackend? _remoteBackend;
  Timer? _toastDelayTimer;
  _RemotePastePhase _phase = _RemotePastePhase.running;
  var _handedOffClose = false;
  var _enteredMonitorExecute = false;

  bool get _isTerminalPhase =>
      _phase != _RemotePastePhase.running &&
      _phase != _RemotePastePhase.progressToastShown;

  bool _sessionMatchesTarget() =>
      !session.isClosed &&
      identical(session.backend, _expectedBackend) &&
      identical(session.foreground, _expectedForeground) &&
      session.tmux.activePane?.id == _expectedTmuxPaneId;

  Duration _remainingBudget() {
    final left = _totalTimeout - _elapsed.elapsed;
    return left > Duration.zero ? left : Duration.zero;
  }

  void _requestCancel() {
    if (_isTerminalPhase || _cancel.cancelled) return;
    _cancel.cancelled = true;
    if (_phase == _RemotePastePhase.progressToastShown) {
      onDismissToast();
    }
    _phase = _RemotePastePhase.cancelled;
    if (!_userCancelled.isCompleted) {
      _userCancelled.complete();
    }
    if (!_enteredMonitorExecute && !_dialCancelled.isCompleted) {
      _dialCancelled.complete();
    }
    final backend = _remoteBackend;
    if (backend is MonitorFileBackend && !_enteredMonitorExecute) {
      unawaited(backend.close().catchError((_) {}));
    }
  }

  Future<void> _cleanupDirOn(FileBackend backend, String dirPath) async {
    try {
      await _awaitWithTimeout(
        backend.remove(dirPath, recursive: true),
        _pruneTimeout,
      );
    } catch (_) {}
  }

  Future<void> _cleanupCreatedDir(FileBackend? backend) async {
    final createdDir = _cancel.createdDirPath;
    if (createdDir == null || backend == null) return;
    _cancel.createdDirPath = null;
    await _cleanupDirOn(backend, createdDir);
  }

  Future<void> _executeOn(
    FileBackend activeBackend,
    Uint8List pngBytes,
  ) async {
    if (_cancel.cancelled) throw const _PasteUploadCancelled();
    final budget = _remainingBudget();
    if (budget <= Duration.zero) {
      throw TimeoutException('Remote clipboard image upload timed out');
    }
    try {
      final uploaded = await _awaitWithTimeout(
        uploadRemoteClipboardImage(activeBackend, pngBytes, cancel: _cancel),
        budget,
        cancelSignal: _userCancelled.future,
        onLateValue: (late) async {
          if (late != null) {
            await _cleanupDirOn(activeBackend, late.dirPath);
          }
        },
      );
      if (uploaded == null) return;

      if (!isTargetLive() || !_sessionMatchesTarget() || _cancel.cancelled) {
        _cancel.createdDirPath = null;
        await _cleanupDirOn(activeBackend, uploaded.dirPath);
        return;
      }

      _cancel.createdDirPath = null;
      _phase = _RemotePastePhase.succeeded;
      _toastDelayTimer?.cancel();
      // Always dismiss by tag so a fast retry clears any lingering error
      // toast from a previous failed paste on this terminal.
      onDismissToast();
      session.typeAsApp(() => onPastePath(uploaded.pastedPath));
      if (identical(activeBackend, _remoteBackend)) {
        final backendToClose = activeBackend;
        _handedOffClose = true;
        unawaited(
          () async {
            try {
              await _pruneRemotePasteDirs(
                backendToClose,
                uploaded.baseDir,
                keepDirName: uploaded.dirName,
                referenceNow: uploaded.remoteNow,
                timeout: _pruneTimeout,
              );
            } finally {
              try {
                await backendToClose.close();
              } catch (_) {}
            }
          }(),
        );
      } else {
        // Inside `MonitorFileBackend.runPinned`, finish bounded pruning before
        // releasing the pinned lease so the prune stays on the exact same node.
        await _pruneRemotePasteDirs(
          activeBackend,
          uploaded.baseDir,
          keepDirName: uploaded.dirName,
          referenceNow: uploaded.remoteNow,
          timeout: _pruneTimeout,
        );
      }
    } catch (_) {
      _cancel.cancelled = true;
      await _cleanupCreatedDir(activeBackend);
      rethrow;
    }
  }

  Future<void> run() async {
    final pngBytes = await readClipboardImagePng();
    if (pngBytes == null || pngBytes.isEmpty) return;

    // Re-verify the captured terminal, session backend/foreground, and active
    // tmux pane after async PNG decoding so a reconnect or pane/node switch
    // during decoding never uploads clipboard bytes to a different host/pane.
    if (!isTargetLive() || !_sessionMatchesTarget()) return;

    if (pngBytes.length > _maxRemotePasteImageBytes) {
      onTooLarge(_maxRemotePasteImageBytes ~/ (1024 * 1024));
      return;
    }

    _elapsed.start();
    // Avoid toast flicker on fast LAN/WSL uploads; show a persistent progress
    // toast with Cancel only if the upload is still running past `_toastDelay`.
    _toastDelayTimer = Timer(_toastDelay, () {
      if (_phase != _RemotePastePhase.running ||
          _cancel.cancelled ||
          !isTargetLive() ||
          !_sessionMatchesTarget()) {
        return;
      }
      _phase = _RemotePastePhase.progressToastShown;
      onShowProgressToast(_requestCancel);
    });

    try {
      final openFuture = _openRemoteFileBackendForSession(
        session,
        timeout: _totalTimeout,
      );
      _remoteBackend = await _awaitWithTimeout(
        openFuture,
        _remainingBudget(),
        cancelSignal: _userCancelled.future,
        onLateValue: (late) async {
          await late?.close();
        },
      );
      final remoteBackend = _remoteBackend;
      if (remoteBackend == null) return;
      if (_cancel.cancelled) throw const _PasteUploadCancelled();

      if (remoteBackend is MonitorFileBackend) {
        final dialBudget = _remainingBudget();
        if (dialBudget <= Duration.zero) {
          throw TimeoutException('Monitor file backend dial timed out');
        }
        final dialTimer = Timer(dialBudget, () {
          if (!_enteredMonitorExecute) {
            unawaited(remoteBackend.close().catchError((_) {}));
          }
        });
        try {
          await _awaitWithTimeout(
            remoteBackend.runPinned((pinned) {
              _enteredMonitorExecute = true;
              dialTimer.cancel();
              return _executeOn(pinned, pngBytes);
            }),
            dialBudget + _pruneTimeout * 2,
            cancelSignal: _dialCancelled.future,
          );
        } finally {
          dialTimer.cancel();
        }
      } else {
        await _executeOn(remoteBackend, pngBytes);
      }
    } on _PasteUploadCancelled {
      // User tapped Cancel on the progress toast; cleanup already ran in
      // `_executeOn` or below.
      await _cleanupCreatedDir(_remoteBackend);
    } catch (e, s) {
      _cancel.cancelled = true;
      await _cleanupCreatedDir(_remoteBackend);
      // If the user cancelled while an underlying RPC (e.g. Monitor dial)
      // aborted first, treat it as a clean cancellation without warning logs
      // or an error toast.
      if (_userCancelled.isCompleted) return;
      Loggers.app.warning('Remote clipboard image paste failed', e, s);
      if (isErrorToastLive() &&
          session.tmux.activePane?.id == _expectedTmuxPaneId) {
        _phase = _RemotePastePhase.failedWithErrorToast;
        onUploadError(classifyFileError(e) == FileIssue.timeout);
      }
    } finally {
      _toastDelayTimer?.cancel();
      if (_phase == _RemotePastePhase.progressToastShown) {
        onDismissToast();
      }
      if (!_isTerminalPhase) {
        _phase = _RemotePastePhase.ended;
      }
      if (!_handedOffClose && _remoteBackend != null) {
        try {
          await _remoteBackend!.close();
        } catch (_) {}
      }
    }
  }
}
