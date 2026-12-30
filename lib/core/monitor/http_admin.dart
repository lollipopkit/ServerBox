import 'package:server_box/core/monitor/http_transport.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/monitor/monitor_api_token.dart';
import 'package:server_box/data/model/server/monitor/monitor_push.dart';
import 'package:server_box/data/model/server/monitor/monitor_settings.dart';

/// Admin, settings, push channels, watch tokens, MCP API tokens, and account
/// endpoints on a Monitor agent.
mixin MonitorAdminHttp on MonitorHttpTransport {
  /// Mints a read-only, independently revocable credential for a second
  /// device. The normal session token is never handed to one.
  ///
  /// The agent's `expires_at` is returned rather than dropped: these live 90
  /// days, and a caller that keeps the token without keeping the deadline has
  /// no way to renew it before the device it was given to starts answering
  /// 401 with nobody to report it to. Zero when the agent did not say — an
  /// older one — which `ScopedToken` treats as due for renewal.
  Future<({String token, int expiresAt})> issueWatchToken(
    String clientId,
  ) async {
    final resp = await postObject(
      '/api/v1/watch-token',
      data: {'client_id': clientId},
    );
    final token = resp['token'];
    if (token is! String || token.isEmpty) {
      throw const MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message: 'Empty or invalid token in /api/v1/watch-token response',
      );
    }
    final expiresAt = resp['expires_at'];
    return (
      token: token,
      expiresAt: expiresAt is num && expiresAt.isFinite ? expiresAt.toInt() : 0,
    );
  }

  Future<void> revokeWatchToken(String clientId) =>
      delete('/api/v1/watch-token', data: {'client_id': clientId});

  // ------------------------------------------------------------ settings
  //
  // The agent's own configuration, not this app's record of the server. Two
  // endpoints rather than one: a notification channel holds a credential the
  // agent will not disclose, and keeping that on its own save means an edit to
  // an interval can never be what drops one. See `monitor_push.dart`.

  Future<MonitorSettings> settings() async =>
      MonitorSettings.fromJson(await getObject('/api/v1/settings'));

  /// Replaces every field the payload names. Nothing here merges: the agent
  /// takes the whole whitelist at once, so [settings] must be what was loaded
  /// with the edits applied.
  Future<void> saveSettings(MonitorSettings settings) =>
      putVoid('/api/v1/settings', data: settings.toPayload());

  Future<MonitorPushList> pushChannels() async =>
      MonitorPushList.fromJson(await getObject('/api/v1/push'));

  /// Answers with the saved set read back, not with what was sent: after a
  /// reorder the `from_index` positions an editor needs next are the new ones.
  Future<MonitorPushList> savePush(MonitorPushList pushes) async =>
      MonitorPushList.fromJson(
        await putObject('/api/v1/push', data: pushes.toPayload()),
      );

  /// Sends one notification through [entry] as it stands, saved or not.
  ///
  /// A withheld credential is resolved against `entry.fromIndex` on the
  /// agent's side, so a channel can be tested without the app ever holding its
  /// key. [message] travels with the request so it arrives in the user's
  /// language; the agent caps its length.
  Future<MonitorPushTestResult> testPush(
    MonitorPushEntry entry,
    String message,
  ) async => MonitorPushTestResult.fromJson(
    await postObject(
      '/api/v1/push/test',
      data: {'push': entry.toJson(), 'message': message},
    ),
  );

  // ------------------------------------------------------------- MCP tokens
  //
  // Credentials and global permission ceiling for MCP clients (`/api/v1/api-tokens*`, #1681).

  String get mcpEndpointUrl =>
      '${agentUri.toString().replaceAll(RegExp(r'/+$'), '')}/api/v1/mcp';

  Future<MonitorMcpPolicy> mcpPolicy() async =>
      MonitorMcpPolicy.fromJson(await getObject('/api/v1/api-tokens/policy'));

  Future<MonitorMcpPolicy> saveMcpPolicy({
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  }) async {
    final json = await putObject(
      '/api/v1/api-tokens/policy',
      data: {
        'scopes': scopes,
        'commands': commands.toJson(),
        'current_password': password,
      },
    );
    return MonitorMcpPolicy.fromJson(json);
  }

  Future<List<MonitorApiToken>> apiTokens() async {
    final data = (await getRaw('/api/v1/api-tokens')).data;
    return MonitorApiToken.listFrom(data);
  }

  /// Mints a token, shown this once. [days] defaults to 90 and maxes at 3650.
  Future<({MonitorApiToken token, String value})> createApiToken({
    required String name,
    required String password,
    List<String>? scopes,
    MonitorMcpCommandPolicy? commands,
    int? days,
  }) async {
    final json = await postObject(
      '/api/v1/api-tokens',
      data: {
        'name': name,
        'password': password,
        'scopes': ?scopes,
        'commands': ?commands?.toJson(),
        'days': ?days,
      },
    );
    final tokenValue = json['token_value'];
    if (tokenValue != null && tokenValue is! String) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message:
            '/api/v1/api-tokens token_value had '
            '${tokenValue.runtimeType}, not a String',
      );
    }
    try {
      return (
        token: MonitorApiToken.fromJson(json),
        value: tokenValue is String ? tokenValue : '',
      );
    } on FormatException catch (e) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message: e.message,
      );
    }
  }

  Future<MonitorApiToken> updateApiToken(
    int id, {
    required String name,
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  }) async {
    final json = await putObject(
      '/api/v1/api-tokens/$id',
      data: {
        'name': name,
        'scopes': scopes,
        'commands': commands.toJson(),
        'current_password': password,
      },
    );
    try {
      return MonitorApiToken.fromJson(json);
    } on FormatException catch (e) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message: e.message,
      );
    }
  }

  Future<void> revokeApiToken(int id) => delete('/api/v1/api-tokens/$id');

  // ------------------------------------------------------------- account
  //
  // One account, signed in with its password — `docs/src/content/docs/development/monitor-agent.md`.

  /// Changes this account's own password. The app keeps logging in with the
  /// one it has stored, so a caller updates that as well.
  Future<void> changeOwnPassword({
    required String currentPassword,
    required String newPassword,
  }) => putVoid(
    '/api/v1/me/password',
    data: {
      'current_password': currentPassword,
      'new_password': newPassword,
    },
  );
}
