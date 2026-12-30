import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/data/model/plugin/deps.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

final class _DepsFfiAdapter implements PluginFfiAdapter {
  int initCalls = 0;
  int probeScriptCalls = 0;
  int parseProbeCalls = 0;
  int planCalls = 0;

  String? probeScript;
  String? lastProbeStdout;
  String? lastLocale;
  List<String>? lastPlanTools;
  bool? lastRequireAuto;
  BigInt? lastExpectedGeneration;

  String Function(String pluginId, String stdout, String locale)? onParseProbe;
  String Function(
    String pluginId,
    String reportJson,
    List<String> tools,
    bool requireAuto,
  )? onPlanInstall;

  @override
  Future<void> init(String rootDir) async => initCalls++;

  @override
  Future<String?> depsProbeScript(String pluginId) async {
    probeScriptCalls++;
    return probeScript;
  }

  @override
  Future<String> depsParseProbe(
    String pluginId,
    String stdout,
    String locale,
  ) async {
    parseProbeCalls++;
    lastProbeStdout = stdout;
    lastLocale = locale;
    return onParseProbe!(pluginId, stdout, locale);
  }

  @override
  Future<String> depsPlanInstall(
    String pluginId,
    String reportJson,
    List<String> selectedTools, {
    bool requireAuto = false,
    BigInt? expectedGeneration,
  }) async {
    planCalls++;
    lastPlanTools = List<String>.from(selectedTools);
    lastRequireAuto = requireAuto;
    lastExpectedGeneration = expectedGeneration;
    return onPlanInstall!(pluginId, reportJson, selectedTools, requireAuto);
  }

  @override
  Future<ffi.PluginInfo> reload(String id, String locale) async =>
      _fakeInfo(id);

  @override
  Future<ffi.PluginInfo> rollback(
    String id,
    String locale, {
    String? expectedVersion,
  }) async => _fakeInfo(id);

  @override
  Future<void> remove(String id) async {}

