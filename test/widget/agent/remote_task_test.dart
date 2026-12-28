import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show ComposerButton;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/ai/remote_agent.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/agent/remote_composer.dart';
import 'package:server_box/view/page/agent/remote_task.dart';

import '../../helpers/fake_agent_health.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

class _RealHttp extends HttpOverrides {}

class _FakeAgent {
  _FakeAgent._(this._server);
  final HttpServer _server;

  Map<String, Object?>? flowDetail;
  int flowStatusCode = 200;
  int flowReads = 0;
  Future<void> Function(int readIndex)? onFlowRead;

  /// Before an answer's own request is answered.
  Future<void> Function()? onAnswer;
  StreamController<String>? sseController;
  final List<HttpResponse> _sseResponses = [];
  final List<Map<String, dynamic>> answers = [];
  final List<Map<String, dynamic>> replies = [];
  int stopCalls = 0;

  String get addr => 'http://127.0.0.1:${_server.port}';

  static Future<_FakeAgent> start() async {
    final agent = _FakeAgent._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    listenAgentTestServer(agent._server, agent._serve);
    return agent;
  }

  Future<void> _serve(HttpRequest req) async {
    if (await answerAgentHealth(req)) return;
    final bodyStr = await utf8.decoder.bind(req).join();
    final res = req.response..headers.contentType = ContentType.json;
    final path = req.uri.path;
    if (path == '/api/v1/login') {
      res.write(jsonEncode({'token': 'tok'}));
    } else if (path == '/api/v1/agent/flows') {
      res.write(jsonEncode({
        'flows': const <Object?>[],
        'configured': true,
        'defaultMode': 'auto',
        'bypassAllowed': false,
      }));
    } else if (path == '/api/v1/agent/choices') {
      res.write(jsonEncode({
        'models': const <Object?>[],
        'thinkingLevels': const <String>[],
        'thinkingLevel': 'off',
      }));
    } else if (path == '/api/v1/agent/events') {
      final ctrl = sseController;
      if (ctrl == null) {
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
      }
      res
        ..bufferOutput = false
        ..headers.contentType = ContentType('text', 'event-stream')
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      res.write(': ping\n\n');
      await res.flush();
      _sseResponses.add(res);
      final done = Completer<void>();
      var writeChain = Future<void>.value();
      late StreamSubscription<String> sub;
      sub = ctrl.stream.listen(
        (frame) {
          writeChain = writeChain.then((_) async {
            if (done.isCompleted) return;
            res.write('data: $frame\n\n');
            await res.flush();
          }).catchError((_) {
            if (!done.isCompleted) done.complete();
          });
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );
      unawaited(res.done.catchError((_) {}).whenComplete(() {
        if (!done.isCompleted) done.complete();
      }));
      await done.future;
      await sub.cancel();
      _sseResponses.remove(res);
      await res.close().catchError((_) {});
      return;
    } else if (path == '/api/v1/agent/flows/f1') {
      final readIndex = ++flowReads;
      if (onFlowRead case final hook?) {
        await hook(readIndex);
      }
      res.statusCode = flowStatusCode;
      if (flowStatusCode == 200 && flowDetail != null) {
        res.write(jsonEncode(flowDetail));
      } else {
        res.write(jsonEncode({'error': 'not found'}));
      }
    } else if (path == '/api/v1/agent/flows/f1/answer') {
      answers.add(jsonDecode(bodyStr) as Map<String, dynamic>);
      await onAnswer?.call();
      res.write(jsonEncode({'ok': true}));
    } else if (path == '/api/v1/agent/flows/f1/reply') {
      replies.add(jsonDecode(bodyStr) as Map<String, dynamic>);
      res.write(jsonEncode({
        'id': 'f1',
        'title': 'Check logs',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      }));
    } else if (path == '/api/v1/agent/flows/f1/stop') {
      stopCalls++;
      res.write(jsonEncode({'ok': true}));
    } else {
      res.statusCode = 404;
    }
    await res.close();
  }

  /// Ends the event streams, as a lost connection does.
  Future<void> dropStreams() async {
    for (final r in [..._sseResponses]) {
      await r.close().catchError((_) {});
    }
  }

  Future<void> close() async {
    await sseController?.close();
    for (final r in [..._sseResponses]) {
      await r.close().catchError((_) {});
    }
    _sseResponses.clear();
    await _server.close(force: true);
  }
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

  setUpAll(() async {
    await initRustLibForTest();
    container = ProviderContainer(
      overrides: [
        serversProvider.overrideWith(_FakeServersNotifier.new),
        serverProvider.overrideWith2((_) => _FakeServerNotifier()),
      ],
    );
    final unbind = AppContainer.bind(container);
    addTearDown(() {
      unbind();
      container.dispose();
    });
  });

  setUp(() async {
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
      );
    container.invalidate(serversProvider);
    container.invalidate(serverProvider('s1'));
  });

