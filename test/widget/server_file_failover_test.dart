import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/app.dart' show installAppRoutes;
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/monitor/monitor_login_devices.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/shell_pin.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/file/file_browser.dart';
import 'package:server_box/view/page/file/send_to.dart';
import 'package:server_box/view/page/file/server_file.dart';
import 'package:server_box/view/page/file/server_file_actions.dart';
import 'package:server_box/view/page/file/sftp.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/page/ssh/page/args.dart';

import '../helpers/fake_agent_health.dart';
import '../helpers/route_fixture.dart';
import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

class _TestServerNotifier extends ServerNotifier {
  _TestServerNotifier(this._initial);

  final ServerState _initial;
  int shellDials = 0;

  @override
  ServerState build(String serverId) => _initial;

  @override
  Future<SSHClient> ensureShellClient({VoidCallback? onSshDial}) {
    shellDials++;
    return Future.error(const SocketException('ssh unreachable'));
  }
}

class _Handle implements FileBrowserHandle {
  _Handle(this.path);

  @override
  String path;

  @override
  FileBackend get backend => throw UnimplementedError();

  @override
  Future<void> refresh() async {}

  @override
  Future<void> goTo(String path) async {}
}

/// Keeps what is queued and runs none of it.
class _Queue extends FileTransferNotifier {
  final jobs = <FileTransfer>[];

