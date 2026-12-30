import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart' show SSHError;
import 'package:dio/dio.dart';
import 'package:fl_tty/fl_tty.dart' show LocalExec;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/plugin/plugin_diagnostics.dart';
import 'package:server_box/core/plugin/plugin_ffi_adapter.dart';
import 'package:server_box/core/plugin/plugin_store.dart';
import 'package:server_box/core/route/failures.dart'
    show RouteConfigurationException;
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart'
    show ProxyCommandApprovalRequiredException, ProxyCommandRejectedException;
import 'package:server_box/core/tailscale/errors.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/utils/privileged_exec.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Services host capability calls (`log`, `store`, `exec`, `exec_argv`,
/// `exec_root`, `job.run`, `schedule`) on behalf of running Wasm plugins
/// without depending on [PluginService].
final class PluginCapabilityBridge {
  static const maxExecOutputBytes = 8 * 1024 * 1024;
  static const targetChangedErrorCode = 'target_changed';
  static const targetChangedPreconditionDetail = '__plugin_target_changed__';
  static final _defaultLog = Logger('Plugin');

  final PluginDiagnostics _diagnostics;
  final PluginStore Function() _getStore;
  final bool Function(String pluginId, String? serverId) _isServerAllowed;
  final String? Function(ProviderContainer container, String? serverId)
  _targetIdentityFor;
  final void Function(String pluginId, String level, String message) _emitDevLog;
  final Logger _log;

