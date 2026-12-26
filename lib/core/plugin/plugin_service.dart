import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/fl_tty.dart' show LocalExec;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_bundled.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/plugin/plugin_diagnostics.dart';
import 'package:server_box/core/plugin/plugin_hooks.dart';
import 'package:server_box/core/plugin/plugin_http_policy.dart';
import 'package:server_box/core/plugin/plugin_metrics.dart';
import 'package:server_box/core/plugin/plugin_settings.dart';
import 'package:server_box/core/plugin/plugin_store.dart';
import 'package:server_box/core/route/dial_cancel.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/exec.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/utils/privileged_exec.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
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

/// Buffers streaming stdout/stderr chunks and emits bounded lines (<= 8 KiB)
/// in O(N) time without unbounded concatenation on `\r`-only progress output.
final class _StreamLineEmitter {
  static const _maxLineChars = 8 * 1024;

  final PluginJobLineCallback _onLine;
  final StringBuffer _buf = StringBuffer();

  _StreamLineEmitter(this._onLine);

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

final _log = Logger('Plugin');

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
  });
  Future<void> setEnabled(String id, bool enabled, String locale);
  Future<void> remove(String id);
  Future<List<ffi.PluginInfo>> list(String locale);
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
    required String locale,
    List<String>? excludedPlugins,
  });

  /// Asks the plugins that guard [action]; the rest is as for [dispatchHook].
  Future<List<ffi.PluginObjection>> guard(
    ffi.PluginGuardedAction action,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    required String targetId,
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

  /// [id]'s settings form, filled in from [stored], a JSON object.
  Future<List<ffi.PluginSetting>> settings(
    String id,
    String stored,
    String locale,
  );

  /// What is wrong with [values], a JSON object, as [id]'s settings.
  Future<List<ffi.PluginSettingProblem>> checkSettings(String id, String values);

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
  String validateUiJson(String jsonStr);
}

final class _RealPluginFfiAdapter implements PluginFfiAdapter {
  const _RealPluginFfiAdapter();

