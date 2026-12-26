import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show LlmEffect;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/data/model/app/keybinding.dart';
import 'package:server_box/data/provider/app/keybindings.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/src/rust/api/plugin.dart';
import 'package:server_box/view/agent/plugin_tools.dart';
import 'package:server_box/view/widget/plugin_command.dart';

import '../helpers/plugin_commands.dart';
import '../helpers/plugin_hooks.dart';
import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

const _clean = PluginCommand(
  id: 'clean',
  title: 'Clean',
  contexts: [PluginCommandContext.server, PluginCommandContext.file],
  destructive: true,
  args: [],
);
const _note = PluginCommand(
  id: 'note',
  title: 'Take a note',
  contexts: [PluginCommandContext.global],
  destructive: false,
  args: [
    PluginSetting(
      key: 'text',
      title: 'Text',
      required_: true,
      kind: PluginSettingKind.text(maxLength: 50),
    ),
  ],
  shortcut: 'Mod+Shift+N',
);
const _file = PluginCommandTarget.file(path: '/a', directory: false);

void main() {
  late RecordingCommands plugin;
  late BuildContext context;

  setUp(() async {
    await openTestDb();
    plugin = RecordingCommands(const [_clean, _note]);
  });

  tearDown(() async {
    Toast.dismissAll();
    await closeTestDb();
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: plugin.overrides,
        child: MaterialApp(
          localizationsDelegates: const [
            LibLocalizations.delegate,
            ...AppLocalizations.localizationsDelegates,
          ],
          builder: (context, child) {
            context.setLibL10n();
            l10n = AppLocalizations.of(context)!;
            return ToastHost(child: child!);
          },
          home: Consumer(
            builder: (ctx, ref, _) {
              ref.watch(pluginsProvider);
              context = ctx;
              return const Scaffold();
            },
          ),
        ),
      ),
    );
    await tester.pump();
  }

  OfferedCommand offered(PluginCommand command) => (
    plugin: hookedPlugin(const [], commands: plugin.commands),
    command: command,
  );

  testWidgets('a menu offers what applies to it, on a server it may touch', (
    tester,
  ) async {
    await pump(tester);
    List<String> menu(PluginCommandTarget target) => [
      for (final action in pluginCommandActions(
        context,
        serverId: 'srv-1',
        target: target,
      ))
        action.text,
    ];
    expect(menu(_file), [_clean.title]);
    expect(
      menu(const PluginCommandTarget.container(id: 'c', name: 'web')),
      isEmpty,
    );
    plugin.service.setAllowedServers('example.hooked', ['srv-2']);
    expect(menu(_file), isEmpty);
  });

  testWidgets('a destructive one runs once it is confirmed', (tester) async {
    await pump(tester);
    Future<void> run() => runPluginCommand(
      context,
      offered(_clean),
      serverId: 'srv-1',
      target: _file,
    );
    unawaited(run());
    await settle(tester);
    await tester.tap(find.text(libL10n.cancel));
    await settle(tester);
    expect(plugin.ran, isEmpty);

    unawaited(run());
    await settle(tester);
    await tester.tap(find.text(libL10n.ok));
    await settle(tester);
    final (command, target, args, server) = plugin.ran.single;
    expect((command, target, server), ('clean', _file, 'srv-1'));
    expect(args, isEmpty);
    expect(find.text('All of it'), findsOneWidget);
  });

  testWidgets('one with arguments asks for them until they are taken', (
    tester,
  ) async {
    await pump(tester);
    plugin.answer = (_) async => const PluginCommandAnswer.refused(
      problems: [
        PluginSettingProblem(key: 'text', error: PluginSettingError.required_),
      ],
      detail: '',
    );
    unawaited(
      runPluginCommand(
        context,
        offered(_note),
        target: const PluginCommandTarget.global(),
      ),
    );
    await settle(tester);
    await tester.tap(find.text(libL10n.ok));
    await settle(tester);
    expect(find.text(l10n.pluginSettingRequired), findsOneWidget);

    plugin.answer = (_) async =>
        const PluginCommandAnswer.done(text: 'One\nand two');
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.tap(find.text(libL10n.ok));
    await settle(tester);
    expect(plugin.ran.last.$3, {'text': 'hello'});
    // More than a line stays until it is read, in place of the form.
    expect(find.byType(TextField), findsNothing);
    expect(find.text('One\nand two'), findsOneWidget);
  });

  testWidgets('one that takes long can be cancelled', (tester) async {
    await pump(tester);
    PluginCancelHandle? handle;
    final gate = Completer<PluginCommandAnswer>();
    plugin.answer = (cancel) {
      handle = cancel;
      return gate.future;
    };
    unawaited(
      runPluginCommand(
        context,
        offered(
          const PluginCommand(
            id: 'slow',
            title: 'Slow',
            contexts: [PluginCommandContext.global],
            destructive: false,
            args: [],
          ),
        ),
        target: const PluginCommandTarget.global(),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(libL10n.cancel), findsNothing);
    await settle(tester);
    await tester.tap(find.text(libL10n.cancel));
    expect(handle!.isCancelled, isTrue);
    gate.completeError(const PluginBridgeError.cancelled());
    await settle(tester);
    expect(find.text(libL10n.cancel), findsNothing);
    expect(find.text('Slow'), findsNothing);
  });

  testWidgets('on several servers it is asked once and each answers', (
    tester,
  ) async {
    seedSshServer(id: 'srv-1', name: 'Alpha', host: '10.0.0.1');
    seedSshServer(id: 'srv-2', name: 'Beta', host: '10.0.0.2');
    const scan = PluginCommand(
      id: 'scan',
      title: 'Scan',
      contexts: [PluginCommandContext.server],
      destructive: false,
      args: [
        PluginSetting(
          key: 'text',
          title: 'Text',
          required_: true,
          kind: PluginSettingKind.text(maxLength: 50),
        ),
      ],
    );
    await pump(tester);
    unawaited(runPluginCommandAnywhere(context, offered(scan)));
    await settle(tester);
    for (final name in ['Alpha', 'Beta']) {
      await tester.tap(find.text(name));
      await settle(tester);
    }
    await tester.tap(find.text(libL10n.ok));
    await settle(tester);
    expect(find.textContaining(l10n.pluginBatchServers('2')), findsOneWidget);

    // Wrong for all of them: said at the field, and none ran it.
    plugin.problems = const [
      PluginSettingProblem(key: 'text', error: PluginSettingError.required_),
    ];
    await tester.tap(find.text(libL10n.ok));
    await settle(tester);
    expect(find.text(l10n.pluginSettingRequired), findsOneWidget);
    expect(plugin.ran, isEmpty);

    plugin.problems = const [];
    plugin.answer = (_) async => plugin.ran.last.$4 == 'srv-1'
        ? const PluginCommandAnswer.done(text: 'Clean')
        : throw const PluginBridgeError.appError(code: 'internal', message: 'no');
    await tester.enterText(find.byType(TextField), 'x');
    await tester.tap(find.text(libL10n.ok));
    await settle(tester);
    expect(plugin.ran.map((r) => (r.$1, r.$3['text'], r.$4)), [
      ('scan', 'x', 'srv-1'),
      ('scan', 'x', 'srv-2'),
    ]);
    expect(find.text('Clean'), findsOneWidget);
    expect(find.text('internal: no'), findsOneWidget);
    expect(
      find.text(
        '${l10n.pluginBatchDone('1', '2')} · ${l10n.pluginBatchFailed('1')}',
      ),
      findsOneWidget,
    );

    // Only the one that failed runs again.
    plugin.answer = (_) async => const PluginCommandAnswer.done();
    await tester.tap(find.text(l10n.snippetBatchRetryFailed));
    await settle(tester);
    expect(plugin.ran.skip(2).map((r) => r.$4), ['srv-2']);
    expect(find.text(l10n.pluginBatchDone('2', '2')), findsOneWidget);
    expect(find.text(l10n.snippetBatchRetryFailed), findsNothing);
    await tester.tap(find.text(libL10n.ok));
    await settle(tester);
    expect(find.text('Alpha'), findsNothing);
  });

  testWidgets('the palette finds a command by its plugin', (tester) async {
    await pump(tester);
    unawaited(showPluginPalette(context));
    await settle(tester);
    expect(find.text(_clean.title), findsOneWidget);
    expect(find.text(_note.title), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'note');
    await settle(tester);
    expect(find.text(_clean.title), findsNothing);
    await tester.tap(find.text(_note.title));
    await settle(tester);
    // On the App itself, so no server is asked for.
    expect(find.widgetWithText(Input, 'Text'), findsOneWidget);
  });

  test('an agent has a command as a tool of the server it runs on', () {
    const scan = PluginCommand(
      id: 'scan',
      title: 'Scan',
      contexts: [PluginCommandContext.server],
      destructive: false,
      args: [],
      tool: PluginCommandTool(
        name: 'app_example__hooked__scan',
        description: 'Hooked: Scan',
        schema: '{"type":"object","properties":{},"required":["args"]}',
      ),
    );
    final plugins = PluginsState(
      plugins: [hookedPlugin(const [], commands: const [scan, _clean])],
    );
    expect(plugins.agentCommands(plugin.service), isEmpty);
    // Not one its plugin does not call fit for an agent, whatever was kept.
    plugin.service.setAgentCommands('example.hooked', {'scan', 'clean'});
    final tool = PluginCommandAgentTool(
      plugins.agentCommands(plugin.service).single,
    );
    expect(tool.name, 'app_example__hooked__scan');
    final schema = tool.parametersSchema;
    expect(schema['required'], ['server_id', 'args']);
    expect(tool.effect(const {}), LlmEffect.change);
    expect(tool.allowAlways, isFalse);
  });

  test("a plugin's keys are the keyboard's own, and never the app's", () {
    String? chord(KbPlatform platform, String shortcut) =>
        KbState(platform: platform, overrides: const {}).pluginChord(shortcut);
    expect(chord(KbPlatform.pc, 'Mod+Shift+N'), 'Ctrl+Shift+N');
    expect(chord(KbPlatform.mac, 'Mod+Alt+Shift+9'), 'Meta+Alt+Shift+9');
    expect(KbChord.activator('Meta+Alt+Shift+9'), isNotNull);
    // The palette's.
    expect(chord(KbPlatform.pc, 'Mod+Shift+P'), isNull);
    expect(
      const KbState(
        platform: KbPlatform.pc,
        overrides: {'app.commands': 'Ctrl+Shift+N'},
      ).pluginChord('Mod+Shift+N'),
      isNull,
    );
  });
}
