import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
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
import 'package:server_box/view/widget/plugin_command.dart';

import '../helpers/plugin_hooks.dart';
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

final class _Cancel implements PluginCancelHandle {
  final _cancelled = Completer<void>();

  @override
  bool get isCancelled => _cancelled.isCompleted;

  @override
  Future<void> get onCancel => _cancelled.future;

  @override
  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }

  @override
  void dispose() {}
}

/// Runs what it is asked to, as told.
class _Commands extends RecordingHooks {
  _Commands() : super(const []);

  final ran = <(String, PluginCommandTarget, Map<String, Object?>, String?)>[];
  Future<PluginCommandAnswer> Function(PluginCancelHandle cancel) answer =
      (_) async => const PluginCommandAnswer.done(text: 'All of it');

  @override
  List<PluginCommand> get commands => const [_clean, _note];

  @override
  PluginCancelHandle createCancelHandle() => _Cancel();

  @override
  Future<PluginCommandAnswer> runCommand(
    String id,
    String command,
    PluginCommandTarget target,
    String args,
    PluginCancelHandle cancel,
    FutureOr<PluginHostReply> Function(PluginHostCall) hostCall, {
    String? scope,
    String? targetId,
    String? locale,
  }) {
    ran.add((command, target, (jsonDecode(args) as Map).cast(), targetId));
    return answer(cancel);
  }
}

void main() {
  late _Commands plugin;
  late BuildContext context;

  setUp(() async {
    await openTestDb();
    plugin = _Commands();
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
