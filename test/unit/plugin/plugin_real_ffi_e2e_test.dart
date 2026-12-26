import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_dev_server.dart';
import 'package:server_box/core/plugin/plugin_hooks.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

import '../../helpers/test_db.dart';

Future<Directory> _prepareNativeDemoDir(Directory tmp) async {
  final dir = await Directory('${tmp.path}/demo_pkg').create();
  await File('monitor/examples/plugin-native-demo/manifest.json')
      .copy('${dir.path}/manifest.json');

  final targetDir = '${Directory.current.path}/target/app-guests';
  final wasmPath = '$targetDir/wasm32-wasip2/release/plugin_native_demo.wasm';
  if (!File(wasmPath).existsSync()) {
    final res = await Process.run('cargo', [
      'build',
      '--release',
      '--locked',
      '--target',
      'wasm32-wasip2',
      '--manifest-path',
      'monitor/examples/plugin-native-demo/Cargo.toml',
      '--target-dir',
      targetDir,
    ]);
    if (res.exitCode != 0) {
      fail('cargo build plugin-native-demo failed: ${res.stderr}');
    }
  }
  await File(wasmPath).copy('${dir.path}/backend.wasm');
  return dir;
}

void main() {
  test(
    'real FFI + Wasmtime + PluginDevServer + plugin-dev.py E2E roundtrip',
    () async {
      await openTestDb();
      addTearDown(closeTestDb);
      FlutterSecureStorage.setMockInitialValues({});
      final tmp = await Directory.systemTemp.createTemp('sbm_real_ffi_e2e_');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final demoDir = await _prepareNativeDemoDir(tmp);
      final svc = PluginService();
      addTearDown(svc.dispose);
      await svc.init(rootDir: Directory('${tmp.path}/runtime'));

      // Clean any pre-existing singleton plugin state from prior runs.
      try {
        await svc.remove('example.native_demo');
      } catch (_) {}

      final devServer = PluginDevServer();
      addTearDown(devServer.dispose);
      await devServer.start(
        address: InternetAddress.loopbackIPv4,
        logStream: svc.devLogs.map((e) => e.toJson()),
        onReload: (bytes) => svc.installFsba(
          bytes,
          locale: 'en',
          approvePermissions: false,
        ),
      );

      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${devServer.port}/logs',
        headers: {'Authorization': 'Bearer ${devServer.token}'},
      );
      addTearDown(ws.close);
      final firstWsEvent = ws.first;

      // Push initial .fsba through the real `scripts/plugin-dev.py push` CLI.
      final push1 = await Process.run('python3', [
        'scripts/plugin-dev.py',
        'push',
        '--url',
        'http://127.0.0.1:${devServer.port}',
        '--token',
        devServer.token!,
        demoDir.path,
      ]);
      expect(push1.exitCode, 0, reason: '${push1.stdout}\n${push1.stderr}');
      expect(push1.stdout.toString(), contains('example.native_demo'));

      final reloadLog =
          jsonDecode(await firstWsEvent as String) as Map<String, Object?>;
      expect(reloadLog['level'], 'reload');
      expect(reloadLog['pluginId'], 'example.native_demo');

      // Pushed packages must NOT auto-approve permissions.
      final listed = await svc.list(locale: 'en');
      final info1 = listed.firstWhere((p) => p.id == 'example.native_demo');
      expect(info1.hasNativeUi, isTrue);
      expect(info1.hasServerCard, isTrue);
      expect(info1.hasHooks, isTrue);
      expect(info1.subscribedHooks, contains(ffi.PluginHookKind.serverConnected));
      expect(info1.pendingPermissions, contains('status'));

      // Approve permissions explicitly, then run real Wasmtime calls across FFI.
      final approved = await svc.approvePermissions(
        'example.native_demo',
        locale: 'en',
      );
      expect(approved.pendingPermissions, isEmpty);

      final container = ProviderContainer();
      addTearDown(container.dispose);

      // 0. Reactive `ui.spec` + `ui.action` roundtrip validated inline in Rust (single FFI hop).
      final spec = await svc.invokeUiSpec(
        container: container,
        pluginId: 'example.native_demo',
      );
      expect(spec.version, 1);
      expect(spec.sheets.containsKey('metricDetail'), isTrue);
      expect(spec.derivedById.containsKey('visibleRows'), isTrue);
      final actionRes = await svc.invokeUiAction(
        container: container,
        pluginId: 'example.native_demo',
        args: {
          'actionId': 'save',
          'payload': jsonEncode({'note': 'reactive-ffi-ok'}),
        },
      );
      expect(actionRes.patch['note'], 'reactive-ffi-ok');
      expect(actionRes.effects, isNotEmpty);

      // 1. Dispatch typed lifecycle hook `serverConnected`.
      final hookPlugins = await svc.dispatchHook(
        container: container,
        event: const ffi.PluginHookEvent.serverConnected(
          serverId: 'local-e2e',
          transport: 'ssh',
        ),
      );
      expect(hookPlugins, contains('example.native_demo'));

      // 2. Render compact server card (`sbm:app/ui.card`).
      final card = await svc.invokeUi(
        container: container,
        pluginId: 'example.native_demo',
        method: 'card',
      );
      expect(card, isA<PluginUiRow>());

      // 3. Fire interactive `save` and `bump` reactive actions backed by real store.
      await svc.invokeUiAction(
        container: container,
        pluginId: 'example.native_demo',
        args: {
          'actionId': 'save',
          'payload': jsonEncode({'note': 'e2e-real-ffi'}),
        },
      );
      final bumpRes = await svc.invokeUiAction(
        container: container,
        pluginId: 'example.native_demo',
        args: const {'actionId': 'bump', 'payload': '{}'},
      );
      expect(bumpRes.patch['count'], 1);
      expect(
        utf8.decode(
          (await svc.store.get('example.native_demo', 'default', 'note'))!,
        ),
        '"e2e-real-ffi"',
      );
      expect(
        utf8.decode(
          (await svc.store.get(
            'example.native_demo',
            'default',
            'last_server',
            scope: 'local-e2e',
          ))!,
        ),
        '"local-e2e"',
      );

      // The other lifecycle events, each through the codec and into the guest.
      const id = 'local-e2e';
      for (final (event, told) in <(ffi.PluginHookEvent, String)>[
        (const ffi.PluginHookEvent.serverAdded(serverId: id), 'added'),
        (const ffi.PluginHookEvent.serverRemoved(serverId: id), 'removed'),
        for (final reason in ffi.PluginDisconnectReason.values)
          (
            ffi.PluginHookEvent.serverDisconnected(serverId: id, reason: reason),
            'disconnected: ${reason.name}',
          ),
        for (final error in ffi.PluginServerErrorKind.values)
          (
            ffi.PluginHookEvent.serverError(serverId: id, error: error),
            'error: ${error.name}',
          ),
        (const ffi.PluginHookEvent.appForeground(), 'app in front'),
        (const ffi.PluginHookEvent.appBackground(), 'app left'),
        (
          const ffi.PluginHookEvent.pluginEnabled(version: '1.0.0'),
          'enabled 1.0.0',
        ),
        (
          const ffi.PluginHookEvent.pluginUpdated(
            previous: '0.9.0',
            version: '1.0.0',
          ),
          'updated from 0.9.0 to 1.0.0',
        ),
        (
          const ffi.PluginHookEvent.pluginDisabling(version: '1.0.0'),
          'disabling 1.0.0',
        ),
      ]) {
        final isPluginOwn =
            event is ffi.PluginHookEvent_PluginEnabled ||
            event is ffi.PluginHookEvent_PluginUpdated ||
            event is ffi.PluginHookEvent_PluginDisabling;
        if (isPluginOwn) {
          // Plugin-own lifecycle events must never broadcast without `only`.
          expect(
            await svc.dispatchHook(container: container, event: event),
            isEmpty,
            reason: '$told without only',
          );
        }
        expect(
          await svc.dispatchHook(
            container: container,
            event: event,
            only: isPluginOwn ? 'example.native_demo' : null,
          ),
          contains('example.native_demo'),
          reason: told,
        );
        expect(
          utf8.decode(
            (await svc.store.get(
              'example.native_demo',
              'default',
              'last_event',
              // Its server's store, while there is one.
              scope: event is ffi.PluginHookEvent_ServerRemoved
                  ? null
                  : event.servers.lastOrNull,
            ))!,
          ),
          '"$told"',
        );
      }
      // Its settings: refused whole, kept, and read back by the guest.
      expect(info1.hasSettings, isTrue);
      final (:fields, :secrets) = await svc.settingsOf(
        'example.native_demo',
        locale: 'zh-Hans',
      );
      expect(fields.map((f) => (f.key, f.title, f.value)), const [
        (
          'summaryTitle',
          '摘要标题',
          ffi.PluginSettingValue.text(value: 'Host Summary'),
        ),
        (
          'showTrend',
          'CPU 趋势',
          ffi.PluginSettingValue.flag(value: true),
        ),
        (
          'trendMinutes',
          '趋势时长（分钟）',
          ffi.PluginSettingValue.number(value: 5),
        ),
        ('token', '令牌', null),
      ]);
      expect(secrets, isEmpty);
      var saved = await svc.saveSettings('example.native_demo', {
        'summaryTitle': 'Mine',
        'trendMinutes': 90,
        'nope': 1,
      });
      expect(saved.changed, isEmpty);
      expect(saved.problems, const [
        ffi.PluginSettingProblem(
          key: 'nope',
          error: ffi.PluginSettingError.unknown,
        ),
        ffi.PluginSettingProblem(
          key: 'trendMinutes',
          error: ffi.PluginSettingError.outOfRange,
        ),
      ]);
      saved = await svc.saveSettings('example.native_demo', {
        'summaryTitle': 'Mine',
        'token': 's3cret',
      });
      expect(saved.problems, isEmpty);
      expect(saved.changed, ['token', 'summaryTitle']);
      expect(
        await svc.dispatchHook(
          container: container,
          event: ffi.PluginHookEvent.settingsChanged(keys: saved.changed),
          only: 'example.native_demo',
        ),
        ['example.native_demo'],
      );
      expect(
        utf8.decode(
          (await svc.store.get('example.native_demo', 'default', 'last_event'))!,
        ),
        '"settings: token, summaryTitle; a token of 6"',
      );

      // Its commands, on what each is for.
      expect(info1.commands.map((c) => (c.id, c.shortcut)), const [
        ('note', 'Mod+Shift+N'),
        ('note_this', null),
        ('clear', null),
      ]);
      Future<ffi.PluginCommandAnswer> run(
        String command,
        ffi.PluginCommandTarget target, [
        Map<String, Object?> args = const {},
      ]) async {
        final cancel = svc.createCancelHandle();
        try {
          return await svc.runCommand(
            container: container,
            pluginId: 'example.native_demo',
            command: command,
            target: target,
            args: args,
            serverId: 'local-e2e',
            cancel: cancel,
          );
        } finally {
          cancel.dispose();
        }
      }

      expect(
        await run('note', const ffi.PluginCommandTarget.server()),
        const ffi.PluginCommandAnswer.refused(
          problems: [
            ffi.PluginSettingProblem(
              key: 'text',
              error: ffi.PluginSettingError.required_,
            ),
          ],
          detail: 'args.text: a value is required',
        ),
      );
      // The same, asked before several servers run it.
      expect(await svc.checkCommand('example.native_demo', 'note', const {}), const [
        ffi.PluginSettingProblem(
          key: 'text',
          error: ffi.PluginSettingError.required_,
        ),
      ]);
      expect(
        await svc.checkCommand('example.native_demo', 'note', {'text': 'hi'}),
        isEmpty,
      );
      await expectLater(
        svc.checkCommand('example.native_demo', 'note_this', const {}),
        throwsA(isA<ffi.PluginBridgeError_UnknownMethod>()),
      );
      expect(
        await run('note', const ffi.PluginCommandTarget.server(), {
          'text': 'hi',
        }),
        const ffi.PluginCommandAnswer.done(text: 'Noted: hi'),
      );
      for (final (target, noted) in const [
        (ffi.PluginCommandTarget.file(path: '/a b', directory: true), '/a b'),
        (ffi.PluginCommandTarget.container(id: 'c1', name: 'web'), 'web'),
        (ffi.PluginCommandTarget.process(pid: 7, name: 'sh'), 'sh (7)'),
      ]) {
        expect(
          await run('note_this', target),
          ffi.PluginCommandAnswer.done(text: 'Noted: $noted'),
        );
      }
      // Asked before what the note names is deleted.
      await run('note_this', const ffi.PluginCommandTarget.file(path: '/a b', directory: true));
      Future<List<ffi.PluginObjection>> guard(ffi.PluginGuardedAction action) =>
          svc.guard(container: container, serverId: 'local-e2e', action: action);
      expect(
        await guard(const ffi.PluginGuardedAction.fileDelete(paths: ['/c', '/a b'])),
        const [
          ffi.PluginObjection(
            id: 'example.native_demo',
            title: 'Native UI Demo',
            reason: 'it is in the note',
          ),
        ],
      );
      for (final action in const [
        ffi.PluginGuardedAction.fileDelete(paths: ['/c']),
        ffi.PluginGuardedAction.container(target: '/a b', action: 'stop'),
        // Not one of the actions it guards.
        ffi.PluginGuardedAction.power(action: ffi.PluginPowerAction.reboot),
      ]) {
        expect(await guard(action), isEmpty);
      }

      expect(
        await run('clear', const ffi.PluginCommandTarget.global()),
        const ffi.PluginCommandAnswer.done(),
      );
      // Not where it applies.
      await expectLater(
        run('clear', const ffi.PluginCommandTarget.container(id: 'c', name: 'c')),
        throwsA(isA<ffi.PluginBridgeError_UnknownMethod>()),
      );

      // The same as an agent asks for one, once the user allows it.
      final tool = info1.commands.first.tool!;
      expect(tool.name, 'app_example__native_demo__note');
      expect(
        (jsonDecode(tool.schema) as Map)['properties']['args']['required'],
        ['text'],
      );
      expect(info1.commands.last.tool, isNull);
      Future<String> asAgent(String arguments) async {
        final cancel = svc.createCancelHandle();
        try {
          return await svc.runAgentCommand(
            container: container,
            pluginId: 'example.native_demo',
            command: 'note',
            arguments: arguments,
            serverId: 'local-e2e',
            cancel: cancel,
          );
        } finally {
          cancel.dispose();
        }
      }

      await expectLater(
        asAgent('{"args":{"text":"hi"}}'),
        throwsA(isA<ffi.PluginBridgeError_PermissionDenied>()),
      );
      svc.setAgentCommands('example.native_demo', {'note'});
      expect(await asAgent('{"args":{"text":"hi"}}'), 'Noted: hi');
      await expectLater(
        asAgent('{}'),
        throwsA(
          const ffi.PluginBridgeError.invalidArguments(
            detail: 'args.text: a value is required',
          ),
        ),
      );

      // What all of it took, by what called it.
      final usage = (await svc.usageOf('example.native_demo'))!;
      final byKind = {for (final e in usage.entries) e.kind: e};
      // Not for the power action, which it does not guard.
      expect(byKind[ffi.PluginExportKind.guard]!.calls, 3);
      expect(byKind[ffi.PluginExportKind.command]!.calls, greaterThan(4));
      expect(byKind[ffi.PluginExportKind.ui]!.cpuUs, greaterThan(0));
      expect(usage.peakMemory, greaterThan(0));

      // Another plugin's own affair is not this one's, and neither is what
      // needs a permission it was not given.
      expect(
        await svc.dispatchHook(
          container: container,
          event: const ffi.PluginHookEvent.pluginEnabled(version: '1.0.0'),
          only: 'example.other',
        ),
        isEmpty,
      );
      final demoInfo = (await svc.list(locale: 'en')).firstWhere(
        (p) => p.id == 'example.native_demo',
      );
      expect(
        demoInfo.subscribedHooks,
        contains(ffi.PluginHookKind.sessionOpened),
      );
      expect(demoInfo.approvedPermissions, isNot(contains('events')));
      expect(
        await svc.dispatchHook(
          container: container,
          event: const ffi.PluginHookEvent.sessionOpened(serverId: id),
        ),
        isEmpty,
      );

      // 4. Push hot reload via CLI again and verify generation advances cleanly.
      final push2 = await Process.run('python3', [
        'scripts/plugin-dev.py',
        'push',
        '--url',
        'http://127.0.0.1:${devServer.port}',
        '--token',
        devServer.token!,
        demoDir.path,
      ]);
      expect(push2.exitCode, 0, reason: '${push2.stdout}\n${push2.stderr}');
      final afterReload = (await svc.list(locale: 'en')).firstWhere(
        (p) => p.id == 'example.native_demo',
      );
      expect(afterReload.generation, greaterThan(info1.generation));

      // Cleanup installed test plugin.
      await svc.remove('example.native_demo');
      expect(
        (await svc.list(locale: 'en')).any((p) => p.id == 'example.native_demo'),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
