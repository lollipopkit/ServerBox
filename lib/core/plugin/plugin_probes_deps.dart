import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/plugin/plugin_capability_bridge.dart';
import 'package:server_box/core/plugin/plugin_diagnostics.dart';
import 'package:server_box/core/plugin/plugin_ffi_adapter.dart';
import 'package:server_box/core/ssh/exec.dart';
import 'package:server_box/data/model/plugin/deps.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Runs scheduled declarative plugin probes (SSH and local) and host-mediated
/// dependency probing/planning/installation without depending on [PluginService].
final class PluginProbesDepsRunner {
  static const _probeBatchTimeout = Duration(seconds: 30);
  static final _defaultLog = Logger('Plugin');

  final PluginFfiAdapter _ffi;
  final PluginDiagnostics _diagnostics;
  final PluginCapabilityBridge _capabilities;
  final bool Function() _isInitialized;
  final Future<void> Function() _ensureInit;
  final bool Function(String pluginId, String? serverId) _isServerAllowed;
  final bool Function() _isLocalOffered;
  final List<String> Function(String? serverId) _deniedPluginsFor;
  final String? Function(ProviderContainer container, String? serverId)
  _residentScopeFor;
  final void Function(ProviderContainer container, String? serverId)
  _syncMetricRevision;
  final Logger _log;

  final Map<String, int> _focusedProbeTargets = <String, int>{};
  final Map<String, int> _probeTargetEpochs = <String, int>{};
  final Set<String> _probesInFlight = <String>{};
  final Map<(String, String, String?, String), PluginDepCheckReport>
  _depsCache = <(String, String, String?, String), PluginDepCheckReport>{};
  int _depsCacheGen = 0;
  int _depsReqSeq = 0;
  final Map<(String, String, String?, String), int> _depsLatestReq = {};

  PluginProbesDepsRunner({
    required this._ffi,
    required this._diagnostics,
    required this._capabilities,
    required this._isInitialized,
    required this._ensureInit,
    required this._isServerAllowed,
    required this._isLocalOffered,
    required this._deniedPluginsFor,
    required this._residentScopeFor,
    required this._syncMetricRevision,
    Logger? log,
  }) : _log = log ?? _defaultLog;

