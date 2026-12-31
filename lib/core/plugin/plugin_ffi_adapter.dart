import 'dart:async';
import 'dart:typed_data';

import 'package:server_box/data/res/build_data.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Optional interactive sudo prompt supplied by an active UI page so
/// `host.exec_root` can ask the user for a password without exposing it to the plugin.
typedef PluginSudoPrompt = Future<String?> Function(String serverId, String? label);

/// Real-time log line callback emitted by `sbm:app/job` (`job.line`, `job.run`, `job.run_root`).
typedef PluginJobLineCallback = void Function(String line);

/// Cooperative cancellation handle for a running plugin invocation or job.
abstract interface class PluginCancelHandle {
  bool get isCancelled;

  /// Completes as soon as [cancel] or [dispose] is invoked, allowing host
  /// commands (`CommandExec.run`) to abort promptly alongside Wasmtime.
  Future<void> get onCancel;

  void cancel();
  void dispose();
}

final class _FfiPluginCancelHandle implements PluginCancelHandle {
  final ffi.PluginCancelToken token;
  final Completer<void> _cancelled = Completer<void>();
  bool _disposed = false;
  bool _inFlight = false;
  bool _tokenDisposed = false;

  _FfiPluginCancelHandle(this.token);

  @override
  bool get isCancelled => _disposed || _cancelled.isCompleted || token.isCancelled();

  @override
  Future<void> get onCancel => _cancelled.future;

  /// Marks the underlying FRB opaque token as borrowed by an active FFI call so
  /// concurrent [dispose] cancels immediately but defers `token.dispose()`
  /// until the FFI call returns (preventing use-after-dispose).
  bool acquireForFfi() {
    if (_disposed || _tokenDisposed || isCancelled) return false;
    _inFlight = true;
    return true;
  }

  void releaseFromFfi() {
    _inFlight = false;
    if (_disposed && !_tokenDisposed) {
      _tokenDisposed = true;
      token.dispose();
    }
  }

  @override
  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    if (!_tokenDisposed) {
      token.cancel();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancel();
    if (!_inFlight && !_tokenDisposed) {
      _tokenDisposed = true;
      token.dispose();
    }
  }
}

/// Pure-Dart cooperative cancellation handle used for host-side dependency installs.
final class LocalPluginCancelHandle implements PluginCancelHandle {
  final Completer<void> _cancelled = Completer<void>();
  bool _disposed = false;

  @override
  bool get isCancelled => _disposed || _cancelled.isCompleted;

  @override
  Future<void> get onCancel => _cancelled.future;

  @override
  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  @override
  void dispose() {
    _disposed = true;
    cancel();
  }
}

/// Buffers streaming stdout/stderr chunks and emits bounded lines (<= 8 KiB)
/// in O(N) time without unbounded concatenation on `\r`-only progress output.
final class PluginStreamLineEmitter {
  static const _maxLineChars = 8 * 1024;

  final PluginJobLineCallback _onLine;
  final StringBuffer _buf = StringBuffer();

  PluginStreamLineEmitter(this._onLine);

  void add(String chunk) {
    if (chunk.isEmpty) return;
    var start = 0;
    for (var i = 0; i < chunk.length; i++) {
      final code = chunk.codeUnitAt(i);
      if (code == 0x0A || code == 0x0D) {
        if (i > start) {
          _appendBounded(chunk.substring(start, i));
        }
        if (code == 0x0A || _buf.isNotEmpty) {
          _emitBuffered();
        }
        if (code == 0x0D &&
            i + 1 < chunk.length &&
            chunk.codeUnitAt(i + 1) == 0x0A) {
          i++;
        }
        start = i + 1;
      }
    }
    if (start < chunk.length) {
      _appendBounded(chunk.substring(start));
    }
  }

  void _appendBounded(String segment) {
    final remaining = _maxLineChars - _buf.length;
    if (remaining <= 0) {
      _emitBuffered();
      _appendBounded(segment);
      return;
    }
    if (segment.length <= remaining) {
      _buf.write(segment);
      return;
    }
    _buf.write(segment.substring(0, remaining));
    _emitBuffered();
    var offset = remaining;
    while (offset < segment.length) {
      final end = (offset + _maxLineChars).clamp(0, segment.length);
      if (end - offset == _maxLineChars) {
        _onLine(segment.substring(offset, end));
      } else {
        _buf.write(segment.substring(offset, end));
      }
      offset = end;
    }
  }

