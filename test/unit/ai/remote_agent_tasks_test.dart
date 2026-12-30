/// `remoteAgentTasksProvider` against a loopback agent: which servers are
/// listed, how pages are read and kept, what a server that stops offering
/// Agent mode leaves behind (nothing), `autoDispose` pause/resume/dispose
/// lifecycle, and container isolation.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_pi_llm/fl_pi_llm.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/monitor/http_agent.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_agent.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/ai/remote_agent.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';

import '../../helpers/fake_agent_health.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

/// An agent with [count] tasks, newest first, served
/// [RemoteAgentTasksNotifier.pageSize] at a time behind a `before` cursor.
class _Agent {
  _Agent._(this._server);

  final HttpServer _server;
  var count = 0;

  /// Answers the next list read with a 500.
  var failNext = false;

  /// Holds list reads until completed, to catch two in flight.
  Completer<void>? hold;

  final reads = <Map<String, String>>[];

  /// Event streams the agent holds open now.
  var openEvents = 0;

  String get addr => 'http://127.0.0.1:${_server.port}';

  static Future<_Agent> start() async {
    final agent = _Agent._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    listenAgentTestServer(agent._server, agent._serve);
    return agent;
  }

  static String id(int i) => 't${i.toString().padLeft(3, '0')}';

  Map<String, Object?> flow(int i) => {
    'id': id(i),
    'title': 'task $i',
    'status': 'done',
    // Newest first: a higher index is older.
    'updatedAt': DateTime.utc(
      2026,
      1,
      1,
    ).subtract(Duration(minutes: i)).toIso8601String(),
  };