  void clearCache() {
    _depsCache.clear();
    _depsLatestReq.clear();
    _depsCacheGen++;
  }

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
    if (!_isInitialized() || _probesInFlight.contains(serverId)) return;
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
          maxBytes: PluginCapabilityBridge.maxExecOutputBytes,
        );
      } else {
        final res = await PluginCapabilityBridge.runPosixSh(
          exec,
          batch.script(),
          cancel: cancel.future,
        );
        rawStdout = PluginCapabilityBridge.boundedUtf8(res.stdout);
      }
      if ((_probeTargetEpochs[serverId] ?? 0) != startEpoch) return;
      final parseDenied = _deniedPluginsFor(serverId);
      final summary = await _ffi.completeSshProbes(
        batch: batch,
        stdout: rawStdout,
        targetId: serverId,
        excludedPlugins: parseDenied.isEmpty ? null : parseDenied,
        hostCall: (pluginId, call) => _capabilities.handleHostCall(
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
    if (!_isLocalOffered() ||
        !_isInitialized() ||
        _probesInFlight.contains(serverId)) {
      return;
    }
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
        hostCall: (pluginId, call) => _capabilities.handleHostCall(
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
        _diagnostics.recordCall(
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
      _diagnostics.recordCall(
        pluginId: pluginId,
        serverId: serverId,
        entryPoint: entryPoint,
        durationMs: durationMs,
      );
    }
    for (final pluginId in summary.failedPlugins) {
      _diagnostics.recordCall(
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
    invalidateDependenciesCache(serverId: serverId);
    if (clearFocus) {
      _focusedProbeTargets.remove(serverId);
    }
    if (!_isInitialized()) return;
    await _ffi.removeProbeTarget(serverId);
  }

  /// Drops cached dependency probe results matching [pluginId] and/or [serverId].
  void invalidateDependenciesCache({String? pluginId, String? serverId}) {
    _depsCacheGen++;
    bool matches((String, String, String?, String) k) =>
        (pluginId == null || k.$1 == pluginId) &&
        (serverId == null || k.$2 == serverId);
    _depsCache.removeWhere((k, _) => matches(k));
    _depsLatestReq.removeWhere((k, _) => matches(k));
  }

  /// Probes server-side CLI dependencies declared in [pluginId]'s manifest
  /// using a single non-root host command. Returns `null` when the plugin
  /// declares no dependencies or when a non-interactive probe cannot parse
  /// (e.g. non-POSIX Windows target) and [throwOnError] is false.
  Future<PluginDepCheckReport?> checkDependencies({
    required ProviderContainer container,
    required String pluginId,
    required String? serverId,
    required String locale,
    bool forceRefresh = false,
    bool throwOnError = false,
  }) async {
    if (serverId == null || serverId.isEmpty) return null;
    if (!_isServerAllowed(pluginId, serverId)) {
      if (throwOnError) {
        throw ffi.PluginBridgeError.permissionDenied(
          permission: 'server:$serverId',
        );
      }
      return null;
    }
    try {
      await _ensureInit();
    } on ffi.PluginBridgeError {
      if (throwOnError) rethrow;
      return null;
    }
    final scope = _residentScopeFor(container, serverId);
    final cacheKey = (pluginId, serverId, scope, locale);
    if (!forceRefresh) {
      final cached = _depsCache[cacheKey];
      if (cached != null) return cached;
    }
    final probeGen = _depsCacheGen;
    final reqToken = ++_depsReqSeq;
    _depsLatestReq[cacheKey] = reqToken;
    try {
      final String? script;
      try {
        script = await _ffi.depsProbeScript(pluginId);
      } on ffi.PluginBridgeError {
        if (throwOnError) rethrow;
        return null;
      }
      if (script == null || script.isEmpty) return null;
      if (_residentScopeFor(container, serverId) != scope) {
        if (throwOnError) {
          throw const ffi.PluginBridgeError.appError(
            code: PluginCapabilityBridge.targetChangedErrorCode,
            message: '',
          );
        }
        return null;
      }

      final reply = await _capabilities.handleExec(
        container,
        serverId,
        script,
        null,
        pluginId: pluginId,
        auditKind: 'deps-probe',
        expectedTargetIdentity: scope,
      );
      if (_residentScopeFor(container, serverId) != scope) {
        if (throwOnError) {
          throw const ffi.PluginBridgeError.appError(
            code: PluginCapabilityBridge.targetChangedErrorCode,
            message: '',
          );
        }
        return null;
      }
      switch (reply) {
        case ffi.PluginHostReply_Exec(:final stdout):
          final text = utf8.decode(stdout, allowMalformed: true);
          try {
            final jsonStr = await _ffi.depsParseProbe(pluginId, text, locale);
            if (_residentScopeFor(container, serverId) != scope) {
              if (throwOnError) {
                throw const ffi.PluginBridgeError.appError(
                  code: PluginCapabilityBridge.targetChangedErrorCode,
                  message: '',
                );
              }
              return null;
            }
            final report = PluginDepCheckReport.parseJson(
              jsonStr,
              targetIdentity: scope,
            );
            // Only cache if no invalidation (install, reload, server edit),
            // no newer probe for the same key, and no target route change
            // occurred while this probe was in flight.
            if (_depsCacheGen == probeGen &&
                _depsLatestReq[cacheKey] == reqToken &&
                _residentScopeFor(container, serverId) == scope) {
              _depsCache.removeWhere(
                (k, _) =>
                    k.$1 == pluginId &&
                    k.$2 == serverId &&
                    k.$4 == locale &&
                    k.$3 != scope,
              );
              _depsCache[cacheKey] = report;
            }
            return report;
          } on ffi.PluginBridgeError {
            if (throwOnError) rethrow;
            return null;
          } on FormatException catch (e) {
            if (throwOnError) {
              throw ffi.PluginBridgeError.appError(
                code: 'invalid_response',
                message: e.message,
              );
            }
            return null;
          }
        case ffi.PluginHostReply_FailedPrecondition(
              detail: PluginCapabilityBridge.targetChangedPreconditionDetail,
            ):
          if (throwOnError) {
            throw const ffi.PluginBridgeError.appError(
              code: PluginCapabilityBridge.targetChangedErrorCode,
              message: '',
            );
          }
          return null;
        case ffi.PluginHostReply_PermissionDenied(:final detail):
          if (throwOnError) {
            throw ffi.PluginBridgeError.permissionDenied(permission: detail);
          }
          return null;
        case ffi.PluginHostReply_Cancelled():
          if (throwOnError) throw const ffi.PluginBridgeError.cancelled();
          return null;
        case ffi.PluginHostReply_Unavailable(:final detail):
        case ffi.PluginHostReply_Internal(:final detail):
        case ffi.PluginHostReply_InvalidArgument(:final detail):
        case ffi.PluginHostReply_FailedPrecondition(:final detail):
        case ffi.PluginHostReply_ResourceExhausted(:final detail):
        case ffi.PluginHostReply_Unimplemented(:final detail):
          if (throwOnError) {
            throw ffi.PluginBridgeError.appError(
              code: 'unavailable',
              message: detail,
            );
          }
          return null;
        case ffi.PluginHostReply_DeadlineExceeded():
          if (throwOnError) throw const ffi.PluginBridgeError.deadlineExceeded();
          return null;
        default:
          if (throwOnError) {
            throw const ffi.PluginBridgeError.appError(
              code: 'unavailable',
              message: 'Unexpected host reply',
            );
          }
          return null;
      }
    } finally {
      if (_depsLatestReq[cacheKey] == reqToken) {
        _depsLatestReq.remove(cacheKey);
      }
    }
  }

  /// Plans a validated install command (and optional root script) for
  /// [selectedTools] via `sbm_app_runtime::deps`.
  Future<PluginDepInstallPlan> planDependencyInstall({
    required String pluginId,
    required PluginDepCheckReport report,
    required List<String> selectedTools,
    bool requireAuto = false,
    BigInt? expectedGeneration,
  }) async {
    await _ensureInit();
    final jsonStr = await _ffi.depsPlanInstall(
      pluginId,
      report.rawJson,
      selectedTools,
      requireAuto: requireAuto,
      expectedGeneration: expectedGeneration,
    );
    return PluginDepInstallPlan.parseJson(jsonStr);
  }

  /// Executes a host-mediated, manifest-validated package installation as root
  /// with live streamed stdout/stderr lines and cooperative cancellation.
  ///
  /// The plugin itself never holds `root` permission and never sees sudo
  /// credentials; every package name is re-verified in Rust against the loaded
  /// manifest before running.
  ({PluginCancelHandle cancel, Future<int> exitCode}) startInstallDependencies({
    required ProviderContainer container,
    required String pluginId,
    required String? serverId,
    required PluginDepCheckReport report,
    required List<String> selectedTools,
    BigInt? expectedGeneration,
    String? expectedTargetIdentity,
    PluginSudoPrompt? sudoPrompt,
    PluginJobLineCallback? onLine,
  }) {
    final cancel = LocalPluginCancelHandle();
    final future = () async {
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      if (serverId == null || serverId.isEmpty) {
        throw const ffi.PluginBridgeError.invalidArguments(
          detail: 'No target server selected',
        );
      }
      if (!_isServerAllowed(pluginId, serverId)) {
        throw ffi.PluginBridgeError.permissionDenied(
          permission: 'server:$serverId',
        );
      }
      final expectedIdentity = expectedTargetIdentity ?? report.targetIdentity;
      void verifyTargetUnchanged() {
        if (expectedIdentity == null) {
          if (serverId != LocalDevice.id) {
            throw const ffi.PluginBridgeError.appError(
              code: PluginCapabilityBridge.targetChangedErrorCode,
              message: '',
            );
          }
          return;
        }
        final currentIdentity = _residentScopeFor(container, serverId);
        if (currentIdentity != expectedIdentity) {
          throw const ffi.PluginBridgeError.appError(
            code: PluginCapabilityBridge.targetChangedErrorCode,
            message: '',
          );
        }
      }

      verifyTargetUnchanged();
      final plan = await planDependencyInstall(
        pluginId: pluginId,
        report: report,
        selectedTools: selectedTools,
        requireAuto: true,
        expectedGeneration: expectedGeneration,
      );
      final rootScript = plan.rootScript;
      if (!plan.canAutoInstall || rootScript == null || rootScript.isEmpty) {
        throw const ffi.PluginBridgeError.invalidArguments(
          detail: 'Selected dependencies require manual installation',
        );
      }
      if (cancel.isCancelled) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      verifyTargetUnchanged();
      onLine?.call(
        report.host.isRoot
            ? '# ${plan.displayCommand}'
            : '\$ ${plan.displayCommand}',
      );
      final ffi.PluginHostReply reply;
      try {
        reply = await _capabilities.handleExecRoot(
          container,
          serverId,
          rootScript,
          pluginId: pluginId,
          sudoPrompt: sudoPrompt,
          exitCodeOnly: true,
          emitCommandHeader: false,
          onJobLine: onLine,
          cancel: cancel,
          expectedTargetIdentity: expectedIdentity,
        );
      } finally {
        // Any root execution attempt (including partial failure, cancel, or
        // timeout) may have installed some packages on this host.
        invalidateDependenciesCache(serverId: serverId);
      }
      switch (reply) {
        case ffi.PluginHostReply_ExitCode(:final status):
          return status;
        case ffi.PluginHostReply_FailedPrecondition(
              detail: PluginCapabilityBridge.targetChangedPreconditionDetail,
            ):
          throw const ffi.PluginBridgeError.appError(
            code: PluginCapabilityBridge.targetChangedErrorCode,
            message: '',
          );
        case ffi.PluginHostReply_Cancelled():
          throw const ffi.PluginBridgeError.cancelled();
        case ffi.PluginHostReply_PermissionDenied(:final detail):
          throw ffi.PluginBridgeError.permissionDenied(permission: detail);
        case ffi.PluginHostReply_DeadlineExceeded():
          throw const ffi.PluginBridgeError.deadlineExceeded();
        case ffi.PluginHostReply_Unavailable(:final detail):
        case ffi.PluginHostReply_Internal(:final detail):
        case ffi.PluginHostReply_InvalidArgument(:final detail):
        case ffi.PluginHostReply_FailedPrecondition(:final detail):
        case ffi.PluginHostReply_ResourceExhausted(:final detail):
        case ffi.PluginHostReply_Unimplemented(:final detail):
          throw ffi.PluginBridgeError.appError(
            code: 'install_failed',
            message: detail,
          );
        default:
          throw const ffi.PluginBridgeError.appError(
            code: 'install_failed',
            message: 'Unexpected host reply',
          );
      }
    }();
    return (cancel: cancel, exitCode: future);
  }
}
