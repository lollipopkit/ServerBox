import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/sync/backup_kv_merge.dart';
import 'package:server_box/core/sync/backup_restore.dart';
import 'package:server_box/core/sync/category.dart';
import 'package:server_box/core/sync/server_import_service.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/model/app/bak/backup_reader.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/ssh_credential.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/test_db.dart';

void main() {
  const backup = BackupV2(
    version: BackupV2.formatVer,
    date: 123,
    spis: {},
    snippets: {},
    keys: {},
    container: {},
    history: {},
    settings: {},
  );

  test('full exports use restore while server arrays use bulk import', () async {
    final text = backup.toJsonString();
    expect(BackupReader.isBackup(text), isTrue);
    expect(BackupReader.fromJsonString(text).$1, isA<BackupV2>());
    expect(BackupReader.isBackup('[{"name":"example"}]'), isFalse);

    // The envelope this build writes, and the one every build before wrote.
    final age = await AgeCryptor.encrypt(utf8.encode(text), 'synthetic-password');
    final lkfl = Cryptor.encrypt(text, 'synthetic-password');
    for (final encrypted in [age, lkfl]) {
      expect(BackupReader.isBackup(encrypted), isTrue);
      final plain = await BackupV2.unlock(
        utf8.encode(encrypted),
        'synthetic-password',
      );
      expect(BackupReader.fromBytes(plain).$1, isA<BackupV2>());
    }
  });

  test('legacy array-based backups still restore', () {
    final text = jsonEncode({
      'version': 1,
      'date': '12:00',
      'spis': [],
      'snippets': [],
      'keys': [],
      'container': {},
      'history': {},
      'settings': {},
    });
    expect(BackupReader.isBackup(text), isTrue);
    expect(BackupReader.fromJsonString(text).$1, isA<BackupV1>());
    final legacy = jsonEncode(text.codeUnits.map((e) => e * 2 + 1).toList());
    expect(BackupReader.isBackup(legacy), isTrue);
    expect(BackupReader.fromJsonString(legacy).$1, isA<BackupV1>());
  });

  test('current-format and versionless maps do not fall back to v1', () {
    final legacyShape = {
      'version': BackupV2.formatVer,
      'date': '12:00',
      'spis': [],
      'snippets': [],
      'keys': [],
      'container': {},
      'history': {},
      'settings': {},
    };
    final versionless = Map<String, dynamic>.from(legacyShape)
      ..remove('version');

    expect(
      () => BackupReader.fromJsonString(jsonEncode(legacyShape)),
      throwsA(isA<TypeError>()),
    );
    expect(
      () => BackupReader.fromJsonString(jsonEncode(versionless)),
      throwsA(isA<TypeError>()),
    );
  });

  test('bytes that are not text do not fall back to v1', () {
    // Decrypted with the right password and still not a backup: the
    // current reader's error, not a decoding error from the v1 fallback.
    expect(
      () => BackupReader.fromBytes([0x1f, 0x8b, 0xff, 0xfe]),
      throwsA(isNot(isA<TypeError>())),
    );
  });

  test('a wrong password is said as one, for either envelope', () async {
    final text = backup.toJsonString();
    final age = await AgeCryptor.encrypt(utf8.encode(text), 'correct');
    final lkfl = Cryptor.encrypt(text, 'correct');
    for (final encrypted in [age, lkfl]) {
      await expectLater(
        BackupV2.unlock(utf8.encode(encrypted), 'wrong'),
        throwsA(isA<WrongPasswordException>()),
      );
    }
    await expectLater(
      BackupV2.unlock(utf8.encode(age), null),
      throwsA(isA<RemoteBackupPasswordMissing>()),
    );
  });

  test('BackupReader returns a sealed BackupPayload union covering V2 and V1', () {
    String describe(BackupPayload payload) => switch (payload) {
      final BackupV2 v2 => 'v2:${v2.version}',
      final BackupV1 v1 => 'v1:${v1.version}',
    };

    final (v2Payload, _) = BackupReader.fromJsonString(backup.toJsonString());
    expect(describe(v2Payload), 'v2:${BackupV2.formatVer}');

    final v1Json = jsonEncode({
      'version': 1,
      'date': '12:00',
      'spis': [],
      'snippets': [],
      'keys': [],
      'container': {},
      'history': {},
      'settings': {},
    });
    final (v1Payload, _) = BackupReader.fromJsonString(v1Json);
    expect(describe(v1Payload), 'v1:1');
  });

  test(
    'ServerImportService.persistImportedServers invalidates PveStore only when PVE configs are written',
    () async {
      await openTestDb();
      addTearDown(closeTestDb);

      var pveEvents = 0;
      final sub = Stores.pve.watch().listen((_) => pveEvents++);
      addTearDown(sub.cancel);

      ServerImportService.persistImportedServers(const [
        (
          data: LegacySpiData(
            base: Spi(id: 'imp-no-pve', name: 'no-pve'),
            ssh: LegacySshCredential(ip: '10.0.0.1', port: 22, user: 'root'),
          ),
          pve: null,
        ),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(pveEvents, 0);

      ServerImportService.persistImportedServers(const [
        (
          data: LegacySpiData(
            base: Spi(id: 'imp-with-pve', name: 'with-pve'),
            ssh: LegacySshCredential(ip: '10.0.0.2', port: 22, user: 'root'),
          ),
          pve: PveConfig.example,
        ),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(pveEvents, 1);
      expect(Stores.pve.fetch('imp-with-pve'), PveConfig.example);
    },
  );

  test(
    'BackupV2.lacksLocal tolerates non-string keys in generic KV store maps',
    () async {
      await openTestDb();
      addTearDown(closeTestDb);

      final kvNames = syncedKvStores.keys.toList();
      expect(kvNames, isNotEmpty);
      final malformedStores = BackupV2(
        version: BackupV2.formatVer,
        date: 123,
        spis: const {},
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {},
        settings: const {},
        stores: {
          kvNames.first: <Object?, Object?>{1: 'bad-key', 'okKey': 'value'},
          if (kvNames.length > 1) kvNames[1]: 'not-a-map',
        },
      );

      final nonPluginCategories = {
        for (final c in SyncCategory.values)
          if (c != SyncCategory.plugins) c,
      };
      expect(malformedStores.lacksLocal(categories: nonPluginCategories), isA<bool>());
    },
  );
}
