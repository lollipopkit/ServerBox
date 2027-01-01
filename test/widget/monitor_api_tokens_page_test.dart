/// Behavioral widget tests for `MonitorApiTokensPage`:
/// - initial loading, error state, retry, and holder disposal,
/// - global MCP permission ceiling (`configScopes` enforcement and late save),
/// - token minting validation, secret reveal, and late completion after sheet
///   dismissal,
/// - token editing and revocation.
library;

import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show llmL10n;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/monitor/monitor_api_token.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/monitor/settings/api_tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/route_fixture.dart';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
  });

  tearDown(Toast.dismissAll);

  Spi makeSpi() => monitorServerFixture(
    id: 'mon-api-tokens',
    name: 'Box',
    url: 'https://box.example.com:3770',
    pwd: 'pw',
  ).spi;

  Future<void> pumpPage(
    WidgetTester tester,
    _FakeTokensHolder holder, {
    Spi? spi,
  }) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) =>
              ResponsivePoints.builder(context, ToastHost(child: child!)),
          home: MonitorApiTokensPage(
            args: MonitorApiTokensArgs(
              spi ?? makeSpi(),
              createHolder: (_) => holder,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> settleFrames(WidgetTester tester, {int count = 12}) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Finder fieldWithLabel(String label) => find.widgetWithText(TextField, label);

  testWidgets('loads tokens, surfaces error with disabled add button, retries, and releases holder on dispose', (
    tester,
  ) async {
    final initialGate = Completer<List<MonitorApiToken>>();
    var loadCalls = 0;
    final client = _FakeTokensClient(
      endpointUrl: 'https://box.example.com:3770/api/v1/mcp',
      onApiTokens: () {
        loadCalls++;
        if (loadCalls == 1) return initialGate.future;
        return Future.value([
          const MonitorApiToken(
            id: 1,
            name: 'ci-bot',
            scopes: [MonitorApiToken.scopeRead],
            commands: MonitorMcpCommandPolicy(),
            createdAt: '2026-12-01 00:00:00',
            expiresAt: '2027-03-01 00:00:00',
            expired: true,
          ),
        ]);
      },
      onMcpPolicy: () async => const MonitorMcpPolicy(
        scopes: [MonitorApiToken.scopeRead],
        commands: MonitorMcpCommandPolicy(),
      ),
    );
    final holder = _FakeTokensHolder(client);

    await pumpPage(tester, holder);
    await tester.pump();
    expect(find.byType(SizedLoading), findsOneWidget);

    // Fail initial load with forbidden -> shows PageIssueView & disables add.
    initialGate.completeError(
      const MonitorHttpErr(
        type: MonitorHttpErrType.forbidden,
        message: 'not_admin',
      ),
    );
    await settleFrames(tester);

    expect(find.byType(PageIssueView), findsOneWidget);
    expect(find.text(l10n.monitorNoRemoteAccess), findsOneWidget);
    await tester.tap(find.byIcon(Icons.add));
    await settleFrames(tester, count: 4);
    expect(find.text(l10n.monitorMcpDays), findsNothing);

    // Retry succeeds and renders endpoint URL, policy tile, and expired token.
    await tester.tap(find.text(libL10n.refresh));
    await settleFrames(tester);

    expect(loadCalls, 2);
    expect(find.text('https://box.example.com:3770/api/v1/mcp'), findsOneWidget);
    expect(find.text(l10n.monitorMcpGlobalPolicy), findsOneWidget);
    expect(
      find.text('ci-bot (${l10n.monitorMcpExpired})'),
      findsOneWidget,
    );

    // Disposing the page releases the holder.
    expect(holder.released, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
    await settleFrames(tester, count: 4);
    expect(holder.released, isTrue);
  });

  testWidgets('global policy enforces configScopes ceiling, validates password, handles reauth error, and reconciles late save', (
    tester,
  ) async {
    final savedCalls = <({List<String> scopes, MonitorMcpCommandPolicy commands, String password})>[];
    var rejectNext = true;
    Completer<MonitorMcpPolicy>? lateSaveGate;

    final client = _FakeTokensClient(
      endpointUrl: 'https://box.example.com:3770/api/v1/mcp',
      onApiTokens: () async => const [],
      onMcpPolicy: () async => const MonitorMcpPolicy(
        // `power` is outside `configScopes` and must be masked out and disabled.
        scopes: [
          MonitorApiToken.scopeRead,
          MonitorApiToken.scopeExec,
          MonitorApiToken.scopePower,
        ],
        commands: MonitorMcpCommandPolicy(
          mode: MonitorMcpCommandPolicy.modeAllowAll,
          deny: ['rm -rf *'],
        ),
        configScopes: [
          MonitorApiToken.scopeRead,
          MonitorApiToken.scopeFsRead,
          MonitorApiToken.scopeExec,
        ],
      ),
      onSaveMcpPolicy: ({
        required scopes,
        required commands,
        required password,
      }) async {
        savedCalls.add((scopes: scopes, commands: commands, password: password));
        if (lateSaveGate != null) return lateSaveGate.future;
        if (rejectNext) {
          rejectNext = false;
          throw const MonitorHttpErr(
            type: MonitorHttpErrType.reauth,
            message: 'Wrong password',
          );
        }
        return MonitorMcpPolicy(
          scopes: scopes,
          commands: commands,
          configScopes: const [
            MonitorApiToken.scopeRead,
            MonitorApiToken.scopeFsRead,
            MonitorApiToken.scopeExec,
          ],
        );
      },
    );
    final holder = _FakeTokensHolder(client);

    await pumpPage(tester, holder);
    await settleFrames(tester);
    expect(find.text(l10n.monitorMcpNoTokens), findsOneWidget);

    // Open global policy sheet.
    await tester.tap(find.text(l10n.monitorMcpGlobalPolicy));
    await settleFrames(tester);

    // Scope outside configScopes (`power`) must be disabled & unselected.
    final powerChip = tester.widget<FilterChip>(
      find.widgetWithText(FilterChip, l10n.monitorMcpScopePower),
    );
    expect(powerChip.onSelected, isNull);
    expect(powerChip.selected, isFalse);

    // Empty password fails validation inline without calling saveMcpPolicy.
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester, count: 4);
    expect(find.text(l10n.monitorMcpPasswordRequired), findsOneWidget);
    expect(savedCalls, isEmpty);

    // Enable allowed `fs_read`, switch to allowlist, enter allow/deny + password.
    await tester.tap(find.widgetWithText(FilterChip, l10n.monitorMcpScopeFsRead));
    await tester.pump();
    await tester.tap(find.text(l10n.monitorMcpAllowlist));
    await tester.pump();
    await tester.enterText(fieldWithLabel(llmL10n.permDeny), 'rm -rf /\n\nshutdown');
    await tester.enterText(fieldWithLabel(llmL10n.permAllow), 'df -h\nuptime');
    await tester.enterText(fieldWithLabel(l10n.monitorCurrentPassword), 'wrong-pw');
    await tester.pump();

    // First submit returns reauth -> stays in sheet with inline error.
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester, count: 6);
    expect(savedCalls, hasLength(1));
    expect(find.text(l10n.monitorErrReauth), findsOneWidget);

    // Fix password and submit -> succeeds, closes sheet, updates policy summary.
    await tester.enterText(fieldWithLabel(l10n.monitorCurrentPassword), 'good-pw');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester);

    expect(savedCalls, hasLength(2));
    expect(savedCalls.last.scopes, [
      MonitorApiToken.scopeRead,
      MonitorApiToken.scopeFsRead,
      MonitorApiToken.scopeExec,
    ]);
    expect(savedCalls.last.commands.mode, MonitorMcpCommandPolicy.modeAllowlist);
    expect(savedCalls.last.commands.allow, ['df -h', 'uptime']);
    expect(savedCalls.last.commands.deny, ['rm -rf /', 'shutdown']);
    expect(savedCalls.last.password, 'good-pw');
    expect(find.text(libL10n.saved), findsOneWidget);
    expect(find.textContaining(l10n.monitorMcpAllowlist), findsOneWidget);

    // Late completion after sheet dismissal still updates displayed policy.
    lateSaveGate = Completer<MonitorMcpPolicy>();
    await tester.tap(find.text(l10n.monitorMcpGlobalPolicy));
    await settleFrames(tester);
    await tester.enterText(fieldWithLabel(l10n.monitorCurrentPassword), 'good-pw');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await tester.pump();
    await tester.tap(find.text(libL10n.cancel));
    await settleFrames(tester);

    lateSaveGate.complete(
      const MonitorMcpPolicy(
        scopes: [MonitorApiToken.scopeRead],
        commands: MonitorMcpCommandPolicy(),
        configScopes: [
          MonitorApiToken.scopeRead,
          MonitorApiToken.scopeFsRead,
          MonitorApiToken.scopeExec,
        ],
      ),
    );
    await settleFrames(tester);

    expect(find.text(l10n.monitorMcpScopeRead), findsOneWidget);
  });

  testWidgets('minting validates inputs, reveals one-time secret, and handles late completion after sheet dismissal', (
    tester,
  ) async {
    final tokens = <MonitorApiToken>[];
    final createCalls = <({String name, String password, List<String>? scopes, MonitorMcpCommandPolicy? commands, int? days})>[];
    Completer<({MonitorApiToken token, String value})>? mintGate;

    final client = _FakeTokensClient(
      endpointUrl: 'https://box.example.com:3770/api/v1/mcp',
      onApiTokens: () async => List.of(tokens),
      onMcpPolicy: () async => const MonitorMcpPolicy(
        scopes: MonitorApiToken.allScopes,
        commands: MonitorMcpCommandPolicy(),
      ),
      onCreateApiToken: ({
        required name,
        required password,
        scopes,
        commands,
        days,
      }) async {
        createCalls.add((
          name: name,
          password: password,
          scopes: scopes,
          commands: commands,
          days: days,
        ));
        if (mintGate != null) return mintGate.future;
        final created = MonitorApiToken(
          id: tokens.length + 1,
          name: name,
          scopes: scopes ?? MonitorApiToken.allScopes,
          commands: commands ?? const MonitorMcpCommandPolicy(),
          createdAt: '2026-12-29 00:00:00',
          expiresAt: '2027-01-28 00:00:00',
        );
        tokens.add(created);
        return (token: created, value: 'sbt_once_secret_${created.id}');
      },
    );
    final holder = _FakeTokensHolder(client);

    await pumpPage(tester, holder);
    await settleFrames(tester);

    // Open mint sheet.
    await tester.tap(find.byIcon(Icons.add));
    await settleFrames(tester);

    // 1. Empty name.
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester, count: 4);
    expect(find.text(l10n.monitorMcpNameRequired), findsOneWidget);

    // 2. Empty scopes (deselect all).
    await tester.enterText(fieldWithLabel(libL10n.name), 'my-agent');
    await tester.pump();
    for (final scope in MonitorApiToken.allScopes) {
      await tester.tap(
        find.widgetWithText(FilterChip, monitorScopeLabel(scope)),
      );
      await tester.pump();
    }
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester, count: 4);
    expect(find.text(l10n.monitorMcpScopesRequired), findsOneWidget);

    // Re-select `read`.
    await tester.tap(
      find.widgetWithText(FilterChip, monitorScopeLabel(MonitorApiToken.scopeRead)),
    );
    await tester.pump();

    // 3. Invalid days (`0` and `3651`).
    for (final badDays in ['0', '3651', 'abc']) {
      await tester.enterText(fieldWithLabel(l10n.monitorMcpDays), badDays);
      await tester.pump();
      await tester.tap(find.text(libL10n.ok));
      await settleFrames(tester, count: 4);
      expect(
        find.text('${libL10n.invalid}: ${l10n.monitorMcpDays}'),
        findsOneWidget,
      );
    }

    // 4. Empty password.
    await tester.enterText(fieldWithLabel(l10n.monitorMcpDays), '30');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester, count: 4);
    expect(find.text(l10n.monitorMcpPasswordRequired), findsOneWidget);
    expect(createCalls, isEmpty);

    // 5. Valid mint -> shows one-time secret sheet -> reloads token list.
    await tester.enterText(fieldWithLabel(l10n.monitorCurrentPassword), 'pw');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester);

    expect(createCalls, hasLength(1));
    expect(createCalls.single.name, 'my-agent');
    expect(createCalls.single.days, 30);
    expect(createCalls.single.scopes, [MonitorApiToken.scopeRead]);
    expect(find.text(l10n.monitorMcpCreated), findsOneWidget);
    expect(find.text('sbt_once_secret_1'), findsOneWidget);

    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester);
    expect(find.text('my-agent'), findsOneWidget);

    // 6. Late completion after sheet dismissal still reveals secret & reloads.
    mintGate = Completer<({MonitorApiToken token, String value})>();
    await tester.tap(find.byIcon(Icons.add));
    await settleFrames(tester);
    await tester.enterText(fieldWithLabel(libL10n.name), 'late-bot');
    await tester.enterText(fieldWithLabel(l10n.monitorCurrentPassword), 'pw');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await tester.pump();

    // Dismiss the mint sheet while request is still in flight.
    await tester.tap(find.text(libL10n.cancel));
    await settleFrames(tester);
    expect(find.text(l10n.monitorMcpCreated), findsNothing);

    const lateToken = MonitorApiToken(
      id: 2,
      name: 'late-bot',
      scopes: MonitorApiToken.allScopes,
      commands: MonitorMcpCommandPolicy(),
      createdAt: '2026-12-29 00:00:00',
      expiresAt: '2027-03-29 00:00:00',
    );
    tokens.add(lateToken);
    mintGate.complete((token: lateToken, value: 'sbt_late_secret_2'));
    await settleFrames(tester);

    expect(find.text(l10n.monitorMcpCreated), findsOneWidget);
    expect(find.text('sbt_late_secret_2'), findsOneWidget);

    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester);
    expect(find.text('late-bot'), findsOneWidget);
  });

  testWidgets('edits existing token with validation and reauth retry, and revokes token with confirmation', (
    tester,
  ) async {
    var tokens = <MonitorApiToken>[
      const MonitorApiToken(
        id: 7,
        name: 'claude',
        scopes: [MonitorApiToken.scopeRead, MonitorApiToken.scopeExec],
        commands: MonitorMcpCommandPolicy(
          mode: MonitorMcpCommandPolicy.modeAllowAll,
          deny: ['rm -rf *'],
        ),
        createdAt: '2026-12-01 00:00:00',
        expiresAt: '2027-03-01 00:00:00',
      ),
    ];
    final updatedCalls = <({int id, String name, List<String> scopes, MonitorMcpCommandPolicy commands, String password})>[];
    final revokedIds = <int>[];
    var failUpdateOnce = true;
    var failRevokeOnce = true;

    final client = _FakeTokensClient(
      endpointUrl: 'https://box.example.com:3770/api/v1/mcp',
      onApiTokens: () async => List.of(tokens),
      onMcpPolicy: () async => const MonitorMcpPolicy(
        scopes: MonitorApiToken.allScopes,
        commands: MonitorMcpCommandPolicy(),
      ),
      onUpdateApiToken: (
        id, {
        required name,
        required scopes,
        required commands,
        required password,
      }) async {
        updatedCalls.add((
          id: id,
          name: name,
          scopes: scopes,
          commands: commands,
          password: password,
        ));
        if (failUpdateOnce) {
          failUpdateOnce = false;
          throw const MonitorHttpErr(
            type: MonitorHttpErrType.reauth,
            message: 'Wrong password',
          );
        }
        final updated = MonitorApiToken(
          id: id,
          name: name,
          scopes: scopes,
          commands: commands,
          createdAt: '2026-12-01 00:00:00',
          expiresAt: '2027-03-01 00:00:00',
        );
        tokens = [updated];
        return updated;
      },
      onRevokeApiToken: (id) async {
        if (failRevokeOnce) {
          failRevokeOnce = false;
          throw const MonitorHttpErr(
            type: MonitorHttpErrType.forbidden,
            message: 'denied',
          );
        }
        revokedIds.add(id);
        tokens = tokens.where((t) => t.id != id).toList();
      },
    );
    final holder = _FakeTokensHolder(client);

    await pumpPage(tester, holder);
    await settleFrames(tester);

    // Open edit sheet by tapping the token tile.
    await tester.tap(find.text('claude'));
    await settleFrames(tester);

    // Clear name -> inline validation error.
    await tester.enterText(fieldWithLabel(libL10n.name), '   ');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester, count: 4);
    expect(find.text(l10n.monitorMcpNameRequired), findsOneWidget);

    // Enter new name without password -> password required error.
    await tester.enterText(fieldWithLabel(libL10n.name), 'claude-ro');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester, count: 4);
    expect(find.text(l10n.monitorMcpPasswordRequired), findsOneWidget);
    expect(updatedCalls, isEmpty);

    // Deselect exec, enter wrong password -> inline reauth error.
    await tester.tap(
      find.widgetWithText(FilterChip, monitorScopeLabel(MonitorApiToken.scopeExec)),
    );
    await tester.pump();
    await tester.enterText(fieldWithLabel(l10n.monitorCurrentPassword), 'bad');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester, count: 6);
    expect(find.text(l10n.monitorErrReauth), findsOneWidget);

    // Correct password -> updates token and reloads list.
    await tester.enterText(fieldWithLabel(l10n.monitorCurrentPassword), 'pw');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester);

    expect(updatedCalls, hasLength(2));
    expect(updatedCalls.last.id, 7);
    expect(updatedCalls.last.name, 'claude-ro');
    expect(updatedCalls.last.scopes, [MonitorApiToken.scopeRead]);
    expect(find.text('claude-ro'), findsOneWidget);
    expect(find.text(libL10n.saved), findsOneWidget);

    // Revoke: cancel keeps the token.
    await tester.tap(find.byIcon(Icons.delete_outline));
    await settleFrames(tester);
    expect(find.text(l10n.monitorMcpRevoke), findsOneWidget);
    expect(find.text(l10n.monitorMcpRevokeHint('claude-ro')), findsOneWidget);
    await tester.tap(find.text(libL10n.cancel));
    await settleFrames(tester);
    expect(revokedIds, isEmpty);
    expect(find.text('claude-ro'), findsOneWidget);

    // Revoke: first confirm fails with forbidden toast.
    await tester.tap(find.byIcon(Icons.delete_outline));
    await settleFrames(tester);
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester);
    expect(revokedIds, isEmpty);
    expect(find.text(l10n.monitorNoRemoteAccess), findsOneWidget);
    expect(find.text('claude-ro'), findsOneWidget);

    // Revoke: second confirm succeeds and clears token list.
    await tester.tap(find.byIcon(Icons.delete_outline));
    await settleFrames(tester);
    await tester.tap(find.text(libL10n.ok));
    await settleFrames(tester);
    expect(revokedIds, [7]);
    expect(find.text('claude-ro'), findsNothing);
    expect(find.text(l10n.monitorMcpNoTokens), findsOneWidget);
  });
}

