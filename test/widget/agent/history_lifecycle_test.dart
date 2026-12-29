import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show ChatMeta, LlmStores;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/ai/remote_agent.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/agent/history.dart';

import '../../helpers/fake_agent_health.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

class _RealHttp extends HttpOverrides {}

class _PagingAgent {
  _PagingAgent._(this._server);

  final HttpServer _server;
  int count = 0;
  int maxPerPage = RemoteAgentTasks.pageSize;
  int openEvents = 0;
  final List<Map<String, String>> flowReads = [];

  String get addr => 'http://127.0.0.1:${_server.port}';

  static Future<_PagingAgent> start() async {
    final agent = _PagingAgent._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    listenAgentTestServer(agent._server, agent._serve);
    return agent;
  }

  static String id(int i) => 't${i.toString().padLeft(3, '0')}';

  Map<String, Object?> _flow(int i) => {
    'id': id(i),
    'title': 'remote task $i',
    'status': 'done',
    'updatedAt': DateTime.utc(2026, 2, 1)
        .subtract(Duration(minutes: i))
        .toIso8601String(),
  };

  Future<void> _serve(HttpRequest req) async {
    if (await answerAgentHealth(req)) return;
    await req.drain<void>();
    final res = req.response..headers.contentType = ContentType.json;
    switch (req.uri.path) {
      case '/api/v1/login':
        res.write(jsonEncode({'token': 'tok'}));
      case '/api/v1/agent/flows':
        flowReads.add(req.uri.queryParameters);
        final reqLimit = int.parse(req.uri.queryParameters['limit'] ?? '50');
        final limit = reqLimit < maxPerPage ? reqLimit : maxPerPage;
        final before = req.uri.queryParameters['before'];
        final start = before == null ? 0 : int.parse(before.substring(1)) + 1;
        final end = (start + limit).clamp(0, count);
        res.write(jsonEncode({
          'flows': [for (var i = start; i < end; i++) _flow(i)],
          'configured': true,
          'defaultMode': 'auto',
          'bypassAllowed': false,
          if (end < count) 'next': id(end - 1),
        }));
      case '/api/v1/agent/events':
        res.headers
          ..contentType = ContentType('text', 'event-stream')
          ..chunkedTransferEncoding = false;
        final socket = await res.detachSocket();
        socket.done.ignore();
        openEvents++;
        try {
          socket.write(': ping\n\n');
          await socket.drain<void>().catchError((_) {});
        } finally {
          socket.destroy();
          openEvents--;
        }
        return;
      default:
        res.statusCode = 404;
    }
    await res.close();
  }

  Future<void> close() => _server.close(force: true);
}

final _servers = <String, Spi>{};

class _FakeServers extends ServersNotifier {
  @override
  ServersState build() => ServersState(
    servers: {..._servers},
    serverOrder: [..._servers.keys],
  );
}