  void _emitBuffered() {
    final line = _buf.toString();
    _buf.clear();
    _onLine(line);
  }

  void flush() {
    if (_buf.isEmpty) return;
    _emitBuffered();
  }
}

/// Thin abstraction over generated FRB functions so unit tests can inject a
/// fake runtime without loading native libraries.
abstract interface class PluginFfiAdapter {
  Future<void> init(String rootDir);
  Future<ffi.PluginEventCursor> subscribeEvents();
  Future<ffi.PluginPreview> inspectFsba(List<int> bytes, String locale);
  Future<ffi.PluginPreview> inspectDevDir(String dir, String locale);
  Future<ffi.PluginInfo> installFsba(
    List<int> bytes,
    String locale, {
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
    List<String>? preApprovedPermissions,
    bool? initialEnabled,
    ffi.PluginExpectedInstall? expectedState,
  });
  Future<ffi.PluginInfo> mountDevDir(
    String dir,
    String locale, {
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
  });
  Future<ffi.PluginInfo> reload(String id, String locale);
  Future<ffi.PluginInfo> rollback(
    String id,
    String locale, {
    String? expectedVersion,
  });
  Future<List<String>> setRevocations(String raw);
  Future<ffi.PluginInfo> approvePermissions(
    String id,
    String locale, {
    List<String>? expectedPermissions,
    List<String>? expectedExecAllow,
    List<String>? expectedHttpAllow,
    BigInt? expectedGeneration,
    String? expectedWasmDigest,
    ffi.PluginGuardInfo? expectedGuards,
  });
  Future<void> setEnabled(String id, bool enabled, String locale);
  Future<void> remove(String id);
  Future<List<ffi.PluginInfo>> list(String locale);
  Future<List<ffi.PluginUnresolvedGuard>> unresolvedFailClosedGuards(
    String locale,
  );
  Future<bool> hasKnownId(String id);
  Future<bool> hasLiveOrUnresolvedDev(String id);
  Future<String> invoke(
    ffi.PluginInvokeRequest req,
    FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall,
  );
  PluginCancelHandle createCancelHandle();
  Future<String> invokeCancellable(
    ffi.PluginInvokeRequest req,
    PluginCancelHandle cancel,
    FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall,
  );
  Future<List<String>> dispatchHook(
    ffi.PluginHookEvent event,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    String? only,
    String? scope,
    String? targetId,
    List<String>? excludedPlugins,
    String? locale,
  });

  /// Tells the plugins that watch metrics of those that changed on [targetId];
  /// the rest is as for [dispatchHook].
  Future<List<String>> tellMetricChanges(
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    required String targetId,
    String? scope,
    required String locale,
    List<String>? excludedPlugins,
  });

  /// Asks the plugins that guard [action]; the rest is as for [dispatchHook].
  Future<List<ffi.PluginObjection>> guard(
    ffi.PluginGuardedAction action,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    required String targetId,
    String? scope,
    required String locale,
    List<String>? excludedPlugins,
  });

  /// Runs [command] of plugin [id]; the rest is as for [invokeCancellable].
  Future<ffi.PluginCommandAnswer> runCommand(
    String id,
    String command,
    ffi.PluginCommandTarget target,
    String args,
    PluginCancelHandle cancel,
    FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall, {
    String? scope,
    String? targetId,
    String? locale,
  });

  /// What is wrong with [args] for [command] of plugin [id] on a server.
  Future<List<ffi.PluginSettingProblem>> checkCommand(
    String id,
    String command,
    String args,
  );

  /// What an agent's [arguments] ask [command] of plugin [id] for.
  Future<ffi.PluginToolCall> toolCall(
    String id,
    String command,
    String arguments, {
    String? serverId,
  });

  /// Atomically authorizes, parses, validates, and runs [command] of plugin [id]
  /// for an agent under a single registration snapshot.
  Future<ffi.PluginCommandAnswer> runAgentCommand(
    String id,
    String command,
    String arguments,
    PluginCancelHandle cancel,
    FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall, {
    String? scope,
    String? serverId,
    String? locale,
    BigInt? expectedGeneration,
    String? expectedWasmDigest,
  });

  /// [id]'s settings form, filled in from [stored], a JSON object.
  Future<List<ffi.PluginSetting>> settings(
    String id,
    String stored,
    String locale,
  );

  /// What is wrong with [values], a JSON object, as [id]'s settings, together
  /// with the live `secretKeys` and `generation` observed under the same lock.
  Future<ffi.PluginSettingsCheck> checkSettings(
    String id,
    String values, {
    BigInt? expectedGeneration,
    List<String>? expectedSecretKeys,
  });

  /// What plugin [id]'s calls used since it was loaded; none before its first.
  Future<ffi.PluginUsage?> usage(String id);
  Future<int> trimIdleInstances(Duration maxAge);
  Future<bool> hasProbePlugins();
  Future<ffi.PluginProbeBatch?> planSshProbes({
    required String targetId,
    required String targetOs,
    required bool focused,
    List<String>? excludedPlugins,
  });
  Future<ffi.PluginProbeRunSummary> completeSshProbes({
    required ffi.PluginProbeBatch batch,
    required Uint8List stdout,
    required String targetId,
    List<String>? excludedPlugins,
    required FutureOr<ffi.PluginHostReply> Function(
      String pluginId,
      ffi.PluginHostCall,
    )
    hostCall,
  });
  Future<ffi.PluginProbeRunSummary> runLocalProbes({
    required String targetId,
    required String targetOs,
    required bool focused,
    List<String>? excludedPlugins,
    required FutureOr<ffi.PluginHostReply> Function(
      String pluginId,
      ffi.PluginHostCall,
    )
    hostCall,
  });
  Future<void> removeProbeTarget(String targetId);
  Future<ffi.PluginAsset> readAsset(String pluginId, String path);
  Future<String?> depsProbeScript(String pluginId);
  Future<String> depsParseProbe(String pluginId, String stdout, String locale);
  Future<String> depsPlanInstall(
    String pluginId,
    String reportJson,
    List<String> selectedTools, {
    bool requireAuto = false,
    BigInt? expectedGeneration,
  });
}

