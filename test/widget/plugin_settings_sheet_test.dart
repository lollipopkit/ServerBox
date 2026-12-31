import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_settings.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/src/rust/api/plugin.dart';
import 'package:server_box/view/page/plugin/plugin_settings_sheet.dart';

import '../helpers/plugin_hooks.dart';
import '../helpers/test_db.dart';

const _id = 'example.hooked';

const _fields = [
  PluginSetting(
    key: 'endpoint',
    title: 'Endpoint',
    description: 'Where to send',
    required_: true,
    kind: PluginSettingKind.text(maxLength: 100),
  ),
  PluginSetting(
    key: 'every',
    title: 'Every',
    required_: false,
    kind: PluginSettingKind.number(min: 1, max: 60, integer: true),
    value: PluginSettingValue.number(value: 10),
  ),
  PluginSetting(
    key: 'verbose',
    title: 'Verbose',
    required_: false,
    kind: PluginSettingKind.flag(),
    value: PluginSettingValue.flag(value: false),
  ),
  PluginSetting(
    key: 'token',
    title: 'Token',
    required_: false,
    kind: PluginSettingKind.secret(maxLength: 100),
  ),
];

/// Takes what the runtime would, as far as these tests go.
class _Settings extends RecordingHooks {
  _Settings() : super(const [PluginHookKind.settingsChanged]);

  final checked = <Map<String, Object?>>[];
  List<PluginSettingProblem> problems = const [];

  @override
  Future<List<PluginSetting>> settings(
    String id,
    String stored,
    String locale,
  ) async => _fields;

  @override
  Future<PluginSettingsCheck> checkSettings(
    String id,
    String values, {
    BigInt? expectedGeneration,
    List<String>? expectedSecretKeys,
  }) async {
    checked.add((jsonDecode(values) as Map).cast());
    return PluginSettingsCheck(
      problems: problems,
      secretKeys: const ['token'],
      generation: expectedGeneration ?? BigInt.one,
    );
  }
}

void main() {
  late Directory tempDir;
  late _Settings plugin;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('sbm-plugin-settings-');
    Paths.doc = tempDir.path;
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(() async {
    await openTestDb();
    FlutterSecureStorage.setMockInitialValues({});
    plugin = _Settings();
  });

  tearDown(closeTestDb);

  Future<void> open(WidgetTester tester) async {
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
            return child!;
          },
          home: Consumer(
            builder: (context, ref, _) {
              ref.watch(pluginsProvider);
              return TextButton(
                onPressed: () => showPluginSettingsSheet(
                  context,
                  ref,
                  plugin: hookedPlugin(const []),
                ),
                child: const Text('open'),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('open'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.text(libL10n.save));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Finder field(String label) => find.descendant(
    of: find.widgetWithText(Input, label),
    matching: find.byType(TextField),
  );

  testWidgets('what is wrong stays open and is said at its field', (
    tester,
  ) async {
    await open(tester);
    expect(find.text('Where to send'), findsOneWidget);
    expect(tester.widget<TextField>(field('Every')).controller!.text, '10');

    plugin.problems = const [
      PluginSettingProblem(key: 'endpoint', error: PluginSettingError.required_),
      PluginSettingProblem(key: 'every', error: PluginSettingError.outOfRange),
    ];
    await tester.enterText(field('Every'), '90');
    await save(tester);
    expect(plugin.checked.single, {'endpoint': null, 'every': 90});
    expect(find.text(l10n.pluginSettingRequired), findsOneWidget);
    expect(find.text(l10n.pluginSettingRange('1', '60')), findsOneWidget);
    expect(PluginSettings.of(_id), isEmpty);

    // Non-finite numbers (NaN / Infinity) are sent as typed strings instead of
    // crashing JSON encoding with JsonUnsupportedObjectError.
    plugin.problems = const [
      PluginSettingProblem(key: 'every', error: PluginSettingError.wrongType),
    ];
    await tester.enterText(field('Every'), 'NaN');
    await save(tester);
    expect(plugin.checked.last['every'], 'NaN');
    expect(find.text(l10n.pluginSettingNumber), findsOneWidget);

    // Typed again: no longer what was refused.
    await tester.enterText(field('Every'), '9');
    await tester.pump();
    expect(find.text(l10n.pluginSettingNumber), findsNothing);
  });

  testWidgets('what is saved is kept, told, and no secret is shown again', (
    tester,
  ) async {
    await open(tester);
    await tester.enterText(field('Endpoint'), 'http://a');
    await tester.enterText(field('Token'), 's3cret');
    await tester.tap(find.text('Verbose'));
    await save(tester);
    expect(find.text(libL10n.save), findsNothing);
    // Untouched default `every: 10` is not persisted or reported as changed.
    expect(PluginSettings.of(_id), {'endpoint': 'http://a', 'verbose': true});
    expect(plugin.events, const [
      PluginHookEvent.settingsChanged(keys: ['token', 'endpoint', 'verbose']),
    ]);
    expect(plugin.only, [_id]);

    await open(tester);
    expect(find.text('s3cret'), findsNothing);
    expect(tester.widget<TextField>(field('Token')).controller!.text, '');
    // Left as it is, it stays; taken away, it goes.
    await save(tester);
    expect(plugin.checked.last, isNot(contains('token')));
    expect(await PluginSettings.secretsOf(_id), {'token': 's3cret'});

    await open(tester);
    await tester.tap(find.byIcon(Icons.delete_outline));
    await save(tester);
    expect(await PluginSettings.secretsOf(_id), isEmpty);
  });
}
