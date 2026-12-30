import 'package:server_box/core/monitor/http_transport.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/monitor/monitor_desk_app.dart';
import 'package:server_box/data/model/server/monitor/monitor_metrics.dart';
import 'package:server_box/data/model/server/monitor/monitor_overview.dart';
import 'package:server_box/data/model/server/monitor/monitor_stack.dart';

/// Metrics, web/desk apps, and overview endpoints on a Monitor agent.
mixin MonitorOverviewHttp on MonitorHttpTransport {
  Future<MonitorMetrics> metrics() async =>
      MonitorMetrics.fromJson(await getObject('/api/v1/metrics'));

  /// [maxPoints] is how many points to come back with; the agent averages the
  /// window into that many buckets rather than answering with its own default
  /// of 300 for the caller to throw most of away.
  Future<List<MonitorHistoryPoint>> history({
    int minutes = 60,
    int maxPoints = 300,
    DateTime? from,
    DateTime? to,
  }) async {
    // The endpoint answers with a bare JSON array of points, not an
    // envelope object — see `get_metrics_history` in monitor's api/server.rs
    //
    // `from`/`to` name a window outright and the agent ignores `minutes`
    // when they are given; an agent too old for them falls back to it, which
    // is why it is still sent.
    final resp = await getRaw(
      '/api/v1/metrics/history',
      query: {
        'minutes': minutes,
        'max_points': maxPoints,
        if (from != null) 'from': from.millisecondsSinceEpoch ~/ 1000,
        if (to != null) 'to': to.millisecondsSinceEpoch ~/ 1000,
      },
    );
    final points = resp.data;
    if (points is! List) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message:
            '/api/v1/metrics/history answered with '
            '${points.runtimeType}, not a JSON array',
      );
    }
    final out = <MonitorHistoryPoint>[];
    for (final point in points) {
      if (point is! Map<String, dynamic>) {
        throw MonitorHttpErr(
          type: MonitorHttpErrType.invalidResponse,
          message:
              '/api/v1/metrics/history contained '
              '${point.runtimeType}, not a JSON object',
        );
      }
      out.add(MonitorHistoryPoint.fromJson(point));
    }
    return out;
  }

  // ------------------------------------------------------------ web apps
  //
  // `/api/v1/stacks*`: the web apps the agent deployed, any account.

  /// The deployed web apps, in the agent's order.
  Future<List<MonitorWebApp>> stacks() async =>
      MonitorWebApp.deployed(await getObject('/api/v1/stacks'));

  /// A single-use ticket into web app [id] through the agent's proxy, which
  /// a browser takes within seconds ([MonitorStackEntry.uri]).
  Future<MonitorStackEntry> stackEnter(String id) async =>
      MonitorStackEntry.fromJson(
        await postObject(
          '/api/v1/stacks/${Uri.encodeComponent(id)}/enter',
          data: const <String, Object?>{},
        ),
      );

  // ------------------------------------------------------------ desk apps
  //
  // `/api/v1/apps`: the apps installed on the agent's desk, any account.

  /// The approved desk apps, in the agent's order.
  Future<List<MonitorDeskApp>> deskApps() async =>
      MonitorDeskApp.approved(await getObject('/api/v1/apps'));

  // ------------------------------------------------------------ overview
  //
  // What the Monitor tab reads beside the apps: the rules firing now, the
  // notifications, the audit log, and what is signed in and open.

  /// The monitoring rules firing at the agent's last check.
  Future<MonitorAlerts> alerts() async =>
      MonitorAlerts.fromJson(await getObject('/api/v1/alerts'));

  /// Whether a newer agent is released, and how this one is updated; with
  /// [check], the agent reads its releases again first.
  Future<MonitorUpdate> updateStatus({bool check = false}) async =>
      MonitorUpdate.fromJson(
        await getObject('/api/v1/update', query: {if (check) 'check': 1}),
      );

  /// Starts the agent's update (`POST /api/v1/update/run`): it runs apart
  /// from the agent and outlives its restart; [updateStatus] then says how it
  /// goes. [password] is sudo's, where the agent `needsPassword`.
  Future<void> startUpdate({String? password}) =>
      postVoid('/api/v1/update/run', data: {'password': ?password});

  /// The newest [limit] notifications, and how many are unread.
  Future<MonitorNotices> notices({int limit = 100}) async =>
      MonitorNotices.fromJson(
        await getObject('/api/v1/desk/notifications', query: {'limit': limit}),
      );

  /// Marks [ids] read, or every notification with [all].
  Future<void> markNoticesRead({List<int> ids = const [], bool all = false}) =>
      postVoid(
        '/api/v1/desk/notifications/read',
        data: {'ids': ids, 'all': all},
      );

  /// A page of the audit log, newest first: rows older than [before], of one
  /// [kind] and [result] when given. Over a link the account may act on only.
  Future<MonitorAuditPage> audit({
    int? before,
    String? kind,
    String? result,
    int limit = 100,
  }) async => MonitorAuditPage.fromJson(
    await getObject(
      '/api/v1/audit',
      query: {
        'limit': limit,
        'before': ?before,
        'kind': ?kind,
        'result': ?result,
      },
    ),
  );

  /// Terminal sessions, connections, watch tokens and signed-in devices.
  Future<MonitorLive> live() async =>
      MonitorLive.fromJson(await getObject('/api/v1/live'));

  Future<void> endSession(String id) =>
      delete('/api/v1/live/sessions/${Uri.encodeComponent(id)}');

  Future<void> endConnection(String id) =>
      delete('/api/v1/live/connections/${Uri.encodeComponent(id)}');

  /// Forgets a signed-in device: its next sign-in is a new device's. It does
  /// not sign it out; a new password does.
  Future<void> forgetDevice(int id) => delete('/api/v1/live/devices/$id');
}
