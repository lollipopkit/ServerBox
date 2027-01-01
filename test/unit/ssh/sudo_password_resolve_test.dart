import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

/// Which password the terminal's sudo key types: the one typed this session,
/// the one saved with the server, the SSH login's.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Spi spi;

  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('sbm-sudo-');
    Paths.doc = dir.path;
    addTearDown(() => dir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
  });

  setUp(() async {
    await SudoPassword.resetAdoptionForTesting();
    FlutterSecureStorage.setMockInitialValues({});
    await openTestDb(initStores: true);
    spi = seedSshServer(
      name: 'lkd',
      id: 's',
      host: '10.0.0.4',
      port: 22,
      user: 'root',
      pwd: 'login',
    );
    SudoPassword.forget('s');
  });

  tearDown(closeTestDb);

  test('typed, then saved, then the login', () async {
    expect(await SudoPassword.resolveForTerminal(spi), 'login');
    SudoPassword.save('s', 'saved');
    expect(await SudoPassword.resolveForTerminal(spi), 'saved');
    SudoPassword.remember('s', 'typed');
    expect(await SudoPassword.resolveForTerminal(spi), 'typed');
    SudoPassword.forget('s');
    SudoPassword.save('s', '');
    expect(SudoPassword.saved('s'), isNull);
  });

  test("the login's is not typed for another account's shell", () async {
    Future<String?> viaAgent(String? account) => SudoPassword.resolveForTerminal(
      spi,
      shellUsesAgent: true,
      account: account,
    );
    expect(await viaAgent('sbm'), isNull);
    expect(await viaAgent(null), isNull);
    expect(await viaAgent('root'), 'login');
    SudoPassword.save('s', 'saved');
    expect(await viaAgent('sbm'), 'saved');
    SudoPassword.save('s', '');
  });

  test('one the keychain held is moved into the store', () async {
    FlutterSecureStorage.setMockInitialValues({'sudo_pwd_s': 'old'});

    await SudoPassword.adoptKeychain();

    expect(SudoPassword.saved('s'), 'old');
    expect(await SecureStore.storage.readAll(), isEmpty);
    // Once.
    FlutterSecureStorage.setMockInitialValues({'sudo_pwd_s': 'again'});
    await SudoPassword.adoptKeychain();
    expect(SudoPassword.saved('s'), 'old');
  });

  test('retries keychain adoption after a transient read failure and clears unreadable state', () async {
    final platform = _FlakySecureStorage({'sudo_pwd_s': 'recovered'});
    FlutterSecureStoragePlatform.instance = platform;

    platform.failReads = true;
    await SudoPassword.adoptKeychain();
    await expectLater(
      SudoPassword.resolveForTerminal(spi),
      throwsA(isA<SudoPasswordUnreadable>()),
    );

    platform.failReads = false;
    await SudoPassword.adoptKeychain();
    expect(SudoPassword.saved('s'), 'recovered');
    expect(await SudoPassword.resolveForTerminal(spi), 'recovered');
  });
}

final class _FlakySecureStorage extends TestFlutterSecureStoragePlatform {
  _FlakySecureStorage(super.data);

  bool failReads = false;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    if (failReads) throw StateError('keychain temporarily locked');
    return super.read(key: key, options: options);
  }
}