/// Default FRB-backed implementation of [PluginFfiAdapter].
final class RealPluginFfiAdapter implements PluginFfiAdapter {
  static const defaultHostVersion = '1.0.${BuildData.build}';

  final String hostVersion;

  const RealPluginFfiAdapter({this.hostVersion = defaultHostVersion});

  @override
  Future<void> init(String rootDir) => ffi.pluginInit(
    rootDir: rootDir,
    hostVersion: hostVersion,
  );

  @override
  Future<ffi.PluginEventCursor> subscribeEvents() => ffi.pluginSubscribeEvents();

  @override
  Future<ffi.PluginPreview> inspectFsba(List<int> bytes, String locale) =>
      ffi.pluginInspectFsba(bytes: bytes, locale: locale);

  @override
  Future<ffi.PluginPreview> inspectDevDir(String dir, String locale) =>
      ffi.pluginInspectDevDir(dir: dir, locale: locale);

  @override
  Future<ffi.PluginInfo> installFsba(
    List<int> bytes,
    String locale, {
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
    List<String>? preApprovedPermissions,
    bool? initialEnabled,
    ffi.PluginExpectedInstall? expectedState,
  }) => ffi.pluginInstallFsba(
    bytes: bytes,
    locale: locale,
    approvePermissions: approvePermissions,
    reviewedPermissions: reviewedPermissions,
    reviewedExecAllow: reviewedExecAllow,
    reviewedHttpAllow: reviewedHttpAllow,
    reviewedGuards: reviewedGuards,
    preApprovedPermissions: preApprovedPermissions,
    initialEnabled: initialEnabled,
    expectedState: expectedState,
  );