final class _FakeTokensHolder implements MonitorApiTokensHolder {
  _FakeTokensHolder(this.client);

  final MonitorApiTokensClient client;
  var released = false;

  @override
  Future<T> run<T>(Future<T> Function(MonitorApiTokensClient client) action) =>
      action(client);

  @override
  void release() {
    released = true;
  }
}

final class _FakeTokensClient implements MonitorApiTokensClient {
  _FakeTokensClient({
    required this.endpointUrl,
    required this.onApiTokens,
    required this.onMcpPolicy,
    this.onSaveMcpPolicy,
    this.onCreateApiToken,
    this.onUpdateApiToken,
    this.onRevokeApiToken,
  });

  final String endpointUrl;
  final Future<List<MonitorApiToken>> Function() onApiTokens;
  final Future<MonitorMcpPolicy> Function() onMcpPolicy;
  final Future<MonitorMcpPolicy> Function({
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  })?
  onSaveMcpPolicy;
  final Future<({MonitorApiToken token, String value})> Function({
    required String name,
    required String password,
    List<String>? scopes,
    MonitorMcpCommandPolicy? commands,
    int? days,
  })?
  onCreateApiToken;
  final Future<MonitorApiToken> Function(
    int id, {
    required String name,
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  })?
  onUpdateApiToken;
  final Future<void> Function(int id)? onRevokeApiToken;

  @override
  String get mcpEndpointUrl => endpointUrl;

  @override
  Future<List<MonitorApiToken>> apiTokens() => onApiTokens();

  @override
  Future<MonitorMcpPolicy> mcpPolicy() => onMcpPolicy();

  @override
  Future<MonitorMcpPolicy> saveMcpPolicy({
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  }) => onSaveMcpPolicy!(scopes: scopes, commands: commands, password: password);

  @override
  Future<({MonitorApiToken token, String value})> createApiToken({
    required String name,
    required String password,
    List<String>? scopes,
    MonitorMcpCommandPolicy? commands,
    int? days,
  }) => onCreateApiToken!(
    name: name,
    password: password,
    scopes: scopes,
    commands: commands,
    days: days,
  );

  @override
  Future<MonitorApiToken> updateApiToken(
    int id, {
    required String name,
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  }) => onUpdateApiToken!(
    id,
    name: name,
    scopes: scopes,
    commands: commands,
    password: password,
  );

  @override
  Future<void> revokeApiToken(int id) => onRevokeApiToken!(id);
}