  tearDown(() async {
    RemoteAgentTasks.reset();
    await agent.close();
    await closeTestDb();
    HttpOverrides.global = prevHttp;
  });

  Future<void> pumpTask(
    WidgetTester tester, {
    String flowId = 'f1',
    List<String>? capturedTitles,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: app_locale.appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return Scaffold(
                body: RemoteTaskView(
                  task: (serverId: 's1', flowId: flowId),
                  header: (title, actions) {
                    capturedTitles?.add(title);
                    return Text(title);
                  },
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

  Future<void> waitForLoad(WidgetTester tester) => pumpUntil(
    tester,
    () =>
        agent.flowReads > 0 &&
        find.byType(CircularProgressIndicator).evaluate().isEmpty,
  );

  Future<void> finishTest(WidgetTester tester) async {
    RemoteAgentTasks.reset();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 15));
  }

  testWidgets('shows agentRemoteGone when flow returns 404', (tester) async {
    agent.flowStatusCode = 404;
    await pumpTask(tester);
    await waitForLoad(tester);

    expect(find.text(app_locale.l10n.agentRemoteGone), findsOneWidget);
    await finishTest(tester);
  });

  testWidgets('renders loaded flow, live output, failed error line, and supports reply & stop', (tester) async {
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Check logs',
        'status': 'failed',
        'line': 'Command exited with 1',
        'mode': 'auto',
      },
      'entries': const <Object?>[],
      'output': {
        'lines': [
          ['stdout', 'line-one'],
          ['stdout', 'line-two'],
        ],
      },
    };
    final titles = <String>[];
    await pumpTask(tester, capturedTitles: titles);
    await waitForLoad(tester);

    expect(titles.last, 'Check logs');
    expect(find.text(app_locale.l10n.agentRemoteStatus('Alpha', 'failed')), findsOneWidget);
    expect(find.text('line-one\nline-two'), findsOneWidget);
    expect(find.text('Command exited with 1'), findsOneWidget);

    // Send a reply -> flow transitions to running
    final replyField = find.descendant(
      of: find.byType(RemoteComposer),
      matching: find.byType(EditableText),
    );
    await tester.enterText(replyField, 'try again');
    await tester.pump();
    await tester.tap(find.byType(ComposerButton));
    await pumpUntil(
      tester,
      () =>
          agent.replies.isNotEmpty &&
          find
              .text(app_locale.l10n.agentRemoteStatus('Alpha', 'running'))
              .evaluate()
              .isNotEmpty,
    );

    expect(agent.replies.length, 1);
    expect(agent.replies.single['text'], 'try again');

    // Now flow is running & composer is empty -> tapping ComposerButton calls stop
    await tester.tap(find.byType(ComposerButton));
    await pumpUntil(tester, () => agent.stopCalls > 0);
    expect(agent.stopCalls, 1);
    await finishTest(tester);
  });

