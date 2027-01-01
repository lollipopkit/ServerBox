import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/app/scripts/cmd_types.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/monitor/monitor_overview.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/monitor_release.dart';
import 'package:server_box/data/provider/server/monitor_overview.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/monitor/update_agent.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/page/server/detail/view.dart';

import '../helpers/route_fixture.dart';
import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

class _FakeServerNotifier extends ServerNotifier {
  _FakeServerNotifier(this._initial);
  final ServerState _initial;

  @override
  ServerState build(String id) => _initial;

  void emit(ServerState next) => state = next;
}

class _FakeMonitorOverviewNotifier extends MonitorOverviewNotifier {
  _FakeMonitorOverviewNotifier(this._initial);
  final MonitorOverviewState _initial;

  @override
  MonitorOverviewState build(String serverId) => _initial;
}

ServerState _onlineMonitorState(
  Spi spi, {
  required String version,
  Set<String> features = const {MonitorFeature.update},
}) {
  final status = InitStatus.status;
  status.more[StatusCmdType.host] = spi.name;
  status.more[StatusCmdType.sys] = 'Ubuntu 26.04.1 LTS';
  return ServerState(
    spi: spi,
    status: status,
    conn: ServerConn.finished,
    activeTransport: ServerTransport.monitorHttp,
    agentVersion: version,
    agentAccess: MonitorAccess.granted,
    agentCapabilities: MonitorCapabilities(
      version: version,
      access: MonitorAccess.granted,
      features: features,
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initRustLibForTest);

  setUp(() async {
    await openTestDb();
    Stores.setting.serverStatusUpdateInterval.put(0);
  });

  tearDown(() async {
    await getIt.reset();
    await closeTestDb();
  });

  Future<void> pumpDetail(
    WidgetTester tester, {
    required Spi spi,
    required _FakeServerNotifier serverNotifier,
    MonitorOverviewState overview = const MonitorOverviewState(),
    String? latestRelease,
  }) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          serverProvider(spi.id).overrideWith(() => serverNotifier),
          monitorOverviewProvider(
            spi.id,
          ).overrideWith(() => _FakeMonitorOverviewNotifier(overview)),
          monitorLatestReleaseProvider.overrideWith((_) async => latestRelease),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: ResponsivePoints.builder,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return ServerDetailPage(args: SpiRequiredArgs(spi), bare: true);
            },
          ),
        ),
      ),
    );
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets('shows upgrade banner for outdated script Monitor and opens one-click update sheet', (tester) async {
    final spi = seedMonitorServer(
      id: 'wsl-update',
      name: 'lkd-wsl',
      url: 'https://wsl.example.com',
      pwd: 'pw',
    );
    final serverNotifier = _FakeServerNotifier(
      _onlineMonitorState(spi, version: '0.4.0'),
    );

    await pumpDetail(
      tester,
      spi: spi,
      serverNotifier: serverNotifier,
      overview: const MonitorOverviewState(
        features: {MonitorFeature.update},
        update: MonitorUpdate(
          version: '0.4.0',
          latest: '0.5.1',
          outdated: true,
          install: MonitorInstall.script,
          command: 'curl -fsSL https://example.com/install.sh | sh -s -- upgrade',
        ),
      ),
    );

    final banner = find.byKey(const ValueKey('detail_monitor_update_banner'));
    expect(banner, findsOneWidget);
    expect(find.text('Monitor v0.4.0 → v0.5.1'), findsOneWidget);
    expect(find.text(app_locale.l10n.monitorUpdateNow), findsOneWidget);

    await tester.tap(find.text(app_locale.l10n.monitorUpdateNow));
    await tester.pumpAndSettle();

    expect(
      find.text('${app_locale.l10n.monitorUpdateAgent} · lkd-wsl'),
      findsOneWidget,
    );
    expect(
      find.text(app_locale.l10n.monitorAgentOutdatedBody('0.5.1', '0.4.0')),
      findsOneWidget,
    );
    // The sheet offers the one-click agent update button.
    expect(find.text(app_locale.l10n.monitorUpdateNow), findsNWidgets(2));
  });

  testWidgets('uses how-to-update label for containerized Monitor', (tester) async {
    final spi = seedMonitorServer(
      id: 'docker-mon',
      name: 'docker-host',
      url: 'https://docker.example.com',
      pwd: 'pw',
    );
    final serverNotifier = _FakeServerNotifier(
      _onlineMonitorState(spi, version: '0.4.0'),
    );

    await pumpDetail(
      tester,
      spi: spi,
      serverNotifier: serverNotifier,
      overview: const MonitorOverviewState(
        features: {MonitorFeature.update},
        update: MonitorUpdate(
          version: '0.4.0',
          latest: '0.5.1',
          outdated: true,
          install: MonitorInstall.container,
        ),
      ),
    );

    expect(find.text('Monitor v0.4.0 → v0.5.1'), findsOneWidget);
    expect(find.text(app_locale.l10n.monitorHowToUpdate), findsOneWidget);

    await tester.tap(find.text(app_locale.l10n.monitorHowToUpdate));
    await tester.pumpAndSettle();

    expect(find.text(app_locale.l10n.monitorUpdateDocker), findsOneWidget);
  });

  testWidgets('falls back to app release lookup when agent cannot fetch latest, and clears once upgraded', (tester) async {
    final spi = seedMonitorServer(
      id: 'offline-mon',
      name: 'airgap-host',
      url: 'https://airgap.example.com',
      pwd: 'pw',
    );
    final serverNotifier = _FakeServerNotifier(
      _onlineMonitorState(spi, version: '0.4.0'),
    );

    await pumpDetail(
      tester,
      spi: spi,
      serverNotifier: serverNotifier,
      overview: const MonitorOverviewState(
        features: {MonitorFeature.update},
        update: MonitorUpdate(
          version: '0.4.0',
          latest: null,
          outdated: false,
          error: 'network unreachable',
          install: MonitorInstall.script,
        ),
      ),
      latestRelease: '0.5.1',
    );

    expect(find.byKey(const ValueKey('detail_monitor_update_banner')), findsOneWidget);
    expect(find.text('Monitor v0.4.0 → v0.5.1'), findsOneWidget);

    // Once the live server state reports the upgraded version, the banner
    // disappears immediately even if the cached overview snapshot is stale.
    serverNotifier.emit(_onlineMonitorState(spi, version: '0.5.1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const ValueKey('detail_monitor_update_banner')), findsNothing);
  });

  testWidgets('offers update action on failed empty detail page when agent is too old', (tester) async {
    final spi = seedMonitorServer(
      id: 'too-old-mon',
      name: 'legacy-host',
      url: 'https://legacy.example.com',
      pwd: 'pw',
    );
    final status = InitStatus.status
      ..err = const MonitorHttpErr(
        type: MonitorHttpErrType.agentTooOld,
        message: 'Agent too old',
      );
    final serverNotifier = _FakeServerNotifier(
      ServerState(spi: spi, status: status, conn: ServerConn.failed),
    );

    await pumpDetail(tester, spi: spi, serverNotifier: serverNotifier);

    expect(find.text(app_locale.l10n.monitorUpdateAgent), findsOneWidget);
    await tester.tap(find.text(app_locale.l10n.monitorUpdateAgent));
    await tester.pumpAndSettle();

    expect(find.text(app_locale.l10n.monitorAgentTooOldBody), findsOneWidget);
  });

  testWidgets('does not show stale banner when /update already reports upgraded version ahead of capabilities', (tester) async {
    final spi = seedMonitorServer(
      id: 'upgraded-race',
      name: 'race-host',
      url: 'https://race.example.com',
      pwd: 'pw',
    );
    final serverNotifier = _FakeServerNotifier(
      _onlineMonitorState(spi, version: '0.4.0'),
    );

    await pumpDetail(
      tester,
      spi: spi,
      serverNotifier: serverNotifier,
      overview: const MonitorOverviewState(
        features: {MonitorFeature.update},
        update: MonitorUpdate(
          version: '0.5.1',
          latest: '0.5.1',
          outdated: false,
          install: MonitorInstall.script,
        ),
      ),
    );

    expect(
      find.byKey(const ValueKey('detail_monitor_update_banner')),
      findsNothing,
    );
  });

  testWidgets('uses how-to-update label when remote access is refused on monitor-only host', (tester) async {
    final spi = seedMonitorServer(
      id: 'ro-mon',
      name: 'readonly-host',
      url: 'https://ro.example.com',
      pwd: 'pw',
    );
    final status = InitStatus.status;
    status.more[StatusCmdType.host] = spi.name;
    final serverNotifier = _FakeServerNotifier(
      ServerState(
        spi: spi,
        status: status,
        conn: ServerConn.finished,
        activeTransport: ServerTransport.monitorHttp,
        agentVersion: '0.4.0',
        agentAccess: MonitorAccess.none,
        agentCapabilities: const MonitorCapabilities(
          version: '0.4.0',
          access: MonitorAccess.none,
          features: {MonitorFeature.update},
        ),
      ),
    );

    await pumpDetail(
      tester,
      spi: spi,
      serverNotifier: serverNotifier,
      overview: const MonitorOverviewState(
        features: {MonitorFeature.update},
        update: MonitorUpdate(
          version: '0.4.0',
          latest: '0.5.1',
          outdated: true,
          install: MonitorInstall.script,
        ),
      ),
    );

    expect(find.text(app_locale.l10n.monitorHowToUpdate), findsOneWidget);
    expect(find.text(app_locale.l10n.monitorUpdateNow), findsNothing);
  });

  testWidgets('populated page with agentTooOld avoids duplicate banner and offers update in error sheet', (tester) async {
    final spi = seedMonitorServer(
      id: 'pop-too-old',
      name: 'pop-legacy',
      url: 'https://poplegacy.example.com',
      pwd: 'pw',
    );
    final status = InitStatus.status
      ..err = const MonitorHttpErr(
        type: MonitorHttpErrType.agentTooOld,
        message: 'Agent too old',
      );
    status.more[StatusCmdType.host] = spi.name;
    final serverNotifier = _FakeServerNotifier(
      ServerState(spi: spi, status: status, conn: ServerConn.failed),
    );

    await pumpDetail(tester, spi: spi, serverNotifier: serverNotifier);

    expect(
      find.byKey(const ValueKey('detail_monitor_update_banner')),
      findsNothing,
    );
    await tester.tap(find.text('Agent too old'));
    await tester.pumpAndSettle();
    expect(find.text(app_locale.l10n.monitorUpdateAgent), findsOneWidget);
  });

  testWidgets('stacks cleanly on narrow viewport with large text scale without overflow', (tester) async {
    final spi = seedMonitorServer(
      id: 'narrow-mon',
      name: 'narrow-host',
      url: 'https://narrow.example.com',
      pwd: 'pw',
    );
    final serverNotifier = _FakeServerNotifier(
      _onlineMonitorState(spi, version: '0.4.0'),
    );

    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          serverProvider(spi.id).overrideWith(() => serverNotifier),
          monitorOverviewProvider(spi.id).overrideWith(
            () => _FakeMonitorOverviewNotifier(
              const MonitorOverviewState(
                features: {MonitorFeature.update},
                update: MonitorUpdate(
                  version: '0.4.0',
                  latest: '0.5.1',
                  outdated: true,
                  install: MonitorInstall.script,
                ),
              ),
            ),
          ),
        ],
        child: MaterialApp(
          locale: const Locale('de'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.8)),
            child: ResponsivePoints.builder(context, child),
          ),
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return ServerDetailPage(args: SpiRequiredArgs(spi), bare: true);
            },
          ),
        ),
      ),
    );
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('detail_monitor_update_banner')),
      findsOneWidget,
    );
  });

  test('monitorAgentUpdateProvider respects provider isolation and version normalization', () async {
    final sshSpi = seedSshServer(
      id: 'ssh-only',
      name: 'ssh-box',
      host: '10.0.0.2',
      user: 'root',
      autoConnect: false,
    );
    final oldMonSpi = seedMonitorServer(
      id: 'no-update-cap',
      name: 'old-box',
      url: 'https://old.example.com',
      pwd: 'pw',
    );
    final pendingMonSpi = seedMonitorServer(
      id: 'pending-cap',
      name: 'pending-box',
      url: 'https://pending.example.com',
      pwd: 'pw',
    );
    final failedOverviewSpi = seedMonitorServer(
      id: 'failed-overview-cap',
      name: 'failed-box',
      url: 'https://failed.example.com',
      pwd: 'pw',
    );

    var releaseCalls = 0;
    var overviewBuilds = 0;
    final container = ProviderContainer(
      overrides: [
        serverProvider(sshSpi.id).overrideWith(
          () => _FakeServerNotifier(
            ServerState(
              spi: sshSpi,
              status: InitStatus.status,
              conn: ServerConn.finished,
            ),
          ),
        ),
        serverProvider(oldMonSpi.id).overrideWith(
          () => _FakeServerNotifier(
            _onlineMonitorState(oldMonSpi, version: 'v0.4.0', features: const {}),
          ),
        ),
        serverProvider(pendingMonSpi.id).overrideWith(
          () => _FakeServerNotifier(
            _onlineMonitorState(
              pendingMonSpi,
              version: '0.4.0',
              features: const {MonitorFeature.update},
            ),
          ),
        ),
        serverProvider(failedOverviewSpi.id).overrideWith(
          () => _FakeServerNotifier(
            _onlineMonitorState(
              failedOverviewSpi,
              version: '0.4.0',
              features: const {MonitorFeature.update},
            ),
          ),
        ),
        monitorOverviewProvider(oldMonSpi.id).overrideWith(() {
          overviewBuilds++;
          return _FakeMonitorOverviewNotifier(const MonitorOverviewState());
        }),
        monitorOverviewProvider(pendingMonSpi.id).overrideWith(
          () => _FakeMonitorOverviewNotifier(
            const MonitorOverviewState(features: {MonitorFeature.update}),
          ),
        ),
        monitorOverviewProvider(failedOverviewSpi.id).overrideWith(
          () => _FakeMonitorOverviewNotifier(
            const MonitorOverviewState(
              features: {MonitorFeature.update},
              error: 'overview read failed',
            ),
          ),
        ),
        monitorLatestReleaseProvider.overrideWith((_) async {
          releaseCalls++;
          return '0.5.1';
        }),
      ],
    );
    addTearDown(container.dispose);

    // SSH-only server triggers neither overview nor GitHub release lookup.
    expect(container.read(monitorAgentUpdateProvider(sshSpi.id)), isNull);
    expect(releaseCalls, 0);
    expect(overviewBuilds, 0);

    // Update-capable agent waiting for its first `/update` does not hit GitHub.
    expect(container.read(monitorAgentUpdateProvider(pendingMonSpi.id)), isNull);
    expect(releaseCalls, 0);

    // Agent without MonitorFeature.update falls back to GitHub release lookup
    // without touching monitorOverviewProvider, normalizing leading `v`.
    final sub = container.listen(
      monitorAgentUpdateProvider(oldMonSpi.id),
      (_, _) {},
    );
    addTearDown(sub.close);
    await container.read(monitorLatestReleaseProvider.future);
    final prompt = container.read(monitorAgentUpdateProvider(oldMonSpi.id));
    expect(prompt?.reason, isA<MonitorOutdated>());
    expect((prompt!.reason as MonitorOutdated).latest, '0.5.1');
    expect(releaseCalls, 1);
    expect(overviewBuilds, 0);

    // Update-capable agent whose overview read failed falls back to the app
    // release lookup instead of staying silent forever.
    final failedPrompt = container.read(
      monitorAgentUpdateProvider(failedOverviewSpi.id),
    );
    expect(failedPrompt?.reason, isA<MonitorOutdated>());
    expect((failedPrompt!.reason as MonitorOutdated).latest, '0.5.1');
  });

  test('formatMonitorVersion normalizes leading v prefix', () {
    expect(formatMonitorVersion('0.5.1'), 'v0.5.1');
    expect(formatMonitorVersion('v0.5.1'), 'v0.5.1');
    expect(formatMonitorVersion('V0.5.1'), 'v0.5.1');
    expect(formatMonitorVersion(''), '');
  });
}
