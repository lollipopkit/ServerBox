import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/file/transfer_refs.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/terminal/shell_backend.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/data/provider/plugin/plugin_hooks.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/src/rust/api/plugin.dart';
import 'package:xterm_plus/core.dart';

import '../../helpers/plugin_hooks.dart';
import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

/// What people do in the App, as the plugins hear of it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late RecordingHooks hooks;
  late ProviderContainer container;
  late void Function() unbind;

  setUpAll(() async {
    await initRustLibForTest();
    tempDir = await Directory.systemTemp.createTemp('sbm-events-');
    Paths.doc = tempDir.path;
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(() async {
    await openTestDb(initStores: true);
    hooks = RecordingHooks(PluginHookKind.values);
    container = ProviderContainer(overrides: hooks.overrides);
    unbind = AppContainer.bind(container);
    await container.read(pluginsProvider.future);
  });

  tearDown(() async {
    unbind();
    container.dispose();
    await closeTestDb();
  });

  PluginHookDispatcher dispatcher() => container.read(pluginHookDispatcherProvider);

  group('a terminal', () {
    test('is told once, with the commands its shell says ended', () async {
      final session = TerminalSession(
        source: const ServerSource(Spi(id: 'srv-1', name: 'web')),
      );
      expect(hooks.take(), isEmpty);
      session.bindForeground(_Shell());
      // A reconnect's shell is the same session.
      session.bindForeground(_Shell());
      session.status.shell.apply(const ShellMark(ShellMarkKind.commandExecuted));
      session.status.shell.apply(
        const ShellMark(ShellMarkKind.commandFinished, exitCode: 3),
      );
      session.close();
      await pumpEventQueue();
      final told = hooks.take();
      expect(told, hasLength(3));
      expect(
        told.first,
        const PluginHookEvent.sessionOpened(serverId: 'srv-1'),
      );
      expect(
        told[1],
        isA<PluginHookEvent_CommandFinished>()
            .having((e) => e.serverId, 'serverId', 'srv-1')
            .having((e) => e.exitCode, 'exitCode', 3)
            .having((e) => e.durationMs, 'durationMs', isNotNull),
      );
      expect(
        told.last,
        const PluginHookEvent.sessionClosed(serverId: 'srv-1'),
      );
    });

    test('that never had a shell is not told as ended', () async {
      TerminalSession(source: LocalSource()).close();
      await pumpEventQueue();
      expect(hooks.take(), isEmpty);
    });

    test('of this device names no server', () async {
      TerminalSession(source: LocalSource())
        ..bindForeground(_Shell())
        ..close();
      await pumpEventQueue();
      expect(hooks.take(), const [
        PluginHookEvent.sessionOpened(),
        PluginHookEvent.sessionClosed(),
      ]);
    });

    test('maps out-of-range OSC 133 exit codes to null instead of truncating', () async {
      final session = TerminalSession(
        source: const ServerSource(Spi(id: 'srv-1', name: 'web')),
      );
      session.bindForeground(_Shell());
      session.status.shell.apply(const ShellMark(ShellMarkKind.commandExecuted));
      session.status.shell.apply(
        const ShellMark(ShellMarkKind.commandFinished, exitCode: 4294967296),
      );
      session.status.shell.apply(const ShellMark(ShellMarkKind.commandExecuted));
      session.status.shell.apply(
        const ShellMark(ShellMarkKind.commandFinished, exitCode: -2147483649),
      );
      session.close();
      await pumpEventQueue();
      final finished = hooks
          .take()
          .whereType<PluginHookEvent_CommandFinished>()
          .toList();
      expect(finished, hasLength(2));
      expect(finished[0].exitCode, isNull);
      expect(finished[1].exitCode, isNull);
    });

    test('dispose tolerates an already-disposed ProviderContainer', () {
      final session = TerminalSession(source: LocalSource())
        ..bindForeground(_Shell());
      container.dispose();
      expect(session.close, returnsNormally);
    });
  });

  group('a transfer', () {
    late FileTransferNotifier transfers;

    setUp(() => transfers = container.read(fileTransferProvider.notifier));
    tearDown(() => transfers.dispose());

    Future<bool> copy(String from, String to) {
      final done = Completer<bool>();
      transfers.add(
        FileTransfer(
          from: LocalFileRef('${tempDir.path}/$from'),
          to: LocalFileRef('${tempDir.path}/$to'),
        ),
        completer: done,
      );
      return done.future;
    }

    test('is told as it ended', () async {
      await File('${tempDir.path}/a').writeAsString('a');
      expect(await copy('a', 'b'), isTrue);
      await pumpEventQueue();
      expect(hooks.take(), const [
        PluginHookEvent.transferFinished(directory: false, ok: true),
      ]);
      expect(await copy('missing', 'c'), isFalse);
      await pumpEventQueue();
      expect(hooks.take(), const [
        PluginHookEvent.transferFinished(directory: false, ok: false),
      ]);
    });

    test('that is cancelled is not told', () async {
      await File('${tempDir.path}/big').writeAsBytes(Uint8List(2 << 20));
      final done = copy('big', 'big-copy');
      transfers.cancel(container.read(fileTransferProvider).transfers.single.id);
      expect(await done, isFalse);
      await pumpEventQueue();
      expect(hooks.take(), isEmpty);
    });

    test('between two servers is kept from a plugin of either', () async {
      final from = seedSshServer(id: 'a', name: 'a', host: '10.0.0.1');
      final to = seedSshServer(id: 'b', name: 'b', host: '10.0.0.2');
      final event = PluginHookEvent.transferFinished(
        fromServer: TransferRefs.sshForServer(from, '/x').serverId,
        toServer: TransferRefs.sshForServer(to, '/x').serverId,
        directory: false,
        ok: true,
      );
      hooks.service.setAllowedServers('example.hooked', [to.id]);
      await dispatcher().tell(container: container, event: event);
      expect(hooks.excluded, [
        ['example.hooked'],
      ]);
      hooks.take();

      hooks.service.setAllowedServers('example.hooked', [to.id, from.id]);
      await dispatcher().tell(container: container, event: event);
      expect(hooks.excluded, [isEmpty]);
      expect(hooks.targets, ['b']);
    });
  });

  test('two of a kind at once are both told', () async {
    const event = PluginHookEvent.containerChanged(
      serverId: 'a',
      target: 'web',
      action: 'stop',
      ok: true,
    );
    await Future.wait([
      dispatcher().tell(container: container, event: event),
      dispatcher().tell(container: container, event: event),
    ]);
    expect(hooks.take(), [event, event]);
  });

  test('a command of an event runs only where the server is connected', () async {
    seedSshServer(id: 'a', name: 'a', host: '10.0.0.1');
    hooks.probe = const PluginHostCall.exec(script: 'id');
    for (final event in const [
      PluginHookEvent.sessionOpened(serverId: 'a'),
      PluginHookEvent.sessionOpened(serverId: 'gone'),
      PluginHookEvent.sessionOpened(),
      PluginHookEvent.appForeground(),
    ]) {
      hooks.reply = null;
      await hooks.service.dispatchHook(container: container, event: event);
      expect(
        hooks.reply,
        const PluginHostReply.unavailable(detail: 'serverNotConnected'),
        reason: '$event',
      );
    }
  });

  test('the App is told as it comes and goes, once each and in order', () async {
    Future<void> foreground(bool value) =>
        dispatcher().onForeground(container: container, foreground: value);
    // It started in front.
    await foreground(true);
    await foreground(false);
    await foreground(false);
    await foreground(true);
    expect(hooks.take(), const [
      PluginHookEvent.appBackground(),
      PluginHookEvent.appForeground(),
    ]);

    // Rapid pause -> resume stays serialized even when background dispatch is slow.
    final gate = Completer<void>();
    hooks.hold = gate.future;
    final bg = foreground(false);
    final fg = foreground(true);
    await pumpEventQueue();
    expect(hooks.events, const [PluginHookEvent.appBackground()]);
    hooks.hold = null;
    gate.complete();
    await Future.wait([bg, fg]);
    expect(hooks.take(), const [
      PluginHookEvent.appBackground(),
      PluginHookEvent.appForeground(),
    ]);
  });

  group('a plugin', () {
    Future<List<PluginHookEvent>> now(List<PluginInfo> plugins) async {
      await dispatcher().onPluginsChanged(
        container: container,
        plugins: plugins,
      );
      expect(hooks.only, everyElement('example.hooked'));
      return hooks.take();
    }

    PluginInfo at(
      String version, {
      bool enabled = true,
      List<String> pendingPermissions = const [],
    }) => hookedPlugin(
      const [],
      version: version,
      enabled: enabled,
      pendingPermissions: pendingPermissions,
    );

    test('hears of being turned on and of a version, and of no reload', () async {
      dispatcher().onPluginsLoaded([at('1.0.0')]);
      expect(await now([at('1.0.0')]), isEmpty);
      expect(await now([at('1.1.0')]), const [
        PluginHookEvent.pluginUpdated(previous: '1.0.0', version: '1.1.0'),
      ]);
      // Gone back from.
      expect(await now([at('1.0.0')]), const [
        PluginHookEvent.pluginUpdated(previous: '1.1.0', version: '1.0.0'),
      ]);
      expect(await now([at('1.0.0', enabled: false)]), isEmpty);
      expect(await now([at('1.0.0')]), const [
        PluginHookEvent.pluginEnabled(version: '1.0.0'),
      ]);
      // Updated while it was off: heard as it is turned on.
      expect(await now([at('1.0.0', enabled: false)]), isEmpty);
      expect(await now([at('2.0.0', enabled: false)]), isEmpty);
      expect(await now([at('2.0.0')]), const [
        PluginHookEvent.pluginUpdated(previous: '1.0.0', version: '2.0.0'),
      ]);
      // Removed and installed again.
      expect(await now([]), isEmpty);
      expect(await now([at('2.0.0')]), const [
        PluginHookEvent.pluginEnabled(version: '2.0.0'),
      ]);
    });

    test('never-run disabled plugin upgraded then enabled gets pluginEnabled', () async {
      dispatcher().onPluginsLoaded([at('1.0.0', enabled: false)]);
      expect(await now([at('2.0.0', enabled: false)]), isEmpty);
      expect(await now([at('2.0.0')]), const [
        PluginHookEvent.pluginEnabled(version: '2.0.0'),
      ]);
    });

    test('hears pluginEnabled when pending permissions are approved', () async {
      dispatcher().onPluginsLoaded([
        at('1.0.0', pendingPermissions: const ['events']),
      ]);
      expect(
        await now([at('1.0.0', pendingPermissions: const ['events'])]),
        isEmpty,
      );
      expect(await now([at('1.0.0')]), const [
        PluginHookEvent.pluginEnabled(version: '1.0.0'),
      ]);
    });

    testWidgets('has a last call, deduplicated and bounded', (
      tester,
    ) async {
      final gate = Completer<void>();
      hooks.hold = gate.future;
      var doneFirst = false;
      var doneSecond = false;
      unawaited(
        dispatcher()
            .onPluginDisabling(container: container, pluginId: 'example.hooked')
            .then((_) => doneFirst = true),
      );
      // Concurrent second disabling call shares the in-flight future so it
      // waits for the hook instead of racing ahead to tear down the plugin.
      unawaited(
        dispatcher()
            .onPluginDisabling(container: container, pluginId: 'example.hooked')
            .then((_) => doneSecond = true),
      );
      await tester.pump(PluginHookDispatcher.lastCall ~/ 2);
      expect(doneFirst, isFalse);
      expect(doneSecond, isFalse);
      await tester.pump(PluginHookDispatcher.lastCall);
      expect(doneFirst, isTrue);
      expect(doneSecond, isTrue);
      expect(hooks.only, ['example.hooked']);
      expect(hooks.take(), const [
        PluginHookEvent.pluginDisabling(version: '1.0.0'),
      ]);
      gate.complete();
    });
  });
}

final class _Shell implements ShellSession {
  final _done = Completer<void>();

  @override
  Stream<Uint8List>? get stdout => const Stream.empty();

  @override
  Stream<Uint8List>? get stderr => null;

  @override
  Future<void> get done => _done.future;

  @override
  void write(List<int> data) {}

  @override
  void resizeTerminal(int width, int height) {}

  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
  }
}