  @override
  Future<void> removeProbeTarget(String targetId) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final class _GatedParseFfiAdapter implements PluginFfiAdapter {
  final _DepsFfiAdapter _inner;
  final Completer<void> _gate;
  final Completer<void> enteredParse = Completer<void>();

  _GatedParseFfiAdapter(this._inner, this._gate);

  @override
  Future<void> init(String rootDir) => _inner.init(rootDir);

  @override
  Future<String?> depsProbeScript(String pluginId) =>
      _inner.depsProbeScript(pluginId);

  @override
  Future<String> depsParseProbe(
    String pluginId,
    String stdout,
    String locale,
  ) async {
    if (!enteredParse.isCompleted) {
      enteredParse.complete();
      await _gate.future;
    }
    return _inner.depsParseProbe(pluginId, stdout, locale);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

ffi.PluginInfo _fakeInfo(String id) => ffi.PluginInfo(
  id: id,
  version: '0.2.6',
  title: id,
  glyph: 'storage',
  tone: 'sky',
  os: const ['linux'],
  permissions: const ['process'],
  approvedPermissions: const ['process'],
  pendingPermissions: const [],
  execAllow: const [],
  httpAllow: const [],
  methods: const [],
  generation: BigInt.one,
  enabled: true,
  isDev: false,
  hasNativeUi: true,
  hasServerCard: false,
  hasProbes: false,
  hasHooks: false,
  subscribedHooks: const [],
  hasWebUi: false,
  hasDependencies: true,
  wasmDigest: '0' * 64,
  sourcePath: '/tmp/$id.fsba',
);

String _sampleReportJson({
  int missingRequired = 0,
  int outdatedRequired = 0,
  int missingOptional = 1,
}) => jsonEncode({
  'host': {
    'os': 'linux',
    'osRaw': 'Linux',
    'distroId': 'debian',
    'distroName': 'Debian GNU/Linux 12 (bookworm)',
    'packageManager': 'apt',
    'isRoot': false,
    'canAutoInstall': true,
  },
  'items': [
    {
      'tool': 'lsblk',
      'required': true,
      'group': null,
      'groupSatisfied': false,
      'recommended': false,
      'purpose': 'List block devices',
      'status': outdatedRequired > 0
          ? {'kind': 'outdated', 'reason': 'lsblk lacks -J and -P'}
          : {'kind': 'installed'},
      'packages': ['util-linux'],
      'manualOnly': false,
      'manualCommand': null,
      'note': null,
    },
    {
      'tool': 'smartctl',
      'required': false,
      'group': null,
      'groupSatisfied': false,
      'recommended': false,
      'purpose': 'S.M.A.R.T. health',
      'status': missingOptional > 0
          ? {'kind': 'missing'}
          : {'kind': 'installed'},
      'packages': ['smartmontools'],
      'manualOnly': false,
      'manualCommand': 'sudo apt-get install -y -- smartmontools',
      'note': null,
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
      'note': 'Requires kernel modules',
    },
  ],
  'missingRequiredCount': missingRequired,
  'outdatedRequiredCount': outdatedRequired,
  'missingOptionalCount': missingOptional,
});

final class _FixedServersNotifier extends ServersNotifier {
  final ServersState _initial;
  _FixedServersNotifier(this._initial);

  @override
  ServersState build() => _initial;
}

final class _FakeCommandExec implements CommandExec {
  final Future<ExecResult> Function(String script, String? entry, String? stdin)
  _handler;
  final List<({String script, String? entry, String? stdin})> calls = [];

  _FakeCommandExec(this._handler);

  @override
  Future<ExecResult> run(
    String script, {
    String? entry,
    Map<String, String>? env,
    String? stdin,
    OnExecOutput? onStdout,
    OnExecOutput? onStderr,
    Future<void>? cancel,
  }) {
    calls.add((script: script, entry: entry, stdin: stdin));
    return _handler(script, entry, stdin);
  }
}

final class _StubExecServerNotifier extends ServerNotifier {
  final Spi _spi;
  final CommandExec _exec;
  _StubExecServerNotifier(this._spi, this._exec);

  @override
  ServerState build(String id) => ServerState(
    spi: _spi,
    status: InitStatus.status,
  );

  @override
  Future<CommandExec> ensureUnattendedExec({
    bool allowMonitorHttp = true,
  }) async => _exec;

  @override
  bool isExecCurrent(CommandExec exec, Spi spi) => identical(exec, _exec);
}

void main() {
  group('PluginDepCheckReport & PluginDepInstallPlan models', () {
    test('parses installed, missing, and outdated statuses and banner flags', () {
      final report = PluginDepCheckReport.parseJson(
        _sampleReportJson(outdatedRequired: 1, missingOptional: 1),
      );
      expect(report.host.os, 'linux');
      expect(report.host.distroId, 'debian');
      expect(report.host.packageManager, 'apt');
      expect(report.host.canAutoInstall, isTrue);
      expect(report.outdatedRequiredCount, 1);
      expect(report.missingOptionalCount, 1);
      expect(report.hasRequiredIssue, isTrue);
      expect(report.hasAnyBanner, isTrue);
      expect(report.actionableCount, 2);

      final lsblk = report.items.first;
      expect(lsblk.isOutdated, isTrue);
      expect(
        lsblk.status,
        isA<PluginDepOutdated>().having(
          (s) => s.reason,
          'reason',
          'lsblk lacks -J and -P',
        ),
      );
      expect(report.items[1].isMissing, isTrue);
      expect(report.items[2].manualOnly, isTrue);
    });

    test('parses install plan and rejects non-object JSON', () {
      final plan = PluginDepInstallPlan.parseJson(
        jsonEncode({
          'packages': ['smartmontools', 'mdadm'],
          'displayCommand': 'sudo apt-get install -y -- smartmontools mdadm',
          'rootScript': 'apt-get update && apt-get install -y -- smartmontools mdadm',
          'canAutoInstall': true,
        }),
      );
      expect(plan.packages, ['smartmontools', 'mdadm']);
      expect(plan.canAutoInstall, isTrue);
      expect(plan.rootScript, isNotNull);

      expect(
        () => PluginDepCheckReport.parseJson('[]'),
        throwsFormatException,
      );
      expect(
        () => PluginDepInstallPlan.parseJson('123'),
        throwsFormatException,
      );
    });
  });

  group('PluginService dependencies lifecycle', () {
    setUp(() async {
      await openTestDb();
      Stores.setting.agentLocalExec.put(true);
    });

    tearDown(() async {
      await closeTestDb();
    });

    test(
      'checkDependencies returns null when plugin has no dependencies',
      () async {
        final adapter = _DepsFfiAdapter()..probeScript = null;
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_none_');
        addTearDown(() async {
          svc.dispose();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        await svc.init(rootDir: tmp);
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final res = await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.users',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        expect(res, isNull);
        expect(adapter.probeScriptCalls, 1);
        expect(adapter.parseProbeCalls, 0);
      },
      skip: Platform.isWindows,
    );

    test(
      'checkDependencies probes once, caches per (plugin, server, locale), and invalidates on reload/remove/forceRefresh',
      () async {
        final adapter = _DepsFfiAdapter()
          ..probeScript = "printf '### tools\\nok\\n'"
          ..onParseProbe = (id, stdout, locale) => _sampleReportJson();
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_cache_');
        addTearDown(() async {
          svc.dispose();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        await svc.init(rootDir: tmp);
        final container = ProviderContainer();
        addTearDown(container.dispose);

        // First call probes via LocalExec and caches.
        final r1 = await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        expect(r1, isNotNull);
        expect(adapter.parseProbeCalls, 1);
        expect(adapter.lastProbeStdout, contains('### tools'));

        // Second call hits cache.
        final r2 = await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        expect(r2, same(r1));
        expect(adapter.parseProbeCalls, 1);

        // forceRefresh bypasses cache.
        await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
          forceRefresh: true,
        );
        expect(adapter.parseProbeCalls, 2);

        // reload invalidates cache for that plugin.
        await svc.reload('serverbox.storage');
        await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        expect(adapter.parseProbeCalls, 3);

        // remove invalidates cache for that plugin.
        await svc.remove('serverbox.storage');
        await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        expect(adapter.parseProbeCalls, 4);
        // removeProbeTarget invalidates cache for that server.
        await svc.removeProbeTarget(LocalDevice.id);
        await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        expect(adapter.parseProbeCalls, 5);
      },
      skip: Platform.isWindows,
    );

    test(
      'in-flight probe does not restore stale cache after invalidation',
      () async {
        final gate = Completer<void>();
        final adapter = _DepsFfiAdapter()
          ..probeScript = "printf '### tools\\nok\\n'";
        var calls = 0;
        adapter.onParseProbe = (id, stdout, locale) {
          calls++;
          return _sampleReportJson(missingOptional: calls == 1 ? 1 : 0);
        };
        // Wrap depsParseProbe with a gate on the first call by using a custom adapter.
        final gatedAdapter = _GatedParseFfiAdapter(adapter, gate);
        final svc = PluginService(ffiAdapter: gatedAdapter);
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_race_');
        addTearDown(() async {
          svc.dispose();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        await svc.init(rootDir: tmp);
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final firstProbe = svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        await gatedAdapter.enteredParse.future;

        // Invalidate cache while first probe is still awaiting parse.
        svc.invalidateDependenciesCache(serverId: LocalDevice.id);
        gate.complete();
        final r1 = await firstProbe;
        expect(r1?.missingOptionalCount, 1);

        // Next check MUST re-probe instead of returning the invalidated report.
        final r2 = await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        expect(r2?.missingOptionalCount, 0);
        expect(adapter.parseProbeCalls, 2);
      },
      skip: Platform.isWindows,
    );

    test(
      'older in-flight probe does not overwrite fresher forceRefresh cache entry',
      () async {
        final gate = Completer<void>();
        final adapter = _DepsFfiAdapter()
          ..probeScript = "printf '### tools\\nok\\n'";
        var calls = 0;
        adapter.onParseProbe = (id, stdout, locale) {
          calls++;
          // Probe B finishes first (calls == 1, missingOptional: 0);
          // Probe A was started earlier and gated, finishes second (calls == 2, missingOptional: 1).
          return _sampleReportJson(missingOptional: calls == 1 ? 0 : 1);
        };
        final gatedAdapter = _GatedParseFfiAdapter(adapter, gate);
        final svc = PluginService(ffiAdapter: gatedAdapter);
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_order_');
        addTearDown(() async {
          svc.dispose();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        await svc.init(rootDir: tmp);
        final container = ProviderContainer();
        addTearDown(container.dispose);

        // Start slow Probe A first.
        final slowProbe = svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        await gatedAdapter.enteredParse.future;

        // Start fast Probe B with forceRefresh while Probe A is still in flight.
        final freshReport = await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
          forceRefresh: true,
        );
        expect(freshReport?.missingOptionalCount, 0);

        // Release slow Probe A; it completes later without overwriting Probe B's cache entry.
        gate.complete();
        final staleReport = await slowProbe;
        expect(staleReport?.missingOptionalCount, 1);

        // Cached read MUST still return Probe B's newer result.
        final cached = await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          locale: 'en',
        );
        expect(cached?.missingOptionalCount, 0);
        expect(adapter.parseProbeCalls, 2);
      },
      skip: Platform.isWindows,
    );

    test(
      'startInstallDependencies rejects target_changed before planning or prompting sudo',
      () async {
        final adapter = _DepsFfiAdapter();
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_target_');
        addTearDown(() async {
          svc.dispose();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        await svc.init(rootDir: tmp);
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final probedReport = PluginDepCheckReport.parseJson(
          _sampleReportJson(),
          targetIdentity: 'old-host-identity',
        );
        var sudoPrompted = false;
        final job = svc.startInstallDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          report: probedReport,
          selectedTools: const ['smartctl'],
          sudoPrompt: (String sid, String? label) async {
            sudoPrompted = true;
            return null;
          },
        );
        await expectLater(
          job.exitCode,
          throwsA(
            isA<ffi.PluginBridgeError_AppError>().having(
              (e) => e.code,
              'code',
              'target_changed',
            ),
          ),
        );
        expect(adapter.planCalls, 0);
        expect(sudoPrompted, isFalse);
      },
    );

    test(
      'startInstallDependencies rejects manualOnly plans and missing serverId before executing root',
      () async {
        final adapter = _DepsFfiAdapter()
          ..onPlanInstall = (id, reportJson, tools, requireAuto) => jsonEncode({
            'packages': ['zfsutils-linux'],
            'displayCommand': 'sudo apt-get install -y zfsutils-linux',
            'rootScript': null,
            'canAutoInstall': false,
          });
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_plan_');
        addTearDown(() async {
          svc.dispose();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        await svc.init(rootDir: tmp);
        final container = ProviderContainer();
        addTearDown(container.dispose);

        final report = PluginDepCheckReport.parseJson(_sampleReportJson());

        // Empty serverId -> rejected cleanly.
        final missingServer = svc.startInstallDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: '',
          report: report,
          selectedTools: const ['smartctl'],
        );
        await expectLater(
          missingServer.exitCode,
          throwsA(isA<ffi.PluginBridgeError_InvalidArguments>()),
        );

        // manualOnly plan (rootScript == null) -> rejected before any root exec.
        final manualJob = svc.startInstallDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
          report: report,
          selectedTools: const ['zpool'],
        );
        await expectLater(
          manualJob.exitCode,
          throwsA(isA<ffi.PluginBridgeError_InvalidArguments>()),
        );
        expect(adapter.planCalls, 1);
        expect(adapter.lastRequireAuto, isTrue);
        expect(adapter.lastPlanTools, ['zpool']);
      },
    );

    test(
      'targetIdentityOfSpi tracks node, credential, via hop edits, and ignores cosmetic renames',
      () {
        final noRoutes = Spi(id: 'empty', name: 'Empty', routes: const []);
        expect(PluginService.targetIdentityOfSpi(noRoutes), isNull);

        final disabledOnly = Spi(
          id: 'off',
          name: 'Disabled',
          routes: const [ServerRoute(nodeId: 'n1', enabled: false)],
        );
        expect(PluginService.targetIdentityOfSpi(disabledOnly), isNull);

        final fx = sshServerFixture(
          id: 'srv-id',
          name: 'Host A',
          host: '10.0.0.10',
          port: 22,
          user: 'alice',
        );
        final spi = fx.save();
        final id1 = PluginService.targetIdentityOfSpi(spi);
        expect(id1, isNotNull);
        expect(id1, matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(id1, isNot(contains('10.0.0.10')));

        // Cosmetic rename does NOT change topology identity.
        final renamed = spi.copyWith(name: 'Host A Renamed');
        expect(PluginService.targetIdentityOfSpi(renamed), id1);

        // Editing SSH host in SQLite changes identity.
        final sshNode = fx.nodes.whereType<SshNode>().single;
        Stores.node.put(sshNode.copyWith(host: '10.0.0.11'));
        final id2 = PluginService.targetIdentityOfSpi(spi);
        expect(id2, isNot(id1));

        // Editing Credential user in SQLite changes identity.
        final sshCred = fx.credentials.whereType<route.SshCredential>().single;
        Stores.credential.put(sshCred.copyWith(user: 'bob'));
        final id3 = PluginService.targetIdentityOfSpi(spi);
        expect(id3, isNot(id2));

        // Adding/editing a Tailcat via hop changes identity.
        final tc = TailcatNode(
          id: 'tc-hop',
          name: 'Tailcat',
          address: 'tc-host-a.example',
        );
        Stores.node.put(tc);
        Stores.node.put(sshNode.copyWith(host: '10.0.0.11', via: () => tc.id));
        final id4 = PluginService.targetIdentityOfSpi(spi);
        expect(id4, isNot(id3));
        Stores.node.put(tc.copyWith(address: 'tc-host-b.example'));
        final id5 = PluginService.targetIdentityOfSpi(spi);
        expect(id5, isNot(id4));

        // Editing MonitorNode certSha256 changes identity.
        final monFx = monitorServerFixture(
          id: 'mon-id',
          name: 'Mon',
          url: 'https://10.0.0.20:3770',
          certSha256: 'aa' * 32,
        );
        final monSpi = monFx.save();
        final m1 = PluginService.targetIdentityOfSpi(monSpi);
        final monNode = monFx.nodes.whereType<MonitorNode>().single;
        Stores.node.put(monNode.copyWith(certSha256: () => 'bb' * 32));
        final m2 = PluginService.targetIdentityOfSpi(monSpi);
        expect(m2, isNot(m1));
      },
    );

    test(
      'checkDependencies rejects mid-probe target drift and never caches mismatched identity',
      () async {
        final fx = sshServerFixture(
          id: 'srv-drift',
          name: 'Drift',
          host: '10.0.0.1',
          user: 'alice',
        );
        final spi = fx.save();
        final serversNotifier = _FixedServersNotifier(
          ServersState(servers: {spi.id: spi}, serverOrder: [spi.id]),
        );
        final fakeExec = _FakeCommandExec(
          (script, entry, stdin) async => const ExecResult(
            exitCode: 0,
            stdout: '### tools\nok\n',
            stderr: '',
          ),
        );
        final gate = Completer<void>();
        final inner = _DepsFfiAdapter()
          ..probeScript = "printf '### tools\\nok\\n'"
          ..onParseProbe = (id, stdout, locale) => _sampleReportJson();
        final gated = _GatedParseFfiAdapter(inner, gate);
        final svc = PluginService(ffiAdapter: gated);
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_drift_');
        addTearDown(() async {
          svc.dispose();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        await svc.init(rootDir: tmp);
        final container = ProviderContainer(
          overrides: [
            serversProvider.overrideWith(() => serversNotifier),
            serverProvider(spi.id).overrideWith(
              () => _StubExecServerNotifier(spi, fakeExec),
            ),
          ],
        );
        addTearDown(container.dispose);

        final probeFuture = svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: spi.id,
          locale: 'en',
        );
        await gated.enteredParse.future;

        // Mutate backing node in SQLite while probe is in flight.
        final sshNode = fx.nodes.whereType<SshNode>().single;
        Stores.node.put(sshNode.copyWith(host: '10.0.0.99'));
        gate.complete();

        await expectLater(
          probeFuture,
          throwsA(
            isA<ffi.PluginBridgeError_AppError>().having(
              (e) => e.code,
              'code',
              PluginService.targetChangedErrorCode,
            ),
          ),
        );

        // Next check must probe freshly rather than serving any cached entry.
        final fresh = await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: spi.id,
          locale: 'en',
        );
        expect(fresh, isNotNull);
        expect(
          fresh!.targetIdentity,
          PluginService.targetIdentityOfSpi(spi),
        );
        expect(inner.parseProbeCalls, 2);
      },
    );

    test(
      'startInstallDependencies fails closed without targetIdentity on remote server and aborts on drift during sudoPrompt',
      () async {
        final fx = sshServerFixture(
          id: 'srv-sudo-drift',
          name: 'Sudo Drift',
          host: '10.0.0.5',
          user: 'alice',
        );
        final spi = fx.save();
        final serversNotifier = _FixedServersNotifier(
          ServersState(servers: {spi.id: spi}, serverOrder: [spi.id]),
        );

        var receivedTypedPassword = false;
        var executedInstallScript = false;
        final fakeExec = _FakeCommandExec((script, entry, stdin) async {
          if (script.contains('id -u')) {
            return const ExecResult(
              exitCode: 0,
              stdout: '1000\nalice\n',
              stderr: '',
            );
          }
          if (stdin != null && stdin.contains('super-secret')) {
            receivedTypedPassword = true;
          }
          if (script.contains('apt-get install')) {
            executedInstallScript = true;
          }
          // Reject passwordless `sudo -n true` so sudoPrompt is invoked.
          return const ExecResult(
            exitCode: 1,
            stdout: '',
            stderr: 'sudo: a password is required\n',
          );
        });

        final adapter = _DepsFfiAdapter()
          ..onPlanInstall = (id, reportJson, tools, requireAuto) => jsonEncode({
            'packages': ['smartmontools'],
            'displayCommand': 'sudo apt-get install -y -- smartmontools',
            'rootScript': 'apt-get install -y -- smartmontools',
            'canAutoInstall': true,
          });
        final svc = PluginService(ffiAdapter: adapter);
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_sudo_');
        addTearDown(() async {
          svc.dispose();
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        await svc.init(rootDir: tmp);
        final container = ProviderContainer(
          overrides: [
            serversProvider.overrideWith(() => serversNotifier),
            serverProvider(spi.id).overrideWith(
              () => _StubExecServerNotifier(spi, fakeExec),
            ),
          ],
        );
        addTearDown(container.dispose);

        // 1. Omitting targetIdentity on a remote server must fail closed.
        final unpinned = PluginDepCheckReport.parseJson(_sampleReportJson());
        final failClosed = svc.startInstallDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: spi.id,
          report: unpinned,
          selectedTools: const ['smartctl'],
        );
        await expectLater(
          failClosed.exitCode,
          throwsA(
            isA<ffi.PluginBridgeError_AppError>().having(
              (e) => e.code,
              'code',
              PluginService.targetChangedErrorCode,
            ),
          ),
        );
        expect(adapter.planCalls, 0);

        // 2. Target changing while awaiting sudoPrompt must abort BEFORE
        // sending the typed password or executing the install script.
        final pinned = PluginDepCheckReport.parseJson(
          _sampleReportJson(),
          targetIdentity: PluginService.targetIdentityOfSpi(spi),
        );
        var prompted = false;
        final drifted = svc.startInstallDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: spi.id,
          report: pinned,
          selectedTools: const ['smartctl'],
          sudoPrompt: (String sid, String? label) async {
            prompted = true;
            // Edit the server's SSH host in SQLite while user is typing password.
            final sshNode = fx.nodes.whereType<SshNode>().single;
            Stores.node.put(sshNode.copyWith(host: '10.0.0.88'));
            return 'super-secret';
          },
        );
        await expectLater(
          drifted.exitCode,
          throwsA(
            isA<ffi.PluginBridgeError_AppError>().having(
              (e) => e.code,
              'code',
              PluginService.targetChangedErrorCode,
            ),
          ),
        );
        expect(prompted, isTrue);
        expect(receivedTypedPassword, isFalse);
        expect(executedInstallScript, isFalse);
      },
    );

    test(
      'checkDependencies auto-inits, resolves optional locale, and always throws typed PluginBridgeError on failures',
      () async {
        final adapter = _DepsFfiAdapter()
          ..probeScript = "printf '### tools\\nok\\n'"
          ..onParseProbe = (id, stdout, locale) => _sampleReportJson();
        final tmp = await Directory.systemTemp.createTemp('sbm_deps_errors_');
        addTearDown(() async {
          if (await tmp.exists()) await tmp.delete(recursive: true);
        });
        final svc = PluginService(ffiAdapter: adapter, rootDir: tmp);
        addTearDown(svc.dispose);
        final container = ProviderContainer();
        addTearDown(container.dispose);

        // Empty serverId throws invalidArguments before booting runtime.
        await expectLater(
          svc.checkDependencies(
            container: container,
            pluginId: 'serverbox.storage',
            serverId: '',
          ),
          throwsA(isA<ffi.PluginBridgeError_InvalidArguments>()),
        );
        expect(adapter.initCalls, 0);

        // Omitting locale auto-inits and resolves the host locale.
        final ok = await svc.checkDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: LocalDevice.id,
        );
        expect(ok, isNotNull);
        expect(adapter.initCalls, 1);
        expect(adapter.lastLocale, isNotNull);
        expect(adapter.lastLocale, isNotEmpty);

        // Denied server scope throws permissionDenied.
        svc.setAllowedServers('serverbox.storage', const ['other-server']);
        await expectLater(
          svc.checkDependencies(
            container: container,
            pluginId: 'serverbox.storage',
            serverId: LocalDevice.id,
            forceRefresh: true,
          ),
          throwsA(isA<ffi.PluginBridgeError_PermissionDenied>()),
        );
        svc.setAllowedServers('serverbox.storage', null);

        // Missing server in container throws PluginBridgeError.appError('unavailable').
        await expectLater(
          svc.checkDependencies(
            container: container,
            pluginId: 'serverbox.storage',
            serverId: 'missing-server',
            forceRefresh: true,
          ),
          throwsA(
            isA<ffi.PluginBridgeError_AppError>().having(
              (e) => e.code,
              'code',
              'unavailable',
            ),
          ),
        );

        // Malformed parse response throws PluginBridgeError.appError('invalid_response').
        adapter.onParseProbe = (id, stdout, locale) => 'not-json';
        await expectLater(
          svc.checkDependencies(
            container: container,
            pluginId: 'serverbox.storage',
            serverId: LocalDevice.id,
            forceRefresh: true,
          ),
          throwsA(
            isA<ffi.PluginBridgeError_AppError>().having(
              (e) => e.code,
              'code',
              'invalid_response',
            ),
          ),
        );
      },
      skip: Platform.isWindows,
    );
  });
}