  testWidgets('opens at its end, and follows what is added until scrolled up', (tester) async {
    Map<String, Object?> detail(int count) => {
      'flow': {'id': 'f1', 'title': 'Long', 'status': 'running', 'line': '', 'mode': 'auto'},
      'entries': [
        for (var i = 0; i < count; i++)
          {
            'id': 'e$i',
            'seq': i,
            'type': 'message',
            'message': {
              'role': i.isEven ? 'user' : 'assistant',
              'content': [
                {'type': 'text', 'text': 'message $i.'},
              ],
            },
          },
      ],
    };
    final sse = StreamController<String>.broadcast();
    agent
      ..sseController = sse
      ..flowDetail = detail(40);
    await pumpTask(tester);
    await waitForLoad(tester);
    expect(find.textContaining('message 39.'), findsOneWidget);

    Future<void> grow(int count) async {
      agent.flowDetail = detail(count);
      final reads = agent.flowReads;
      sse.add(jsonEncode({'type': 'resync'}));
      await pumpUntil(tester, () => agent.flowReads > reads);
      await tester.pump();
    }

    await grow(42);
    expect(find.textContaining('message 41.'), findsOneWidget);

    // Reading further up: an answer goes on being written without moving it.
    final list = find.byType(ListView);
    await tester.drag(list, const Offset(0, 900));
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('message 41.'), findsNothing);
    final at = tester.widget<ListView>(list).controller!.offset;
    final beforeCount =
        tester.widget<ListView>(list).childrenDelegate.estimatedChildCount!;
    sse.add(
      jsonEncode({
        'type': 'output',
        'id': 'f1',
        'lines': [
          [1, 'more'],
        ],
      }),
    );
    await pumpUntil(
      tester,
      () =>
          tester.widget<ListView>(list).childrenDelegate.estimatedChildCount! >
          beforeCount,
    );
    expect(
      tester.widget<ListView>(list).childrenDelegate.estimatedChildCount!,
      greaterThan(beforeCount),
    );
    await tester.pump();
    expect(tester.widget<ListView>(list).controller!.offset, at);

    // A message of the person's brings it back.
    await grow(43);
    expect(find.textContaining('message 42.'), findsOneWidget);
    await finishTest(tester);
  });

  testWidgets('confirm pending card sends run answer', (tester) async {
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Restart nginx',
        'status': 'waiting',
        'line': '',
        'mode': 'manual',
        'waiting': 'confirm',
      },
      'entries': const <Object?>[],
      'pending': {
        'id': 'p1',
        'kind': 'confirm',
        'title': 'Approve command',
        'summary': 'Will reload nginx',
        'command': 'systemctl reload nginx',
        'allowRule': 'systemctl reload *',
      },
    };
    await pumpTask(tester);
    await waitForLoad(tester);

    expect(find.text('Approve command'), findsOneWidget);
    expect(find.text('Will reload nginx'), findsOneWidget);
    expect(find.text('systemctl reload nginx'), findsOneWidget);
    expect(find.text(app_locale.l10n.agentRemoteAlways('systemctl reload *')), findsOneWidget);

    await tester.tap(find.text(libL10n.run));
    await pumpUntil(tester, () => agent.answers.isNotEmpty);

    expect(agent.answers.length, 1);
    expect(agent.answers.single['id'], 'p1');
    expect(agent.answers.single['action'], 'run');
    await finishTest(tester);
  });

  testWidgets('an answer leaves the question that came after it', (tester) async {
    final sse = agent.sseController = StreamController<String>.broadcast();
    agent.flowDetail = {
      'flow': {'id': 'f1', 'title': 'Restart nginx', 'status': 'waiting', 'line': '', 'mode': 'manual', 'waiting': 'confirm'},
      'entries': const <Object?>[],
      'pending': {'id': 'p1', 'kind': 'confirm', 'title': 'Approve command', 'command': 'sudo systemctl reload nginx'},
    };
    // The next question is on its way before the answer's request is done.
    agent.onAnswer = () async {
      sse.add(jsonEncode({
        'type': 'pending',
        'id': 'f1',
        'pending': {'id': 'p2', 'kind': 'sudo', 'title': 'Password needed', 'user': 'admin', 'command': 'systemctl reload nginx'},
      }));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    };
    await pumpTask(tester);
    await waitForLoad(tester);
    await pumpUntil(tester, () => sse.hasListener);

    await tester.tap(find.text(libL10n.run));
    await pumpUntil(tester, () => find.text('Password needed').evaluate().isNotEmpty);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();
    expect(agent.answers.single['id'], 'p1');
    expect(find.text('Password needed'), findsOneWidget);
    await finishTest(tester);
  });

  testWidgets('a stream that was lost and comes back reads the task again', (tester) async {
    final sse = agent.sseController = StreamController<String>.broadcast();
    Map<String, Object?> detail(String status, List<String> said) => {
      'flow': {'id': 'f1', 'title': 'Live task', 'status': status, 'line': '', 'mode': 'auto'},
      'entries': [
        for (final (i, text) in said.indexed)
          {
            'id': 'e$i',
            'seq': i + 1,
            'type': 'message',
            'message': {'role': 'user', 'content': [{'type': 'text', 'text': text}]},
          },
      ],
    };
    agent.flowDetail = detail('running', ['first']);
    await pumpTask(tester);
    await waitForLoad(tester);
    await pumpUntil(tester, () => sse.hasListener);
    expect(find.text('first'), findsOneWidget);
    final read = agent.flowReads;

    agent.flowDetail = detail('done', ['first', 'said meanwhile']);
    await tester.runAsync(agent.dropStreams);
    await pumpUntil(tester, () => !sse.hasListener);
    await tester.pump(const Duration(seconds: 2));
    await pumpUntil(tester, () => agent.flowReads > read);
    expect(find.text('said meanwhile'), findsOneWidget);
    await finishTest(tester);
  });

  testWidgets('a read that fails leaves the task there, with another try', (tester) async {
    final sse = agent.sseController = StreamController<String>.broadcast();
    agent.flowDetail = {
      'flow': {'id': 'f1', 'title': 'Live task', 'status': 'done', 'line': '', 'mode': 'auto'},
      'entries': [
        {
          'id': 'e1',
          'seq': 1,
          'type': 'message',
          'message': {'role': 'user', 'content': [{'type': 'text', 'text': 'first'}]},
        },
      ],
    };
    await pumpTask(tester);
    await waitForLoad(tester);
    await pumpUntil(tester, () => sse.hasListener);

    agent.flowStatusCode = 500;
    sse.add(jsonEncode({'type': 'resync'}));
    await pumpUntil(tester, () => find.text(libL10n.retry).evaluate().isNotEmpty);
    expect(find.text(libL10n.retry), findsOneWidget);
    expect(find.text('first'), findsOneWidget);

    agent.flowStatusCode = 200;
    agent.flowDetail = {
      'flow': {'id': 'f1', 'title': 'Live task', 'status': 'done', 'line': '', 'mode': 'auto'},
      'entries': [
        {
          'id': 'e1',
          'seq': 1,
          'type': 'message',
          'message': {'role': 'user', 'content': [{'type': 'text', 'text': 'first'}]},
        },
        {
          'id': 'e2',
          'seq': 2,
          'type': 'message',
          'message': {'role': 'assistant', 'content': [{'type': 'text', 'text': 'recovered'}]},
        },
      ],
    };
    final read = agent.flowReads;
    await tester.tap(find.text(libL10n.retry));
    await pumpUntil(tester, () => agent.flowReads > read && find.text('recovered').evaluate().isNotEmpty);
    expect(agent.flowReads, greaterThan(read));
    expect(find.text(libL10n.retry), findsNothing);
    expect(find.text('recovered'), findsOneWidget);
    await finishTest(tester);
  });

  testWidgets('danger pending card gates Run anyway behind confirmText', (tester) async {
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Clean disk',
        'status': 'waiting',
        'line': '',
        'mode': 'manual',
        'waiting': 'danger',
      },
      'entries': const <Object?>[],
      'pending': {
        'id': 'p2',
        'kind': 'danger',
        'title': 'Dangerous command',
        'command': 'rm -rf /tmp/old',
        'confirmText': 'DELETE',
        'alternatives': ['ls /tmp/old'],
      },
    };
    await pumpTask(tester);
    await waitForLoad(tester);

    expect(find.text('Dangerous command'), findsOneWidget);
    expect(find.text('ls /tmp/old'), findsOneWidget);

    // Run anyway is disabled until confirmText matches
    await tester.tap(find.text(app_locale.l10n.agentRemoteRunAnyway));
    await tester.pump();
    expect(agent.answers, isEmpty);

    // Type exact confirmText into the pending card's TextField
    final confirmField = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.labelText == app_locale.l10n.agentRemoteTypeToRun('DELETE'),
    );
    await tester.enterText(confirmField, 'DELETE');
    await tester.pump();

    await tester.tap(find.text(app_locale.l10n.agentRemoteRunAnyway));
    await pumpUntil(tester, () => agent.answers.isNotEmpty);

    expect(agent.answers.length, 1);
    expect(agent.answers.single['id'], 'p2');
    expect(agent.answers.single['confirm'], 'DELETE');
    await finishTest(tester);
  });

  testWidgets('sudo pending card shows wrongPassword error and submits password with remember', (tester) async {
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Apt update',
        'status': 'waiting',
        'line': '',
        'mode': 'auto',
        'waiting': 'sudo',
      },
      'entries': const <Object?>[],
      'pending': {
        'id': 'p3',
        'kind': 'sudo',
        'title': 'Sudo required',
        'user': 'admin',
        'command': 'sudo apt update',
        'error': 'wrongPassword',
      },
    };
    await pumpTask(tester);
    await waitForLoad(tester);

    expect(find.text(app_locale.l10n.agentRemoteSudoWrong), findsOneWidget);

    final pwdField = find.byWidgetPredicate((w) => w is TextField && w.obscureText);
    await tester.enterText(pwdField, 's3cr3t');
    await tester.pump();
    await tester.tap(find.text(app_locale.l10n.agentRemoteSudoRemember));
    await tester.pump();
    await tester.tap(find.text(libL10n.ok));
    await pumpUntil(tester, () => agent.answers.isNotEmpty);

    expect(agent.answers.length, 1);
    expect(agent.answers.single['id'], 'p3');
    expect(agent.answers.single['password'], 's3cr3t');
    expect(agent.answers.single['remember'], isTrue);
    await finishTest(tester);
  });

  testWidgets('clarify pending card sends pick answer on option tap', (tester) async {
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Pick service',
        'status': 'waiting',
        'line': '',
        'mode': 'auto',
        'waiting': 'clarify',
      },
      'entries': const <Object?>[],
      'pending': {
        'id': 'p4',
        'kind': 'clarify',
        'title': 'Which service?',
        'options': [
          {'label': 'nginx', 'hint': 'web'},
          {'label': 'postgres'},
        ],
      },
    };
    await pumpTask(tester);
    await waitForLoad(tester);

    expect(find.text('nginx — web'), findsOneWidget);
    expect(find.text('postgres'), findsOneWidget);

    await tester.tap(find.text('postgres'));
    await pumpUntil(tester, () => agent.answers.isNotEmpty);

    expect(agent.answers.length, 1);
    expect(agent.answers.single['id'], 'p4');
    expect(agent.answers.single['action'], 'pick');
    expect(agent.answers.single['index'], 1);
    await finishTest(tester);
  });

  testWidgets('danger pending card stays disabled when confirmText is missing or blank', (tester) async {
    for (final rawConfirm in <Object?>[null, '', '   ']) {
      agent.flowDetail = {
        'flow': {
          'id': 'f1',
          'title': 'Wipe disk',
          'status': 'waiting',
          'line': '',
          'mode': 'manual',
          'waiting': 'danger',
        },
        'entries': const <Object?>[],
        'pending': {
          'id': 'p-blank',
          'kind': 'danger',
          'title': 'Dangerous command',
          'command': 'rm -rf /data',
          'confirmText': ?rawConfirm,
        },
      };
      await pumpTask(tester);
      await waitForLoad(tester);

      final btn = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, app_locale.l10n.agentRemoteRunAnyway),
      );
      expect(btn.onPressed, isNull, reason: 'confirmText=$rawConfirm must disable Run anyway');
      await tester.tap(find.text(app_locale.l10n.agentRemoteRunAnyway));
      await tester.pump();
      expect(agent.answers, isEmpty);

      await finishTest(tester);
      agent.flowReads = 0;
    }
  });

  testWidgets('resync snapshot is merged instead of dropped when live SSE events arrive in flight', (tester) async {
    final sse = StreamController<String>.broadcast();
    agent.sseController = sse;
    final resyncStarted = Completer<void>();
    final releaseResync = Completer<void>();
    agent.onFlowRead = (readIndex) async {
      if (readIndex == 2) {
        if (!resyncStarted.isCompleted) resyncStarted.complete();
        await releaseResync.future;
      }
    };
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Live task',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': [
        {
          'id': 'e1',
          'seq': 1,
          'type': 'message',
          'message': {
            'role': 'user',
            'content': [{'type': 'text', 'text': 'initial prompt'}],
          },
        },
      ],
    };

    await pumpTask(tester);
    await waitForLoad(tester);
    expect(find.text('initial prompt'), findsOneWidget);

    // Prepare the resync snapshot carrying an entry missed during disconnect
    // plus a pending card.
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Live task',
        'status': 'waiting',
        'line': '',
        'mode': 'auto',
        'waiting': 'confirm',
      },
      'entries': [
        {
          'id': 'e1',
          'seq': 1,
          'type': 'message',
          'message': {
            'role': 'user',
            'content': [{'type': 'text', 'text': 'initial prompt'}],
          },
        },
        {
          'id': 'e2',
          'seq': 2,
          'type': 'message',
          'message': {
            'role': 'assistant',
            'content': [{'type': 'text', 'text': 'missed during outage'}],
          },
        },
      ],
      'pending': {
        'id': 'p-resync',
        'kind': 'confirm',
        'title': 'Approve after resync',
        'command': 'systemctl status nginx',
      },
    };

    // Wait for SSE client to attach, then trigger resync.
    await pumpUntil(tester, () => sse.hasListener);
    expect(sse.hasListener, isTrue);
    sse.add(jsonEncode({'type': 'resync'}));
    await pumpUntil(tester, () => resyncStarted.isCompleted);
    expect(resyncStarted.isCompleted, isTrue);

    // While the resync HTTP request is in flight, deliver live SSE events
    // (a text_delta and a newer entry_added).
    sse.add(jsonEncode({
      'type': 'event',
      'id': 'f1',
      'event': {
        'type': 'message_update',
        'event': {'type': 'text_delta', 'delta': 'streaming...'},
      },
    }));
    sse.add(jsonEncode({
      'type': 'event',
      'id': 'f1',
      'event': {
        'type': 'entry_added',
        'entry': {
          'id': 'e3',
          'seq': 3,
          'type': 'message',
          'message': {
            'role': 'assistant',
            'content': [{'type': 'text', 'text': 'arrived in flight'}],
          },
        },
      },
    }));
    await pumpUntil(
      tester,
      () => find.text('arrived in flight', findRichText: true).evaluate().isNotEmpty,
    );

    // Complete the resync HTTP response: both the missed entry/pending card
    // from the snapshot AND the in-flight live entry must be present.
    releaseResync.complete();
    await pumpUntil(
      tester,
      () => find.text('Approve after resync').evaluate().isNotEmpty,
    );

    expect(find.text('missed during outage', findRichText: true), findsOneWidget);
    expect(find.text('arrived in flight', findRichText: true), findsOneWidget);
    expect(find.text('Approve after resync'), findsOneWidget);
    await finishTest(tester);
  });

  testWidgets('resync output merge uses stream offsets to keep repeated new lines', (tester) async {
    final sse = StreamController<String>.broadcast();
    agent.sseController = sse;
    final resyncStarted = Completer<void>();
    final releaseResync = Completer<void>();
    agent.onFlowRead = (readIndex) async {
      if (readIndex == 2) {
        if (!resyncStarted.isCompleted) resyncStarted.complete();
        await releaseResync.future;
      }
    };
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Output test',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': const <Object?>[],
      'output': {
        'toolCallId': 'tc1',
        'omitted': 0,
        'lines': [
          [1, 'ok'],
        ],
      },
    };

    await pumpTask(tester);
    await waitForLoad(tester);
    expect(find.text('ok'), findsOneWidget);

    // Resync snapshot covers offsets [0, 3): ["ok", "missed", "."].
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Output test',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': const <Object?>[],
      'output': {
        'toolCallId': 'tc1',
        'omitted': 0,
        'lines': [
          [1, 'ok'],
          [1, 'missed'],
          [1, '.'],
        ],
      },
    };

    await pumpUntil(tester, () => sse.hasListener);
    sse.add(jsonEncode({'type': 'resync'}));
    await pumpUntil(tester, () => resyncStarted.isCompleted);

    // Deliver an overlapping line at offset 2 (".") and a genuinely new
    // repeated line at offset 3 (".").
    sse.add(jsonEncode({
      'type': 'output',
      'id': 'f1',
      'toolCallId': 'tc1',
      'offset': 2,
      'lines': [
        [1, '.'],
      ],
    }));
    sse.add(jsonEncode({
      'type': 'output',
      'id': 'f1',
      'toolCallId': 'tc1',
      'offset': 3,
      'lines': [
        [1, '.'],
      ],
    }));
    await pumpUntil(tester, () => find.text('ok\n.\n.').evaluate().isNotEmpty);

    releaseResync.complete();
    await pumpUntil(tester, () => find.text('ok\nmissed\n.\n.').evaluate().isNotEmpty);

    // Exact merged output: offset 0 ("ok"), offset 1 ("missed"), offset 2 ("."), offset 3 (".").
    expect(find.text('ok\nmissed\n.\n.'), findsOneWidget);
    await finishTest(tester);
  });

  testWidgets('inactive flow event during in-flight load prevents stale snapshot output from returning', (tester) async {
    final sse = StreamController<String>.broadcast();
    agent.sseController = sse;
    final resyncStarted = Completer<void>();
    final releaseResync = Completer<void>();
    agent.onFlowRead = (readIndex) async {
      if (readIndex == 2) {
        if (!resyncStarted.isCompleted) resyncStarted.complete();
        await releaseResync.future;
      }
    };
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Finish test',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': const <Object?>[],
      'output': {
        'toolCallId': 'tc1',
        'attempt': 1,
        'omitted': 0,
        'lines': [
          [1, 'stale line before finish'],
        ],
      },
    };

    await pumpTask(tester);
    await waitForLoad(tester);
    expect(find.text('stale line before finish'), findsOneWidget);

    // Add a snapshot entry so we can verify the second load actually completed
    // and merged into state while still keeping output empty.
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Finish test',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': [
        {
          'id': 'e-done-snap',
          'seq': 1,
          'type': 'message',
          'message': {
            'role': 'assistant',
            'content': [{'type': 'text', 'text': 'snapshot applied'}],
          },
        },
      ],
      'output': {
        'toolCallId': 'tc1',
        'attempt': 1,
        'omitted': 0,
        'lines': [
          [1, 'stale line before finish'],
        ],
      },
    };

    await pumpUntil(tester, () => sse.hasListener);
    sse.add(jsonEncode({'type': 'resync'}));
    await pumpUntil(tester, () => resyncStarted.isCompleted);

    // Task ends while the load snapshot (which still carries old output) is in flight.
    sse.add(jsonEncode({
      'type': 'flow',
      'flow': {
        'id': 'f1',
        'title': 'Finish test',
        'status': 'done',
        'line': '',
        'mode': 'auto',
      },
    }));
    await pumpUntil(tester, () => find.text('stale line before finish').evaluate().isEmpty);

    releaseResync.complete();
    await pumpUntil(
      tester,
      () => find.text('snapshot applied', findRichText: true).evaluate().isNotEmpty,
    );

    expect(find.text('snapshot applied', findRichText: true), findsOneWidget);
    expect(find.text('stale line before finish'), findsNothing);
    await finishTest(tester);
  });

  testWidgets('sudo retry with higher attempt keeps offset 0 output when snapshot came from attempt 1', (tester) async {
    final sse = StreamController<String>.broadcast();
    agent.sseController = sse;
    final resyncStarted = Completer<void>();
    final releaseResync = Completer<void>();
    agent.onFlowRead = (readIndex) async {
      if (readIndex == 2) {
        if (!resyncStarted.isCompleted) resyncStarted.complete();
        await releaseResync.future;
      }
    };
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Sudo retry test',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': const <Object?>[],
      'output': {
        'toolCallId': 'tc1',
        'attempt': 1,
        'omitted': 0,
        'lines': [
          [2, 'Sorry, try again.'],
        ],
      },
    };

    await pumpTask(tester);
    await waitForLoad(tester);
    expect(find.text('Sorry, try again.'), findsOneWidget);

    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Sudo retry test',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': [
        {
          'id': 'e-retry-snap',
          'seq': 1,
          'type': 'message',
          'message': {
            'role': 'assistant',
            'content': [{'type': 'text', 'text': 'attempt 1 snapshot applied'}],
          },
        },
      ],
      'output': {
        'toolCallId': 'tc1',
        'attempt': 1,
        'omitted': 0,
        'lines': [
          [2, 'Sorry, try again.'],
        ],
      },
    };

    await pumpUntil(tester, () => sse.hasListener);
    sse.add(jsonEncode({'type': 'resync'}));
    await pumpUntil(tester, () => resyncStarted.isCompleted);

    // Retry reuses tc1 with attempt=2 and offset=0 while attempt=1 snapshot is still in flight.
    sse.add(jsonEncode({
      'type': 'output',
      'id': 'f1',
      'toolCallId': 'tc1',
      'attempt': 2,
      'offset': 0,
      'lines': [
        [1, 'retry succeeded'],
      ],
    }));
    await pumpUntil(tester, () => find.text('retry succeeded').evaluate().isNotEmpty);

    releaseResync.complete();
    await pumpUntil(
      tester,
      () => find.text('attempt 1 snapshot applied', findRichText: true).evaluate().isNotEmpty,
    );

    expect(find.text('attempt 1 snapshot applied', findRichText: true), findsOneWidget);
    expect(find.text('retry succeeded'), findsOneWidget);
    expect(find.text('Sorry, try again.'), findsNothing);
    // Lagging SSE frame from attempt 1 must be ignored after attempt 2 is active.
    sse.add(jsonEncode({
      'type': 'output',
      'id': 'f1',
      'toolCallId': 'tc1',
      'attempt': 1,
      'offset': 1,
      'lines': [
        [2, 'lagging attempt 1 line'],
      ],
    }));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
    expect(find.text('retry succeeded'), findsOneWidget);
    expect(find.text('lagging attempt 1 line'), findsNothing);
    await finishTest(tester);
  });

  testWidgets('newer snapshot attempt wins over stale in-flight SSE from an earlier tool call', (tester) async {
    final sse = StreamController<String>.broadcast();
    agent.sseController = sse;
    final resyncStarted = Completer<void>();
    final releaseResync = Completer<void>();
    agent.onFlowRead = (readIndex) async {
      if (readIndex == 2) {
        if (!resyncStarted.isCompleted) resyncStarted.complete();
        await releaseResync.future;
      }
    };
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Cross tool test',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': const <Object?>[],
      'output': {
        'toolCallId': 'tc1',
        'attempt': 1,
        'omitted': 0,
        'lines': [
          [1, 'tc1 initial'],
        ],
      },
    };

    await pumpTask(tester);
    await waitForLoad(tester);
    expect(find.text('tc1 initial'), findsOneWidget);

    // Snapshot already moved on to tc2 (attempt 2).
    agent.flowDetail = {
      'flow': {
        'id': 'f1',
        'title': 'Cross tool test',
        'status': 'running',
        'line': '',
        'mode': 'auto',
      },
      'entries': const <Object?>[],
      'output': {
        'toolCallId': 'tc2',
        'attempt': 2,
        'omitted': 0,
        'lines': [
          [1, 'tc2 snap line'],
        ],
      },
    };

    await pumpUntil(tester, () => sse.hasListener);
    sse.add(jsonEncode({'type': 'resync'}));
    await pumpUntil(tester, () => resyncStarted.isCompleted);

    // In-flight SSE still delivers an older tc1 (attempt 1) line.
    sse.add(jsonEncode({
      'type': 'output',
      'id': 'f1',
      'toolCallId': 'tc1',
      'attempt': 1,
      'offset': 1,
      'lines': [
        [1, 'tc1 stale line'],
      ],
    }));
    await pumpUntil(tester, () => find.text('tc1 initial\ntc1 stale line').evaluate().isNotEmpty);

    // Completing the load with tc2 (attempt 2) must replace tc1 output and sync metadata.
    releaseResync.complete();
    await pumpUntil(tester, () => find.text('tc2 snap line').evaluate().isNotEmpty);
    expect(find.text('tc1 stale line'), findsNothing);

    // Subsequent tc2 SSE appends cleanly to tc2 snapshot output.
    sse.add(jsonEncode({
      'type': 'output',
      'id': 'f1',
      'toolCallId': 'tc2',
      'attempt': 2,
      'offset': 1,
      'lines': [
        [1, 'tc2 next line'],
      ],
    }));
    await pumpUntil(tester, () => find.text('tc2 snap line\ntc2 next line').evaluate().isNotEmpty);
    expect(find.text('tc2 snap line\ntc2 next line'), findsOneWidget);
    await finishTest(tester);
  });
}