  PluginCapabilityBridge({
    required this._diagnostics,
    required this._getStore,
    required this._isServerAllowed,
    required this._targetIdentityFor,
    required this._emitDevLog,
    Logger? log,
  }) : _log = log ?? _defaultLog;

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
    String? expectedTargetIdentity,
  }) async {
    if (hostCallCounts != null) {
      final cat = _hostCallCategory(call);
      hostCallCounts[cat] = (hostCallCounts[cat] ?? 0) + 1;
    }
    // Exec/JobRun/ExecRoot enforce the scope check themselves so denied
    // attempts still land in the command audit ring buffer.
    if (!_isServerAllowed(pluginId, serverId) &&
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
          final val = await _getStore().get(
            pluginId,
            bucket,
            key,
            scope: serverId,
          );
          return ffi.PluginHostReply.optionalBytes(value: val);
        } on PluginInvalidArgumentException catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e, s) {
          _log.warning('Plugin store get failed for $pluginId: $e', e, s);
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreSet(
        :final bucket,
        :final key,
        :final value,
        :final ttlSecs,
      ):
        try {
          await _getStore().set(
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
        } on PluginInvalidArgumentException catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e, s) {
          _log.warning('Plugin store set failed for $pluginId: $e', e, s);
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreDelete(:final bucket, :final key):
        try {
          await _getStore().delete(pluginId, bucket, key, scope: serverId);
          return const ffi.PluginHostReply.unit();
        } on PluginInvalidArgumentException catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e, s) {
          _log.warning('Plugin store delete failed for $pluginId: $e', e, s);
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreClearBucket(:final bucket):
        try {
          final removed = await _getStore().clearBucket(
            pluginId,
            bucket,
            scope: serverId,
          );
          return ffi.PluginHostReply.count(value: BigInt.from(removed));
        } on PluginInvalidArgumentException catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e, s) {
          _log.warning(
            'Plugin store clearBucket failed for $pluginId: $e',
            e,
            s,
          );
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreList(:final bucket, :final prefix, :final limit):
        try {
          final entries = await _getStore().listEntries(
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
        } on PluginInvalidArgumentException catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e, s) {
          _log.warning('Plugin store list failed for $pluginId: $e', e, s);
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_StoreUsage():
        try {
          final u = await _getStore().usage(pluginId, scope: serverId);
          return ffi.PluginHostReply.storeUsage(
            usedBytes: BigInt.from(u.usedBytes < 0 ? 0 : u.usedBytes),
            maxBytes: BigInt.from(u.maxBytes < 0 ? 0 : u.maxBytes),
          );
        } on PluginInvalidArgumentException catch (e) {
          return ffi.PluginHostReply.invalidArgument(detail: e.toString());
        } on TimeoutException {
          return const ffi.PluginHostReply.deadlineExceeded();
        } catch (e, s) {
          _log.warning('Plugin store usage failed for $pluginId: $e', e, s);
          return ffi.PluginHostReply.internal(detail: e.toString());
        }

      case ffi.PluginHostCall_Exec(:final script, :final stdin):
        return handleExec(
          container,
          serverId,
          script,
          stdin,
          pluginId: pluginId,
          cancel: cancel,
          expectedTargetIdentity: expectedTargetIdentity,
        );

      case ffi.PluginHostCall_ExecArgv(:final argv, :final stdin):
        return _handleExecArgv(
          container,
          serverId,
          argv,
          stdin,
          pluginId: pluginId,
          cancel: cancel,
          expectedTargetIdentity: expectedTargetIdentity,
        );

      case ffi.PluginHostCall_ExecRoot(:final script):
        return handleExecRoot(
          container,
          serverId,
          script,
          pluginId: pluginId,
          sudoPrompt: sudoPrompt,
          cancel: cancel,
          expectedTargetIdentity: expectedTargetIdentity,
        );

      case ffi.PluginHostCall_ExecRootStdin(:final script, :final stdin):
        return handleExecRoot(
          container,
          serverId,
          script,
          stdin: stdin,
          pluginId: pluginId,
          sudoPrompt: sudoPrompt,
          cancel: cancel,
          expectedTargetIdentity: expectedTargetIdentity,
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
          expectedTargetIdentity: expectedTargetIdentity,
        );

      case ffi.PluginHostCall_JobRunRoot(:final script):
        return handleExecRoot(
          container,
          serverId,
          script,
          pluginId: pluginId,
          sudoPrompt: sudoPrompt,
          exitCodeOnly: true,
          onJobLine: onJobLine,
          cancel: cancel,
          expectedTargetIdentity: expectedTargetIdentity,
        );

      case ffi.PluginHostCall_HttpFetch():
        return const ffi.PluginHostReply.unimplemented(
          detail: 'http_fetch is handled natively in Rust',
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
    if (!_isServerAllowed(pluginId, serverId)) {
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
        options: const RouteDialOptions(allowProxyCommandPrompt: false),
      );
      if (cancel?.isCancelled ?? false) {
        return const ffi.PluginHostReply.cancelled();
      }
      final resp = await run(lease.client, httpCancel);
      return mapMonitorScheduleReply(resp, unitReply: unitReply);
    } on MonitorHttpErr catch (e) {
      if (RouteDialService.isMonitorTransportError(e)) {
        lease?.invalidate();
      }
      return _mapMonitorHttpErr(e);
    } catch (e, s) {
      if (RouteDialService.isMonitorTransportError(e)) {
        lease?.invalidate();
      }
      return mapExecException(e, s, _log, 'schedule($pluginId)');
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

  static Uint8List boundedUtf8(String text) {
    final raw = utf8.encode(text);
    if (raw.length <= maxExecOutputBytes) return raw;
    return Uint8List.sublistView(raw, 0, maxExecOutputBytes);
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
  static Future<ExecResult> runPosixSh(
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
  /// `handleExec`, `_handleJobRun`, and `handleExecRoot`.
  /// Delegates to [PrivilegedExec.resolveIdentity] so plugin, container, and
  /// power flows share the same live OS identity probe and cache.
  static Future<({bool isRoot, String? user})> resolveExecIdentityForRoot(
    CommandExec exec, {
    Spi? spi,
    Future<void>? cancel,
    Duration? probeTimeout,
  }) => PrivilegedExec.resolveIdentity(
    exec,
    spi: spi,
    cancel: cancel,
    probeTimeout: probeTimeout,
  );

  Future<
    ({
      CommandExec? exec,
      Spi? spi,
      ServerNotifier? notifier,
      bool isRoot,
      String? user,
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
        user: null,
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
        user: null,
        label: null,
        error: const ffi.PluginHostReply.unavailable(
          detail: 'No target server selected',
        ),
      );
    }
    if (pluginId != null && !_isServerAllowed(pluginId, serverId)) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        user: null,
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
          user: null,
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
          user: null,
          label: null,
          error: const ffi.PluginHostReply.unavailable(
            detail: 'Local device shell unavailable',
          ),
        );
      }
      if (forRoot) {
        final identity = await resolveExecIdentityForRoot(
          local,
          cancel: cancel?.onCancel,
        );
        if (cancel?.isCancelled ?? false) {
          return (
            exec: null,
            spi: null,
            notifier: null,
            isRoot: false,
            user: null,
            label: null,
            error: const ffi.PluginHostReply.cancelled(),
          );
        }
        return (
          exec: local,
          spi: null,
          notifier: null,
          isRoot: identity.isRoot,
          user: identity.user,
          label: identity.user ?? Platform.localHostname,
          error: null,
        );
      }
      return (
        exec: local,
        spi: null,
        notifier: null,
        isRoot: false,
        user: null,
        label: null,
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
        user: null,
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
        user: null,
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
        user: null,
        label: null,
        error: const ffi.PluginHostReply.cancelled(),
      );
    }
    if (pluginId != null && !_isServerAllowed(pluginId, serverId)) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        user: null,
        label: null,
        error: ffi.PluginHostReply.permissionDenied(
          detail: 'Plugin $pluginId is not permitted on server $serverId',
        ),
      );
    }
    if (!notifier.isExecCurrent(exec, spi)) {
      return (
        exec: null,
        spi: null,
        notifier: null,
        isRoot: false,
        user: null,
        label: null,
        error: const ffi.PluginHostReply.unavailable(
          detail: 'Server configuration changed while connecting',
        ),
      );
    }
    if (forRoot) {
      final identity = await resolveExecIdentityForRoot(
        exec,
        spi: spi,
        cancel: cancel?.onCancel,
      );
      if (cancel?.isCancelled ?? false) {
        return (
          exec: null,
          spi: null,
          notifier: null,
          isRoot: false,
          user: null,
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
          user: null,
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
        isRoot: identity.isRoot,
        user: identity.user,
        label: identity.user ?? spi.name,
        error: null,
      );
    }
    return (
      exec: exec,
      spi: spi,
      notifier: notifier,
      isRoot: false,
      user: null,
      label: null,
      error: null,
    );
  }

  static ffi.PluginHostReply _mapMonitorHttpErr(MonitorHttpErr e) {
    final detail = e.message ?? e.type.name;
    return switch (e.type) {
      MonitorHttpErrType.cancelled => const ffi.PluginHostReply.cancelled(),
      MonitorHttpErrType.auth ||
      MonitorHttpErrType.loginFailed ||
      MonitorHttpErrType.forbidden ||
      MonitorHttpErrType.notGranted ||
      MonitorHttpErrType.reauth ||
      MonitorHttpErrType.relayForbidden ||
      MonitorHttpErrType.sudoRefused => ffi.PluginHostReply.permissionDenied(
        detail: detail,
      ),
      MonitorHttpErrType.badRequest => ffi.PluginHostReply.invalidArgument(
        detail: detail,
      ),
      MonitorHttpErrType.conflict ||
      MonitorHttpErrType.modified => ffi.PluginHostReply.failedPrecondition(
        detail: detail,
      ),
      _ => ffi.PluginHostReply.unavailable(detail: detail),
    };
  }

  /// Translates host capability exceptions uniformly across exec, job, root,
  /// and schedule bridges, logging stack traces on unexpected fallbacks.
  @visibleForTesting
  static ffi.PluginHostReply mapExecException(
    Object e, [
    StackTrace? stackTrace,
    Logger? log,
    String context = 'exec',
  ]) => switch (e) {
    SshInteractionRequired() => const ffi.PluginHostReply.permissionDenied(
      detail: 'Interactive SSH confirmation required; connect to server first',
    ),
    ProxyCommandApprovalRequiredException() ||
    ProxyCommandRejectedException() => ffi.PluginHostReply.permissionDenied(
      detail: e.toString(),
    ),
    ServerChangedConcurrently() => const ffi.PluginHostReply.unavailable(
      detail: 'Server changed concurrently',
    ),
    DialCancelledException() ||
    SshAuthCancelled() => const ffi.PluginHostReply.cancelled(),
    TimeoutException() => const ffi.PluginHostReply.deadlineExceeded(),
    ArgumentError() => ffi.PluginHostReply.invalidArgument(
      detail: e.message?.toString() ?? e.toString(),
    ),
    MonitorHttpErr() => _mapMonitorHttpErr(e),
    SSHErr(:final type, :final message) => ffi.PluginHostReply.unavailable(
      detail: message ?? type.name,
    ),
    SSHError() ||
    RouteConfigurationException() => ffi.PluginHostReply.unavailable(
      detail: e.toString(),
    ),
    SocketException(:final message) => ffi.PluginHostReply.unavailable(
      detail: message.isEmpty ? e.toString() : message,
    ),
    TailscaleErr() => ffi.PluginHostReply.unavailable(detail: e.toString()),
    CloudflareAccessErr() => ffi.PluginHostReply.unavailable(
      detail: e.toString(),
    ),
    _ => _logAndReturnInternal(e, stackTrace, log, context),
  };

  static ffi.PluginHostReply _logAndReturnInternal(
    Object e,
    StackTrace? stackTrace,
    Logger? log,
    String context,
  ) {
    (log ?? _defaultLog).warning(
      'Plugin host $context failed unexpectedly: $e',
      e,
      stackTrace,
    );
    return ffi.PluginHostReply.internal(detail: e.toString());
  }

  static String _shellQuoteUnix(String s) =>
      "'${s.replaceAll("'", "'\\''")}'";

  /// The `sh` command replacing the shell with [argv].
  ///
  /// No `--` after `exec`: dash (`sh` on Debian and Ubuntu) takes it for the
  /// program's name. [_handleExecArgv] refuses a program starting with `-`.
  static String argvCommand(List<String> argv) =>
      'exec ${argv.map(_shellQuoteUnix).join(' ')}';

  Future<ffi.PluginHostReply> _handleExecArgv(
    ProviderContainer container,
    String? serverId,
    List<String> argv,
    Uint8List? stdin, {
    String? pluginId,
    PluginCancelHandle? cancel,
    String? expectedTargetIdentity,
  }) async {
    if (argv.isEmpty ||
        argv.first.startsWith('-') ||
        argv.any((a) => a.contains('\x00'))) {
      return const ffi.PluginHostReply.invalidArgument(detail: 'Invalid argv');
    }
    return handleExec(
      container,
      serverId,
      argvCommand(argv),
      stdin,
      pluginId: pluginId,
      cancel: cancel,
      auditKind: 'argv',
      expectedTargetIdentity: expectedTargetIdentity,
    );
  }

  Future<ffi.PluginHostReply> handleExec(
    ProviderContainer container,
    String? serverId,
    String script,
    Uint8List? stdin, {
    String? pluginId,
    PluginCancelHandle? cancel,
    String auditKind = 'shell',
    String? expectedTargetIdentity,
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
    bool targetIdentityChanged() =>
        expectedTargetIdentity != null &&
        _targetIdentityFor(container, serverId) != expectedTargetIdentity;
    final sw = Stopwatch()..start();
    int? exitCode;
    String? errorKind;
    try {
      if (targetIdentityChanged()) {
        const reply = ffi.PluginHostReply.failedPrecondition(
          detail: targetChangedPreconditionDetail,
        );
        errorKind = reply.runtimeType.toString();
        return reply;
      }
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
      if (targetIdentityChanged()) {
        const reply = ffi.PluginHostReply.failedPrecondition(
          detail: targetChangedPreconditionDetail,
        );
        errorKind = reply.runtimeType.toString();
        return reply;
      }
      final res = await runPosixSh(
        target.exec!,
        script,
        stdinText: stdinText,
        cancel: cancel?.onCancel,
      );
      exitCode = res.exitCode ?? -1;
      return ffi.PluginHostReply.exec(
        status: exitCode,
        stdout: boundedUtf8(res.stdout),
        stderr: boundedUtf8(res.stderr),
      );
    } catch (e, s) {
      final mapped = mapExecException(e, s, _log, 'exec($pluginId)');
      errorKind = mapped.runtimeType.toString();
      return mapped;
    } finally {
      sw.stop();
      if (pluginId != null && serverId != null) {
        _diagnostics.recordExec(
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
    String? expectedTargetIdentity,
  }) async {
    bool targetIdentityChanged() =>
        expectedTargetIdentity != null &&
        _targetIdentityFor(container, serverId) != expectedTargetIdentity;
    final sw = Stopwatch()..start();
    int? exitCode;
    String? errorKind;
    try {
      if (targetIdentityChanged()) {
        const reply = ffi.PluginHostReply.failedPrecondition(
          detail: targetChangedPreconditionDetail,
        );
        errorKind = reply.runtimeType.toString();
        return reply;
      }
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
      if (targetIdentityChanged()) {
        const reply = ffi.PluginHostReply.failedPrecondition(
          detail: targetChangedPreconditionDetail,
        );
        errorKind = reply.runtimeType.toString();
        return reply;
      }
      final exec = target.exec!;
      onJobLine?.call('# $script');
      final outEmitter =
          onJobLine != null ? PluginStreamLineEmitter(onJobLine) : null;
      final errEmitter =
          onJobLine != null ? PluginStreamLineEmitter(onJobLine) : null;
      if (!(Platform.isIOS && exec is LocalExec)) {
        // As the account: nothing more to become.
        exitCode = await PrivilegedExec.streamVerified(
          exec,
          script,
          isRoot: true,
          onStdout: outEmitter?.add,
          onStderr: errEmitter?.add,
          cancel: cancel?.onCancel,
        );
      } else {
        final res = await runPosixSh(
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
    } catch (e, s) {
      final mapped = mapExecException(e, s, _log, 'jobRun($pluginId)');
      errorKind = mapped.runtimeType.toString();
      return mapped;
    } finally {
      sw.stop();
      if (pluginId != null && serverId != null) {
        _diagnostics.recordExec(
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
  Future<ffi.PluginHostReply> handleExecRoot(
    ProviderContainer container,
    String? serverId,
    String script, {
    Uint8List? stdin,
    String? pluginId,
    PluginSudoPrompt? sudoPrompt,
    bool exitCodeOnly = false,
    bool emitCommandHeader = true,
    PluginJobLineCallback? onJobLine,
    PluginCancelHandle? cancel,
    String? expectedTargetIdentity,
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

    bool targetIdentityChanged() =>
        expectedTargetIdentity != null &&
        _targetIdentityFor(container, serverId) != expectedTargetIdentity;

    try {
      if (targetIdentityChanged()) {
        return recordAndReturn(
          const ffi.PluginHostReply.failedPrecondition(
            detail: targetChangedPreconditionDetail,
          ),
        );
      }
      final target = await _resolveExecTarget(
        container,
        serverId,
        pluginId: pluginId,
        cancel: cancel,
        forRoot: true,
      );
      if (target.error case final err?) return recordAndReturn(err);
      if (targetIdentityChanged()) {
        return recordAndReturn(
          const ffi.PluginHostReply.failedPrecondition(
            detail: targetChangedPreconditionDetail,
          ),
        );
      }
      final exec = target.exec!;
      final spi = target.spi;
      final serverNotifier = target.notifier;
      final isRoot = target.isRoot;
      final user = target.user;
      final label = target.label;
      final resolvedServerId = serverId!;

      final outEmitter =
          onJobLine != null ? PluginStreamLineEmitter(onJobLine) : null;
      final errEmitter =
          onJobLine != null ? PluginStreamLineEmitter(onJobLine) : null;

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
            stdout: boundedUtf8(res.stdout),
            stderr: boundedUtf8(res.stderr),
          ),
        );
      }

      if (isRoot) {
        if (exitCodeOnly) {
          if (emitCommandHeader) onJobLine?.call('# $script');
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
                  detail: detail.isEmpty ? l10n.pluginSudoUnavailable : detail,
                ),
              );
            }
          }
        }
      }

      if (!authed && sudoPrompt != null) {
        if (targetIdentityChanged()) {
          return recordAndReturn(
            const ffi.PluginHostReply.failedPrecondition(
              detail: targetChangedPreconditionDetail,
            ),
          );
        }
        final typed = await sudoPrompt(resolvedServerId, label);
        if (cancel?.isCancelled ?? false) {
          return recordAndReturn(const ffi.PluginHostReply.cancelled());
        }
        if (typed == null || typed.isEmpty) {
          return recordAndReturn(const ffi.PluginHostReply.cancelled());
        }
        if (targetIdentityChanged()) {
          return recordAndReturn(
            const ffi.PluginHostReply.failedPrecondition(
              detail: targetChangedPreconditionDetail,
            ),
          );
        }
        if (pluginId != null && !_isServerAllowed(pluginId, resolvedServerId)) {
          return recordAndReturn(
            ffi.PluginHostReply.permissionDenied(
              detail:
                  'Plugin $pluginId is not permitted on server $resolvedServerId',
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
                detail: detail.isEmpty ? l10n.pluginSudoUnavailable : detail,
              ),
            );
          }
        }
      }

      if (!authed) {
        final authDetail = (user != null && user.isNotEmpty)
            ? l10n.pluginSudoAuthFailedFor(user)
            : l10n.pluginSudoAuthFailed;
        return recordAndReturn(
          ffi.PluginHostReply.permissionDenied(detail: authDetail),
        );
      }

      // 2. Run the actual plugin script exactly once with the verified auth.
      if (targetIdentityChanged()) {
        return recordAndReturn(
          const ffi.PluginHostReply.failedPrecondition(
            detail: targetChangedPreconditionDetail,
          ),
        );
      }
      if (pluginId != null && !_isServerAllowed(pluginId, resolvedServerId)) {
        return recordAndReturn(
          ffi.PluginHostReply.permissionDenied(
            detail:
                'Plugin $pluginId is not permitted on server $resolvedServerId',
          ),
        );
      }
      if (exitCodeOnly) {
        if (emitCommandHeader) onJobLine?.call('# $script');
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
    } catch (e, s) {
      return recordAndReturn(
        mapExecException(e, s, _log, 'execRoot($pluginId)'),
      );
    } finally {
      sw.stop();
      if (pluginId != null && serverId != null) {
        _diagnostics.recordExec(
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
}