  @override
  Future<ffi.PluginInfo> mountDevDir(
    String dir,
    String locale, {
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
  }) => ffi.pluginMountDevDir(
    dir: dir,
    locale: locale,
    approvePermissions: approvePermissions,
    reviewedPermissions: reviewedPermissions,
    reviewedExecAllow: reviewedExecAllow,
    reviewedHttpAllow: reviewedHttpAllow,
    reviewedGuards: reviewedGuards,
  );

  @override
  Future<ffi.PluginInfo> reload(String id, String locale) =>
      ffi.pluginReload(id: id, locale: locale);

  @override
  Future<ffi.PluginInfo> rollback(
    String id,
    String locale, {
    String? expectedVersion,
  }) => ffi.pluginRollback(
    id: id,
    locale: locale,
    expectedVersion: expectedVersion,
  );

  @override
  Future<List<String>> setRevocations(String raw) =>
      ffi.pluginSetRevocations(raw: raw);

  @override
  Future<ffi.PluginInfo> approvePermissions(
    String id,
    String locale, {
    List<String>? expectedPermissions,
    List<String>? expectedExecAllow,
    List<String>? expectedHttpAllow,
    BigInt? expectedGeneration,
    String? expectedWasmDigest,
    ffi.PluginGuardInfo? expectedGuards,
  }) => ffi.pluginApprovePermissions(
    id: id,
    locale: locale,
    expectedPermissions: expectedPermissions,
    expectedExecAllow: expectedExecAllow,
    expectedHttpAllow: expectedHttpAllow,
    expectedGeneration: expectedGeneration,
    expectedWasmDigest: expectedWasmDigest,
    expectedGuards: expectedGuards,
  );

  @override
  Future<void> setEnabled(String id, bool enabled, String locale) =>
      ffi.pluginSetEnabled(id: id, enabled: enabled, locale: locale);

  @override
  Future<void> remove(String id) => ffi.pluginRemove(id: id);

  @override
  Future<List<ffi.PluginInfo>> list(String locale) =>
      ffi.pluginList(locale: locale);

  @override
  Future<List<ffi.PluginUnresolvedGuard>> unresolvedFailClosedGuards(
    String locale,
  ) => ffi.pluginUnresolvedFailClosedGuards(locale: locale);

  @override
  Future<bool> hasKnownId(String id) => ffi.pluginHasKnownId(id: id);

  @override
  Future<bool> hasLiveOrUnresolvedDev(String id) =>
      ffi.pluginHasLiveOrUnresolvedDev(id: id);

  @override
  Future<String> invoke(
    ffi.PluginInvokeRequest req,
    FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall,
  ) => ffi.pluginInvoke(req: req, hostCall: hostCall);

  @override
  PluginCancelHandle createCancelHandle() =>
      _FfiPluginCancelHandle(ffi.pluginCancelToken());

  @override
  Future<String> invokeCancellable(
    ffi.PluginInvokeRequest req,
    PluginCancelHandle cancel,
    FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall,
  ) async {
    final _FfiPluginCancelHandle ffiCancel;
    final bool ownsHandle;
    if (cancel is _FfiPluginCancelHandle) {
      ffiCancel = cancel;
      ownsHandle = false;
    } else {
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      ffiCancel = _FfiPluginCancelHandle(ffi.pluginCancelToken());
      ownsHandle = true;
      unawaited(cancel.onCancel.then((_) => ffiCancel.cancel()));
    }
    if (!ffiCancel.acquireForFfi()) {
      if (ownsHandle) ffiCancel.dispose();
      throw const ffi.PluginBridgeError.cancelled();
    }
    try {
      return await ffi.pluginInvokeCancellable(
        req: req,
        cancel: ffiCancel.token,
        hostCall: hostCall,
      );
    } finally {
      ffiCancel.releaseFromFfi();
      if (ownsHandle) ffiCancel.dispose();
    }
  }

