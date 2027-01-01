import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart'
    show AttachButton, ComposerButton, ComposerModelChip, ComposerThinkingChip, PermissionModeChip, llmL10n;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_agent.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/ai/remote_agent.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/agent/remote_composer.dart';

import '../../helpers/fake_agent_health.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

class _RealHttp extends HttpOverrides {}

class _FakeAgent {
  _FakeAgent._(this._server);
  final HttpServer _server;

  Map<String, Object?> choices = {
    'models': [
      {'provider': 'openai', 'id': 'gpt-4o', 'name': 'GPT-4o', 'reasoning': false},
      {'provider': 'anthropic', 'id': 'claude-4', 'name': 'Claude 4', 'reasoning': true},
    ],
    'thinkingLevels': ['off', 'low', 'high'],
    'model': {'provider': 'anthropic', 'id': 'claude-4', 'name': 'Claude 4', 'reasoning': true},
    'thinkingLevel': 'low',
  };

  int choicesCalls = 0;
  String defaultMode = 'auto';
  bool bypassAllowed = false;

  String get addr => 'http://127.0.0.1:${_server.port}';

  static Future<_FakeAgent> start() async {
    final agent = _FakeAgent._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    listenAgentTestServer(agent._server, agent._serve);
    return agent;
  }

  Future<void> _serve(HttpRequest req) async {
    if (await answerAgentHealth(req)) return;
    await req.drain<void>();
    final res = req.response..headers.contentType = ContentType.json;
    switch (req.uri.path) {
      case '/api/v1/login':
        res.write(jsonEncode({'token': 'tok'}));
      case '/api/v1/agent/flows':
        res.write(jsonEncode({
          'flows': const <Object?>[],
          'configured': true,
          'defaultMode': defaultMode,
          'bypassAllowed': bypassAllowed,
        }));
      case '/api/v1/agent/events':
        res.headers
          ..contentType = ContentType('text', 'event-stream')
          ..chunkedTransferEncoding = false;
        final socket = await res.detachSocket();
        socket.done.ignore();
        try {
          socket.write(': ping\n\n');
          await socket.drain<void>().catchError((_) {});
        } finally {
          socket.destroy();
        }
        return;
      case '/api/v1/agent/choices':
        choicesCalls++;
        res.write(jsonEncode(choices));
      default:
        res.statusCode = 404;
    }
    await res.close();
  }

  Future<void> close() => _server.close(force: true);
}

final _servers = <String, Spi>{};

class _FakeServersNotifier extends ServersNotifier {
  @override
  ServersState build() => ServersState(servers: {..._servers}, serverOrder: [..._servers.keys]);
}

class _FakeServerNotifier extends ServerNotifier {
  @override
  ServerState build(String id) => ServerState(
    spi: _servers[id]!,
    status: InitStatus.status,
    conn: ServerConn.finished,
    agentCapabilities: const MonitorCapabilities(
      access: MonitorAccess.granted,
      features: {MonitorFeature.agentMode},
      version: '0.4.0',
    ),
  );
}

