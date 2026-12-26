import 'dart:convert';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_settings.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/test_db.dart';

const _id = 'acme.notes';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;

  setUp(() async {
    await openTestDb();
    dir = await Directory.systemTemp.createTemp('sbm-plugin-settings-');
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(() async {
    await closeTestDb();
    await dir.delete(recursive: true);
  });

  test('only what is not as it was is a change, and a null takes it away', () async {
    Future<List<String>> put(
      Map<String, Object?> values, [
      Map<String, String?> secrets = const {},
    ]) => PluginSettings.put(_id, values: values, secrets: secrets);

    expect(await put({'a': 1, 'b': true}, {'token': 's3cret'}), [
      'token',
      'a',
      'b',
    ]);
    expect(await put({'a': 1, 'b': false}, {'token': 's3cret'}), ['b']);
    expect(PluginSettings.of(_id), {'a': 1, 'b': false});
    expect(await PluginSettings.secretsOf(_id), {'token': 's3cret'});
    expect(await put({'a': null, 'c': null}, {'token': null}), ['token', 'a']);
    expect(PluginSettings.of(_id), {'b': false});
    expect(await PluginSettings.secretsOf(_id), isEmpty);
    expect(await SecureStore.storage.readAll(), isEmpty);
  });

  test('a secret is in no backup, and one restored leaves it alone', () async {
    await PluginSettings.put(
      _id,
      values: {'endpoint': 'http://a', 'every': 5},
      secrets: {'token': 's3cret'},
    );
    final snapshot = await PluginBackup.exportSnapshot(rootDir: dir);
    expect(jsonEncode(snapshot), isNot(contains('s3cret')));
    expect(Stores.setting.getAllMap().toString(), isNot(contains('s3cret')));

    await PluginSettings.put(_id, values: {'endpoint': 'http://b', 'x': 'y'});
    await PluginBackup.restoreSnapshot(
      (jsonDecode(jsonEncode(snapshot)) as Map).cast(),
      force: true,
      rootDir: dir,
    );
    expect(PluginSettings.of(_id), {'endpoint': 'http://a', 'every': 5});
    expect(await PluginSettings.secretsOf(_id), {'token': 's3cret'});

    // As the form keeps them, and nothing else.
    await PluginBackup.restoreSnapshot({
      'settings': {
        _id: {'a': [1], 'b': 'c'},
        'acme.other': 'x',
      },
    }, force: true, rootDir: dir);
    expect(PluginSettings.of(_id), {'b': 'c'});
    expect(PluginSettings.of('acme.other'), isEmpty);
  });

  test('a removed plugin leaves nothing', () async {
    await PluginSettings.put(_id, values: {'a': 1}, secrets: {'t': 's'});
    await PluginSettings.put('acme.other', values: {'a': 2});
    await PluginSettings.remove(_id);
    expect(PluginSettings.of(_id), isEmpty);
    expect(await PluginSettings.secretsOf(_id), isEmpty);
    expect(PluginSettings.of('acme.other'), {'a': 2});
  });
}
