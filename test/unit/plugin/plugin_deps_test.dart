import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/data/model/plugin/deps.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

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

        // Missing serverId -> rejected cleanly.
        final missingServer = svc.startInstallDependencies(
          container: container,
          pluginId: 'serverbox.storage',
          serverId: null,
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
  });
}
