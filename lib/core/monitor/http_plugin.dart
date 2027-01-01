import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:server_box/core/monitor/http_transport.dart';
import 'package:server_box/data/model/app/error.dart';

/// Response from Monitor's `/api/v1/apps/{id}/schedules*` endpoints, preserving
/// structured error codes for transparent forwarding to Wasm plugins.
final class MonitorPluginScheduleResponse {
  final int statusCode;
  final List<Map<String, dynamic>> schedules;
  final String? error;
  final String? message;

  const MonitorPluginScheduleResponse({
    required this.statusCode,
    this.schedules = const [],
    this.error,
    this.message,
  });

  bool get isOk => statusCode >= 200 && statusCode < 300;
}

/// Plugin metrics and background schedule endpoints on a Monitor agent.
mixin MonitorPluginHttp on MonitorHttpTransport {
  /// Queries a plugin metric's time-series points from Monitor's
  /// `GET /api/v1/apps/metrics/series`, covering both live in-memory points
  /// and persisted multi-day history from the plugin's isolated SQLite store.
  Future<List<({int tsMs, double value})>> pluginMetricSeries({
    required String key,
    List<(String, String)> labels = const [],
    int windowSecs = 300,
    CancelToken? cancelToken,
  }) async {
    final data = await getObject(
      '/api/v1/apps/metrics/series',
      query: {
        'key': key,
        'window_secs': windowSecs,
        if (labels.isNotEmpty)
          'labels': jsonEncode([
            for (final (k, v) in labels) [k, v],
          ]),
      },
      cancelToken: cancelToken,
    );
    final rawPoints = data['points'];
    if (rawPoints is! List) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message:
            '/api/v1/apps/metrics/series points answered with '
            '${rawPoints.runtimeType}, not a JSON array',
      );
    }
    final out = <({int tsMs, double value})>[];
    for (final item in rawPoints) {
      if (item is! Map) continue;
      final ts = item['tsMs'] ?? item['ts_ms'];
      final val = item['value'];
      if (ts is num && val is num && val.toDouble().isFinite) {
        out.add((tsMs: ts.toInt(), value: val.toDouble()));
      }
    }
    return out;
  }

  static bool _validateScheduleStatus(int? s) =>
      s != null && s != 401 && s != 426 && (s < 300 || s >= 400) && s < 600;

  static MonitorPluginScheduleResponse parseScheduleResponse(
    Response<Object?> resp, {
    required bool expectSchedules,
  }) {
    final status = resp.statusCode ?? 500;
    final data = resp.data;
    if (status >= 200 && status < 300) {
      if (data is! Map) {
        throw MonitorHttpErr(
          type: MonitorHttpErrType.invalidResponse,
          message: 'Expected JSON object from Monitor schedules API (HTTP $status)',
        );
      }
      if (expectSchedules) {
        final raw = data['schedules'];
        if (raw is! List) {
          throw MonitorHttpErr(
            type: MonitorHttpErrType.invalidResponse,
            message: 'Missing schedules list in Monitor response (HTTP $status)',
          );
        }
        final schedules = <Map<String, dynamic>>[];
        for (final item in raw) {
          if (item is! Map) {
            throw MonitorHttpErr(
              type: MonitorHttpErrType.invalidResponse,
              message: 'Malformed schedule item in Monitor response (HTTP $status)',
            );
          }
          schedules.add(Map<String, dynamic>.from(item));
        }
        return MonitorPluginScheduleResponse(
          statusCode: status,
          schedules: schedules,
        );
      }
      if (data['started'] != true) {
        throw MonitorHttpErr(
          type: MonitorHttpErrType.invalidResponse,
          message: 'Unexpected run-schedule payload (HTTP $status)',
        );
      }
      return MonitorPluginScheduleResponse(statusCode: status);
    }
    final err = data is Map && data['error'] is String
        ? data['error'] as String
        : null;
    final msg = data is Map && data['message'] is String
        ? data['message'] as String
        : null;
    return MonitorPluginScheduleResponse(
      statusCode: status,
      error: err,
      message: msg,
    );
  }

  /// Lists persisted background task schedules for [appId] on this Monitor
  /// (`GET /api/v1/apps/{id}/schedules`).
  Future<MonitorPluginScheduleResponse> pluginSchedules(
    String appId, {
    CancelToken? cancelToken,
  }) async {
    final encoded = Uri.encodeComponent(appId);
    final resp = await getRaw(
      '/api/v1/apps/$encoded/schedules',
      validateStatus: _validateScheduleStatus,
      cancelToken: cancelToken,
    );
    return parseScheduleResponse(resp, expectSchedules: true);
  }

  /// Creates, updates, or disables (`cadence == null`) a background task
  /// schedule for [appId] on this Monitor (`PUT /api/v1/apps/{id}/schedules`).
  Future<MonitorPluginScheduleResponse> setPluginSchedule(
    String appId, {
    required String taskId,
    Map<String, Object?>? cadence,
    CancelToken? cancelToken,
  }) async {
    final encoded = Uri.encodeComponent(appId);
    final resp = await requestRaw(
      'PUT',
      '/api/v1/apps/$encoded/schedules',
      data: {
        'taskId': taskId,
        'cadence': cadence,
      },
      validateStatus: _validateScheduleStatus,
      cancelToken: cancelToken,
    );
    return parseScheduleResponse(resp, expectSchedules: true);
  }

  /// Triggers a declared background task on this Monitor in unattended mode
  /// (`POST /api/v1/apps/{id}/schedules/{task_id}/run`).
  Future<MonitorPluginScheduleResponse> runPluginScheduleNow(
    String appId,
    String taskId, {
    CancelToken? cancelToken,
  }) async {
    final encodedApp = Uri.encodeComponent(appId);
    final encodedTask = Uri.encodeComponent(taskId);
    final resp = await requestRaw(
      'POST',
      '/api/v1/apps/$encodedApp/schedules/$encodedTask/run',
      validateStatus: _validateScheduleStatus,
      cancelToken: cancelToken,
    );
    return parseScheduleResponse(resp, expectSchedules: false);
  }
}