class _FakeServer extends ServerNotifier {
  @override
  ServerState build(String id) => ServerState(
    spi: _servers[id]!,
    status: InitStatus.status,
    conn: ServerConn.finished,
    agentCapabilities: const MonitorCapabilities(
      access: MonitorAccess.granted,
      features: {MonitorFeature.agentMode},
      version: '0.6.0',
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(initRustLibForTest);

  late HttpOverrides? prevHttpOverrides;

  setUp(() async {
    prevHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = _RealHttp();
    await openTestDb();
    AgentChats.reset();
    RemoteAgentTasks.reset();
    AgentHistorySource.shown.value = null;
    _servers.clear();
  });

  tearDown(() async {
    RemoteAgentTasks.reset();
    AgentHistorySource.shown.value = null;
    AgentChats.reset();
    AppContainer.reset();
    _servers.clear();
    HttpOverrides.global = prevHttpOverrides;
    await closeTestDb();
  });

  Widget buildApp({
    required ProviderContainer container,
    required String? scope,
    int tick = 0,
  }) {
    return UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        builder: ResponsivePoints.builder,
        locale: const Locale('en'),
        localizationsDelegates: app_locale.appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) {
            app_locale.l10n = AppLocalizations.of(context)!;
            context.setLibL10n();
            return Scaffold(
              body: Column(
                children: [
                  SizedBox.shrink(key: ValueKey(tick)),
                  Expanded(
                    child: AgentHistoryPanel(
                      inSheet: false,
                      scope: scope,
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  SizeTransition? transitionOf(WidgetTester tester, String rowKey) {
    final rowFinder = find.byKey(ValueKey(rowKey));
    if (rowFinder.evaluate().isEmpty) return null;
    return tester.widget<SizeTransition>(
      find.descendant(of: rowFinder, matching: find.byType(SizeTransition)),
    );
  }

  Listenable panelListenable(WidgetTester tester) {
    return tester
        .widget<ListenableBuilder>(
          find.descendant(
            of: find.byType(AgentHistoryPanel),
            matching: find.byType(ListenableBuilder),
          ).first,
        )
        .listenable;
  }

  testWidgets(
    'initState stays context-free with untitled/orphan chats, initial rows skip arrival animation, and new rows animate once',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      LlmStores.chat.put(
        ChatMeta(
          id: 'c-untitled',
          title: null,
          updatedAt: DateTime(2026, 1, 3),
        ),
      );
      LlmStores.chat.put(
        ChatMeta(
          id: 'c-initial',
          title: 'Initial chat',
          scope: AgentScope.terminal('deleted-srv'),
          updatedAt: DateTime(2026, 1, 2),
        ),
      );

      await tester.pumpWidget(buildApp(container: container, scope: null));
      expect(tester.takeException(), isNull);

      // Initial rows are already at full height on the very first frame.
      expect(transitionOf(tester, 'local:c-untitled')?.sizeFactor.value, 1.0);
      expect(transitionOf(tester, 'local:c-initial')?.sizeFactor.value, 1.0);

      // Finish frame so the panel marks itself primed.
      await tester.pumpAndSettle();

      // Rebuilding the parent with the same scope reuses the merged Listenable.
      final beforeListenable = panelListenable(tester);
      await tester.pumpWidget(
        buildApp(container: container, scope: null, tick: 1),
      );
      expect(identical(panelListenable(tester), beforeListenable), isTrue);

      // A chat added after priming starts arriving at 0 and settles to 1.
      LlmStores.chat.put(
        ChatMeta(
          id: 'c-new',
          title: 'Arrived chat',
          updatedAt: DateTime(2026, 1, 4),
        ),
      );
      await tester.pump();
      expect(transitionOf(tester, 'local:c-new')?.sizeFactor.value, 0.0);

      // An unrelated rebuild during the arrival animation stays pure and keeps animating.
      await tester.pumpWidget(
        buildApp(container: container, scope: null, tick: 2),
      );
      expect(tester.takeException(), isNull);

      await tester.pumpAndSettle();
      expect(transitionOf(tester, 'local:c-new')?.sizeFactor.value, 1.0);
    },
  );

  testWidgets(
    'searching for localized untitled title matches untitled chats via didChangeDependencies',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      LlmStores.chat.put(
        ChatMeta(
          id: 'c-untitled',
          title: null,
          updatedAt: DateTime(2026, 1, 2),
        ),
      );
      LlmStores.chat.put(
        ChatMeta(
          id: 'c-named',
          title: 'Deploy nginx',
          updatedAt: DateTime(2026, 1, 1),
        ),
      );

      await tester.pumpWidget(buildApp(container: container, scope: null));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();
      await tester.enterText(
        find.byType(TextField),
        app_locale.l10n.askAiUntitledConversation.toLowerCase(),
      );
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text(app_locale.l10n.askAiUntitledConversation), findsOneWidget);
      expect(find.text('Deploy nginx'), findsNothing);

      // Switching scope while search is active defers provider updates out of didUpdateWidget.
      await tester.pumpWidget(
        buildApp(container: container, scope: AgentScope.terminal('srv-1')),
      );
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'didUpdateWidget updates follow/unfollow, rebuilds Listenable, and re-primes without animating existing rows',
    (tester) async {
      final agent = await tester.runAsync(_PagingAgent.start);
      addTearDown(() => tester.runAsync(agent!.close));
      agent!.count = 2;

      _servers['srv-a'] = seedMonitorServer(
        id: 'srv-a',
        name: 'alpha',
        url: agent.addr,
        pwd: 'pw',
      );
      LlmStores.chat.put(
        ChatMeta(
          id: 'c-term',
          title: 'Terminal chat',
          scope: AgentScope.terminal('srv-a'),
          updatedAt: DateTime(2026, 1, 2),
        ),
      );

      final container = ProviderContainer(
        overrides: [
          serversProvider.overrideWith(_FakeServers.new),
          serverProvider.overrideWith2((_) => _FakeServer()),
        ],
      );
      final unbind = AppContainer.bind(container);
      addTearDown(() {
        unbind();
        container.dispose();
      });

      Future<void> waitUntil(bool Function() condition) async {
        for (var i = 0; i < 60 && !condition(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
      }

      // Start app-wide: follows RemoteAgentTasks.
      await tester.pumpWidget(buildApp(container: container, scope: null));
      await waitUntil(() => agent.openEvents == 1);
      expect(
        agent.openEvents,
        1,
        reason:
            'servers=${RemoteAgentTasks.servers()}, errors=${RemoteAgentTasks.errors.value}, '
            'tasks=${RemoteAgentTasks.tasks.value}, loading=${RemoteAgentTasks.loading.value}',
      );
      final wideListenable = panelListenable(tester);

      // Switch in-place to terminal scope: unfollows remote and re-primes.
      await tester.pumpWidget(
        buildApp(container: container, scope: AgentScope.terminal('srv-a')),
      );
      expect(identical(panelListenable(tester), wideListenable), isFalse);
      expect(transitionOf(tester, 'local:c-term')?.sizeFactor.value, 1.0);
      await waitUntil(() => agent.openEvents == 0);
      expect(agent.openEvents, 0);

      // Switch back to app-wide: follows again.
      await tester.pumpWidget(buildApp(container: container, scope: null));
      await waitUntil(() => agent.openEvents == 1);
      expect(agent.openEvents, 1);

      // Disposing unfollows cleanly.
      await tester.pumpWidget(const SizedBox.shrink());
      await waitUntil(() => agent.openEvents == 0);
      expect(agent.openEvents, 0);
      RemoteAgentTasks.reset();
      await tester.pump(const Duration(seconds: 15));
    },
  );

  testWidgets(
    'long remote list waits for vertical scroll to bottom before calling RemoteAgentTasks.loadMore',
    (tester) async {
      tester.view.physicalSize = const Size(360, 400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final agent = await tester.runAsync(_PagingAgent.start);
      addTearDown(() => tester.runAsync(agent!.close));
      agent!.count = RemoteAgentTasks.pageSize + 10;

      _servers['srv-a'] = seedMonitorServer(
        id: 'srv-a',
        name: 'alpha',
        url: agent.addr,
        pwd: 'pw',
      );

      final container = ProviderContainer(
        overrides: [
          serversProvider.overrideWith(_FakeServers.new),
          serverProvider.overrideWith2((_) => _FakeServer()),
        ],
      );
      final unbind = AppContainer.bind(container);
      addTearDown(() {
        unbind();
        container.dispose();
      });

      Future<void> waitUntil(bool Function() condition) async {
        for (var i = 0; i < 80 && !condition(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
      }

      await tester.pumpWidget(buildApp(container: container, scope: null));
      await waitUntil(
        () => (RemoteAgentTasks.tasks.value['srv-a']?.length ?? 0) ==
            RemoteAgentTasks.pageSize,
      );
      await tester.pump();

      // First page fills well beyond the 400px viewport; loadMore must not run yet.
      expect(
        agent.flowReads.where((q) => q.containsKey('before')),
        isEmpty,
      );
      expect(RemoteAgentTasks.more.value.containsKey('srv-a'), isTrue);

      // Unrelated parent rebuilds and horizontal notifications never trigger loadMore.
      await tester.pumpWidget(
        buildApp(container: container, scope: null, tick: 1),
      );
      await tester.pump();
      ScrollUpdateNotification(
        metrics: FixedScrollMetrics(
          minScrollExtent: 0,
          maxScrollExtent: 0,
          pixels: 0,
          viewportDimension: 300,
          axisDirection: AxisDirection.right,
          devicePixelRatio: 1.0,
        ),
        context: tester.element(find.byType(SideBarList)),
        scrollDelta: 0,
      ).dispatch(tester.element(find.byType(SideBarList)));
      await tester.pump();
      expect(
        agent.flowReads.where((q) => q.containsKey('before')),
        isEmpty,
      );

      // Scroll the vertical list to the bottom -> triggers loadMore via NotificationListener.
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ),
      );
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pump();

      await waitUntil(
        () => (RemoteAgentTasks.tasks.value['srv-a']?.length ?? 0) ==
            RemoteAgentTasks.pageSize + 10,
      );
      expect(
        agent.flowReads.where((q) => q.containsKey('before')),
        hasLength(1),
      );
      expect(RemoteAgentTasks.more.value.containsKey('srv-a'), isFalse);

      RemoteAgentTasks.reset();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    },
  );

  testWidgets(
    'short remote list continues paginating across multiple pages when maxScrollExtent stays 0',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final agent = await tester.runAsync(_PagingAgent.start);
      addTearDown(() => tester.runAsync(agent!.close));
      // 3 short pages of 2 tasks each: all 6 tasks still fit in the 800px viewport.
      agent!.count = 6;
      agent.maxPerPage = 2;

      _servers['srv-a'] = seedMonitorServer(
        id: 'srv-a',
        name: 'alpha',
        url: agent.addr,
        pwd: 'pw',
      );

      final container = ProviderContainer(
        overrides: [
          serversProvider.overrideWith(_FakeServers.new),
          serverProvider.overrideWith2((_) => _FakeServer()),
        ],
      );
      final unbind = AppContainer.bind(container);
      addTearDown(() {
        unbind();
        container.dispose();
      });

      Future<void> waitUntil(bool Function() condition) async {
        for (var i = 0; i < 100 && !condition(); i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
      }

      await tester.pumpWidget(buildApp(container: container, scope: null));
      await waitUntil(
        () => (RemoteAgentTasks.tasks.value['srv-a']?.length ?? 0) == 6,
      );
      await tester.pump();

      expect(
        agent.flowReads.where((q) => q.containsKey('before')),
        hasLength(2),
      );
      expect(RemoteAgentTasks.more.value, isEmpty);
      expect(find.text('remote task 0'), findsOneWidget);
      expect(find.text('remote task 5'), findsOneWidget);

      RemoteAgentTasks.reset();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    },
  );
}