  @override
  int add(
    FileTransfer job, {
    Completer<bool>? completer,
    FileBackend Function(FileRef ref)? backendFactory,
  }) {
    jobs.add(job);
    completer?.complete(false);
    return jobs.length;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(initRustLibForTest);

  late HttpServer agent;
  late bool agentUp;
  late bool agentGranted;

  setUp(() async {
    await openTestDb();
    final prevHttp = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevHttp);
    MonitorLoginDevices.store = MemoryDeviceTokenStore();
    MonitorLoginDevices.resetForTest();

    agentUp = true;
    agentGranted = true;
    agent = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    agent.listen((req) async {
      if (!agentUp) {
        await req.drain<void>();
        req.response
          ..statusCode = HttpStatus.serviceUnavailable
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'error': 'down'}));
        await req.response.close();
        return;
      }
      if (await answerAgentHealth(req)) return;
      await req.drain<void>();
      final res = req.response..headers.contentType = ContentType.json;
      switch (req.uri.path) {
        case '/api/v1/login':
          res.write(jsonEncode({'token': 'tok'}));
        case '/api/v1/capabilities':
          res.write(jsonEncode({
            'platform': 'linux',
            'version': '2.0.0',
            'access': agentGranted
                ? {'ok': true}
                : {'ok': false, 'why': 'insecure_transport'},
            'features': ['metrics', 'exec'],
          }));
        case '/api/v1/fs/list':
          res.write(jsonEncode(const <Object>[]));
        case '/api/v1/fs/roots':
          res.write(jsonEncode({'roots': const ['/']}));
        default:
          res.statusCode = HttpStatus.notFound;
          res.write(jsonEncode({'error': 'not_found'}));
      }
      await res.close();
    });
  });

  tearDown(() async {
    await RouteDialService.resetPoolsForTesting();
    await agent.close(force: true);
    await closeTestDb();
  });

  Spi dualSpi({required ServerTransport preferred, String id = 'dual-file'}) =>
      seedDualServer(
        name: 'Dual',
        id: id,
        host: '10.0.0.1',
        port: 22,
        user: 'root',
        monitorUrl: 'http://127.0.0.1:${agent.port}',
        monitorPwd: 'pw',
        monitorFirst: preferred == ServerTransport.monitorHttp,
      );

  Future<ProviderContainer> pumpPage(
    WidgetTester tester, {
    required ServerState initialState,
    required _TestServerNotifier notifier,
    MonitorFileCapabilitiesProbe? probe,
    FileTransferNotifier Function()? queue,
    void Function(ServerTransport transport)? onTransportChanged,
    void Function(String? path, String? nodeId, String? routeSignature)?
    onMonitorNodeChanged,
  }) async {
    late ProviderContainer container;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          serverProvider(initialState.spi.id).overrideWith(() => notifier),
          if (queue != null) fileTransferProvider.overrideWith(queue),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Consumer(
            builder: (context, ref, _) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              container = ProviderScope.containerOf(context);
              return ServerFilePage(
                args: ServerFilePageArgs(
                  spi: initialState.spi,
                  onTransportChanged: onTransportChanged,
                  onMonitorNodeChanged: onMonitorNodeChanged,
                ),
                probeMonitorCapabilities: probe,
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();
    return container;
  }

  testWidgets(
    'SSH lead falls back to Monitor file browser when SSH open fails',
    (tester) async {
      final spi = dualSpi(preferred: ServerTransport.ssh);
      final initial = ServerState(spi: spi, status: InitStatus.status);
      final notifier = _TestServerNotifier(initial);

      final container = await pumpPage(
        tester,
        initialState: initial,
        notifier: notifier,
        probe: (_) async => const MonitorCapabilities(
          version: '2.0.0',
          access: MonitorAccess.granted,
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(notifier.shellDials, 1);
      expect(find.byType(SftpPage), findsNothing);
      expect(find.byType(FileBrowserPage), findsOneWidget);
      final updated = container.read(serverProvider(spi.id));
      expect(updated.agentAccess?.ok, isTrue);
      expect(updated.activeTransport, ServerTransport.monitorHttp);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'SSH lead opens Monitor directly without dialling SSH when activeTransport is monitorHttp',
    (tester) async {
      final spi = dualSpi(preferred: ServerTransport.ssh, id: 'dual-file-2');
      final initial = ServerState(
        spi: spi,
        status: InitStatus.status,
        conn: ServerConn.finished,
        agentAccess: MonitorAccess.granted,
        activeTransport: ServerTransport.monitorHttp,
      );
      final notifier = _TestServerNotifier(initial);

      await pumpPage(tester, initialState: initial, notifier: notifier);
      await tester.pump(const Duration(milliseconds: 200));

      expect(notifier.shellDials, 0);
      expect(find.byType(SftpPage), findsNothing);
      expect(find.byType(FileBrowserPage), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets(
    'SSH lead stays on SftpPage error view when fallback Monitor denies access',
    (tester) async {
      final spi = dualSpi(preferred: ServerTransport.ssh, id: 'dual-file-3');
      final initial = ServerState(spi: spi, status: InitStatus.status);
      final notifier = _TestServerNotifier(initial);

      await pumpPage(
        tester,
        initialState: initial,
        notifier: notifier,
        probe: (_) async => const MonitorCapabilities(
          access: MonitorAccess.none,
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(notifier.shellDials, 1);
      expect(find.byType(SftpPage), findsOneWidget);
      expect(find.text(app_locale.l10n.serverUnreachable), findsOneWidget);
    },
  );

  testWidgets(
    'Monitor lead falls back to SftpPage when agent probe fails',
    (tester) async {
      final spi = dualSpi(
        preferred: ServerTransport.monitorHttp,
        id: 'dual-file-4',
      );
      final initial = ServerState(spi: spi, status: InitStatus.status);
      final notifier = _TestServerNotifier(initial);

      await pumpPage(
        tester,
        initialState: initial,
        notifier: notifier,
        probe: (_) async => throw const SocketException('agent down'),
      );
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(SftpPage), findsOneWidget);
      expect(notifier.shellDials, 1);
    },
  );

  testWidgets(
    'cached activeTransport=monitorHttp falls back to SftpPage when initial Monitor listing fails with transport error',
    (tester) async {
      agentUp = false;
      final spi = dualSpi(
        preferred: ServerTransport.ssh,
        id: 'dual-file-stale-monitor',
      );
      final initial = ServerState(
        spi: spi,
        status: InitStatus.status,
        conn: ServerConn.finished,
        agentAccess: MonitorAccess.granted,
        activeTransport: ServerTransport.monitorHttp,
      );
      final notifier = _TestServerNotifier(initial);

      await pumpPage(tester, initialState: initial, notifier: notifier);
      for (var i = 0; i < 10 && find.byType(SftpPage).evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(find.byType(SftpPage), findsOneWidget);
      expect(notifier.shellDials, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  group("a Monitor's files", () {
    late List<SshPageArgs> terminals;
    late Future<String?> Function() pickLocal;
    late _Queue queue;

    setUp(() {
      terminals = [];
      queue = _Queue();
      pickLocal = () async => null;
      AppRoutes.register(
        openSsh: (_, args) async => terminals.add(args),
        openLocalFiles: (_, _) => pickLocal(),
        openServerFiles: (_, _) async => null,
        openServerEdit: (_, _) async => null,
        openServerDetail: (_, _) async {},
        openPluginRun: (_, _) async {},
      );
    });

    tearDown(installAppRoutes);

    Future<ServerFileActions> open(WidgetTester tester, {bool windows = false}) async {
      final spi = dualSpi(
        preferred: ServerTransport.monitorHttp,
        id: 'monitor-actions-$windows',
      );
      final initial = ServerState(
        spi: spi,
        status: InitStatus.status
          ..system = windows ? SystemType.windows : SystemType.linux,
        conn: ServerConn.finished,
        agentAccess: MonitorAccess.granted,
        activeTransport: ServerTransport.monitorHttp,
      );
      await pumpPage(
        tester,
        initialState: initial,
        notifier: _TestServerNotifier(initial),
        queue: () => queue,
      );
      await tester.pump(const Duration(milliseconds: 200));
      final element = find.byType(FileBrowserPage).evaluate().single;
      ServerFileActions? found;
      element.visitAncestorElements((e) {
        if (e is StatefulElement && e.state is ServerFileActions) {
          found = e.state as ServerFileActions;
        }
        return found == null;
      });
      return found!;
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    }

    FileBrowserHandle handle() => _Handle('/srv');
    const archive = FileEntry(name: 'a.tar.gz', kind: FileKind.file);
    const conf = FileEntry(name: 'a.conf', kind: FileKind.file);
    List<String> texts(List<ContextMenuAction> actions) =>
        [for (final a in actions) a.text];

    testWidgets('offer what SSH ones do', (tester) async {
      final page = await open(tester);
      expect(
        texts(page.serverEntryActions(handle(), archive, '/srv/a.tar.gz')),
        [libL10n.edit, libL10n.download, libL10n.decompress],
      );
      expect(
        texts(page.serverEntryActions(handle(), conf, '/srv/a.conf')),
        [libL10n.edit, libL10n.download],
      );
      expect(texts(page.serverCreateActions(handle())), [libL10n.upload]);
      await close(tester);
    });

    testWidgets('open in the terminal editor when one is set', (tester) async {
      Stores.setting.sftpEditor.put('vim');
      final page = await open(tester);
      await page.openServerFile(handle(), conf, '/srv/a.conf', forceEditor: false);
      expect(terminals.single.initCmd, "vim '/srv/a.conf'");
      expect(terminals.single.initCmdSudo, isFalse);
      // On what listed the file, whatever route the server is on by then.
      expect(terminals.single.pin, isA<MonitorShellPin>());

      // Typed into a shell, a newline is Enter.
      await page.openServerFile(handle(), conf, '/srv/a\nb', forceEditor: true);
      expect(terminals, hasLength(1));
      await tester.pump(const Duration(seconds: 5));
      await close(tester);
    });

    testWidgets('are uploaded to the directory shown when asked', (tester) async {
      final page = await open(tester);
      final shown = _Handle('/srv');
      pickLocal = () async {
        // The listing moved on while the picker was open.
        shown.path = '/etc';
        return '/tmp/new.conf';
      };
      final done = page.uploadInto(shown);
      // The first frame only starts the sheet's way in.
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.text(libL10n.inner));
      // It answers once it is gone.
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      for (var i = 0; i < 40 && queue.jobs.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      final to = queue.jobs.single.to as MonitorFileRef;
      expect(to.path, '/srv/new.conf');
      expect(to.pinnedNodeId, isNotNull);
      expect(queue.jobs.single.replace, isFalse);
      await tester.pump(const Duration(seconds: 1));
      await done;
      await close(tester);
      // The agent's client is kept a while for the next one to ask.
      await tester.pump(const Duration(minutes: 2));
    });

    testWidgets('are not unpacked where there is no POSIX shell', (tester) async {
      final page = await open(tester, windows: true);
      expect(
        texts(page.serverEntryActions(handle(), archive, '/srv/a.tar.gz')),
        [libL10n.edit, libL10n.download],
      );
      await close(tester);
    });
  });

  testWidgets(
    'serverFileRef selects MonitorFileRef when Monitor leads or activeTransport failed over to Monitor',
    (tester) async {
      final sshLead = dualSpi(
        preferred: ServerTransport.ssh,
        id: 'dual-ref-1',
      );
      final monitorLead = dualSpi(
        preferred: ServerTransport.monitorHttp,
        id: 'dual-ref-2',
      );
      final stateFailedOver = ServerState(
        spi: sshLead,
        status: InitStatus.status,
        agentAccess: MonitorAccess.granted,
        activeTransport: ServerTransport.monitorHttp,
      );
      final stateMonitorLead = ServerState(
        spi: monitorLead,
        status: InitStatus.status,
        agentAccess: MonitorAccess.granted,
      );
      final stateSshOk = ServerState(
        spi: sshLead,
        status: InitStatus.status,
        agentAccess: MonitorAccess.granted,
        activeTransport: ServerTransport.ssh,
      );

      late FileRef refFailedOver;
      late FileRef refMonitorLead;
      late FileRef refSshOk;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            serverProvider(sshLead.id).overrideWith(
              () => _TestServerNotifier(stateFailedOver),
            ),
            serverProvider(monitorLead.id).overrideWith(
              () => _TestServerNotifier(stateMonitorLead),
            ),
          ],
          child: Consumer(
            builder: (_, ref, _) {
              refFailedOver = serverFileRef(ref, sshLead, '/tmp/a');
              refMonitorLead = serverFileRef(ref, monitorLead, '/tmp/b');
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          key: const ValueKey('ssh-ok'),
          overrides: [
            serverProvider(sshLead.id).overrideWith(
              () => _TestServerNotifier(stateSshOk),
            ),
          ],
          child: Consumer(
            builder: (_, ref, _) {
              refSshOk = serverFileRef(ref, sshLead, '/tmp/c');
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(refFailedOver, isA<MonitorFileRef>());
      expect(refMonitorLead, isA<MonitorFileRef>());
      expect(refSshOk, isA<SshFileRef>());
    },
  );

  testWidgets(
    'ServerFilePageArgs.onMonitorNodeChanged clears on resolve and reports answering Monitor node after listing',
    (tester) async {
      final spi = dualSpi(
        preferred: ServerTransport.monitorHttp,
        id: 'monitor-node-cb',
      );
      final initial = ServerState(
        spi: spi,
        status: InitStatus.status,
        conn: ServerConn.finished,
        agentAccess: MonitorAccess.granted,
        activeTransport: ServerTransport.monitorHttp,
      );
      final events =
          <({String? path, String? nodeId, String? sig})>[];
      ServerTransport? seenTransport;

      await pumpPage(
        tester,
        initialState: initial,
        notifier: _TestServerNotifier(initial),
        onTransportChanged: (t) => seenTransport = t,
        onMonitorNodeChanged: (path, nodeId, sig) =>
            events.add((path: path, nodeId: nodeId, sig: sig)),
      );
      for (
        var i = 0;
        i < 40 && !events.any((e) => e.path == '/' && e.nodeId != null);
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(seenTransport, ServerTransport.monitorHttp);
      expect(events.first, (path: null, nodeId: null, sig: null));
      final listed = events.last;
      expect(listed.path, '/');
      expect(listed.nodeId, isNotNull);
      expect(listed.sig, isNotNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(minutes: 2));
    },
  );
}
