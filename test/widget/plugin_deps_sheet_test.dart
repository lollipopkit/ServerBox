import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/data/model/plugin/deps.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/plugin/plugin_deps_sheet.dart';
import 'package:server_box/view/page/plugin/plugin_log_view.dart';
import 'package:server_box/view/page/plugin/plugin_reactive_view.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

final class _SheetFfiAdapter implements PluginFfiAdapter {
  final List<List<String>> plannedTools = [];
  int autoPlanCalls = 0;
  Completer<void>? autoPlanGate;
  bool autoPlanCanAuto = true;

  @override
  Future<void> init(String rootDir) async {}

  @override
  Future<String> depsPlanInstall(
    String pluginId,
    String reportJson,
    List<String> selectedTools, {
    bool requireAuto = false,
    BigInt? expectedGeneration,
  }) async {
    plannedTools.add(List<String>.from(selectedTools));
    if (requireAuto) {
      autoPlanCalls++;
      if (autoPlanGate case final gate?) {
        await gate.future;
      }
    }
    final packages = selectedTools.length >= 2
        ? const ['util-linux']
        : selectedTools;
    final allowAuto = !requireAuto || autoPlanCanAuto;
    return jsonEncode({
      'packages': packages,
      'displayCommand': 'sudo apt-get install -y -- ${packages.join(' ')}',
      'rootScript': allowAuto
          ? 'apt-get install -y -- ${packages.join(' ')}'
          : null,
      'canAutoInstall': allowAuto,
    });
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

PluginDepCheckReport _report({
  required List<Map<String, Object?>> items,
  int missingRequired = 0,
  int outdatedRequired = 0,
  int missingOptional = 0,
  bool canAutoInstall = true,
  String? packageManager = 'apt',
}) => PluginDepCheckReport.parseJson(
  jsonEncode({
    'host': {
      'os': 'linux',
      'osRaw': 'Linux',
      'distroId': 'debian',
      'distroName': 'Debian GNU/Linux 12 (bookworm)',
      'packageManager': packageManager,
      'isRoot': false,
      'canAutoInstall': canAutoInstall,
    },
    'items': items,
    'missingRequiredCount': missingRequired,
    'outdatedRequiredCount': outdatedRequired,
    'missingOptionalCount': missingOptional,
  }),
);

final class _EmptyServersNotifier extends ServersNotifier {
  @override
  ServersState build() => const ServersState();
}

final class _FixedServersNotifier extends ServersNotifier {
  final Map<String, Spi> _servers;
  _FixedServersNotifier(this._servers);

  @override
  ServersState build() => ServersState(
    servers: _servers,
    serverOrder: _servers.keys.toList(growable: false),
  );

  void bumpRouteRevision() {
    state = state.copyWith(routeRevision: state.routeRevision + 1);
  }
}

final class _FixedServerNotifier extends ServerNotifier {
  final ServerState _state;
  _FixedServerNotifier(this._state);

  @override
  ServerState build(String id) => _state;
}

Widget _wrapApp(
  Widget child, {
  PluginService? service,
  ServersNotifier Function()? serversOverride,
  List<Override> extraOverrides = const [],
}) {
  return ProviderScope(
    overrides: [
      serversProvider.overrideWith(
        serversOverride ?? _EmptyServersNotifier.new,
      ),
      if (service != null) pluginServiceProvider.overrideWithValue(service),
      ...extraOverrides,
    ],
    child: MaterialApp(
      localizationsDelegates: const [...appLocalizationsDelegates],
      supportedLocales: AppLocalizations.supportedLocales,
      builder: ResponsivePoints.builder,
      home: Builder(
        builder: (context) {
          app_locale.l10n = AppLocalizations.of(context)!;
          context.setLibL10n();
          return Scaffold(body: child);
        },
      ),
    ),
  );
}

void main() {
  group('PluginDepsBanner', () {
    testWidgets(
      'stays hidden when all tools installed or only manualOnly optional tools are missing',
      (tester) async {
        final onlyManual = _report(
          items: [
            {
              'tool': 'lsblk',
              'required': true,
              'groupSatisfied': false,
              'recommended': false,
              'status': {'kind': 'installed'},
              'packages': ['util-linux'],
              'manualOnly': false,
            },
            {
              'tool': 'zpool',
              'required': false,
              'groupSatisfied': false,
              'recommended': false,
              'status': {'kind': 'missing'},
              'packages': ['zfsutils-linux'],
              'manualOnly': true,
              'manualCommand': 'sudo apt-get install -y zfsutils-linux',
            },
          ],
          missingOptional: 0,
        );

        await tester.pumpWidget(
          _wrapApp(PluginDepsBanner(report: onlyManual, onOpenSheet: () {})),
        );
        await tester.pumpAndSettle();

        expect(find.byType(CardX), findsNothing);
      },
    );

    testWidgets(
      'renders danger banner for outdated required tool, warning banner for missing required tool, and Option A compact strip for missing optional tools',
      (tester) async {
        var opened = 0;

        final outdated = _report(
          items: [
            {
              'tool': 'lsblk',
              'required': true,
              'groupSatisfied': false,
              'recommended': false,
              'status': {
                'kind': 'outdated',
                'reason': 'lsblk lacks -J and -P output',
              },
              'packages': ['util-linux'],
              'manualOnly': false,
            },
          ],
          outdatedRequired: 1,
        );
        await tester.pumpWidget(
          _wrapApp(
            PluginDepsBanner(report: outdated, onOpenSheet: () => opened++),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('lsblk'), findsWidgets);
        await tester.tap(find.byType(ListTile));
        expect(opened, 1);

        final missingReq = _report(
          items: [
            {
              'tool': 'iperf3',
              'required': true,
              'groupSatisfied': false,
              'recommended': false,
              'status': {'kind': 'missing'},
              'packages': ['iperf3'],
              'manualOnly': false,
            },
          ],
          missingRequired: 1,
        );
        await tester.pumpWidget(
          _wrapApp(
            PluginDepsBanner(report: missingReq, onOpenSheet: () => opened++),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('iperf3'), findsOneWidget);

        final missingOpt = _report(
          items: [
            for (final tool in ['smartctl', 'mdadm', 'cryptsetup', 'sfdisk'])
              {
                'tool': tool,
                'required': false,
                'groupSatisfied': false,
                'recommended': false,
                'status': {'kind': 'missing'},
                'packages': [tool],
                'manualOnly': false,
              },
          ],
          missingOptional: 4,
        );
        await tester.pumpWidget(
          _wrapApp(
            PluginDepsBanner(report: missingOpt, onOpenSheet: () => opened++),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('smartctl'), findsOneWidget);
        expect(find.text('mdadm'), findsOneWidget);
        expect(find.text('cryptsetup'), findsOneWidget);
        expect(find.text('+1'), findsOneWidget);
      },
    );
  });

  group('showPluginDepsSheet', () {
    testWidgets(
      'enforces radio exclusivity for preselected groups and shows inline manual commands',
      (tester) async {
        final adapter = _SheetFfiAdapter();
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = Directory.systemTemp.createTempSync('sbm_deps_sheet_');
        addTearDown(() {
          svc.dispose();
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        await tester.runAsync(() => svc.init(rootDir: tmp));

        final fwReport = _report(
          items: [
            {
              'tool': 'ufw',
              'required': true,
              'group': 'firewall',
              'groupSatisfied': false,
              'recommended': true,
              'purpose': 'Uncomplicated Firewall',
              'status': {'kind': 'missing'},
              'packages': ['ufw'],
              'manualOnly': false,
            },
            {
              'tool': 'firewalld',
              'required': true,
              'group': 'firewall',
              'groupSatisfied': false,
              'recommended': false,
              'purpose': 'Zone-based firewall',
              'status': {'kind': 'missing'},
              'packages': ['firewalld'],
              'manualOnly': false,
            },
            {
              'tool': 'zpool',
              'required': false,
              'group': null,
              'groupSatisfied': false,
              'recommended': false,
              'purpose': 'OpenZFS pools',
              'status': {'kind': 'missing'},
              'packages': ['zfsutils-linux'],
              'manualOnly': true,
              'manualCommand': 'sudo apt-get install -y zfsutils-linux',
            },
          ],
          missingRequired: 1,
        );

        await tester.pumpWidget(
          _wrapApp(
            Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => showPluginDepsSheet(
                  context,
                  pluginId: 'serverbox.firewall',
                  pluginTitle: 'Firewall',
                  serverId: 'srv-1',
                  report: fwReport,
                  preselectTools: const ['ufw', 'firewalld'],
                ),
                child: const Text('Open sheet'),
              ),
            ),
            service: svc,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Open sheet'));
        await tester.pumpAndSettle();

        // Group exclusivity: even when both ufw & firewalld were preselected, only recommended ufw is planned.
        expect(adapter.plannedTools.last, ['ufw']);
        // Inline manual command is rendered for zpool.
        expect(
          find.text('sudo apt-get install -y zfsutils-linux'),
          findsOneWidget,
        );

        // Tapping firewalld switches selection exclusively to firewalld.
        await tester.tap(find.text('firewalld'));
        await tester.pumpAndSettle();
        expect(adapter.plannedTools.last, ['firewalld']);
      },
    );

    testWidgets(
      'gates terminal action on Monitor-only servers by agent shell access',
      (tester) async {
        await tester.runAsync(openTestDb);
        addTearDown(() async => await tester.runAsync(closeTestDb));

        final monFx = monitorServerFixture(id: 'mon-only', name: 'Monitor Only');
        final spi = monFx.save();

        final adapter = _SheetFfiAdapter();
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = Directory.systemTemp.createTempSync('sbm_deps_mon_term_');
        addTearDown(() {
          svc.dispose();
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        await tester.runAsync(() => svc.init(rootDir: tmp));

        final report = _report(
          items: [
            {
              'tool': 'zpool',
              'required': false,
              'group': null,
              'groupSatisfied': false,
              'recommended': false,
              'purpose': 'OpenZFS pools',
              'status': {'kind': 'missing'},
              'packages': ['zfsutils-linux'],
              'manualOnly': true,
              'manualCommand': 'sudo apt-get install -y zfsutils-linux',
            },
          ],
        );

        Future<void> pumpWithAccess(MonitorAccess access) async {
          final srvState = ServerState(
            spi: spi,
            status: InitStatus.status,
            agentAccess: access,
          );
          await tester.pumpWidget(
            _wrapApp(
              Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => showPluginDepsSheet(
                    context,
                    pluginId: 'serverbox.storage',
                    pluginTitle: 'Storage',
                    serverId: spi.id,
                    report: report,
                  ),
                  child: const Text('Open sheet'),
                ),
              ),
              service: svc,
              serversOverride: () => _FixedServersNotifier({spi.id: spi}),
              extraOverrides: [
                serverProvider(spi.id).overrideWith(
                  () => _FixedServerNotifier(srvState),
                ),
              ],
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Open sheet'));
          await tester.pumpAndSettle();
        }

        // Agent without shell access -> terminal action must be hidden.
        await pumpWithAccess(MonitorAccess.none);
        expect(find.byIcon(Icons.terminal_rounded), findsNothing);

        // Agent granting shell access -> Monitor-only server offers terminal action.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        await pumpWithAccess(MonitorAccess.granted);
        expect(find.byIcon(Icons.terminal_rounded), findsOneWidget);
      },
    );

    testWidgets(
      'blocks install and terminal actions when target topology changes while sheet is open',
      (tester) async {
        await tester.runAsync(openTestDb);
        addTearDown(() async => await tester.runAsync(closeTestDb));

        final sshFx = sshServerFixture(
          id: 'ssh-live',
          name: 'SSH Live',
          host: '10.0.0.1',
          user: 'alice',
        );
        final spi = sshFx.save();
        final initialIdentity = PluginService.targetIdentityOfSpi(spi);
        final serversNotifier = _FixedServersNotifier({spi.id: spi});

        final adapter = _SheetFfiAdapter();
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = Directory.systemTemp.createTempSync('sbm_deps_live_drift_');
        addTearDown(() {
          svc.dispose();
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        await tester.runAsync(() => svc.init(rootDir: tmp));

        final report = _report(
          items: [
            {
              'tool': 'smartctl',
              'required': false,
              'group': null,
              'groupSatisfied': false,
              'recommended': false,
              'purpose': 'S.M.A.R.T.',
              'status': {'kind': 'missing'},
              'packages': ['smartmontools'],
              'manualOnly': false,
            },
          ],
          missingOptional: 1,
        );

        await tester.pumpWidget(
          _wrapApp(
            Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => showPluginDepsSheet(
                  context,
                  pluginId: 'serverbox.storage',
                  pluginTitle: 'Storage',
                  serverId: spi.id,
                  report: report,
                  expectedTargetIdentity: initialIdentity,
                ),
                child: const Text('Open sheet'),
              ),
            ),
            service: svc,
            serversOverride: () => serversNotifier,
            extraOverrides: [
              serverProvider(spi.id).overrideWith(
                () => _FixedServerNotifier(
                  ServerState(spi: spi, status: InitStatus.status),
                ),
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open sheet'));
        await tester.pumpAndSettle();

        // Initially: terminal button is present and Install button is enabled.
        expect(find.byIcon(Icons.terminal_rounded), findsOneWidget);
        final installBtnBefore = tester.widget<FilledButton>(
          find.byType(FilledButton),
        );
        expect(installBtnBefore.onPressed, isNotNull);

        // Mutate server SSH host in SQLite and bump routeRevision as reloadRoutes() does.
        final sshNode = sshFx.nodes.whereType<SshNode>().single;
        Stores.node.put(sshNode.copyWith(host: '10.0.0.2'));
        serversNotifier.bumpRouteRevision();
        await tester.pumpAndSettle();

        // Sheet immediately shows target-changed banner, hides terminal actions,
        // and disables Install.
        expect(
          find.text(app_locale.l10n.pluginDepsTargetChanged),
          findsOneWidget,
        );
        expect(find.byIcon(Icons.terminal_rounded), findsNothing);
        final installBtnAfter = tester.widget<FilledButton>(
          find.byType(FilledButton),
        );
        expect(installBtnAfter.onPressed, isNull);
      },
    );

    testWidgets(
      'guards against duplicate install starts when tapped while running',
      (tester) async {
        final gate = Completer<void>();
        final adapter = _SheetFfiAdapter()
          ..autoPlanGate = gate
          ..autoPlanCanAuto = false;
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = Directory.systemTemp.createTempSync('sbm_deps_reenter_');
        addTearDown(() {
          svc.dispose();
          if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        });
        await tester.runAsync(() => svc.init(rootDir: tmp));

        final report = _report(
          items: [
            {
              'tool': 'smartctl',
              'required': false,
              'group': null,
              'groupSatisfied': false,
              'recommended': false,
              'purpose': 'S.M.A.R.T.',
              'status': {'kind': 'missing'},
              'packages': ['smartmontools'],
              'manualOnly': false,
            },
          ],
          missingOptional: 1,
        );

        await tester.pumpWidget(
          _wrapApp(
            Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => showPluginDepsSheet(
                  context,
                  pluginId: 'serverbox.storage',
                  pluginTitle: 'Storage',
                  serverId: LocalDevice.id,
                  report: report,
                ),
                child: const Text('Open sheet'),
              ),
            ),
            service: svc,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open sheet'));
        await tester.pumpAndSettle();

        final installBtn = find.byType(FilledButton);
        expect(installBtn, findsOneWidget);
        // Invoke onPressed twice synchronously before the next frame to
        // exercise the `_phase == _DepsPhase.running` re-entrancy guard.
        final onPressed = tester.widget<FilledButton>(installBtn).onPressed!;
        onPressed();
        onPressed();
        await tester.pump();
        expect(adapter.autoPlanCalls, 1);

        // Release the gated auto-plan so the run settles cleanly (without
        // spawning any host command since autoPlanCanAuto is false).
        gate.complete();
        await tester.pumpAndSettle();
        expect(adapter.autoPlanCalls, 1);
      },
    );
  });

  group('PluginReactiveView openDeps wiring', () {
    testWidgets(
      'dispatches both PluginUiActionOpenDeps and PluginUiEffectOpenDeps to onOpenDeps',
      (tester) async {
        final openedTools = <List<String>>[];
        final spec = PluginUiSpec.fromMap({
          'version': 1,
          'initialState': const <String, Object?>{},
          'root': {
            'type': 'column',
            'children': [
              {
                'type': 'button',
                'id': 'btn_direct',
                'label': 'Install mdadm',
                'action': {
                  'kind': 'openDeps',
                  'tools': ['mdadm'],
                },
              },
              {
                'type': 'button',
                'id': 'btn_effect',
                'label': 'Start YABS',
                'action': {'kind': 'remote', 'action': 'start_yabs'},
              },
            ],
          },
        });

        await tester.pumpWidget(
          _wrapApp(
            PluginReactiveView(
              sessionId: 'test-open-deps',
              spec: spec,
              onRemoteAction: (actionId, payload, {required isPoll}) async {
                if (actionId == 'start_yabs') {
                  return PluginUiActionResult.fromMap({
                    'effects': [
                      {
                        'type': 'openDeps',
                        'tools': ['bash'],
                      },
                    ],
                  });
                }
                return const PluginUiActionResult();
              },
              onOpenDeps: (tools) async {
                openedTools.add(tools);
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Install mdadm'));
        await tester.pumpAndSettle();
        expect(openedTools, [
          ['mdadm'],
        ]);

        await tester.tap(find.text('Start YABS'));
        await tester.pumpAndSettle();
        expect(openedTools, [
          ['mdadm'],
          ['bash'],
        ]);
      },
    );
  });

  group('PluginLogBufferController and PluginStreamingLogView', () {
    test('coalesces bursts, enforces bounded ring maxLines, flushes immediately, and clears', () async {
      final ctrl = PluginLogBufferController(
        maxLines: 3,
        flushInterval: const Duration(milliseconds: 40),
      );
      addTearDown(ctrl.dispose);

      var notifications = 0;
      ctrl.addListener(() => notifications++);

      ctrl.appendLine('line-1');
      ctrl.appendLine('line-2');
      ctrl.appendLine('line-3');
      ctrl.appendLine('line-4');
      // Not flushed yet while inside flushInterval.
      expect(ctrl.lines, isEmpty);
      expect(notifications, 0);

      ctrl.flushNow();
      expect(ctrl.lines, ['line-2', 'line-3', 'line-4']);
      expect(ctrl.lineCount, 3);
      expect(notifications, 1);

      // Subsequent burst flushes automatically after flushInterval.
      ctrl.appendLine('line-5');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(ctrl.lines, ['line-3', 'line-4', 'line-5']);
      expect(notifications, 2);

      ctrl.clear();
      expect(ctrl.isEmpty, isTrue);
      expect(ctrl.lines, isEmpty);
      expect(notifications, 3);
    });

    testWidgets(
      'PluginStreamingLogView shows spinner while running, emptyText when idle, and streams & auto-scrolls lines',
      (tester) async {
        final ctrl = PluginLogBufferController(
          maxLines: 100,
          flushInterval: const Duration(milliseconds: 20),
        );
        addTearDown(ctrl.dispose);

        await tester.pumpWidget(
          _wrapApp(
            SizedBox(
              height: 180,
              child: PluginStreamingLogView(
                controller: ctrl,
                running: true,
                emptyText: 'No output',
              ),
            ),
          ),
        );
        expect(find.byType(LoadingRing), findsOneWidget);

        // Idle with empty buffer shows emptyText.
        await tester.pumpWidget(
          _wrapApp(
            SizedBox(
              height: 180,
              child: PluginStreamingLogView(
                controller: ctrl,
                running: false,
                emptyText: 'No output',
              ),
            ),
          ),
        );
        expect(find.text('No output'), findsOneWidget);

        // Streaming lines flush and auto-scroll the viewport to the latest line.
        for (var i = 0; i < 40; i++) {
          ctrl.appendLine('step-$i');
        }
        await tester.pump(const Duration(milliseconds: 30));
        await tester.pump();
        expect(find.text('step-39'), findsOneWidget);
        final scrollView = tester.widget<ListView>(find.byType(ListView));
        expect(scrollView.controller!.offset, greaterThan(0));
      },
    );
  });
}