void main() {
  late ProviderContainer container;
  late _FakeAgent agent;
  late HttpOverrides? prevHttp;
  var containerDisposed = false;
  var agentClosed = false;

  setUpAll(initRustLibForTest);

  setUp(() async {
    containerDisposed = false;
    agentClosed = false;
    prevHttp = HttpOverrides.current;
    HttpOverrides.global = _RealHttp();
    await openTestDb();
    agent = await _FakeAgent.start();
    _servers
      ..clear()
      ..['s1'] = seedMonitorServer(
        id: 's1',
        name: 'Alpha',
        url: agent.addr,
        pwd: 'pw',
      )
      ..['s2'] = seedMonitorServer(
        id: 's2',
        name: 'Beta',
        url: agent.addr,
        pwd: 'pw',
      );
    container = ProviderContainer(
      overrides: [
        serversProvider.overrideWith(_FakeServersNotifier.new),
        serverProvider.overrideWith2((_) => _FakeServerNotifier()),
      ],
    );
  });

  tearDown(() async {
    if (!containerDisposed) {
      containerDisposed = true;
      container.dispose();
    }
    clearRemoteDrafts();
    if (!agentClosed) {
      agentClosed = true;
      await agent.close();
    }
    await closeTestDb();
    HttpOverrides.global = prevHttp;
  });

  Future<void> pumpComposer(
    WidgetTester tester, {
    String serverId = 's1',
    String draft = 'new:s1',
    String hint = 'Ask anything',
    MonitorAgentFlow? flow,
    bool blocked = false,
    required Future<bool> Function(RemoteMessage) onSend,
    VoidCallback? onStop,
  }) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return Scaffold(
                body: Padding(
                  padding: const EdgeInsets.all(16),
                  child: RemoteComposer(
                    key: ValueKey(draft),
                    draft: draft,
                    serverId: serverId,
                    hint: hint,
                    flow: flow,
                    blocked: blocked,
                    onSend: onSend,
                    onStop: onStop,
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 60 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 20));
  }

  Future<void> waitForChoices(WidgetTester tester, int expectedCalls) =>
      pumpUntil(
        tester,
        () =>
            agent.choicesCalls >= expectedCalls &&
            find.byType(ComposerModelChip).evaluate().isNotEmpty,
      );

  Future<void> finishTest(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    if (!containerDisposed) {
      containerDisposed = true;
      container.dispose();
    }
    if (!agentClosed) {
      agentClosed = true;
      await tester.runAsync(agent.close);
    }
    // Drain Dio's 30s connect/receive timeout timers created by in-flight SSE
    // reconnects before Flutter's post-test invariant checks `!timersPending`.
    await tester.pump(const Duration(seconds: 35));
  }

  TextEditingController box(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField)).controller!;

  testWidgets('what is typed while a message goes is the next one, and one that fails is back', (tester) async {
    final answers = <Completer<bool>>[];
    final sent = <String>[];
    await pumpComposer(
      tester,
      onSend: (m) {
        sent.add(m.text);
        return (answers..add(Completer<bool>())).last.future;
      },
    );
    await waitForChoices(tester, 1);

    Future<void> send(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump();
      await tester.tap(find.byWidgetPredicate((w) => w is ComposerButton));
      await tester.pump();
    }

    await send('first');
    expect(box(tester).text, isEmpty);
    await tester.enterText(find.byType(TextField), 'second');
    answers[0].complete(true);
    await tester.pump();
    await tester.pump();
    expect(box(tester).text, 'second');

    await send('second');
    await tester.enterText(find.byType(TextField), 'third');
    answers[1].complete(false);
    await tester.pump();
    await tester.pump();
    expect(box(tester).text, 'second\nthird');
    expect(sent, ['first', 'second']);
    await finishTest(tester);
  });

  testWidgets('each task keeps its unsent words while another is shown', (tester) async {
    Future<bool> onSend(RemoteMessage _) async => true;
    await pumpComposer(tester, draft: 'task:s1/a', onSend: onSend);
    await tester.enterText(find.byType(TextField), 'for a');
    await pumpComposer(tester, draft: 'task:s1/b', onSend: onSend);
    expect(box(tester).text, isEmpty);
    await tester.enterText(find.byType(TextField), 'for b');
    await pumpComposer(tester, draft: 'task:s1/a', onSend: onSend);
    expect(box(tester).text, 'for a');
    await pumpComposer(tester, draft: 'task:s1/b', onSend: onSend);
    expect(box(tester).text, 'for b');
    await finishTest(tester);
  });

  testWidgets('loads choices, shows model & thinking chips, picks model, and sends message', (tester) async {
    final sent = <RemoteMessage>[];
    await pumpComposer(
      tester,
      onSend: (m) async {
        sent.add(m);
        return true;
      },
    );
    await waitForChoices(tester, 1);

    expect(find.byType(ComposerModelChip), findsOneWidget);
    expect(find.text('Claude 4'), findsOneWidget);
    expect(find.byType(ComposerThinkingChip), findsOneWidget);
    expect(find.byType(AttachButton), findsOneWidget);

    // Open model picker sheet and choose GPT-4o (non-reasoning)
    await tester.tap(find.byType(ComposerModelChip));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(llmL10n.model), findsOneWidget);
    await tester.tap(find.text('GPT-4o'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('GPT-4o'), findsOneWidget);
    // GPT-4o has reasoning=false -> thinking chip hidden
    expect(find.byType(ComposerThinkingChip), findsNothing);

    // Enter text and tap send
    await tester.enterText(find.byType(EditableText), '  check disk  ');
    await tester.pump();
    await tester.tap(find.byType(ComposerButton));
    await tester.pump();

    expect(sent.length, 1);
    expect(sent.single.text, 'check disk');
    expect(sent.single.files, isEmpty);
    expect(sent.single.model?.id, 'gpt-4o');
    // Box cleared after send returned true
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, isEmpty);
    await finishTest(tester);
  });

  testWidgets('keeps text when onSend returns false', (tester) async {
    await pumpComposer(tester, onSend: (_) async => false);
    await waitForChoices(tester, 1);

    await tester.enterText(find.byType(EditableText), 'retry me');
    await tester.pump();
    await tester.tap(find.byType(ComposerButton));
    await tester.pump();

    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'retry me');
    await finishTest(tester);
  });

  testWidgets('shows stop button when empty and onStop is provided, switching to send when text entered', (tester) async {
    var stops = 0;
    var sends = 0;
    await pumpComposer(
      tester,
      onSend: (_) async {
        sends++;
        return true;
      },
      onStop: () => stops++,
    );
    await waitForChoices(tester, 1);

    // Empty box -> stop button
    await tester.tap(find.byType(ComposerButton));
    await tester.pump();
    expect(stops, 1);
    expect(sends, 0);

    // Non-empty box -> send button
    await tester.enterText(find.byType(EditableText), 'hello');
    await tester.pump();
    await tester.tap(find.byType(ComposerButton));
    await tester.pump();
    expect(stops, 1);
    expect(sends, 1);
    await finishTest(tester);
  });

  testWidgets('blocked disables input and hides attach button', (tester) async {
    var sends = 0;
    await pumpComposer(
      tester,
      blocked: true,
      onSend: (_) async {
        sends++;
        return true;
      },
    );
    await waitForChoices(tester, 1);

    expect(find.byType(AttachButton), findsNothing);
    await tester.tap(find.byType(ComposerButton));
    await tester.pump();
    expect(sends, 0);
    await finishTest(tester);
  });

  testWidgets('shows bypass warning for new task only when bypass is allowed', (tester) async {
    agent
      ..defaultMode = 'bypass'
      ..bypassAllowed = true;
    await pumpComposer(tester, onSend: (_) async => true);
    await waitForChoices(tester, 1);
    await pumpUntil(
      tester,
      () => find.byType(PermissionModeChip).evaluate().isNotEmpty,
    );

    expect(find.byType(PermissionModeChip), findsOneWidget);
    expect(find.text(app_locale.l10n.agentModeBypassWarn), findsOneWidget);

    // When bypassAllowed is false, falls back to manual and hides bypass warning
    agent.bypassAllowed = false;
    await tester.runAsync(
      () => container.read(remoteAgentTasksProvider.notifier).refresh(),
    );
    await tester.pump();
    expect(find.text(app_locale.l10n.agentModeBypassWarn), findsNothing);

    // Switching serverId reloads choices
    await pumpComposer(tester, serverId: 's2', onSend: (_) async => true);
    await waitForChoices(tester, 2);
    expect(agent.choicesCalls, greaterThanOrEqualTo(2));
    await finishTest(tester);
  });
}