  @override
  Future<List<String>> dispatchHook(
    ffi.PluginHookEvent event,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    String? only,
    String? scope,
    String? targetId,
    List<String>? excludedPlugins,
    String? locale,
  }) => ffi.pluginDispatchHook(
    event: event,
    only: only,
    scope: scope,
    targetId: targetId,
    excludedPlugins: excludedPlugins,
    locale: locale,
    hostCall: hostCall,
  );

  @override
  Future<List<String>> tellMetricChanges(
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    required String targetId,
    String? scope,
    required String locale,
    List<String>? excludedPlugins,
  }) => ffi.pluginTellMetricChanges(
    targetId: targetId,
    scope: scope,
    excludedPlugins: excludedPlugins,
    locale: locale,
    hostCall: hostCall,
  );

  @override
  Future<List<ffi.PluginObjection>> guard(
    ffi.PluginGuardedAction action,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    required String targetId,
    String? scope,
    required String locale,
    List<String>? excludedPlugins,
  }) => ffi.pluginGuard(
    action: action,
    targetId: targetId,
    scope: scope,
    excludedPlugins: excludedPlugins,
    locale: locale,
    hostCall: hostCall,
  );

  @override
  Future<ffi.PluginCommandAnswer> runCommand(
    String id,
    String command,
    ffi.PluginCommandTarget target,
    String args,
    PluginCancelHandle cancel,
    FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall, {
    String? scope,
    String? targetId,
    String? locale,
  }) async {
    final _FfiPluginCancelHandle ffiCancel;
    final bool ownsHandle;
    if (cancel is _FfiPluginCancelHandle) {
      ffiCancel = cancel;
      ownsHandle = false;
    } else {
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      ffiCancel = _FfiPluginCancelHandle(ffi.pluginCancelToken());
      ownsHandle = true;
      unawaited(cancel.onCancel.then((_) => ffiCancel.cancel()));
    }
    if (!ffiCancel.acquireForFfi()) {
      if (ownsHandle) ffiCancel.dispose();
      throw const ffi.PluginBridgeError.cancelled();
    }
    try {
      return await ffi.pluginRunCommand(
        id: id,
        command: command,
        target: target,
        args: args,
        scope: scope,
        targetId: targetId,
        locale: locale,
        cancel: ffiCancel.token,
        hostCall: hostCall,
      );
    } finally {
      ffiCancel.releaseFromFfi();
      if (ownsHandle) ffiCancel.dispose();
    }
  }

  @override
  Future<List<ffi.PluginSettingProblem>> checkCommand(
    String id,
    String command,
    String args,
  ) => ffi.pluginCheckCommand(id: id, command: command, args: args);

  @override
  Future<ffi.PluginToolCall> toolCall(
    String id,
    String command,
    String arguments, {
    String? serverId,
  }) => ffi.pluginToolCall(
    id: id,
    command: command,
    serverId: serverId,
    arguments: arguments,
  );

  @override
  Future<ffi.PluginCommandAnswer> runAgentCommand(
    String id,
    String command,
    String arguments,
    PluginCancelHandle cancel,
    FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall, {
    String? scope,
    String? serverId,
    String? locale,
    BigInt? expectedGeneration,
    String? expectedWasmDigest,
  }) async {
    final _FfiPluginCancelHandle ffiCancel;
    final bool ownsHandle;
    if (cancel is _FfiPluginCancelHandle) {
      ffiCancel = cancel;
      ownsHandle = false;
    } else {
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      ffiCancel = _FfiPluginCancelHandle(ffi.pluginCancelToken());
      ownsHandle = true;
      unawaited(cancel.onCancel.then((_) => ffiCancel.cancel()));
    }
    if (!ffiCancel.acquireForFfi()) {
      if (ownsHandle) ffiCancel.dispose();
      throw const ffi.PluginBridgeError.cancelled();
    }
    try {
      return await ffi.pluginRunAgentCommand(
        id: id,
        command: command,
        arguments: arguments,
        scope: scope,
        serverId: serverId,
        locale: locale,
        expectedGeneration: expectedGeneration,
        expectedWasmDigest: expectedWasmDigest,
        cancel: ffiCancel.token,
        hostCall: hostCall,
      );
    } finally {
      ffiCancel.releaseFromFfi();
      if (ownsHandle) ffiCancel.dispose();
    }
  }

  @override
  Future<List<ffi.PluginSetting>> settings(
    String id,
    String stored,
    String locale,
  ) => ffi.pluginSettings(id: id, stored: stored, locale: locale);

  @override
  Future<ffi.PluginSettingsCheck> checkSettings(
    String id,
    String values, {
    BigInt? expectedGeneration,
    List<String>? expectedSecretKeys,
  }) => ffi.pluginCheckSettings(
    id: id,
    values: values,
    expectedGeneration: expectedGeneration,
    expectedSecretKeys: expectedSecretKeys,
  );

  @override
  Future<ffi.PluginUsage?> usage(String id) => ffi.pluginUsage(id: id);

  @override
  Future<int> trimIdleInstances(Duration maxAge) async {
    final secs = maxAge <= Duration.zero
        ? 0
        : (maxAge.inMilliseconds + 999) ~/ 1000;
    final removed = await ffi.pluginTrimIdleInstances(
      maxAgeSecs: BigInt.from(secs),
    );
    return removed.toInt();
  }

  @override
  Future<bool> hasProbePlugins() => ffi.pluginHasProbePlugins();

  @override
  Future<ffi.PluginProbeBatch?> planSshProbes({
    required String targetId,
    required String targetOs,
    required bool focused,
    List<String>? excludedPlugins,
  }) => ffi.pluginPlanSshProbes(
    targetId: targetId,
    targetOs: targetOs,
    focused: focused,
    excludedPlugins: excludedPlugins,
  );

  @override
  Future<ffi.PluginProbeRunSummary> completeSshProbes({
    required ffi.PluginProbeBatch batch,
    required Uint8List stdout,
    required String targetId,
    List<String>? excludedPlugins,
    required FutureOr<ffi.PluginHostReply> Function(
      String pluginId,
      ffi.PluginHostCall,
    )
    hostCall,
  }) => ffi.pluginCompleteSshProbes(
    batch: batch,
    stdout: stdout,
    targetId: targetId,
    excludedPlugins: excludedPlugins,
    hostCall: hostCall,
  );

  @override
  Future<ffi.PluginProbeRunSummary> runLocalProbes({
    required String targetId,
    required String targetOs,
    required bool focused,
    List<String>? excludedPlugins,
    required FutureOr<ffi.PluginHostReply> Function(
      String pluginId,
      ffi.PluginHostCall,
    )
    hostCall,
  }) => ffi.pluginRunLocalProbes(
    targetId: targetId,
    targetOs: targetOs,
    focused: focused,
    excludedPlugins: excludedPlugins,
    hostCall: hostCall,
  );

  @override
  Future<void> removeProbeTarget(String targetId) =>
      ffi.pluginProbesRemoveTarget(targetId: targetId);

  @override
  Future<ffi.PluginAsset> readAsset(String pluginId, String path) =>
      ffi.pluginReadAsset(pluginId: pluginId, path: path);

  @override
  Future<String?> depsProbeScript(String pluginId) =>
      ffi.pluginDepsProbeScript(pluginId: pluginId);

  @override
  Future<String> depsParseProbe(
    String pluginId,
    String stdout,
    String locale,
  ) => ffi.pluginDepsParseProbe(
    pluginId: pluginId,
    stdout: stdout,
    locale: locale,
  );

  @override
  Future<String> depsPlanInstall(
    String pluginId,
    String reportJson,
    List<String> selectedTools, {
    bool requireAuto = false,
    BigInt? expectedGeneration,
  }) => ffi.pluginDepsPlanInstall(
    pluginId: pluginId,
    reportJson: reportJson,
    selectedTools: selectedTools,
    requireAuto: requireAuto,
    expectedGeneration: expectedGeneration,
  );
}

/// Structured log/trap entry streamed to connected mobile dev reload clients.
final class PluginDevLogEntry {
  final DateTime timestamp;
  final String pluginId;
  final String level;
  final String message;

  const PluginDevLogEntry({
    required this.timestamp,
    required this.pluginId,
    required this.level,
    required this.message,
  });

  Map<String, Object?> toJson() => {
    'ts': timestamp.toUtc().toIso8601String(),
    'pluginId': pluginId,
    'level': level,
    'message': message,
  };
}