  Future<void> _serve(HttpRequest req) async {
    if (await answerAgentHealth(req)) return;
    await req.drain<void>();
    final res = req.response..headers.contentType = ContentType.json;
    switch (req.uri.path) {
      case '/api/v1/login':
        res.write(jsonEncode({'token': 't'}));
      case '/api/v1/agent/flows':
        reads.add(req.uri.queryParameters);
        await hold?.future;
        if (failNext) {
          failNext = false;
          res
            ..statusCode = 500
            ..write(jsonEncode({'error': 'boom'}));
          break;
        }
        final limit = int.parse(req.uri.queryParameters['limit'] ?? '50');
        final before = req.uri.queryParameters['before'];
        final start = before == null ? 0 : int.parse(before.substring(1)) + 1;
        final end = (start + limit).clamp(0, count);
        res.write(
          jsonEncode({
            'flows': [for (var i = start; i < end; i++) flow(i)],
            'configured': true,
            'defaultMode': 'auto',
            'bypassAllowed': true,
            if (end < count) 'next': id(end - 1),
          }),
        );
      case '/api/v1/agent/events':
        // Held open, as the agent does; nothing to say.
        // Only a ping, as an idle agent sends: nothing the stream yields. The
        // socket is detached because `HttpResponse.done` never learns that
        // the client went away; a read on the socket does.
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

final class _ServerFixture {
  final servers = <String, Spi>{};
  final offering = <String>{};

  ProviderContainer createContainer() => ProviderContainer(
    overrides: [
      serversProvider.overrideWith(() => _Servers(this)),
      serverProvider.overrideWith2((_) => _Server(this)),
    ],
  );

  void serve(
    ProviderContainer container,
    List<String> ids, {
    required _Agent agent,
    Set<String> offering = const {},
    Set<String> ssh = const {},
  }) {
    servers
      ..clear()
      ..addAll({
        for (final id in ids)
          id: ssh.contains(id)
              ? seedSshServer(id: id, name: 'srv-$id', host: '10.0.0.1')
              : seedMonitorServer(
                  id: id,
                  name: 'srv-$id',
                  url: agent.addr,
                  pwd: 'pw',
                ),
      });
    this.offering
      ..clear()
      ..addAll(offering);
    container.invalidate(serversProvider);
    for (final id in ids) {
      container.invalidate(serverProvider(id));
    }
  }
}

class _Servers extends ServersNotifier {
  _Servers(this._fixture);
  final _ServerFixture _fixture;

  @override
  ServersState build() => ServersState(
    servers: {..._fixture.servers},
    serverOrder: [..._fixture.servers.keys],
  );
}

class _Server extends ServerNotifier {
  _Server(this._fixture);
  final _ServerFixture _fixture;

  @override
  ServerState build(String id) => ServerState(
    spi: _fixture.servers[id]!,
    status: InitStatus.status,
    conn: ServerConn.finished,
    agentCapabilities: MonitorCapabilities(
      access: MonitorAccess.granted,
      features: {if (_fixture.offering.contains(id)) MonitorFeature.agentMode},
      version: '0.4.0',
    ),
  );
}

class _RealHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _ServerFixture fixture;
  late ProviderContainer container;
  late _Agent agent;

  setUpAll(initRustLibForTest);

  setUp(() async {
    HttpOverrides.global = _RealHttp();
    await openTestDb();
    AgentChats.reset();
    agent = await _Agent.start();
    fixture = _ServerFixture();
    container = fixture.createContainer();
  });

  tearDown(() async {
    container.dispose();
    AgentChats.reset();
    await agent.close();
    await closeTestDb();
  });

  void serve(
    List<String> ids, {
    Set<String> offering = const {},
    Set<String> ssh = const {},
  }) => fixture.serve(
    container,
    ids,
    agent: agent,
    offering: offering,
    ssh: ssh,
  );

  ProviderSubscription<RemoteAgentTasksState> watchRemote([
    ProviderContainer? target,
  ]) {
    final c = target ?? container;
    final sub = c.listen(remoteAgentTasksProvider, (_, _) {});
    addTearDown(sub.close);
    return sub;
  }

  RemoteAgentTasksState readState([ProviderContainer? target]) =>
      (target ?? container).read(remoteAgentTasksProvider);

  RemoteAgentTasksNotifier readNotifier([ProviderContainer? target]) =>
      (target ?? container).read(remoteAgentTasksProvider.notifier);

  List<String> ids(String server, [ProviderContainer? target]) => [
    if (readState(target).tasks[server] case final list?)
      for (final f in list) f.id,
  ];

  Future<void> waitForOpenEvents(_Agent target, int expected) async {
    for (var i = 0; i < 100 && target.openEvents != expected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(target.openEvents, expected);
  }

  test('lists the servers whose agent offers Agent mode, in order', () {
    serve(['a', 'b', 'c', 'd'], offering: {'a', 'c', 'd'}, ssh: {'d'});
    watchRemote();

    expect([for (final s in readState().servers) s.id], ['a', 'c']);
    expect(readState().servers.first.name, 'srv-a');
  });

  test('the first page fills the list, its modes and the cursor', () async {
    agent.count = RemoteAgentTasksNotifier.pageSize + 10;
    serve(['a'], offering: {'a'});
    watchRemote();

    await readNotifier().refresh();

    expect(ids('a'), hasLength(RemoteAgentTasksNotifier.pageSize));
    expect(ids('a').first, _Agent.id(0));
    expect(
      readState().modes['a'],
      (defaultMode: LlmPermissionMode.auto, bypassAllowed: true),
    );
    expect(
      readState().more['a'],
      _Agent.id(RemoteAgentTasksNotifier.pageSize - 1),
    );
    expect(readState().loading, isEmpty);
  });

  test('the next page is added once, and a second ask while it reads is not made', () async {
    agent.count = RemoteAgentTasksNotifier.pageSize + 10;
    serve(['a'], offering: {'a'});
    watchRemote();
    await readNotifier().refresh();

    agent.hold = Completer<void>();
    final first = readNotifier().loadMore('a');
    await pumpEventQueue();
    expect(readNotifier().loadingMore('a'), isTrue);
    await readNotifier().loadMore('a');
    agent.hold!.complete();
    await first;

    expect(agent.reads.where((q) => q.containsKey('before')), hasLength(1));
    expect(ids('a'), hasLength(RemoteAgentTasksNotifier.pageSize + 10));
    expect(
      ids('a').toSet(),
      hasLength(RemoteAgentTasksNotifier.pageSize + 10),
      reason: 'no task twice',
    );
    expect(
      readState().more,
      isNot(contains('a')),
      reason: 'the list is whole',
    );
  });

  test('a refresh keeps what was read past the first page, and the list whole', () async {
    agent.count = RemoteAgentTasksNotifier.pageSize + 10;
    serve(['a'], offering: {'a'});
    watchRemote();
    await readNotifier().refresh();
    await readNotifier().loadMore('a');

    await readNotifier().refresh();

    expect(ids('a'), hasLength(RemoteAgentTasksNotifier.pageSize + 10));
    expect(readState().more, isNot(contains('a')));
  });

  test('a failed read says why, and the next one that works clears it', () async {
    agent.count = 3;
    serve(['a'], offering: {'a'});
    watchRemote();

    agent.failNext = true;
    await readNotifier().refresh();
    expect(readState().errors, contains('a'));

    await readNotifier().refresh();
    expect(readState().errors, isNot(contains('a')));
    expect(ids('a'), hasLength(3));
  });

  test('a server that stops offering Agent mode leaves nothing behind', () async {
    agent.count = 3;
    serve(['a'], offering: {'a'});
    watchRemote();
    await readNotifier().refresh();
    readNotifier().select((serverId: 'a', flowId: _Agent.id(0)));
    agent.failNext = true;
    await readNotifier().refresh();
    expect(ids('a'), hasLength(3));
    expect(readState().errors, contains('a'));

    serve(['a']);
    await pumpEventQueue();

    expect(readState().tasks, isNot(contains('a')));
    expect(readState().modes, isNot(contains('a')));
    expect(readState().errors, isNot(contains('a')));
    expect(readState().selected, isNull);
  });

  test('a server dropped lets go of its event stream, idle as it is', () async {
    agent.count = 1;
    serve(['a'], offering: {'a'});
    watchRemote();
    await waitForOpenEvents(agent, 1);

    serve(['a']);
    await waitForOpenEvents(agent, 0);
  });

  test('no stream is held for an app that is not on screen', () async {
    addTearDown(() {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
    });
    agent.count = 1;
    serve(['a'], offering: {'a'});
    final heard = <MonitorAgentEvent>[];
    watchRemote();
    final sub = readNotifier().events('a').listen(heard.add);
    addTearDown(sub.cancel);

    void lifecycle(List<AppLifecycleState> states) => states.forEach(
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged,
    );

    await waitForOpenEvents(agent, 1);
    lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden]);
    await waitForOpenEvents(agent, 0);
    expect(heard, isEmpty);
    lifecycle([AppLifecycleState.inactive, AppLifecycleState.resumed]);
    await waitForOpenEvents(agent, 1);
    // What came meanwhile is to be read.
    expect(heard, [isA<MonitorAgentResyncEvent>()]);

    // Full background -> pause -> detach transitions also keep the stream closed.
    lifecycle([
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]);
    await waitForOpenEvents(agent, 0);
    lifecycle([
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    await waitForOpenEvents(agent, 1);
    lifecycle([
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.detached,
    ]);
    await waitForOpenEvents(agent, 0);
  });

  test('initial watch skips initial _load while backgrounded until foregrounded', () async {
    addTearDown(() {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
    });
    agent.count = 2;
    serve(['a'], offering: {'a'});

    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.hidden,
    );
    watchRemote();

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(agent.reads, isEmpty);
    expect(agent.openEvents, 0);

    // Coming back to foreground triggers both event stream and initial load.
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.inactive,
    );
    for (var i = 0; i < 100 && (agent.openEvents == 0 || ids('a').isEmpty); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(agent.openEvents, 1);
    expect(ids('a'), hasLength(2));
  });

  test('autoDispose ref.onCancel pauses event streams and ref.onResume resumes them', () async {
    agent.count = 2;
    serve(['a'], offering: {'a'});
    final heard = <MonitorAgentEvent>[];
    final sub = watchRemote();
    final eventSub = readNotifier().events('a').listen(heard.add);
    addTearDown(eventSub.cancel);

    await waitForOpenEvents(agent, 1);
    for (var i = 0; i < 100 && ids('a').isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    readNotifier().select((serverId: 'a', flowId: _Agent.id(0)));
    expect(ids('a'), hasLength(2));

    // Pausing the only subscription triggers ref.onCancel -> stops SSE stream
    // without disposing cached tasks or selection.
    sub.pause();
    await waitForOpenEvents(agent, 0);
    expect(ids('a'), hasLength(2));
    expect(readState().selected, (serverId: 'a', flowId: _Agent.id(0)));

    // Resuming triggers ref.onResume -> reconnects SSE and emits resync.
    sub.resume();
    await waitForOpenEvents(agent, 1);
    expect(heard, [isA<MonitorAgentResyncEvent>()]);
    expect(readState().selected, (serverId: 'a', flowId: _Agent.id(0)));
  });

  test('autoDispose closes links, disposes AppLifecycleListener, clears AgentChats hook, and preserves session newOn', () async {
    addTearDown(() {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
    });
    agent.count = 2;
    serve(['a'], offering: {'a'});
    final sub = container.listen(remoteAgentTasksProvider, (_, _) {});
    var eventsClosed = false;
    final eventSub = readNotifier().events('a').listen(
      (_) {},
      onDone: () => eventsClosed = true,
    );
    addTearDown(eventSub.cancel);

    await waitForOpenEvents(agent, 1);
    readNotifier().select((serverId: 'a', flowId: _Agent.id(0)));
    container.read(remoteAgentNewOnProvider.notifier).set('a');
    expect(AgentChats.onAppScopeSelected, isNotNull);

    // Dropping the last listener auto-disposes the provider cleanly.
    sub.close();
    await waitForOpenEvents(agent, 0);
    await pumpEventQueue();
    for (var i = 0; i < 50 && !eventsClosed; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(eventsClosed, isTrue);
    expect(AgentChats.onAppScopeSelected, isNull);

    // Session-scoped newOn survives autoDispose across tab revisits.
    expect(container.read(remoteAgentNewOnProvider), 'a');

    // Disposed AppLifecycleListener must not reopen streams on lifecycle changes.
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.hidden,
    );
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(agent.openEvents, 0);

    // Re-subscribing later starts cleanly from fresh state while keeping newOn.
    watchRemote();
    await waitForOpenEvents(agent, 1);
    expect(container.read(remoteAgentNewOnProvider), 'a');
  });

  test('separate ProviderContainers isolate tasks, links, selection, and newOn', () async {
    final agentB = await _Agent.start();
    addTearDown(agentB.close);
    agent.count = 2;
    agentB.count = 4;

    final fixtureB = _ServerFixture();
    final containerB = fixtureB.createContainer();
    addTearDown(containerB.dispose);

    serve(['a'], offering: {'a'});
    fixtureB.serve(containerB, ['b'], agent: agentB, offering: {'b'});

    watchRemote(container);
    final subB = containerB.listen(remoteAgentTasksProvider, (_, _) {});

    await Future.wait([
      readNotifier(container).refresh(),
      readNotifier(containerB).refresh(),
    ]);
    await waitForOpenEvents(agent, 1);
    await waitForOpenEvents(agentB, 1);

    readNotifier(container).select((serverId: 'a', flowId: _Agent.id(0)));
    container.read(remoteAgentNewOnProvider.notifier).set('a');
    containerB.read(remoteAgentNewOnProvider.notifier).set('b');

    expect(ids('a', container), hasLength(2));
    expect(readState(container).tasks, isNot(contains('b')));
    expect(ids('b', containerB), hasLength(4));
    expect(readState(containerB).tasks, isNot(contains('a')));
    expect(readState(container).selected, (serverId: 'a', flowId: _Agent.id(0)));
    expect(readState(containerB).selected, isNull);
    expect(container.read(remoteAgentNewOnProvider), 'a');
    expect(containerB.read(remoteAgentNewOnProvider), 'b');

    // Disposing containerB closes only containerB's stream and leaves containerA intact.
    subB.close();
    containerB.dispose();
    await waitForOpenEvents(agentB, 0);
    expect(agent.openEvents, 1);
    expect(ids('a', container), hasLength(2));
    expect(readState(container).selected, (serverId: 'a', flowId: _Agent.id(0)));
    expect(container.read(remoteAgentNewOnProvider), 'a');
    expect(AgentChats.onAppScopeSelected, isNotNull);
  });

  test('RemoteAgentTasksNotifier.run separates missing server from void/value results and always throws on agent switch', () async {
    agent.count = 2;
    serve(['a', 'ssh-only'], offering: {'a'}, ssh: {'ssh-only'});
    watchRemote();

    // Missing or non-Monitor server returns RemoteAgentServerMissing.
    final missing = await readNotifier().run('unknown', (_) async => 'ok');
    expect(missing, isA<RemoteAgentServerMissing<String>>());
    final sshOnly = await readNotifier().run('ssh-only', (_) async {});
    expect(sshOnly, isA<RemoteAgentServerMissing<void>>());

    // Valid value and void actions return RemoteAgentRan cleanly without dummy returns.
    Set<String>? seenEndpoints;
    final ranValue = await readNotifier().run(
      'a',
      (c) async => (await c.agentFlows(limit: 1)).flows.length,
      onAgentEndpoints: (eps) => seenEndpoints = eps,
    );
    expect(
      ranValue,
      isA<RemoteAgentRan<int>>().having((r) => r.value, 'value', 1),
    );
    expect(seenEndpoints, isNotNull);

    final ranVoid = await readNotifier().run<void>(
      'a',
      (_) async {},
      expectedAgentEndpoints: seenEndpoints,
    );
    expect(ranVoid, isA<RemoteAgentRan<void>>());

    // Mismatched expectedAgentEndpoints always throws RemoteAgentSwitchedException.
    await expectLater(
      readNotifier().run(
        'a',
        (_) async => 'never',
        expectedAgentEndpoints: const {'url:https://other.invalid'},
      ),
      throwsA(isA<RemoteAgentSwitchedException>()),
    );
  });
}