  @override
  Future<void> init(String rootDir) => ffi.pluginInit(
    rootDir: rootDir,
    hostVersion: PluginCatalog.hostVersion,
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
  }) => ffi.pluginMountDevDir(
    dir: dir,
    locale: locale,
    approvePermissions: approvePermissions,
    reviewedPermissions: reviewedPermissions,
    reviewedExecAllow: reviewedExecAllow,
    reviewedHttpAllow: reviewedHttpAllow,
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
  }) => ffi.pluginApprovePermissions(
    id: id,
    locale: locale,
    expectedPermissions: expectedPermissions,
    expectedExecAllow: expectedExecAllow,
    expectedHttpAllow: expectedHttpAllow,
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
    final ffiCancel = cancel as _FfiPluginCancelHandle;
    if (!ffiCancel.acquireForFfi()) {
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
    }
  }

  @override
  Future<List<String>> dispatchHook(
    ffi.PluginHookEvent event,
    FutureOr<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
    hostCall, {
    String? only,
    String? targetId,
    List<String>? excludedPlugins,
    String? locale,
  }) => ffi.pluginDispatchHook(
    event: event,
    only: only,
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
    required String locale,
    List<String>? excludedPlugins,
  }) => ffi.pluginTellMetricChanges(
    targetId: targetId,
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
    required String locale,
    List<String>? excludedPlugins,
  }) => ffi.pluginGuard(
    action: action,
    targetId: targetId,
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
    final ffiCancel = cancel as _FfiPluginCancelHandle;
    if (!ffiCancel.acquireForFfi()) {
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
  Future<List<ffi.PluginSetting>> settings(
    String id,
    String stored,
    String locale,
  ) => ffi.pluginSettings(id: id, stored: stored, locale: locale);

  @override
  Future<List<ffi.PluginSettingProblem>> checkSettings(
    String id,
    String values,
  ) => ffi.pluginCheckSettings(id: id, values: values);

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
  String validateUiJson(String jsonStr) =>
      ffi.pluginValidateUiJson(jsonStr: jsonStr);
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

/// Coordinates the Rust Wasmtime plugin runtime with ServerBox's server
/// transports, status readings, isolated KV store, and bounded HTTP client.
final class PluginService {
  static const _maxHttpBodyBytes = 8 * 1024 * 1024;
  static const maxPackageBytes = 20 * 1024 * 1024;
  static const _maxExecOutputBytes = 8 * 1024 * 1024;
  static const _defaultHttpTimeoutSecs = 30;
  static const _maxHttpTimeoutSecs = 60;
  static const _probeBatchTimeout = Duration(seconds: 20);

  final PluginFfiAdapter _ffi;
  final Dio _dio;
  final Dio _pluginHttpDio;
  final bool _ownsDio;
  final BundledAssetLoader _bundledLoader;
  final List<BundledPluginDef> _bundledDefs;
  final StreamController<PluginDevLogEntry> _devLogs =
      StreamController<PluginDevLogEntry>.broadcast();
  final Map<String, int> _focusedProbeTargets = <String, int>{};
  final Map<String, int> _probeTargetEpochs = <String, int>{};
  final Set<String> _probesInFlight = <String>{};
  Directory? _rootDir;
  PluginStore? _store;
  BundledPluginTracker? _bundledTracker;
  Future<void>? _bundledSeedFuture;
  Future<void>? _initFuture;
  final PluginDiagnostics diagnostics = PluginDiagnostics();

  static const _allowedHttpMethods = <String>{
    'GET',
    'HEAD',
    'POST',
    'PUT',
    'PATCH',
    'DELETE',
    'OPTIONS',
  };

  static const _forbiddenHttpHeaders = <String>{
    'host',
    'proxy-authorization',
    'proxy-connection',
    'connection',
    'keep-alive',
    'transfer-encoding',
    'te',
    'trailer',
    'upgrade',
    'content-length',
    'expect',
  };

  static final _httpHeaderTokenRe = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");

  static Dio _buildPluginHttpDio() {
    final dio = Dio();
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () =>
          PluginHttpPolicy.createPinnedHttpClient(PluginHttpPolicy()),
    );
    return dio;
  }

  PluginService({
    PluginFfiAdapter? ffiAdapter,
    Dio? dio,
    BundledAssetLoader? bundledLoader,
    List<BundledPluginDef>? bundledDefs,
  }) : _ffi = ffiAdapter ?? const _RealPluginFfiAdapter(),
       _dio = dio ?? Dio(),
       _pluginHttpDio = dio ?? _buildPluginHttpDio(),
       _ownsDio = dio == null,
       _bundledLoader = bundledLoader ?? defaultBundledAssetLoader,
       _bundledDefs = bundledDefs ?? kBundledPlugins;

  /// Releases the dev log broadcast stream and internally owned HTTP client.
  void dispose() {
    PluginBackup.detachService(this);
    if (!_devLogs.isClosed) {
      unawaited(_devLogs.close());
    }
    if (_ownsDio) {
      _dio.close(force: true);
      _pluginHttpDio.close(force: true);
    }
  }

  /// Broadcast stream of plugin host logs and invocation traps for dev tooling.
  Stream<PluginDevLogEntry> get devLogs => _devLogs.stream;

  void _emitDevLog(String pluginId, String level, String message) {
    if (!_devLogs.hasListener || _devLogs.isClosed) return;
    _devLogs.add(
      PluginDevLogEntry(
        timestamp: DateTime.now(),
        pluginId: pluginId,
        level: level,
        message: message,
      ),
    );
  }

  Directory get rootDir {
    final dir = _rootDir;
    if (dir == null) {
      throw StateError('PluginService.init() must be called first');
    }
    return dir;
  }

  PluginStore get store {
    final s = _store;
    if (s == null) {
      throw StateError('PluginService.init() must be called first');
    }
    return s;
  }

  /// Idempotent and concurrency-safe initialization.
  Future<void> init({Directory? rootDir}) {
    final existing = _initFuture;
    if (existing != null) return existing;
    final future = _doInit(rootDir: rootDir);
    _initFuture = future;
    future.catchError((_) {
      if (identical(_initFuture, future)) _initFuture = null;
    });
    return future;
  }

  /// Returns the shared [PluginStore] without eagerly initializing the
  /// Wasmtime FFI runtime.
  PluginStore _ensureStore({Directory? rootDir}) {
    final dir = rootDir ?? _rootDir ?? Directory('${Paths.doc}/plugins');
    final existing = _store;
    if (existing != null && existing.root.path == dir.path) {
      return existing;
    }
    final next = PluginStore(
      dir,
      onNonSensitiveChanged: PluginBackup.touchUpdatedAt,
    );
    _store = next;
    return next;
  }

  Future<void> _doInit({Directory? rootDir}) async {
    final dir = rootDir ?? Directory('${Paths.doc}/plugins');
    await dir.create(recursive: true);
    _rootDir = dir;
    _ensureStore(rootDir: dir);
    _bundledTracker = BundledPluginTracker(dir.path);
    await _ffi.init(dir.path);
    PluginBackup.attachService(this);
  }

  Future<ffi.PluginEventCursor> subscribeEvents() => _ffi.subscribeEvents();

  Future<List<ffi.PluginInfo>> list({String locale = 'en'}) =>
      _ffi.list(locale);

  Future<ffi.PluginPreview> inspectFsba(
    List<int> bytes, {
    String locale = 'en',
  }) => _ffi.inspectFsba(bytes, locale);

  Future<ffi.PluginPreview> inspectDevDir(
    String dir, {
    String locale = 'en',
  }) => _ffi.inspectDevDir(dir, locale);

  Future<ffi.PluginAsset> readAsset(String pluginId, String path) =>
      _ffi.readAsset(pluginId, path);

  Future<ffi.PluginInfo> installFsba(
    List<int> bytes, {
    String locale = 'en',
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    List<String>? preApprovedPermissions,
    bool? initialEnabled,
    ffi.PluginExpectedInstall? expectedState,
  }) async {
    final info = await _ffi.installFsba(
      bytes,
      locale,
      approvePermissions: approvePermissions,
      reviewedPermissions: reviewedPermissions,
      reviewedExecAllow: reviewedExecAllow,
      reviewedHttpAllow: reviewedHttpAllow,
      preApprovedPermissions: preApprovedPermissions,
      initialEnabled: initialEnabled,
      expectedState: expectedState,
    );
    await _bundledTracker?.clearDismissed(info.id);
    if (_bundledDefs.any((d) => d.id == info.id)) {
      // Mark manual/dev-server installs so bundled migration logic never
      // silently grants permissions on a non-bundled package.
      await _bundledTracker?.markAutoGranted(info.id);
    }
    PluginBackup.touchUpdatedAt();
    return info;
  }

  /// Idempotently seeds bundled first-party `.fsba` plugins on first launch
  /// (or upgrades them when a newer bundled version ships), respecting explicit
  /// user removals and never overwriting locally mounted or temporarily
  /// unresolved dev plugins.
  Future<void> ensureBundledPlugins({String locale = 'en'}) {
    if (_bundledDefs.isEmpty) return Future<void>.value();
    final existing = _bundledSeedFuture;
    if (existing != null) return existing;
    final future = _doEnsureBundledPlugins(locale: locale);
    _bundledSeedFuture = future;
    future.catchError((_) {
      if (identical(_bundledSeedFuture, future)) _bundledSeedFuture = null;
    });
    return future;
  }

  Future<void> _doEnsureBundledPlugins({required String locale}) async {
    await init();
    final tracker = _bundledTracker;
    if (tracker == null) return;

    var hadTransientFailure = false;
    final dismissed = await tracker.loadDismissed();
    final existing = await _ffi.list(locale);
    final byId = {for (final p in existing) p.id: p};

    // Pre-filter candidates once before doing any async asset I/O.
    final candidates = <BundledPluginDef>[];
    for (final def in _bundledDefs) {
      final cur = byId[def.id];
      // Guard against clobbering an unresolved dev mount (e.g. unmounted volume)
      // that does not appear in `list()`, while still allowing recovery of
      // broken or WIT-incompatible installed `.fsba` records.
      if (cur == null && await _ffi.hasLiveOrUnresolvedDev(def.id)) {
        continue;
      }
      // Allow signed installs and same-version trust upgrades (unsigned or
      // retired first-party key) through the pre-check so we can inspect the
      // bundled archive's signer once loaded.
      final couldUpgradeTrust =
          cur != null &&
          !cur.isDev &&
          cur.rolledBackFrom != def.version &&
          (cur.signer == null ||
              PluginCatalog.retiredFirstPartyKeys.contains(cur.signer)) &&
          cur.version == def.version &&
          !dismissed.contains(def.id);
      if (!couldUpgradeTrust &&
          !BundledPluginTracker.shouldSeed(
            def: def,
            dismissed: dismissed,
            installedVersion: cur?.version,
            installedIsDev: cur?.isDev ?? false,
            rolledBackFrom: cur?.rolledBackFrom,
          )) {
        continue;
      }
      candidates.add(def);
    }

    if (candidates.isNotEmpty) {
      final loadedBytes = await Future.wait([
        for (final def in candidates) _bundledLoader(def.assetPath),
      ]);
      final latestAutoGranted = await tracker.loadAutoGranted();

      for (var i = 0; i < candidates.length; i++) {
        final def = candidates[i];
        final bytes = loadedBytes[i];
        if (bytes == null || bytes.isEmpty) {
          hadTransientFailure = true;
          continue;
        }
        // Re-read state right before each install so a concurrent remove(),
        // dev mount, or manual install of the same id is observed.
        final latestDismissed = await tracker.loadDismissed();
        final latestCur = (await _ffi.list(
          locale,
        )).where((p) => p.id == def.id).firstOrNull;
        if (latestCur == null && await _ffi.hasLiveOrUnresolvedDev(def.id)) {
          continue;
        }
        final installedSigner = latestCur?.signer;
        String? bundledSigner;
        final needsInspect =
            installedSigner != null ||
            (latestCur != null &&
                !latestCur.isDev &&
                latestCur.signer == null &&
                latestCur.version == def.version);
        if (needsInspect) {
          try {
            bundledSigner = (await _ffi.inspectFsba(bytes, locale)).signer;
          } catch (_) {
            hadTransientFailure = true;
            continue;
          }
        }
        if (!BundledPluginTracker.shouldSeed(
          def: def,
          dismissed: latestDismissed,
          installedVersion: latestCur?.version,
          installedIsDev: latestCur?.isDev ?? false,
          rolledBackFrom: latestCur?.rolledBackFrom,
          installedSigner: installedSigner,
          bundledSigner: bundledSigner,
        )) {
          continue;
        }
        try {
          // Only auto-approve on genuinely fresh bundled installations: not
          // currently loaded, not already tracked as an unresolved registry
          // record (which may come from a pre-ledger install whose prior
          // permission revocations must be preserved via `prev_approved ∩ declared`),
          // and not already in the auto-grant ledger.
          final hasExistingRecord =
              latestCur != null || await _ffi.hasKnownId(def.id);
          final shouldAutoApprove =
              !hasExistingRecord && !latestAutoGranted.contains(def.id);
          await _ffi.installFsba(
            bytes,
            locale,
            approvePermissions: shouldAutoApprove,
          );
          if (shouldAutoApprove) {
            latestAutoGranted.add(def.id);
            await tracker.markAutoGranted(def.id);
          }
        } on ffi.PluginBridgeError catch (e) {
          if (e is! ffi.PluginBridgeError_PublisherChanged) {
            hadTransientFailure = true;
          }
          _log.warning('Failed to seed bundled plugin ${def.id}: $e');
        } catch (e) {
          hadTransientFailure = true;
          _log.warning('Failed to seed bundled plugin ${def.id}: $e');
        }
      }
    }
    if (hadTransientFailure) {
      _bundledSeedFuture = null;
    }
  }

  /// Returns whether [plugin] is an unmodified copy of a first-party `.fsba`
  /// shipped inside the signed App asset bundle.
  ///
  /// Compares the installed archive at [plugin.sourcePath] byte-for-byte
  /// against the matching asset in [_bundledDefs] so tampered manifests,
  /// third-party packages reusing a bundled ID, and dev mounts never match.
  Future<bool> isVerifiedBundled(ffi.PluginInfo plugin) async {
    if (plugin.isDev || plugin.sourcePath.isEmpty) return false;
    final def = _bundledDefs.where((d) => d.id == plugin.id).firstOrNull;
    if (def == null || def.version != plugin.version) return false;
    try {
      final bundledBytes = await _bundledLoader(def.assetPath);
      if (bundledBytes == null || bundledBytes.isEmpty) return false;
      final type = await FileSystemEntity.type(
        plugin.sourcePath,
        followLinks: false,
      );
      if (type != FileSystemEntityType.file) return false;
      final raf = await File(plugin.sourcePath).open();
      try {
        if (await raf.length() != bundledBytes.length) return false;
        final installedBytes = await raf.read(bundledBytes.length + 1);
        if (installedBytes.length != bundledBytes.length) return false;
        for (var i = 0; i < bundledBytes.length; i++) {
          if (installedBytes[i] != bundledBytes[i]) return false;
        }
        return true;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  Future<ffi.PluginInfo> mountDevDir(
    String dir, {
    String locale = 'en',
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
  }) => _ffi.mountDevDir(
    dir,
    locale,
    approvePermissions: approvePermissions,
    reviewedPermissions: reviewedPermissions,
    reviewedExecAllow: reviewedExecAllow,
    reviewedHttpAllow: reviewedHttpAllow,
  );

  Future<ffi.PluginInfo> reload(String id, {String locale = 'en'}) =>
      _ffi.reload(id, locale);

  /// Takes in the official catalog's list of withdrawn plugins ([raw], its
  /// JSON), which Rust checks: one that does not hold changes nothing.
  Future<void> applyRevocations(String raw) async {
    try {
      await init();
      final off = await _ffi.setRevocations(raw);
      if (off.isNotEmpty) _log.warning('Withdrawn, turned off: $off');
    } on ffi.PluginBridgeError catch (e) {
      _log.warning('Catalog revocations refused: $e');
    }
  }

  /// Puts back the version the last update of [id] replaced.
  Future<ffi.PluginInfo> rollback(
    String id, {
    String locale = 'en',
    String? expectedVersion,
  }) async {
    final info = await _ffi.rollback(
      id,
      locale,
      expectedVersion: expectedVersion,
    );
    PluginBackup.touchUpdatedAt();
    return info;
  }

  Future<ffi.PluginInfo> approvePermissions(
    String id, {
    String locale = 'en',
    List<String>? expectedPermissions,
    List<String>? expectedExecAllow,
    List<String>? expectedHttpAllow,
  }) => _ffi.approvePermissions(
    id,
    locale,
    expectedPermissions: expectedPermissions,
    expectedExecAllow: expectedExecAllow,
    expectedHttpAllow: expectedHttpAllow,
  );

  Future<void> setEnabled(
    String id, {
    required bool enabled,
    String locale = 'en',
    bool touchBackup = true,
  }) async {
    await _ffi.setEnabled(id, enabled, locale);
    if (touchBackup) {
      PluginBackup.touchUpdatedAt();
    }
  }

  Future<void> remove(String id) async {
    await init();
    final isBundled = _bundledDefs.any((d) => d.id == id);
    var newlyDismissed = false;
    if (isBundled) {
      // Mark dismissed and wait for any in-flight bundled seed to finish so
      // removal cannot race with an active installFsba and get resurrected.
      newlyDismissed = await _bundledTracker?.markDismissed(id) ?? false;
      final inFlightSeed = _bundledSeedFuture;
      if (inFlightSeed != null) {
        await inFlightSeed.catchError((_) {});
      }
    }
    try {
      await _ffi.remove(id);
    } catch (_) {
      if (newlyDismissed) {
        await _bundledTracker?.clearDismissed(id);
      }
      rethrow;
    }
    await _store?.deletePlugin(id);
    await PluginSettings.remove(id);
    if (agentCommandsFor(id).isNotEmpty) setAgentCommands(id, const {});
    PluginBackup.touchUpdatedAt();
  }

  /// [id]'s settings form as it is filled in now, and the secrets that are set.
  Future<({List<ffi.PluginSetting> fields, Set<String> secrets})> settingsOf(
    String id, {
    String? locale,
  }) async {
    final fields = await _ffi.settings(
      id,
      jsonEncode(PluginSettings.of(id)),
      _resolveHostLocale(locale),
    );
    final secrets = fields.any((f) => f.kind is ffi.PluginSettingKind_Secret)
        ? (await PluginSettings.secretsOf(id)).keys.toSet()
        : const <String>{};
    return (fields: fields, secrets: secrets);
  }

  /// Keeps [values] as [id]'s settings, a null taking one back to its default:
  /// all of them, or none when any has a problem. Settings not in it stay.
  Future<({List<ffi.PluginSettingProblem> problems, List<String> changed})>
  saveSettings(String id, Map<String, Object?> values) async {
    final problems = await _ffi.checkSettings(id, jsonEncode(values));
    if (problems.isNotEmpty) return (problems: problems, changed: const <String>[]);
    final secret = {
      for (final field in await _ffi.settings(id, '{}', 'en'))
        if (field.kind is ffi.PluginSettingKind_Secret) field.key,
    };
    final changed = await PluginSettings.put(
      id,
      values: {
        for (final MapEntry(:key, :value) in values.entries)
          if (!secret.contains(key)) key: value == '' ? null : value,
      },
      secrets: {
        for (final MapEntry(:key, :value) in values.entries)
          if (secret.contains(key))
            key: value is String && value.isNotEmpty ? value : null,
      },
    );
    if (changed.isNotEmpty) PluginBackup.touchUpdatedAt();
    return (problems: problems, changed: changed);
  }

  /// Returns the allowed server IDs for [pluginId], or `null` when all servers
  /// are permitted on this device. An empty set denies all servers.
  Set<String>? allowedServersFor(String pluginId) {
    if (!getIt.isRegistered<SettingStore>()) return null;
    final map = Stores.setting.pluginAllowedServers.fetch();
    if (!map.containsKey(pluginId)) return null;
    final list = map[pluginId];
    if (list == null) return null;
    return list.toSet();
  }

  /// Whether [pluginId] may target [serverId] under the local server-scope policy.
  bool isServerAllowed(String pluginId, String? serverId) {
    if (serverId == null || serverId.isEmpty) return true;
    final allowed = allowedServersFor(pluginId);
    if (allowed == null) return true;
    return allowed.contains(serverId);
  }

  /// Restricts [pluginId] to [serverIds] (an empty iterable denies all servers),
  /// or permits all servers when [serverIds] is `null`.
  void setAllowedServers(String pluginId, Iterable<String>? serverIds) {
    if (!getIt.isRegistered<SettingStore>()) return;
    final prop = Stores.setting.pluginAllowedServers;
    final next = Map<String, List<String>>.from(prop.fetch());
    if (serverIds == null) {
      next.remove(pluginId);
    } else {
      final cleaned = {
        for (final id in serverIds)
          if (id.isNotEmpty) id,
      }.toList()
        ..sort();
      next[pluginId] = cleaned;
    }
    prop.put(next);
  }

  /// Rewrites [oldId] to [newId] across every plugin's local server allowlist.
  void renameAllowedServer(String oldId, String newId) {
    if (oldId.isEmpty ||
        newId.isEmpty ||
        oldId == newId ||
        !getIt.isRegistered<SettingStore>()) {
      return;
    }
    final prop = Stores.setting.pluginAllowedServers;
    final current = prop.fetch();
    Map<String, List<String>>? next;
    for (final entry in current.entries) {
      if (!entry.value.contains(oldId)) continue;
      final updated = {
        for (final id in entry.value)
          if (id.isNotEmpty) (id == oldId ? newId : id),
      }.toList()
        ..sort();
      next ??= Map<String, List<String>>.from(current);
      next[entry.key] = updated;
    }
    if (next != null) {
      prop.put(next);
    }
  }

  /// Removes [serverId] from every plugin's local server allowlist while
  /// preserving explicit empty lists (deny-all) rather than deleting the key.
  void removeAllowedServer(String serverId) {
    if (serverId.isEmpty || !getIt.isRegistered<SettingStore>()) return;
    final prop = Stores.setting.pluginAllowedServers;
    final current = prop.fetch();
    Map<String, List<String>>? next;
    for (final entry in current.entries) {
      if (!entry.value.contains(serverId)) continue;
      final updated = {
        for (final id in entry.value)
          if (id.isNotEmpty && id != serverId) id,
      }.toList()
        ..sort();
      next ??= Map<String, List<String>>.from(current);
      next[entry.key] = updated;
    }
    if (next != null) {
      prop.put(next);
    }
  }

  /// Invokes an exported `api`, `job`, or `ui` function of [pluginId] bound to
  /// [serverId] (or this device when `serverId == LocalDevice.id`).
  Future<String> invoke({
    required ProviderContainer container,
    required String pluginId,
    required ffi.PluginExportKind kind,
    required String method,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
  }) => _recorded(
    container: container,
    pluginId: pluginId,
    serverId: serverId,
    entryPoint: '${kind.name}.$method',
    sudoPrompt: sudoPrompt,
    call: (hostCall) => _ffi.invoke(
      ffi.PluginInvokeRequest(
        pluginId: pluginId,
        kind: kind,
        method: method,
        argsJson: jsonEncode(args),
        scope: _residentScopeFor(container, serverId),
        targetId: serverId,
        locale: locale,
      ),
      hostCall,
    ),
  );

  PluginCancelHandle createCancelHandle() => _ffi.createCancelHandle();

  /// Runs [command] of [pluginId] on [target], of server [serverId] when it has
  /// one, until it answers or [cancel] is.
  Future<ffi.PluginCommandAnswer> runCommand({
    required ProviderContainer container,
    required String pluginId,
    required String command,
    required ffi.PluginCommandTarget target,
    required PluginCancelHandle cancel,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
  }) => _recorded(
    container: container,
    pluginId: pluginId,
    serverId: serverId,
    entryPoint: 'command.$command',
    sudoPrompt: sudoPrompt,
    cancel: cancel,
    call: (hostCall) => _ffi.runCommand(
      pluginId,
      command,
      target,
      jsonEncode(args),
      cancel,
      hostCall,
      scope: _residentScopeFor(container, serverId),
      targetId: serverId,
      locale: _resolveHostLocale(locale),
    ),
  );

  /// What is wrong with [args] for [command] of [pluginId] on a server; nothing is
  /// run.
  Future<List<ffi.PluginSettingProblem>> checkCommand(
    String pluginId,
    String command,
    Map<String, Object?> args,
  ) => _ffi.checkCommand(pluginId, command, jsonEncode(args));

  /// Runs [command] of [pluginId] as an agent's [arguments], a JSON object, ask;
  /// what it answers.
  Future<String> runAgentCommand({
    required ProviderContainer container,
    required String pluginId,
    required String command,
    required String arguments,
    required PluginCancelHandle cancel,
    String? serverId,
  }) async {
    // Asked again: what was allowed when the tools were listed may not be now.
    if (!agentCommandsFor(pluginId).contains(command)) {
      throw const ffi.PluginBridgeError.permissionDenied(permission: 'agent');
    }
    final call = await _ffi.toolCall(
      pluginId,
      command,
      arguments,
      serverId: serverId,
    );
    final answer = await runCommand(
      container: container,
      pluginId: pluginId,
      command: command,
      target: call.target,
      args: (jsonDecode(call.args) as Map).cast(),
      serverId: serverId,
      cancel: cancel,
    );
    return switch (answer) {
      ffi.PluginCommandAnswer_Done(:final text) => text ?? 'Done.',
      ffi.PluginCommandAnswer_Refused(:final detail) =>
        throw ffi.PluginBridgeError.invalidArguments(detail: detail),
    };
  }

  /// The commands of [pluginId] the user lets agents run, on this device.
  Set<String> agentCommandsFor(String pluginId) {
    if (!getIt.isRegistered<SettingStore>()) return const {};
    return {...?Stores.setting.pluginAgentCommands.fetch()[pluginId]};
  }

  void setAgentCommands(String pluginId, Set<String> commands) {
    final prop = Stores.setting.pluginAgentCommands;
    prop.put({
      for (final e in prop.fetch().entries)
        if (e.key != pluginId) e.key: e.value,
      if (commands.isNotEmpty) pluginId: commands.toList()..sort(),
    });
  }

  /// Makes [call], refused for a server [pluginId] is kept from, and records
  /// how it went.
  Future<T> _recorded<T>({
    required ProviderContainer container,
    required String pluginId,
    required String? serverId,
    required String entryPoint,
    required Future<T> Function(
      FutureOr<ffi.PluginHostReply> Function(ffi.PluginHostCall) hostCall,
    )
    call,
    PluginSudoPrompt? sudoPrompt,
    PluginCancelHandle? cancel,
  }) async {
    if (serverId != null &&
        serverId.isNotEmpty &&
        !isServerAllowed(pluginId, serverId)) {
      final err = ffi.PluginBridgeError.permissionDenied(
        permission: 'server:$serverId',
      );
      diagnostics.recordCall(
        pluginId: pluginId,
        serverId: serverId,
        entryPoint: entryPoint,
        durationMs: 0,
        errorKind: err.runtimeType.toString(),
      );
      throw err;
    }
    final sw = Stopwatch()..start();
    final hostCalls = <String, int>{};
    String? errorKind;
    try {
      return await call(
        (hostCall) => handleHostCall(
          container: container,
          pluginId: pluginId,
          serverId: serverId,
          call: hostCall,
          sudoPrompt: sudoPrompt,
          cancel: cancel,
          hostCallCounts: hostCalls,
        ),
      );
    } catch (e) {
      errorKind = e.runtimeType.toString();
      _emitDevLog(pluginId, 'error', '$entryPoint failed: $e');
      rethrow;
    } finally {
      sw.stop();
      diagnostics.recordCall(
        pluginId: pluginId,
        serverId: serverId,
        entryPoint: entryPoint,
        durationMs: sw.elapsedMilliseconds,
        errorKind: errorKind,
        hostCalls: hostCalls,
      );
      _syncMetricRevision(container, serverId);
    }
  }

  static void _syncMetricRevision(
    ProviderContainer container,
    String? serverId,
  ) {
    if (serverId == null || serverId.isEmpty) return;
    try {
      container
          .read(pluginMetricsRevisionsProvider.notifier)
          .syncFromBackend(serverId);
    } catch (_) {
      // Container may already be disposed or uninitialized in bare tests.
    }
  }

  /// Computes a target-bound resident isolation scope for [serverId].
  ///
  /// Binding the scope to the server's active destination endpoints ensures
  /// editing a saved server to point at a different host/port/user/Monitor URL
  /// immediately misses stale resident Stores from the previous target.
  static String? _residentScopeFor(
    ProviderContainer container,
    String? serverId,
  ) {
    if (serverId == null || serverId.isEmpty) return null;
    if (serverId == LocalDevice.id) return LocalDevice.id;
    final Spi? spi;
    try {
      spi = container.read(serversProvider).servers[serverId];
    } catch (_) {
      return null;
    }
    if (spi == null) return null;
    final endpoints = <String>[];
    for (final node in SpiRouteQuery.enabledDestinationsOf(spi)) {
      switch (node) {
        case SshNode(:final host, :final port, :final credentialId, :final via):
          final user = SpiRouteQuery.primarySshUserOf(spi) ?? '';
          endpoints.add('ssh:$host:$port:$user:$credentialId:${via ?? ''}');
        case MonitorNode(:final url, :final credentialId, :final via):
          endpoints.add('mon:$url:$credentialId:${via ?? ''}');
        case LocalNode():
          endpoints.add('local');
        default:
          endpoints.add('${node.kind.name}:${node.id}');
      }
    }
    if (endpoints.isEmpty) return null;
    return '$serverId|${endpoints.join(',')}';
  }

  /// Releases idle resident Wasmtime Stores older than [maxAge] (or all idle
  /// Stores when `maxAge == Duration.zero`) to reclaim memory on backgrounding
  /// or memory pressure.
  Future<int> trimIdleInstances([Duration maxAge = Duration.zero]) async {
    if (_rootDir == null) return 0;
    return _ffi.trimIdleInstances(maxAge);
  }

  /// Returns sorted plugin IDs explicitly blocked from targeting [serverId].
  List<String> _deniedPluginsFor(String? serverId) {
    if (serverId == null ||
        serverId.isEmpty ||
        !getIt.isRegistered<SettingStore>()) {
      return const [];
    }
    final map = Stores.setting.pluginAllowedServers.fetch();
    final denied = <String>[
      for (final e in map.entries)
        if (!e.value.contains(serverId)) e.key,
    ]..sort();
    return denied;
  }

  static String _resolveHostLocale(String? explicit) {
    final trimmed = explicit?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    if (getIt.isRegistered<SettingStore>()) {
      final saved = Stores.setting.locale.fetch().trim();
      if (saved.isNotEmpty) return saved;
    }
    final platform = PlatformDispatcher.instance.locale.toLanguageTag().trim();
    return platform.isNotEmpty ? platform : 'en';
  }

  /// Snapshots plugin IDs excluded from [serverId] by per-server scope so
  /// queued lifecycle hooks observe the scope that existed when the event fired.
  List<String> excludedPluginsForServer(String? serverId) =>
      _deniedPluginsFor(serverId);

  /// Dispatches a typed lifecycle [event] to all enabled plugins subscribed to
  /// its kind and allowed on every server it names, or to [only] when it is
  /// that plugin's own affair.
  Future<List<String>> dispatchHook({
    required ProviderContainer container,
    required ffi.PluginHookEvent event,
    String? only,
    List<String>? excludedPlugins,
    String? locale,
  }) async {
    final Iterable<String> denied =
        excludedPlugins ??
        {for (final id in event.servers) ..._deniedPluginsFor(id)};
    final serverId = event.servers.lastOrNull;
    // A removed server has no store or metrics left to write to.
    final targetId = event is ffi.PluginHookEvent_ServerRemoved ? null : serverId;
    // A command would dial: the server someone just disconnected, or one that
    // keeps failing, past its retry limit.
    final mayRun = switch (event) {
      ffi.PluginHookEvent_ServerConnected() ||
      ffi.PluginHookEvent_ServerStatus() => () => true,
      ffi.PluginHookEvent_ServerDisconnected() ||
      ffi.PluginHookEvent_ServerError() ||
      ffi.PluginHookEvent_ServerAdded() ||
      ffi.PluginHookEvent_ServerRemoved() ||
      ffi.PluginHookEvent_AppForeground() ||
      ffi.PluginHookEvent_AppBackground() ||
      ffi.PluginHookEvent_PluginEnabled() ||
      ffi.PluginHookEvent_PluginUpdated() ||
      ffi.PluginHookEvent_PluginDisabling() ||
      ffi.PluginHookEvent_SettingsChanged() => () => false,
      // A terminal or a transfer has a connection of its own, which says
      // nothing of the one commands go over.
      ffi.PluginHookEvent_SessionOpened() ||
      ffi.PluginHookEvent_SessionClosed() ||
      ffi.PluginHookEvent_CommandFinished() ||
      ffi.PluginHookEvent_TransferFinished() ||
      ffi.PluginHookEvent_ContainerChanged() => () =>
        targetId != null && _isConnected(container, targetId),
    };
    try {
      return await _ffi.dispatchHook(
        event,
        (pluginId, call) async {
          if (_runsCommand(call) && !mayRun()) {
            return const ffi.PluginHostReply.unavailable(
              detail: 'serverNotConnected',
            );
          }
          return handleHostCall(
            container: container,
            pluginId: pluginId,
            serverId: targetId,
            call: call,
          );
        },
        only: only,
        targetId: targetId,
        excludedPlugins: denied.isEmpty ? null : (denied.toList()..sort()),
        locale: _resolveHostLocale(locale),
      );
    } finally {
      _syncMetricRevision(container, targetId);
    }
  }

  /// What plugin [id]'s calls used since it was loaded; none before its first.
  Future<ffi.PluginUsage?> usageOf(String id) => _ffi.usage(id);

  /// Asks the plugins allowed on [serverId] that guard [action] whether it may be
  /// done there; those that object.
  Future<List<ffi.PluginObjection>> guard({
    required ProviderContainer container,
    required String serverId,
    required ffi.PluginGuardedAction action,
  }) async {
    final denied = _deniedPluginsFor(serverId);
    try {
      return await _ffi.guard(
        action,
        _whileConnected(container, serverId),
        targetId: serverId,
        excludedPlugins: denied.isEmpty ? null : denied,
        locale: _resolveHostLocale(null),
      );
    } finally {
      _syncMetricRevision(container, serverId);
    }
  }

  /// Tells the plugins allowed on [serverId] that watch metrics of those that
  /// changed there.
  Future<void> tellMetricChanges({
    required ProviderContainer container,
    required String serverId,
  }) async {
    final denied = _deniedPluginsFor(serverId);
    try {
      await _ffi.tellMetricChanges(
        _whileConnected(container, serverId),
        targetId: serverId,
        excludedPlugins: denied.isEmpty ? null : denied,
        locale: _resolveHostLocale(null),
      );
    } finally {
      _syncMetricRevision(container, serverId);
    }
  }

  /// Answers what a plugin asks of [serverId], commands only while it is
  /// connected: one would dial.
  Future<ffi.PluginHostReply> Function(String pluginId, ffi.PluginHostCall)
  _whileConnected(ProviderContainer container, String serverId) =>
      (pluginId, call) async {
        if (_runsCommand(call) && !_isConnected(container, serverId)) {
          return const ffi.PluginHostReply.unavailable(
            detail: 'serverNotConnected',
          );
        }
        return handleHostCall(
          container: container,
          pluginId: pluginId,
          serverId: serverId,
          call: call,
        );
      };

  static bool _isConnected(ProviderContainer container, String serverId) {
    try {
      if (serverId == LocalDevice.id) return LocalDevice.isOffered;
      return container.read(serversProvider).servers.containsKey(serverId) &&
          !(container.read(serverProvider(serverId)).conn <
              ServerConn.connected);
    } on StateError {
      return false;
    }
  }

  static bool _runsCommand(ffi.PluginHostCall call) => switch (call) {
    ffi.PluginHostCall_Exec() ||
    ffi.PluginHostCall_ExecArgv() ||
    ffi.PluginHostCall_ExecRoot() ||
    ffi.PluginHostCall_ExecRootStdin() ||
    ffi.PluginHostCall_JobRun() ||
    ffi.PluginHostCall_JobRunRoot() => true,
    _ => false,
  };

  /// Marks [serverId] as actively viewed (detail page open) so the probe
  /// scheduler uses focused cadence (`fast` = 3s) instead of background
  /// throttled cadence (`fast` = 10s). Ref-counted to handle overlapping page
  /// transitions safely.
  void acquireProbeFocus(String serverId) {
    if (serverId.isEmpty) return;
    _focusedProbeTargets[serverId] =
        (_focusedProbeTargets[serverId] ?? 0) + 1;
  }

  /// Releases one active detail-page focus reference for [serverId].
  void releaseProbeFocus(String serverId) {
    final cur = _focusedProbeTargets[serverId];
    if (cur == null || cur <= 1) {
      _focusedProbeTargets.remove(serverId);
    } else {
      _focusedProbeTargets[serverId] = cur - 1;
    }
  }

  bool isProbeFocused(String serverId) =>
      (_focusedProbeTargets[serverId] ?? 0) > 0;

  /// Plans and runs due declarative plugin probes over an already-connected
  /// SSH server using a single batched shell execution (one SSH channel RTT).
  ///
  /// Non-reentrant per [serverId] so a slow tick never queues overlapping
  /// batches, cancels and closes the remote SSH channel on timeout before
  /// releasing [_probesInFlight], and drops stale results if the server was
  /// removed or reconfigured while the batch was in flight.
  Future<void> runScheduledSshProbes({
    required ProviderContainer container,
    required String serverId,
    required String targetOs,
    required CommandExec exec,
  }) async {
    if (_rootDir == null || _probesInFlight.contains(serverId)) return;
    _probesInFlight.add(serverId);
    final startEpoch = _probeTargetEpochs[serverId] ?? 0;
    ffi.PluginProbeBatch? batch;
    final cancel = Completer<void>();
    final sw = Stopwatch()..start();
    Timer? timer;
    try {
      if (!await _ffi.hasProbePlugins()) return;
      final denied = _deniedPluginsFor(serverId);
      batch = await _ffi.planSshProbes(
        targetId: serverId,
        targetOs: targetOs,
        focused: isProbeFocused(serverId),
        excludedPlugins: denied.isEmpty ? null : denied,
      );
      if (batch == null) return;
      timer = Timer(_probeBatchTimeout, () {
        if (!cancel.isCompleted) cancel.complete();
      });
      final Uint8List rawStdout;
      if (exec is SshExec) {
        rawStdout = await exec.runRawBytes(
          batch.script(),
          entry: 'sh',
          cancel: cancel.future,
          maxBytes: _maxExecOutputBytes,
        );
      } else {
        final res = await _runPosixSh(
          exec,
          batch.script(),
          cancel: cancel.future,
        );
        rawStdout = _boundedUtf8(res.stdout);
      }
      if ((_probeTargetEpochs[serverId] ?? 0) != startEpoch) return;
      final parseDenied = _deniedPluginsFor(serverId);
      final summary = await _ffi.completeSshProbes(
        batch: batch,
        stdout: rawStdout,
        targetId: serverId,
        excludedPlugins: parseDenied.isEmpty ? null : parseDenied,
        hostCall: (pluginId, call) => handleHostCall(
          container: container,
          pluginId: pluginId,
          serverId: serverId,
          call: call,
        ),
      );
      if ((_probeTargetEpochs[serverId] ?? 0) != startEpoch) return;
      sw.stop();
      _recordProbeSummary(
        entryPoint: 'probe.ssh',
        serverId: serverId,
        durationMs: sw.elapsedMilliseconds,
        summary: summary,
      );
      if (summary.parsedPlugins.isNotEmpty || summary.failedPlugins.isNotEmpty) {
        _syncMetricRevision(container, serverId);
      }
    } catch (e, s) {
      _log.fine('Scheduled SSH probes failed for $serverId', e, s);
    } finally {
      timer?.cancel();
      if (!cancel.isCompleted) cancel.complete();
      batch?.dispose();
      _probesInFlight.remove(serverId);
    }
  }

  /// Plans and runs due declarative plugin probes for the local host:
  /// `read-files` executes via 0-fork `std::fs::read` in Rust while `exec-cmd`
  /// runs with a strict per-probe timeout and `kill_on_drop`.
  Future<void> runScheduledLocalProbes({
    required ProviderContainer container,
    required String serverId,
    required String targetOs,
  }) async {
    if (_rootDir == null || _probesInFlight.contains(serverId)) return;
    _probesInFlight.add(serverId);
    final startEpoch = _probeTargetEpochs[serverId] ?? 0;
    final sw = Stopwatch()..start();
    try {
      if (!await _ffi.hasProbePlugins()) return;
      final denied = _deniedPluginsFor(serverId);
      final summary = await _ffi.runLocalProbes(
        targetId: serverId,
        targetOs: targetOs,
        focused: isProbeFocused(serverId),
        excludedPlugins: denied.isEmpty ? null : denied,
        hostCall: (pluginId, call) => handleHostCall(
          container: container,
          pluginId: pluginId,
          serverId: serverId,
          call: call,
        ),
      );
      if ((_probeTargetEpochs[serverId] ?? 0) != startEpoch) return;
      sw.stop();
      _recordProbeSummary(
        entryPoint: 'probe.local',
        serverId: serverId,
        durationMs: sw.elapsedMilliseconds,
        summary: summary,
      );
      if (summary.parsedPlugins.isNotEmpty || summary.failedPlugins.isNotEmpty) {
        _syncMetricRevision(container, serverId);
      }
    } catch (e, s) {
      _log.fine('Scheduled local probes failed for $serverId', e, s);
    } finally {
      _probesInFlight.remove(serverId);
    }
  }

  void _recordProbeSummary({
    required String entryPoint,
    required String serverId,
    required int durationMs,
    required ffi.PluginProbeRunSummary summary,
  }) {
    if (summary.timings.isNotEmpty) {
      for (final t in summary.timings) {
        diagnostics.recordCall(
          pluginId: t.pluginId,
          serverId: serverId,
          entryPoint: entryPoint,
          durationMs: t.durationMs.toInt(),
          errorKind: t.ok ? null : 'probeFailed',
        );
      }
      return;
    }
    for (final pluginId in summary.parsedPlugins) {
      diagnostics.recordCall(
        pluginId: pluginId,
        serverId: serverId,
        entryPoint: entryPoint,
        durationMs: durationMs,
      );
    }
    for (final pluginId in summary.failedPlugins) {
      diagnostics.recordCall(
        pluginId: pluginId,
        serverId: serverId,
        entryPoint: entryPoint,
        durationMs: durationMs,
        errorKind: 'probeFailed',
      );
    }
  }

  /// Releases probe scheduling state when a server is removed or reconfigured.
  /// Pass [clearFocus] = `true` only when the server ID itself is removed or
  /// replaced, preserving focus for an open detail page during same-ID edits.
  Future<void> removeProbeTarget(
    String serverId, {
    bool clearFocus = false,
  }) async {
    _probeTargetEpochs[serverId] = (_probeTargetEpochs[serverId] ?? 0) + 1;
    if (clearFocus) {
      _focusedProbeTargets.remove(serverId);
    }
    if (_rootDir == null) return;
    await _ffi.removeProbeTarget(serverId);
  }

  /// Deletes all server-scoped plugin store entries for a permanently removed
  /// server so deleted hosts do not leak store files or cache entries.
  Future<void> deleteServerStore(String serverId) =>
      _ensureStore().deleteScope(serverId);

  /// Carries server-scoped plugin store data over a server ID change.
  Future<void> renameServerStore(String oldId, String newId) =>
      _ensureStore().renameScope(oldId, newId);

  /// Drops server-scoped plugin store data for servers not in [liveServerIds]
  /// (removed via sync, or recreated by a late write after deletion).
  Future<void> pruneServerStores(
    Iterable<String>? Function() liveServerIds,
  ) => _ensureStore().retainScopes(() {
    final ids = liveServerIds();
    return ids == null ? null : [...ids, LocalDevice.id];
  });

  /// Downloads a `.fsba` archive from an HTTP(S) URL using bounded streaming
  /// (at most [maxPackageBytes]), enforcing a single total deadline and
  /// per-hop redirect validation (no HTTPS->HTTP downgrade).
  Future<Uint8List> downloadFsba(String url) =>
      downloadBounded(url, maxBytes: maxPackageBytes);

  /// Downloads arbitrary bounded bytes from an HTTP(S) URL with a single total
  /// deadline, per-hop redirect validation, and HTTPS->HTTP downgrade defense.
  Future<Uint8List> downloadBounded(
    String url, {
    required int maxBytes,
  }) async => (await downloadBoundedWithUri(url, maxBytes: maxBytes)).bytes;

  /// Same as [downloadBounded], also returning the final URI after redirects so
  /// relative links (e.g. in a catalog JSON) resolve against the final origin.
  Future<({Uint8List bytes, Uri finalUri})> downloadBoundedWithUri(
    String url, {
    required int maxBytes,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final initial = Uri.tryParse(url.trim());
    if (initial == null ||
        (initial.scheme != 'http' && initial.scheme != 'https') ||
        initial.host.isEmpty ||
        initial.userInfo.isNotEmpty) {
      throw const FormatException('Invalid HTTP(S) URL');
    }
    var current = initial;
    const maxRedirects = 5;
    final deadline = DateTime.now().add(timeout);

    for (var hop = 0; hop <= maxRedirects; hop++) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('Download timed out');
      }
      final cancelToken = CancelToken();
      Response<ResponseBody> resp;
      try {
        resp = await _dio
            .get<ResponseBody>(
              current.toString(),
              cancelToken: cancelToken,
              options: Options(
                responseType: ResponseType.stream,
                followRedirects: false,
                validateStatus: (_) => true,
                sendTimeout: remaining,
                receiveTimeout: remaining,
              ),
            )
            .timeout(remaining);
      } on TimeoutException {
        cancelToken.cancel('timeout');
        rethrow;
      }

      final status = resp.statusCode ?? 0;
      if (status == 301 ||
          status == 302 ||
          status == 303 ||
          status == 307 ||
          status == 308) {
        cancelToken.cancel('redirect');
        await _abortResponseStream(resp.data);
        if (hop == maxRedirects) {
          throw const FormatException('Too many redirects');
        }
        final location = resp.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.isEmpty) {
          throw const FormatException('Redirect missing Location header');
        }
        final next = current.resolve(location);
        if ((next.scheme != 'http' && next.scheme != 'https') ||
            next.host.isEmpty ||
            next.userInfo.isNotEmpty) {
          throw const FormatException('Redirected to unsupported scheme');
        }
        if (current.scheme == 'https' && next.scheme != 'https') {
          throw const FormatException('Refused HTTPS to HTTP downgrade');
        }
        current = next;
        continue;
      }

      if (status != 200) {
        cancelToken.cancel('httpError');
        await _abortResponseStream(resp.data);
        throw FormatException('HTTP $status');
      }

      final contentLength = int.tryParse(
        resp.headers.value(HttpHeaders.contentLengthHeader) ?? '',
      );
      if (contentLength != null && contentLength > maxBytes) {
        cancelToken.cancel('tooLarge');
        await _abortResponseStream(resp.data);
        throw const ffi.PluginBridgeError.packageTooLarge();
      }

      final stream = resp.data?.stream;
      if (stream == null) {
        throw const FormatException('Empty response body');
      }
      final builder = BytesBuilder(copy: false);
      final iterator = StreamIterator<Uint8List>(stream);
      try {
        while (true) {
          final left = deadline.difference(DateTime.now());
          if (left <= Duration.zero) {
            cancelToken.cancel('timeout');
            throw TimeoutException('Download timed out');
          }
          if (!await iterator.moveNext().timeout(left)) break;
          final chunk = iterator.current;
          if (builder.length + chunk.length > maxBytes) {
            cancelToken.cancel('tooLarge');
            throw const ffi.PluginBridgeError.packageTooLarge();
          }
          builder.add(chunk);
        }
      } on TimeoutException {
        cancelToken.cancel('timeout');
        rethrow;
      } finally {
        await iterator.cancel();
      }
      return (bytes: builder.takeBytes(), finalUri: current);
    }
    throw const FormatException('Too many redirects');
  }

  static Future<void> _abortResponseStream(ResponseBody? body) async {
    final stream = body?.stream;
    if (stream == null) return;
    try {
      final sub = stream.listen((_) {}, onError: (_) {});
      await sub.cancel().timeout(const Duration(seconds: 2), onTimeout: () {});
    } catch (_) {}
  }

  static const _isolateDecodeThresholdChars = 32 * 1024;

  static Future<Map<String, Object?>> _decodeJsonObject(String raw) async {
    Object? decoded;
    if (raw.length >= _isolateDecodeThresholdChars) {
      decoded = await Isolate.run<Object?>(() => jsonDecode(raw));
    } else {
      decoded = jsonDecode(raw);
    }
    if (decoded is String) {
      decoded = decoded.length >= _isolateDecodeThresholdChars
          ? await Isolate.run<Object?>(() => jsonDecode(decoded! as String))
          : jsonDecode(decoded);
    }
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Expected JSON object from plugin UI');
    }
    return decoded;
  }

  /// Invokes a plugin's declarative native UI function (`sbm:app/ui.card`).
  /// The Rust FFI layer already validates bounds inline in a single hop,
  /// avoiding a redundant second FFI roundtrip.
  Future<PluginUiNode> invokeUi({
    required ProviderContainer container,
    required String pluginId,
    required String method,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
  }) async {
    final raw = await invoke(
      container: container,
      pluginId: pluginId,
      kind: ffi.PluginExportKind.ui,
      method: method,
      args: args,
      serverId: serverId,
      locale: locale,
      sudoPrompt: sudoPrompt,
    );
    return PluginUiNode.fromMap(await _decodeJsonObject(raw));
  }

  /// Invokes a reactive plugin's `ui.spec` export once on mount or hot reload.
  Future<PluginUiSpec> invokeUiSpec({
    required ProviderContainer container,
    required String pluginId,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
  }) async {
    final raw = await invoke(
      container: container,
      pluginId: pluginId,
      kind: ffi.PluginExportKind.ui,
      method: 'spec',
      args: args,
      serverId: serverId,
      locale: locale,
      sudoPrompt: sudoPrompt,
    );
    return PluginUiSpec.fromMap(await _decodeJsonObject(raw));
  }

  /// Invokes a reactive plugin's `ui.action` export and returns the sparse
  /// state patch + host side effects (offloading large >32 KiB payloads to an
  /// isolate so 120Hz scrolling stays jitter-free).
  Future<PluginUiActionResult> invokeUiAction({
    required ProviderContainer container,
    required String pluginId,
    required Map<String, Object?> args,
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
  }) async {
    final raw = await invoke(
      container: container,
      pluginId: pluginId,
      kind: ffi.PluginExportKind.ui,
      method: 'action',
      args: args,
      serverId: serverId,
      locale: locale,
      sudoPrompt: sudoPrompt,
    );
    return PluginUiActionResult.fromMap(await _decodeJsonObject(raw));
  }

  /// Starts a streaming `jobs.<method>` execution with cooperative cancellation
  /// and real-time line output from `job.line`, `job.run`, and `job.run_root`.
  ///
  /// The caller must call `cancel.dispose()` (or rely on the returned future
  /// completing, which does not auto-dispose until the handle is no longer needed).
  ({PluginCancelHandle cancel, Future<String> result}) startJob({
    required ProviderContainer container,
    required String pluginId,
    required String method,
    Map<String, Object?> args = const {},
    String? serverId,
    String? locale,
    PluginSudoPrompt? sudoPrompt,
    PluginJobLineCallback? onLine,
  }) {
    final cancel = _ffi.createCancelHandle();
    final future = () async {
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      if (serverId != null &&
          serverId.isNotEmpty &&
          !isServerAllowed(pluginId, serverId)) {
        final err = ffi.PluginBridgeError.permissionDenied(
          permission: 'server:$serverId',
        );
        diagnostics.recordCall(
          pluginId: pluginId,
          serverId: serverId,
          entryPoint: 'job.$method',
          durationMs: 0,
          errorKind: err.runtimeType.toString(),
        );
        throw err;
      }
      await init();
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      final sw = Stopwatch()..start();
      final hostCalls = <String, int>{};
      String? errorKind;
      try {
        return await _ffi.invokeCancellable(
          ffi.PluginInvokeRequest(
            pluginId: pluginId,
            kind: ffi.PluginExportKind.job,
            method: method,
            argsJson: jsonEncode(args),
            targetId: serverId,
            locale: locale,
          ),
          cancel,
          (call) => handleHostCall(
            container: container,
            pluginId: pluginId,
            serverId: serverId,
            call: call,
            sudoPrompt: sudoPrompt,
            onJobLine: onLine,
            cancel: cancel,
            hostCallCounts: hostCalls,
          ),
        );
      } on ffi.PluginBridgeError catch (e) {
        errorKind = e.runtimeType.toString();
        _emitDevLog(pluginId, 'error', 'job.$method: $e');
        rethrow;
      } catch (e) {
        errorKind = e.runtimeType.toString();
        rethrow;
      } finally {
        sw.stop();
        diagnostics.recordCall(
          pluginId: pluginId,
          serverId: serverId,
          entryPoint: 'job.$method',
          durationMs: sw.elapsedMilliseconds,
          errorKind: errorKind,
          hostCalls: hostCalls,
        );
        _syncMetricRevision(container, serverId);
      }
    }();
    return (cancel: cancel, result: future);
  }

  static String _hostCallCategory(ffi.PluginHostCall call) => switch (call) {
    ffi.PluginHostCall_Log() || ffi.PluginHostCall_JobLine() => 'log',
    ffi.PluginHostCall_StoreGet() ||
    ffi.PluginHostCall_StoreSet() ||
    ffi.PluginHostCall_StoreDelete() ||
    ffi.PluginHostCall_StoreClearBucket() ||
    ffi.PluginHostCall_StoreList() ||
    ffi.PluginHostCall_StoreUsage() => 'store',
    ffi.PluginHostCall_Exec() => 'shell',
    ffi.PluginHostCall_ExecArgv() => 'argv',
    ffi.PluginHostCall_ExecRoot() || ffi.PluginHostCall_ExecRootStdin() => 'root',
    ffi.PluginHostCall_JobRun() || ffi.PluginHostCall_JobRunRoot() => 'job',
    ffi.PluginHostCall_HttpFetch() ||
    ffi.PluginHostCall_CheckServerScope() => 'http',
    ffi.PluginHostCall_ScheduleList() ||
    ffi.PluginHostCall_ScheduleSet() ||
    ffi.PluginHostCall_ScheduleRunNow() => 'schedule',
    ffi.PluginHostCall_SettingGet() => 'settings',
  };

  /// Services a single host capability call from a running Wasm plugin.
  Future<ffi.PluginHostReply> handleHostCall({
    required ProviderContainer container,
    required String pluginId,
    required String? serverId,
    required ffi.PluginHostCall call,
    PluginSudoPrompt? sudoPrompt,
    PluginJobLineCallback? onJobLine,
    PluginCancelHandle? cancel,
    Map<String, int>? hostCallCounts,
  }) async {
    if (hostCallCounts != null) {
      final cat = _hostCallCategory(call);
      hostCallCounts[cat] = (hostCallCounts[cat] ?? 0) + 1;
    }
    // Exec/JobRun/ExecRoot enforce the scope check themselves so denied
    // attempts still land in the command audit ring buffer.
    if (!isServerAllowed(pluginId, serverId) &&
        call is! ffi.PluginHostCall_Log &&
        call is! ffi.PluginHostCall_JobLine &&
        call is! ffi.PluginHostCall_Exec &&
        call is! ffi.PluginHostCall_ExecArgv &&
        call is! ffi.PluginHostCall_ExecRoot &&
        call is! ffi.PluginHostCall_ExecRootStdin &&
        call is! ffi.PluginHostCall_JobRun &&
        call is! ffi.PluginHostCall_JobRunRoot) {
      return ffi.PluginHostReply.permissionDenied(
        detail: 'Plugin $pluginId is not permitted on server $serverId',
      );
    }
    switch (call) {
      case ffi.PluginHostCall_Log(:final level, :final message):
        switch (level) {
          case ffi.PluginLogLevel.debug:
            _log.fine('[$pluginId] $message');
          case ffi.PluginLogLevel.info:
            _log.info('[$pluginId] $message');
          case ffi.PluginLogLevel.warn:
            _log.warning('[$pluginId] $message');
          case ffi.PluginLogLevel.error:
            _log.severe('[$pluginId] $message');
        }
        _emitDevLog(pluginId, level.name, message);
        return const ffi.PluginHostReply.unit();

      case ffi.PluginHostCall_StoreGet(:final bucket, :final key):
        try {
          final val = await store.get(pluginId, bucket, key, scope: serverId);
          return ffi.PluginHostReply.optionalBytes(value: val);
        } on ArgumentError catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e) {
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreSet(
        :final bucket,
        :final key,
        :final value,
        :final ttlSecs,
      ):
        try {
          await store.set(
            pluginId,
            bucket,
            key,
            value,
            ttlSecs: ttlSecs,
            scope: serverId,
          );
          return const ffi.PluginHostReply.unit();
        } on PluginStorageFullException {
          return const ffi.PluginHostReply.resourceExhausted(
            detail: 'storageFull',
          );
        } on ArgumentError catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e) {
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreDelete(:final bucket, :final key):
        try {
          await store.delete(pluginId, bucket, key, scope: serverId);
          return const ffi.PluginHostReply.unit();
        } on ArgumentError catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e) {
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreClearBucket(:final bucket):
        try {
          final removed = await store.clearBucket(
            pluginId,
            bucket,
            scope: serverId,
          );
          return ffi.PluginHostReply.count(value: BigInt.from(removed));
        } on ArgumentError catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e) {
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreList(:final bucket, :final prefix, :final limit):
        try {
          final entries = await store.listEntries(
            pluginId,
            bucket,
            prefix: prefix,
            limit: limit,
            scope: serverId,
          );
          return ffi.PluginHostReply.storeEntries(
            entries: [
              for (final e in entries)
                ffi.PluginStoreEntry(
                  key: e.key,
                  value: e.value,
                  updatedAtMs: BigInt.from(e.updatedAtMs < 0 ? 0 : e.updatedAtMs),
                  expiresAtMs: e.expiresAtMs == null
                      ? null
                      : BigInt.from(e.expiresAtMs! < 0 ? 0 : e.expiresAtMs!),
                ),
            ],
          );
        } on ArgumentError catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e) {
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreUsage():
        try {
          final u = await store.usage(pluginId, scope: serverId);
          return ffi.PluginHostReply.storeUsage(
            usedBytes: BigInt.from(u.usedBytes < 0 ? 0 : u.usedBytes),
            maxBytes: BigInt.from(u.maxBytes < 0 ? 0 : u.maxBytes),
          );
        } on ArgumentError catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e) {
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_SettingGet(:final key, :final secret):
        final Object? value;
        try {
          value = secret
              ? (await PluginSettings.secretsOf(pluginId))[key]
              : PluginSettings.of(pluginId)[key];
        } catch (e, s) {
          // The keychain's own words are of no use to the plugin.
          _log.warning('Reading a setting of $pluginId failed', e, s);
          return const ffi.PluginHostReply.unavailable(detail: 'settings');
        }
        return ffi.PluginHostReply.optionalBytes(
          value: value == null ? null : utf8.encode(jsonEncode(value)),
        );

      case ffi.PluginHostCall_Exec(:final script, :final stdin):
        return _handleExec(
          container,
          serverId,
          script,
          stdin,
          pluginId: pluginId,
          cancel: cancel,
        );

      case ffi.PluginHostCall_ExecArgv(:final argv, :final stdin):
        return _handleExecArgv(
          container,
          serverId,
          argv,
          stdin,
          pluginId: pluginId,
          cancel: cancel,
        );

      case ffi.PluginHostCall_ExecRoot(:final script):
        return _handleExecRoot(
          container,
          serverId,
          script,
          pluginId: pluginId,
          sudoPrompt: sudoPrompt,
          cancel: cancel,
        );

      case ffi.PluginHostCall_ExecRootStdin(:final script, :final stdin):
        return _handleExecRoot(
          container,
          serverId,
          script,
          stdin: stdin,
          pluginId: pluginId,
          sudoPrompt: sudoPrompt,
          cancel: cancel,
        );

      case ffi.PluginHostCall_JobLine(:final text):
        onJobLine?.call(text);
        _emitDevLog(pluginId, 'info', text);
        return const ffi.PluginHostReply.unit();

      case ffi.PluginHostCall_JobRun(:final script):
        return _handleJobRun(
          container,
          serverId,
          script,
          pluginId: pluginId,
          onJobLine: onJobLine,
          cancel: cancel,
        );

      case ffi.PluginHostCall_JobRunRoot(:final script):
        return _handleExecRoot(
          container,
          serverId,
          script,
          pluginId: pluginId,
          sudoPrompt: sudoPrompt,
          exitCodeOnly: true,
          onJobLine: onJobLine,
          cancel: cancel,
        );

      case ffi.PluginHostCall_HttpFetch(
        :final method,
        :final url,
        :final headers,
        :final body,
        :final timeoutSecs,
      ):
        return _handleHttpFetch(
          method,
          url,
          headers,
          body,
          timeoutSecs,
          cancel: cancel,
        );

      case ffi.PluginHostCall_CheckServerScope():
        // The live `isServerAllowed(pluginId, serverId)` check at the top of
        // `handleHostCall` already rejected revoked server scopes.
        return const ffi.PluginHostReply.unit();

      case ffi.PluginHostCall_ScheduleList():
        return _handleSchedule(
          container,
          serverId,
          pluginId,
          cancel: cancel,
          run: (client, cancelToken) =>
              client.pluginSchedules(pluginId, cancelToken: cancelToken),
        );

      case ffi.PluginHostCall_ScheduleSet(:final taskId, :final cadence):
        final cadenceJson = switch (cadence) {
          null => null,
          ffi.PluginScheduleCadence_Weekly(
            :final weekday,
            :final hour,
            :final minute,
          ) =>
            <String, Object?>{
              'every': 'weekly',
              'weekday': weekday,
              'hour': hour,
              'minute': minute,
            },
          ffi.PluginScheduleCadence_Monthly(
            :final day,
            :final hour,
            :final minute,
          ) =>
            <String, Object?>{
              'every': 'monthly',
              'day': day,
              'hour': hour,
              'minute': minute,
            },
        };
        return _handleSchedule(
          container,
          serverId,
          pluginId,
          cancel: cancel,
          run: (client, cancelToken) => client.setPluginSchedule(
            pluginId,
            taskId: taskId,
            cadence: cadenceJson,
            cancelToken: cancelToken,
          ),
        );

      case ffi.PluginHostCall_ScheduleRunNow(:final taskId):
        return _handleSchedule(
          container,
          serverId,
          pluginId,
          cancel: cancel,
          unitReply: true,
          run: (client, cancelToken) => client.runPluginScheduleNow(
            pluginId,
            taskId,
            cancelToken: cancelToken,
          ),
        );
    }
  }

  /// Forwards `sbm:monitor/schedule` calls to a target `MonitorNode`'s persistent
  /// scheduler API (`/api/v1/apps/{id}/schedules*`). Direct SSH targets and the
  /// local device have no persistent background daemon and return
  /// `Unimplemented("schedulesNotSupported")`.
  Future<ffi.PluginHostReply> _handleSchedule(
    ProviderContainer container,
    String? serverId,
    String pluginId, {
    required Future<MonitorPluginScheduleResponse> Function(
      MonitorHttpClient client,
      CancelToken cancelToken,
    )
    run,
    PluginCancelHandle? cancel,
    bool unitReply = false,
  }) async {
    if (cancel?.isCancelled ?? false) {
      return const ffi.PluginHostReply.cancelled();
    }
    if (serverId == null ||
        serverId.isEmpty ||
        serverId == LocalDevice.id) {
      return const ffi.PluginHostReply.unimplemented(
        detail: 'schedulesNotSupported',
      );
    }
    if (!isServerAllowed(pluginId, serverId)) {
      return ffi.PluginHostReply.permissionDenied(
        detail: 'Plugin $pluginId is not permitted on server $serverId',
      );
    }
    final spi = container.read(serversProvider).servers[serverId];
    if (spi == null || SpiRouteQuery.enabledMonitorNodesOf(spi).isEmpty) {
      return const ffi.PluginHostReply.unimplemented(
        detail: 'schedulesNotSupported',
      );
    }
    final serverState = container.read(serverProvider(spi.id));
    final preferNodeId =
        serverState.effectiveTransport == ServerTransport.monitorHttp
        ? serverState.activeRouteNodeId
        : null;

    DialCancel? dialCancel = DialCancel();
    CancelToken? httpCancel = CancelToken();
    var completed = false;
    unawaited(
      cancel?.onCancel.then((_) {
        if (completed) return;
        dialCancel?.cancel();
        final token = httpCancel;
        if (token != null && !token.isCancelled) {
          token.cancel('cancelled');
        }
      }),
    );
    RouteMonitorLease? lease;
    try {
      lease = await RouteDialService.acquireMonitor(
        spi,
        preferNodeId: preferNodeId,
        cancel: dialCancel,
        allowProxyCommandPrompt: false,
      );
      if (cancel?.isCancelled ?? false) {
        return const ffi.PluginHostReply.cancelled();
      }
      final resp = await run(lease.client, httpCancel);
      return mapMonitorScheduleReply(resp, unitReply: unitReply);
    } on DialCancelledException {
      return const ffi.PluginHostReply.cancelled();
    } on MonitorHttpErr catch (e) {
      if (e.type == MonitorHttpErrType.cancelled) {
        return const ffi.PluginHostReply.cancelled();
      }
      if (RouteDialService.isMonitorTransportError(e)) {
        lease?.invalidate();
      }
      if (e.type == MonitorHttpErrType.auth ||
          e.type == MonitorHttpErrType.loginFailed ||
          e.type == MonitorHttpErrType.forbidden ||
          e.type == MonitorHttpErrType.notGranted) {
        return ffi.PluginHostReply.permissionDenied(
          detail: e.message ?? e.type.name,
        );
      }
      return ffi.PluginHostReply.unavailable(detail: e.message ?? e.type.name);
    } catch (e) {
      if (RouteDialService.isMonitorTransportError(e)) {
        lease?.invalidate();
      }
      return ffi.PluginHostReply.unavailable(detail: e.toString());
    } finally {
      completed = true;
      dialCancel = null;
      httpCancel = null;
      lease?.release();
    }
  }

  /// Maps Monitor's `/api/v1/apps/{id}/schedules*` HTTP response into the
  /// corresponding [`ffi.PluginHostReply`], preserving structured error codes.
  static ffi.PluginHostReply mapMonitorScheduleReply(
    MonitorPluginScheduleResponse resp, {
    bool unitReply = false,
  }) {
    if (resp.isOk) {
      return unitReply
          ? const ffi.PluginHostReply.unit()
          : ffi.PluginHostReply.text(value: jsonEncode(resp.schedules));
    }
    final detail = (resp.message != null && resp.message!.isNotEmpty)
        ? resp.message!
        : (resp.error ?? 'http_${resp.statusCode}');
    if (resp.statusCode >= 300 && resp.statusCode < 400) {
      return ffi.PluginHostReply.unavailable(detail: detail);
    }
    switch (resp.statusCode) {
      case 400:
        return ffi.PluginHostReply.invalidArgument(detail: detail);
      case 403:
        return ffi.PluginHostReply.permissionDenied(detail: detail);
      case 404:
      case 501:
        return const ffi.PluginHostReply.unimplemented(
          detail: 'schedulesNotSupported',
        );
      case 409:
        return ffi.PluginHostReply.failedPrecondition(detail: detail);
      case 429:
        return ffi.PluginHostReply.resourceExhausted(detail: detail);
      case 499:
        return const ffi.PluginHostReply.cancelled();
      case 504:
        return const ffi.PluginHostReply.deadlineExceeded();
      case 502:
      case 503:
        return ffi.PluginHostReply.unavailable(detail: detail);
      default:
        return ffi.PluginHostReply.internal(detail: detail);
    }
  }

  static Uint8List _boundedUtf8(String text) {
    final raw = utf8.encode(text);
    if (raw.length <= _maxExecOutputBytes) return raw;
    return Uint8List.sublistView(raw, 0, _maxExecOutputBytes);
  }

  /// Runs [script] inside POSIX `sh` across any remote login shell (including
  /// `fish`, where backslashes inside single quotes are escape characters):
  /// - On iOS local `IulExec` (which forbids `entry != null`): invokes `exec.run` directly.
  /// - Explicit [stdinText] (including empty `""` from `Some(b"")`): passes
  ///   base64-encoded [script] as `$1` (or on line 1 of stdin when encoded
  ///   length exceeds 65536 bytes to stay under `exec_session::wrap`'s argv
  ///   limit) so inner POSIX `sh` preserves remaining stdin verbatim and stays
  ///   single-line for `fish`/`csh`/`tcsh` login shells.
  /// - No stdin (`stdinText == null`): streams [script] via `entry: 'sh'`.
  static Future<ExecResult> _runPosixSh(
    CommandExec exec,
    String script, {
    String? stdinText,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) {
    if (Platform.isIOS && exec is LocalExec) {
      return exec.run(
        script,
        stdin: stdinText,
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    if (stdinText == null) {
      return exec.run(
        script,
        entry: 'sh',
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    final b64 = base64Encode(utf8.encode(script));
    if (b64.length > 65536) {
      return exec.run(
        'sh -c \'IFS= read -r _sbm_b && _sbm_s=\$(printf %s "\$_sbm_b" | base64 -d) && unset _sbm_b && eval "\$_sbm_s"\'',
        stdin: '$b64\n$stdinText',
        onStdout: onStdout,
        onStderr: onStderr,
        cancel: cancel,
      );
    }
    return exec.run(
      'sh -c \'eval "\$(printf %s "\$1" | base64 -d)"\' _ $b64',
      stdin: stdinText,
      onStdout: onStdout,
      onStderr: onStderr,
      cancel: cancel,
    );
  }

  /// Resolves the target [CommandExec] and optional server metadata shared by
  /// `_handleExec`, `_handleJobRun`, and `_handleExecRoot`.
  Future<
    ({
      CommandExec? exec,
      Spi? spi,
      ServerNotifier? notifier,
      bool isRoot,
      String? label,
      ffi.PluginHostReply? error,
    })
  >
  _resolveExecTarget(
    ProviderContainer container,
    String? serverId, {
    String? pluginId,
    PluginCancelHandle? cancel,
    bool forRoot = false,
  }) async {
    if (cancel?.isCancelled ?? false) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        label: null,
        error: const ffi.PluginHostReply.cancelled(),
      );
    }
    if (serverId == null || serverId.isEmpty) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        label: null,
        error: const ffi.PluginHostReply.unavailable(
          detail: 'No target server selected',
        ),
      );
    }
    if (pluginId != null && !isServerAllowed(pluginId, serverId)) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        label: null,
        error: ffi.PluginHostReply.permissionDenied(
          detail: 'Plugin $pluginId is not permitted on server $serverId',
        ),
      );
    }
    if (serverId == LocalDevice.id) {
      if (forRoot && Platform.isIOS) {
        return (
          exec: null,
          spi: null,
          notifier: null,
          isRoot: false,
          label: null,
          error: const ffi.PluginHostReply.unavailable(
            detail: 'Root execution is not available on iOS local device',
          ),
        );
      }
      final local = LocalExec.forThisDevice();
      if (local == null || !LocalDevice.isOffered) {
        return (
          exec: null,
          spi: null,
          notifier: null,
          isRoot: false,
          label: null,
          error: const ffi.PluginHostReply.unavailable(
            detail: 'Local device shell unavailable',
          ),
        );
      }
      return (
        exec: local,
        spi: null,
        notifier: null,
        isRoot: false,
        label: forRoot ? Platform.localHostname : null,
        error: null,
      );
    }

    final servers = container.read(serversProvider).servers;
    final spi = servers[serverId];
    if (spi == null) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        label: null,
        error: ffi.PluginHostReply.unavailable(
          detail: 'Server not found: $serverId',
        ),
      );
    }
    if (SpiRouteQuery.isLocalServer(spi) && !LocalDevice.isOffered) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        label: null,
        error: const ffi.PluginHostReply.unavailable(
          detail: 'Local server execution disabled',
        ),
      );
    }
    final notifier = container.read(serverProvider(spi.id).notifier);
    final exec = await notifier.ensureUnattendedExec();
    if (cancel?.isCancelled ?? false) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        label: null,
        error: const ffi.PluginHostReply.cancelled(),
      );
    }
    if (!notifier.isExecCurrent(exec, spi)) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        label: null,
        error: const ffi.PluginHostReply.unavailable(
          detail: 'Server configuration changed while connecting',
        ),
      );
    }
    return (
      exec: exec,
      spi: spi,
      notifier: notifier,
      isRoot: forRoot && SpiRouteQuery.isRootUserOf(spi),
      label: forRoot ? (SpiRouteQuery.primarySshUserOf(spi) ?? spi.name) : null,
      error: null,
    );
  }

  static ffi.PluginHostReply _mapExecException(Object e) => switch (e) {
    SshInteractionRequired() => const ffi.PluginHostReply.permissionDenied(
      detail: 'Interactive SSH confirmation required; connect to server first',
    ),
    ServerChangedConcurrently() => const ffi.PluginHostReply.unavailable(
      detail: 'Server changed concurrently',
    ),
    MonitorHttpErr(:final type) => ffi.PluginHostReply.unavailable(
      detail: type.name,
    ),
    _ => ffi.PluginHostReply.internal(detail: e.toString()),
  };

  static String _shellQuoteUnix(String s) =>
      "'${s.replaceAll("'", "'\\''")}'";

  /// The `sh` command replacing the shell with [argv].
  ///
  /// No `--` after `exec`: dash (`sh` on Debian and Ubuntu) takes it for the
  /// program's name. [_handleExecArgv] refuses a program starting with `-`.
  @visibleForTesting
  static String argvCommand(List<String> argv) =>
      'exec ${argv.map(_shellQuoteUnix).join(' ')}';

  Future<ffi.PluginHostReply> _handleExecArgv(
    ProviderContainer container,
    String? serverId,
    List<String> argv,
    Uint8List? stdin, {
    String? pluginId,
    PluginCancelHandle? cancel,
  }) async {
    if (argv.isEmpty ||
        argv.first.startsWith('-') ||
        argv.any((a) => a.contains('\x00'))) {
      return const ffi.PluginHostReply.invalidArgument(detail: 'Invalid argv');
    }
    return _handleExec(
      container,
      serverId,
      argvCommand(argv),
      stdin,
      pluginId: pluginId,
      cancel: cancel,
      auditKind: 'argv',
    );
  }

  Future<ffi.PluginHostReply> _handleExec(
    ProviderContainer container,
    String? serverId,
    String script,
    Uint8List? stdin, {
    String? pluginId,
    PluginCancelHandle? cancel,
    String auditKind = 'shell',
  }) async {
    String? stdinText;
    if (stdin != null) {
      try {
        // Match Monitor's contract: stdin must be valid UTF-8, preserving empty `Some(b"")`.
        stdinText = utf8.decode(stdin, allowMalformed: false);
      } on FormatException {
        return const ffi.PluginHostReply.invalidArgument(
          detail: 'stdin must be valid UTF-8',
        );
      }
    }
    final sw = Stopwatch()..start();
    int? exitCode;
    String? errorKind;
    try {
      final target = await _resolveExecTarget(
        container,
        serverId,
        pluginId: pluginId,
        cancel: cancel,
      );
      if (target.error case final err?) {
        errorKind = err.runtimeType.toString();
        return err;
      }
      final res = await _runPosixSh(
        target.exec!,
        script,
        stdinText: stdinText,
        cancel: cancel?.onCancel,
      );
      exitCode = res.exitCode ?? -1;
      return ffi.PluginHostReply.exec(
        status: exitCode,
        stdout: _boundedUtf8(res.stdout),
        stderr: _boundedUtf8(res.stderr),
      );
    } catch (e) {
      final mapped = _mapExecException(e);
      errorKind = mapped.runtimeType.toString();
      return mapped;
    } finally {
      sw.stop();
      if (pluginId != null && serverId != null) {
        diagnostics.recordExec(
          pluginId: pluginId,
          serverId: serverId,
          kind: auditKind,
          command: script,
          durationMs: sw.elapsedMilliseconds,
          exitCode: exitCode,
          errorKind: errorKind,
        );
      }
    }
  }

  Future<ffi.PluginHostReply> _handleJobRun(
    ProviderContainer container,
    String? serverId,
    String script, {
    String? pluginId,
    PluginJobLineCallback? onJobLine,
    PluginCancelHandle? cancel,
  }) async {
    final sw = Stopwatch()..start();
    int? exitCode;
    String? errorKind;
    try {
      final target = await _resolveExecTarget(
        container,
        serverId,
        pluginId: pluginId,
        cancel: cancel,
      );
      if (target.error case final err?) {
        errorKind = err.runtimeType.toString();
        return err;
      }
      final exec = target.exec!;
      onJobLine?.call('# $script');
      final outEmitter = onJobLine != null ? _StreamLineEmitter(onJobLine) : null;
      final errEmitter = onJobLine != null ? _StreamLineEmitter(onJobLine) : null;
      if (exec is CommandByteExec && !(Platform.isIOS && exec is LocalExec)) {
        exitCode = await PrivilegedExec.streamSession(
          exec,
          'sh',
          stdin: '$script\n',
          onStdout: outEmitter?.add,
          onStderr: errEmitter?.add,
          cancel: cancel?.onCancel,
        );
      } else {
        final res = await _runPosixSh(
          exec,
          script,
          onStdout: outEmitter?.add,
          onStderr: errEmitter?.add,
          cancel: cancel?.onCancel,
        );
        exitCode = res.exitCode;
      }
      outEmitter?.flush();
      errEmitter?.flush();
      return ffi.PluginHostReply.exitCode(status: exitCode ?? -1);
    } catch (e) {
      final mapped = _mapExecException(e);
      errorKind = mapped.runtimeType.toString();
      return mapped;
    } finally {
      sw.stop();
      if (pluginId != null && serverId != null) {
        diagnostics.recordExec(
          pluginId: pluginId,
          serverId: serverId,
          kind: 'job',
          command: script,
          durationMs: sw.elapsedMilliseconds,
          exitCode: exitCode,
          errorKind: errorKind,
        );
      }
    }
  }

  /// Executes [script] as root via [PrivilegedExec].
  ///
  /// Sudo credentials are verified up front with a harmless `true` probe so
  /// untrusted plugin stderr can never trigger double root execution or wipe
  /// the user's cached sudo password. Non-interactive calls (`sudoPrompt == null`)
  /// only use session-typed passwords and never retry saved passwords on failure
  /// (preventing PAM faillock lockouts during background polling).
  Future<ffi.PluginHostReply> _handleExecRoot(
    ProviderContainer container,
    String? serverId,
    String script, {
    Uint8List? stdin,
    String? pluginId,
    PluginSudoPrompt? sudoPrompt,
    bool exitCodeOnly = false,
    PluginJobLineCallback? onJobLine,
    PluginCancelHandle? cancel,
  }) async {
    String? stdinText;
    if (stdin != null) {
      try {
        stdinText = utf8.decode(stdin, allowMalformed: false);
      } on FormatException {
        return const ffi.PluginHostReply.invalidArgument(
          detail: 'stdin must be valid UTF-8',
        );
      }
    }
    final sw = Stopwatch()..start();
    int? auditExitCode;
    String? auditErrorKind;
    ffi.PluginHostReply recordAndReturn(ffi.PluginHostReply reply) {
      switch (reply) {
        case ffi.PluginHostReply_Exec(:final status):
        case ffi.PluginHostReply_ExitCode(:final status):
          auditExitCode = status;
        default:
          auditErrorKind = reply.runtimeType.toString();
      }
      return reply;
    }

    try {
      final target = await _resolveExecTarget(
        container,
        serverId,
        pluginId: pluginId,
        cancel: cancel,
        forRoot: true,
      );
      if (target.error case final err?) return recordAndReturn(err);
      final exec = target.exec!;
      final spi = target.spi;
      final serverNotifier = target.notifier;
      final isRoot = target.isRoot;
      final label = target.label;
      final resolvedServerId = serverId!;

      final outEmitter = onJobLine != null ? _StreamLineEmitter(onJobLine) : null;
      final errEmitter = onJobLine != null ? _StreamLineEmitter(onJobLine) : null;

      ffi.PluginHostReply buildReply(ExecResult res) {
        outEmitter?.flush();
        errEmitter?.flush();
        if (exitCodeOnly) {
          return recordAndReturn(
            ffi.PluginHostReply.exitCode(status: res.exitCode ?? -1),
          );
        }
        return recordAndReturn(
          ffi.PluginHostReply.exec(
            status: res.exitCode ?? -1,
            stdout: _boundedUtf8(res.stdout),
            stderr: _boundedUtf8(res.stderr),
          ),
        );
      }

      if (isRoot) {
        if (exitCodeOnly) {
          onJobLine?.call('# $script');
          final code = await PrivilegedExec.streamVerified(
            exec,
            script,
            isRoot: true,
            onStdout: outEmitter?.add,
            onStderr: errEmitter?.add,
            cancel: cancel?.onCancel,
          );
          outEmitter?.flush();
          errEmitter?.flush();
          return recordAndReturn(
            ffi.PluginHostReply.exitCode(status: code ?? -1),
          );
        }
        final res = stdinText != null
            ? await PrivilegedExec.runVerifiedWithStdin(
                exec,
                script,
                isRoot: true,
                stdinText: stdinText,
                onStdout: outEmitter?.add,
                onStderr: errEmitter?.add,
                cancel: cancel?.onCancel,
              )
            : await PrivilegedExec.runVerified(
                exec,
                script,
                isRoot: true,
                onStdout: outEmitter?.add,
                onStderr: errEmitter?.add,
                cancel: cancel?.onCancel,
              );
        return buildReply(res);
      }

      // 1. Verify passwordless or cached sudo with a single side-effect-free `true` probe.
      String? verifiedPassword;
      var authed = false;
      final probeNoPwd = await PrivilegedExec.runVerified(
        exec,
        'true',
        isRoot: false,
        cancel: cancel?.onCancel,
      );
      if (cancel?.isCancelled ?? false) {
        return recordAndReturn(const ffi.PluginHostReply.cancelled());
      }
      if (probeNoPwd.succeeded) {
        authed = true;
      }

      if (!authed) {
        // Non-interactive callers only try session-typed passwords (forgotten on
        // first refusal) so background polls cannot lock accounts with stale saved pwds.
        final candidate = sudoPrompt != null
            ? SudoPassword.known(resolvedServerId)
            : SudoPassword.typed(resolvedServerId);
        if (candidate != null) {
          final probeKnown = await PrivilegedExec.runVerified(
            exec,
            'true',
            isRoot: false,
            password: candidate,
            cancel: cancel?.onCancel,
          );
          if (cancel?.isCancelled ?? false) {
            return recordAndReturn(const ffi.PluginHostReply.cancelled());
          }
          if (probeKnown.succeeded) {
            verifiedPassword = candidate;
            authed = true;
          } else {
            SudoPassword.forget(resolvedServerId);
            if (!probeKnown.sudoRejected) {
              final detail = probeKnown.stderr.trim();
              return recordAndReturn(
                ffi.PluginHostReply.permissionDenied(
                  detail: detail.isEmpty ? 'Sudo unavailable' : detail,
                ),
              );
            }
          }
        }
      }

      if (!authed && sudoPrompt != null) {
        final typed = await sudoPrompt(resolvedServerId, label);
        if (cancel?.isCancelled ?? false) {
          return recordAndReturn(const ffi.PluginHostReply.cancelled());
        }
        if (typed == null || typed.isEmpty) {
          return recordAndReturn(
            const ffi.PluginHostReply.permissionDenied(
              detail: 'Sudo password cancelled',
            ),
          );
        }
        // Re-verify exec is still current after awaiting user input.
        if (spi != null &&
            serverNotifier != null &&
            !serverNotifier.isExecCurrent(exec, spi)) {
          return recordAndReturn(
            const ffi.PluginHostReply.unavailable(
              detail: 'Server configuration changed while prompting for sudo',
            ),
          );
        }
        final probeTyped = await PrivilegedExec.runVerified(
          exec,
          'true',
          isRoot: false,
          password: typed,
          cancel: cancel?.onCancel,
        );
        if (cancel?.isCancelled ?? false) {
          return recordAndReturn(const ffi.PluginHostReply.cancelled());
        }
        if (probeTyped.succeeded) {
          verifiedPassword = typed;
          authed = true;
        } else {
          SudoPassword.forget(resolvedServerId);
          if (!probeTyped.sudoRejected) {
            final detail = probeTyped.stderr.trim();
            return recordAndReturn(
              ffi.PluginHostReply.permissionDenied(
                detail: detail.isEmpty ? 'Sudo unavailable' : detail,
              ),
            );
          }
        }
      }

      if (!authed) {
        return recordAndReturn(
          const ffi.PluginHostReply.permissionDenied(
            detail: 'Sudo authentication required or rejected',
          ),
        );
      }

      // 2. Run the actual plugin script exactly once with the verified auth.
      if (exitCodeOnly) {
        onJobLine?.call('# $script');
        final code = await PrivilegedExec.streamVerified(
          exec,
          script,
          isRoot: false,
          password: verifiedPassword,
          onStdout: outEmitter?.add,
          onStderr: errEmitter?.add,
          cancel: cancel?.onCancel,
        );
        outEmitter?.flush();
        errEmitter?.flush();
        return recordAndReturn(
          ffi.PluginHostReply.exitCode(status: code ?? -1),
        );
      }
      final res = stdinText != null
          ? await PrivilegedExec.runVerifiedWithStdin(
              exec,
              script,
              isRoot: false,
              stdinText: stdinText,
              password: verifiedPassword,
              onStdout: outEmitter?.add,
              onStderr: errEmitter?.add,
              cancel: cancel?.onCancel,
            )
          : await PrivilegedExec.runVerified(
              exec,
              script,
              isRoot: false,
              password: verifiedPassword,
              onStdout: outEmitter?.add,
              onStderr: errEmitter?.add,
              cancel: cancel?.onCancel,
            );
      return buildReply(res);
    } catch (e) {
      return recordAndReturn(_mapExecException(e));
    } finally {
      sw.stop();
      if (pluginId != null && serverId != null) {
        diagnostics.recordExec(
          pluginId: pluginId,
          serverId: serverId,
          kind: exitCodeOnly ? 'job_root' : 'root',
          command: script,
          durationMs: sw.elapsedMilliseconds,
          exitCode: auditExitCode,
          errorKind: auditErrorKind,
        );
      }
    }
  }

  Future<ffi.PluginHostReply> _handleHttpFetch(
    String method,
    String url,
    List<(String, String)> headers,
    Uint8List? body,
    int timeoutSecs, {
    PluginCancelHandle? cancel,
  }) async {
    if (cancel?.isCancelled == true) {
      return const ffi.PluginHostReply.cancelled();
    }
    final normalizedMethod = method.trim().toUpperCase();
    if (!_allowedHttpMethods.contains(normalizedMethod)) {
      return const ffi.PluginHostReply.permissionDenied(
        detail: 'Unsupported HTTP method',
      );
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return const ffi.PluginHostReply.invalidArgument(detail: 'Invalid URL');
    }
    if (!PluginHttpPolicy().checkUri(uri)) {
      return const ffi.PluginHostReply.permissionDenied(
        detail: 'Blocked by SSRF policy',
      );
    }
    final headerMap = <String, List<String>>{};
    for (final (k, v) in headers) {
      if (!_httpHeaderTokenRe.hasMatch(k)) {
        return const ffi.PluginHostReply.invalidArgument(
          detail: 'Invalid HTTP header name',
        );
      }
      if (_forbiddenHttpHeaders.contains(k.toLowerCase())) {
        return ffi.PluginHostReply.permissionDenied(
          detail: 'Forbidden HTTP header: $k',
        );
      }
      if (v.codeUnits.any((c) => (c < 0x20 && c != 0x09) || c == 0x7f)) {
        return const ffi.PluginHostReply.invalidArgument(
          detail: 'Invalid HTTP header value',
        );
      }
      headerMap.putIfAbsent(k, () => <String>[]).add(v);
    }
    final clampedSecs = timeoutSecs <= 0
        ? _defaultHttpTimeoutSecs
        : timeoutSecs.clamp(1, _maxHttpTimeoutSecs);
    final timeout = Duration(seconds: clampedSecs);
    final deadline = DateTime.now().add(timeout);
    final cancelToken = CancelToken();
    if (cancel != null) {
      unawaited(cancel.onCancel.then((_) {
        if (!cancelToken.isCancelled) cancelToken.cancel('cancelled');
      }));
    }
    try {
      final resp = await _pluginHttpDio
          .request<ResponseBody>(
            url,
            data: body,
            cancelToken: cancelToken,
            options: Options(
              method: normalizedMethod,
              headers: headerMap,
              responseType: ResponseType.stream,
              followRedirects: false,
              validateStatus: (_) => true,
              sendTimeout: timeout,
              receiveTimeout: timeout,
            ),
          )
          .timeout(timeout);
      if (cancel?.isCancelled == true) {
        cancelToken.cancel('cancelled');
        await _abortResponseStream(resp.data);
        return const ffi.PluginHostReply.cancelled();
      }
      final status = resp.statusCode ?? 0;
      final bodyless =
          normalizedMethod == 'HEAD' ||
          (status >= 100 && status < 200) ||
          status == 204 ||
          status == 304;
      final rawContentLength = resp.headers.value(Headers.contentLengthHeader);
      final parsedLength =
          rawContentLength == null ? null : int.tryParse(rawContentLength.trim());
      if (!bodyless && parsedLength != null && parsedLength > _maxHttpBodyBytes) {
        cancelToken.cancel('tooLarge');
        await _abortResponseStream(resp.data);
        return const ffi.PluginHostReply.unavailable(detail: 'tooLarge');
      }
      final stream = resp.data?.stream;
      if (stream == null) {
        return ffi.PluginHostReply.httpResponse(
          status: resp.statusCode ?? 0,
          body: Uint8List(0),
        );
      }
      final builder = BytesBuilder(copy: false);
      final iterator = StreamIterator<Uint8List>(stream);
      try {
        while (true) {
          if (cancel?.isCancelled == true) {
            cancelToken.cancel('cancelled');
            return const ffi.PluginHostReply.cancelled();
          }
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) {
            cancelToken.cancel('timeout');
            return const ffi.PluginHostReply.deadlineExceeded();
          }
          if (!await iterator.moveNext().timeout(remaining)) break;
          final chunk = iterator.current;
          if (builder.length + chunk.length > _maxHttpBodyBytes) {
            cancelToken.cancel('tooLarge');
            return const ffi.PluginHostReply.unavailable(detail: 'tooLarge');
          }
          builder.add(chunk);
        }
      } finally {
        await iterator.cancel();
      }
      return ffi.PluginHostReply.httpResponse(
        status: resp.statusCode ?? 0,
        body: builder.takeBytes(),
      );
    } on TimeoutException {
      cancelToken.cancel('timeout');
      return const ffi.PluginHostReply.deadlineExceeded();
    } on DioException catch (e) {
      if (cancel?.isCancelled == true || e.type == DioExceptionType.cancel) {
        return const ffi.PluginHostReply.cancelled();
      }
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        return const ffi.PluginHostReply.deadlineExceeded();
      }
      return ffi.PluginHostReply.unavailable(detail: e.type.name);
    } catch (e) {
      if (cancel?.isCancelled == true) {
        return const ffi.PluginHostReply.cancelled();
      }
      return ffi.PluginHostReply.internal(detail: e.toString());
    }
  }
}
