import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_bundled.dart';
import 'package:server_box/core/plugin/plugin_store.dart';
import 'package:server_box/core/sync/backup_restore.dart';
import 'package:server_box/core/sync/category.dart';
import 'package:server_box/core/sync/sync.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/store/local_sync_state.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

import '../../helpers/fake_plugin_ffi_adapter.dart';
import '../../helpers/test_db.dart';

/// Two plugins that are off, the first of them withdrawn since the backup.
final class _OneWithdrawn extends FakePluginFfiAdapter {
  final turnedOn = <String>[];

  @override
  Future<List<ffi.PluginInfo>> list(String locale) async => [
    for (final id in ['acme.withdrawn', 'acme.notes'])
      ffi.PluginInfo(
        id: id,
        version: '1.0.0',
        title: id,
        glyph: 'extension',
        tone: 'sky',
        os: const [],
        permissions: const [],
        approvedPermissions: const [],
        pendingPermissions: const [],
        execAllow: const [],
        httpAllow: const [],
        methods: const [],
        generation: BigInt.one,
        enabled: false,
        isDev: false,
        hasNativeUi: false,
        hasServerCard: false,
        hasProbes: false,
        hasHooks: false,
        subscribedHooks: const [],
        hasWebUi: false,
        hasSettings: false,
        commands: const [],
        hasDependencies: false,
        wasmDigest: '0' * 64,
        sourcePath: '',
      ),
  ];

  @override
  Future<void> setEnabled(String id, bool enabled, String locale) async {
    if (id == 'acme.withdrawn') {
      throw const ffi.PluginBridgeError.revoked(reason: 'Leaks keys');
    }
    turnedOn.add(id);
  }
}

void main() {
  test('PluginStore export/import filters sensitive keys', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_backup_test_');
    addTearDown(() => dir.delete(recursive: true));

    final store = PluginStore(dir);
    await store.set('serverbox.gpu', 'prefs', 'unit', Uint8List.fromList(utf8.encode('celsius')));
    await store.set('serverbox.gpu', 'prefs', 'api_token', Uint8List.fromList(utf8.encode('secret')));
    await store.set('serverbox.gpu', 'auth', 'bearer', Uint8List.fromList(utf8.encode('secret2')));
    await store.set(
      'serverbox.gpu',
      'prefs',
      'serverLabel',
      Uint8List.fromList(utf8.encode('pve')),
      scope: 'srv-1',
    );

    final exported = await store.exportSnapshot();
    final gpuGlobal =
        ((exported['serverbox.gpu']! as Map)['global']! as Map)['prefs']! as Map;
    expect(gpuGlobal.containsKey('unit'), isTrue);
    expect(gpuGlobal.containsKey('api_token'), isFalse);
    expect(((exported['serverbox.gpu']! as Map)['global']! as Map).containsKey('auth'), isFalse);

    final targetDir = await Directory.systemTemp.createTemp('plugin_backup_restore_');
    addTearDown(() => targetDir.delete(recursive: true));
    final target = PluginStore(targetDir);
    await target.importSnapshot(exported);
    expect(
      utf8.decode((await target.get('serverbox.gpu', 'prefs', 'unit'))!),
      'celsius',
    );
    expect(await target.get('serverbox.gpu', 'prefs', 'api_token'), isNull);
    expect(
      utf8.decode((await target.get('serverbox.gpu', 'prefs', 'serverLabel', scope: 'srv-1'))!),
      'pve',
    );
  });

  test('PluginBackup roundtrips dismissed state and excludes permissions', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_backup_meta_');
    addTearDown(() => dir.delete(recursive: true));
    final tracker = BundledPluginTracker(dir.path);
    await tracker.markDismissed('serverbox.iperf');

    final snap = await PluginBackup.exportSnapshot(rootDir: dir);
    expect(snap['dismissed'], ['serverbox.iperf']);
    expect(snap.containsKey('approvedPermissions'), isFalse);

    final restoreDir = await Directory.systemTemp.createTemp('plugin_backup_meta_r_');
    addTearDown(() => restoreDir.delete(recursive: true));
    // Stale/undated snapshot (updatedAtMs: 0 <= localAt: 0) with force: false
    // must not overwrite local dismissed state.
    await PluginBackup.restoreSnapshot(
      {
        ...snap,
        'approvedPermissions': ['process', 'root'],
      },
      rootDir: restoreDir,
    );
    expect(
      await BundledPluginTracker(restoreDir.path).loadDismissed(),
      isEmpty,
    );

    await PluginBackup.restoreSnapshot(
      {
        ...snap,
        'approvedPermissions': ['process', 'root'],
      },
      force: true,
      rootDir: restoreDir,
    );
    expect(
      await BundledPluginTracker(restoreDir.path).loadDismissed(),
      {'serverbox.iperf'},
    );

    expect(PluginBackup.normalizeCatalogUrl('ftp://bad.example/index.json'), isNull);
    expect(
      PluginBackup.normalizeCatalogUrl('https://example.com/plugins/index.json'),
      'https://example.com/plugins/index.json',
    );

    final bak = BackupV2(
      version: BackupV2.formatVer,
      date: 1,
      spis: const {},
      snippets: const {},
      keys: const {},
      container: const {},
      history: const {},
      settings: const {},
      plugins: snap,
    );
    final decoded = BackupV2.fromJson(bak.toJson());
    expect(decoded.plugins['dismissed'], ['serverbox.iperf']);
  });

  test('PluginBackup restores canonical metadata, multi-source catalog URLs, autoUpdate, and guards corrupt shapes', () async {
    await openTestDb();
    addTearDown(closeTestDb);
    final setting = Stores.setting;

    setting.pluginCustomCatalogUrls.put([
      'https://custom.example/index.json',
    ]);
    setting.pluginAutoUpdate.put(true);
    final dir = await Directory.systemTemp.createTemp('plugin_backup_meta_restore_');
    addTearDown(() => dir.delete(recursive: true));

    await PluginBackup.restoreSnapshot(
      {
        'schema': PluginBackup.schemaVersion,
        'updatedAtMs': 500,
        'customCatalogUrls': [
          'https://one.example/index.json',
          'HTTPS://ONE.EXAMPLE:443/index.json',
          'https://one.example/index.json#frag',
          'https://user:pass@bad.example/index.json',
          'HTTPS://SERVERBOX.LOLLIPOPKIT.COM:443/plugins/index.json',
          'ftp://bad.example/index.json',
          'https://two.example/index.json',
        ],
        'autoUpdate': false,
        'cardPlacements': {
          'serverbox.cron': 'inline',
          'serverbox.gpu': 'card',
          'serverbox.invalid': 'bogus',
        },
        'dismissed': ['serverbox.iperf'],
        'store': {
          'serverbox.cron': {
            'global': {
              'prefs': {
                'k': {'v': base64Encode(utf8.encode('current')), 'u': 2},
              },
            },
          },
          'serverbox.gpu': {
            'global': {
              'prefs': {
                'unit': {'v': base64Encode(utf8.encode('C')), 'u': 1},
              },
            },
          },
        },
      },
      rootDir: dir,
    );

    expect(setting.pluginCustomCatalogUrls.fetch(), [
      'https://one.example/index.json',
      'https://two.example/index.json',
    ]);
    expect(setting.pluginAutoUpdate.fetch(), isFalse);
    expect(setting.pluginCardPlacements.fetch(), {
      'serverbox.cron': 'inline',
      'serverbox.gpu': 'card',
    });
    expect(
      await BundledPluginTracker(dir.path).loadDismissed(),
      {'serverbox.iperf'},
    );
    final store = PluginStore(dir);
    expect(
      utf8.decode((await store.get('serverbox.cron', 'prefs', 'k'))!),
      'current',
    );
    expect(
      utf8.decode((await store.get('serverbox.gpu', 'prefs', 'unit'))!),
      'C',
    );

    // Corrupt types must not throw or wipe existing values.
    setting.pluginCustomCatalogUrls.put(['https://keep.example/index.json']);
    setting.pluginAutoUpdate.put(true);
    await PluginBackup.restoreSnapshot(
      {'customCatalogUrls': 12345, 'autoUpdate': 'yes'},
      force: true,
      rootDir: dir,
    );
    expect(setting.pluginCustomCatalogUrls.fetch(), [
      'https://keep.example/index.json',
    ]);
    expect(setting.pluginAutoUpdate.fetch(), isTrue);

    // lacksLocal compares both pluginStateUpdatedAtMs and pluginDataUpdatedAtMs
    // against remote metadata/data timestamps.
    setting.pluginStateUpdatedAtMs.put(1000);
    expect(PluginBackup.lacksLocal({'updatedAtMs': 500}), isTrue);
    expect(PluginBackup.lacksLocal({'updatedAtMs': 1500}), isTrue);
    expect(
      PluginBackup.lacksLocal({'updatedAtMs': 1500, 'dataUpdatedAtMs': 2}),
      isFalse,
    );
  });

  test('a plugin withdrawn since the backup keeps no other one off', () async {
    await openTestDb();
    addTearDown(closeTestDb);
    final dir = await Directory.systemTemp.createTemp('plugin_backup_revoked_');
    addTearDown(() => dir.delete(recursive: true));
    final adapter = _OneWithdrawn();
    final service = PluginService(ffiAdapter: adapter);
    addTearDown(service.dispose);
    await service.init(rootDir: dir);

    final report = await PluginBackup.restoreSnapshot(
      {
        'installed': [
          {'id': 'acme.withdrawn', 'enabled': true},
          {'id': 'acme.notes', 'enabled': true},
        ],
      },
      force: true,
      binding: service.backupBinding,
    );
    expect(report.appliedEnabled, ['acme.notes']);
    expect(adapter.turnedOn, ['acme.notes']);
  });

  test('PluginStore importSnapshot tolerates corrupt shapes and accepts entries within quota', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_store_quota_');
    addTearDown(() => dir.delete(recursive: true));
    final store = PluginStore(dir, maxStoreBytes: 64);

    await store.importSnapshot({
      'serverbox.gpu': {
        'global': {
          'p': {
            'a': {'v': base64Encode(utf8.encode('1234567890')), 'u': 1},
            'bad': {'v': '!!!not-base64!!!', 'u': 1},
            'huge': {'v': base64Encode(utf8.encode('x' * 200)), 'u': 1},
            'b': {'v': base64Encode(utf8.encode('ok')), 'u': 2},
          },
          'corruptBucket': 'not-a-map',
        },
        'scoped': 'not-a-map',
      },
    });
    expect(utf8.decode((await store.get('serverbox.gpu', 'p', 'a'))!), '1234567890');
    expect(utf8.decode((await store.get('serverbox.gpu', 'p', 'b'))!), 'ok');
    expect(await store.get('serverbox.gpu', 'p', 'huge'), isNull);
  });

  test('PluginStore exportSnapshot shares maxPluginBytes across global and scoped data', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_store_budget_');
    addTearDown(() => dir.delete(recursive: true));
    final store = PluginStore(dir);
    // Each entry costs ~90B with base64 + JSON overhead estimate.
    final payload = Uint8List.fromList(utf8.encode('123456789012345'));
    await store.set('serverbox.gpu', 'p', 'g1', payload);
    await store.set('serverbox.gpu', 'p', 's1', payload, scope: 'srv-1');

    final exported = await store.exportSnapshot(maxPluginBytes: 100);
    final gpu = exported['serverbox.gpu'] as Map<String, Object?>?;
    final hasGlobal = gpu?.containsKey('global') ?? false;
    final hasScoped = gpu?.containsKey('scoped') ?? false;
    expect(hasGlobal && hasScoped, isFalse);
  });

  test('PluginStore syncs deletions via tombstones without resurrecting stale values or leaking sensitive keys', () async {
    final dirA = await Directory.systemTemp.createTemp('plugin_store_tomb_a_');
    final dirB = await Directory.systemTemp.createTemp('plugin_store_tomb_b_');
    addTearDown(() => dirA.delete(recursive: true));
    addTearDown(() => dirB.delete(recursive: true));

    var clockMs = 1000;
    final storeA = PluginStore(dirA, now: () => DateTime.fromMillisecondsSinceEpoch(clockMs));
    final storeB = PluginStore(dirB, now: () => DateTime.fromMillisecondsSinceEpoch(clockMs));

    await storeA.set('serverbox.gpu', 'prefs', 'unit', Uint8List.fromList(utf8.encode('C')));
    await storeA.set('serverbox.gpu', 'prefs', 'api_token', Uint8List.fromList(utf8.encode('sec')));
    final initialSnap = await storeA.exportSnapshot();
    await storeB.importSnapshot(initialSnap);
    expect(utf8.decode((await storeB.get('serverbox.gpu', 'prefs', 'unit'))!), 'C');

    // Delete on A at t=2000; export emits tombstone for non-sensitive key only.
    clockMs = 2000;
    await storeA.delete('serverbox.gpu', 'prefs', 'unit');
    await storeA.delete('serverbox.gpu', 'prefs', 'api_token');
    expect(await storeA.get('serverbox.gpu', 'prefs', 'unit'), isNull);
    final deleteSnap = await storeA.exportSnapshot();
    final prefsSnap = ((deleteSnap['serverbox.gpu']! as Map)['global']! as Map)['prefs']! as Map;
    expect(prefsSnap['unit'], {'t': 2000});
    expect(prefsSnap.containsKey('api_token'), isFalse);

    // Importing A's tombstone into B deletes B's copy.
    await storeB.importSnapshot(deleteSnap);
    expect(await storeB.get('serverbox.gpu', 'prefs', 'unit'), isNull);

    // Stale backup from t=1000 must not resurrect the deleted key on B.
    await storeB.importSnapshot(initialSnap);
    expect(await storeB.get('serverbox.gpu', 'prefs', 'unit'), isNull);

    // Writing a new value on A advances past the tombstone and syncs cleanly.
    clockMs = 1500; // Even if local clock regressed, updatedAtMs > tombstone.
    await storeA.set('serverbox.gpu', 'prefs', 'unit', Uint8List.fromList(utf8.encode('F')));
    final reviveSnap = await storeA.exportSnapshot();
    await storeB.importSnapshot(reviveSnap);
    expect(utf8.decode((await storeB.get('serverbox.gpu', 'prefs', 'unit'))!), 'F');

    // clearBucket also emits tombstones for non-sensitive keys.
    clockMs = 3000;
    expect(await storeA.clearBucket('serverbox.gpu', 'prefs'), 1);
    final clearSnap = await storeA.exportSnapshot();
    await storeB.importSnapshot(clearSnap);
    expect(await storeB.get('serverbox.gpu', 'prefs', 'unit'), isNull);
  });

  test('PluginStore rolls back cache on save failure and hardens tombstone limits', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_store_hard_');
    addTearDown(() => dir.delete(recursive: true));

    var clockMs = 1000;
    final store = PluginStore(dir, now: () => DateTime.fromMillisecondsSinceEpoch(clockMs));
    await store.set('serverbox.gpu', 'prefs', 'keep', Uint8List.fromList(utf8.encode('v1')));

    // TTL entries and expired entries must not emit tombstones on delete/clearBucket.
    await store.set(
      'serverbox.gpu',
      'prefs',
      'ephemeral',
      Uint8List.fromList(utf8.encode('tmp')),
      ttlSecs: 60,
    );
    await store.delete('serverbox.gpu', 'prefs', 'ephemeral');
    await store.set(
      'serverbox.gpu',
      'prefs',
      'short',
      Uint8List.fromList(utf8.encode('tmp2')),
      ttlSecs: 60,
    );
    await store.set(
      'serverbox.gpu',
      'prefs',
      'expiring',
      Uint8List.fromList(utf8.encode('old')),
      ttlSecs: 1,
    );
    clockMs = 5000;
    await store.clearBucket('serverbox.gpu', 'prefs');
    final snapAfterClear = await store.exportSnapshot();
    final prefsAfterClear =
        ((snapAfterClear['serverbox.gpu']! as Map)['global']! as Map)['prefs']! as Map;
    expect(prefsAfterClear.containsKey('keep'), isTrue);
    expect(prefsAfterClear['keep'], {'t': 5000});
    expect(prefsAfterClear.containsKey('ephemeral'), isFalse);
    expect(prefsAfterClear.containsKey('short'), isFalse);
    expect(prefsAfterClear.containsKey('expiring'), isFalse);

    // Reject t == _maxInt64, u == _maxInt64, and far-future timestamps; enforce tombstone cap on import.
    const maxInt64 = 0x7fffffffffffffff;
    final farFuture = clockMs + PluginStore.maxFutureClockSkewMs + 1000;
    final incoming = <String, Object?>{
      'bad_t': {'t': maxInt64},
      'bad_u': {'v': base64Encode(utf8.encode('x')), 'u': maxInt64},
      'future_t': {'t': farFuture},
      'future_u': {'v': base64Encode(utf8.encode('x')), 'u': farFuture},
      for (var i = 0; i < PluginStore.maxTombstonesPerSlot + 20; i++)
        'k$i': {'t': 6000 + i},
    };
    await store.importSnapshot({
      'serverbox.gpu': {
        'global': {'tomb': incoming},
      },
    });
    final cappedSnap = await store.exportSnapshot();
    final tombBucket =
        ((cappedSnap['serverbox.gpu']! as Map)['global']! as Map)['tomb']! as Map;
    expect(tombBucket.containsKey('bad_t'), isFalse);
    expect(tombBucket.containsKey('bad_u'), isFalse);
    expect(tombBucket.containsKey('future_t'), isFalse);
    expect(tombBucket.containsKey('future_u'), isFalse);
    expect(tombBucket.length, PluginStore.maxTombstonesPerSlot);
    expect(tombBucket.containsKey('k0'), isFalse);
    expect(tombBucket.containsKey('k${PluginStore.maxTombstonesPerSlot + 19}'), isTrue);

    // Replace the live JSON file with a directory to force rename failure while
    // cached state is populated, verifying set/delete/clearBucket/importSnapshot leave _cache intact.
    await store.set('serverbox.cpu', 'prefs', 'a', Uint8List.fromList(utf8.encode('orig')));
    final cpuFile = File('${dir.path}/store/serverbox.cpu.json');
    await cpuFile.delete();
    await Directory(cpuFile.path).create();

    await expectLater(
      store.set('serverbox.cpu', 'prefs', 'a', Uint8List.fromList(utf8.encode('new'))),
      throwsA(isA<FileSystemException>()),
    );
    expect(utf8.decode((await store.get('serverbox.cpu', 'prefs', 'a'))!), 'orig');

    await expectLater(
      store.delete('serverbox.cpu', 'prefs', 'a'),
      throwsA(isA<FileSystemException>()),
    );
    expect(utf8.decode((await store.get('serverbox.cpu', 'prefs', 'a'))!), 'orig');

    await expectLater(
      store.clearBucket('serverbox.cpu', 'prefs'),
      throwsA(isA<FileSystemException>()),
    );
    expect(utf8.decode((await store.get('serverbox.cpu', 'prefs', 'a'))!), 'orig');

    await expectLater(
      store.importSnapshot({
        'serverbox.cpu': {
          'global': {
            'prefs': {
              'a': {'v': base64Encode(utf8.encode('imported')), 'u': clockMs + 100},
            },
          },
        },
      }),
      throwsA(isA<FileSystemException>()),
    );
    expect(utf8.decode((await store.get('serverbox.cpu', 'prefs', 'a'))!), 'orig');

    // Compact tombstones when encoded size exceeds maxEncodedBytes.
    final tinyDir = await Directory.systemTemp.createTemp('plugin_store_compact_');
    addTearDown(() => tinyDir.delete(recursive: true));
    final tiny = PluginStore(
      tinyDir,
      maxStoreBytes: 64,
      maxEncodedBytes: 220,
      now: () => DateTime.fromMillisecondsSinceEpoch(clockMs),
    );
    for (var i = 0; i < 20; i++) {
      clockMs = 10000 + i * 10;
      await tiny.set('serverbox.cpu', 'b', 'k$i', Uint8List.fromList([i]));
      await tiny.delete('serverbox.cpu', 'b', 'k$i');
    }
    expect(await tiny.get('serverbox.cpu', 'b', 'k19'), isNull);
    final rawLen = await File('${tinyDir.path}/store/serverbox.cpu.json').length();
    expect(rawLen, lessThanOrEqualTo(220));
  });

  test('PluginStore importSnapshot scopeHashMap gives canonical scope precedence on force and timestamp ties', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_store_remap_');
    addTearDown(() => dir.delete(recursive: true));
    const clockMs = 10000;
    final store = PluginStore(
      dir,
      now: () => DateTime.fromMillisecondsSinceEpoch(clockMs),
    );
    final aliasHash = PluginStore.scopeHashFor('mac-new')!;
    final canonicalHash = PluginStore.scopeHashFor('android-new')!;
    final scopeHashMap = {aliasHash: canonicalHash};

    Map<String, Object?> snapshot() => {
      'serverbox.demo': {
        'scoped': {
          // Put alias first in iteration order to prove precedence is not
          // order-dependent.
          aliasHash: {
            'prefs': {
              'tie': {'v': base64Encode(utf8.encode('from-alias')), 'u': 1000},
              'newer': {'v': base64Encode(utf8.encode('alias-newer')), 'u': 2000},
              'aliasOnly': {'v': base64Encode(utf8.encode('only-alias')), 'u': 1000},
            },
          },
          canonicalHash: {
            'prefs': {
              'tie': {'v': base64Encode(utf8.encode('from-canonical')), 'u': 1000},
              'newer': {'v': base64Encode(utf8.encode('canonical-older')), 'u': 1500},
            },
          },
        },
      },
    };

    // force: false — tie goes to canonical, strictly newer remapped wins LWW.
    await store.importSnapshot(
      snapshot(),
      force: false,
      scopeHashMap: scopeHashMap,
    );
    expect(
      utf8.decode((await store.get('serverbox.demo', 'prefs', 'tie', scope: 'android-new'))!),
      'from-canonical',
    );
    expect(
      utf8.decode((await store.get('serverbox.demo', 'prefs', 'newer', scope: 'android-new'))!),
      'alias-newer',
    );
    expect(
      utf8.decode((await store.get('serverbox.demo', 'prefs', 'aliasOnly', scope: 'android-new'))!),
      'only-alias',
    );

    // force: true — canonical wins even when remapped carries a higher timestamp.
    await store.importSnapshot(
      snapshot(),
      force: true,
      scopeHashMap: scopeHashMap,
    );
    expect(
      utf8.decode((await store.get('serverbox.demo', 'prefs', 'tie', scope: 'android-new'))!),
      'from-canonical',
    );
    expect(
      utf8.decode((await store.get('serverbox.demo', 'prefs', 'newer', scope: 'android-new'))!),
      'canonical-older',
    );
    expect(
      utf8.decode((await store.get('serverbox.demo', 'prefs', 'aliasOnly', scope: 'android-new'))!),
      'only-alias',
    );
  });

  test('PluginBackup SyncKind registers under SyncCategory.plugins and handles winning HLC ops cleanly', () async {
    await openTestDb();
    addTearDown(closeTestDb);
    final dir = await Directory.systemTemp.createTemp('plugin_sync_kind_');
    addTearDown(() async {
      PluginBackup.syncRootDirForTest = null;
      await dir.delete(recursive: true);
    });
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(PluginBackup.resetForTest);
    SyncRecorder.resetForTest();
    installAppSyncRecords();

    expect(SyncRecords.kinds[PluginBackup.syncCollection], same(PluginBackup.syncKind));
    expect(SyncCategory.of(PluginBackup.syncCollection), SyncCategory.plugins);
    expect(
      await PluginBackup.readSyncRecord('unknown-id'),
      same(SyncRecords.silent),
    );

    // Local device has a higher wall-clock pluginStateUpdatedAtMs and a newer KV entry.
    Stores.setting.pluginStateUpdatedAtMs.put(5000);
    Stores.setting.pluginAutoUpdate.put(true);
    final localStore = PluginStore(dir, now: () => DateTime.fromMillisecondsSinceEpoch(9000));
    await localStore.set(
      'serverbox.gpu',
      'prefs',
      'localNewer',
      Uint8List.fromList(utf8.encode('keep-me')),
    );

    // Incoming winning HLC op carries an older wall-clock updatedAtMs (3000)
    // plus an older value for `localNewer` and a new key `remoteOnly`.
    final winningHlc = syncTick(
      device: BigInt.from(7),
      last: '',
      nowMs: BigInt.from(10000),
    );
    await PluginBackup.installSyncOps([
      (
        c: PluginBackup.syncCollection,
        id: PluginBackup.syncRecordId,
        h: winningHlc,
        d: {
          'schema': PluginBackup.schemaVersion,
          'updatedAtMs': 3000,
          'customCatalogUrls': ['https://hlc-win.example/index.json'],
          'autoUpdate': false,
          'cardPlacements': {'serverbox.gpu': 'card'},
          'dismissed': ['serverbox.iperf'],
          'store': {
            'serverbox.gpu': {
              'global': {
                'prefs': {
                  'localNewer': {
                    'v': base64Encode(utf8.encode('stale')),
                    'u': 2000,
                  },
                  'remoteOnly': {
                    'v': base64Encode(utf8.encode('from-peer')),
                    'u': 2500,
                  },
                },
              },
            },
          },
        },
      ),
    ]);

    // Metadata from the HLC-winning op applies even when remoteAt <= localAt,
    // while KV keeps per-key LWW (`localNewer` stays 'keep-me').
    expect(Stores.setting.pluginAutoUpdate.fetch(), isFalse);
    expect(Stores.setting.pluginCustomCatalogUrls.fetch(), [
      'https://hlc-win.example/index.json',
    ]);
    expect(Stores.setting.pluginCardPlacements.fetch(), {
      'serverbox.gpu': 'card',
    });
    final reloadedStore = PluginStore(dir);
    expect(
      utf8.decode((await reloadedStore.get('serverbox.gpu', 'prefs', 'localNewer'))!),
      'keep-me',
    );
    expect(
      utf8.decode((await reloadedStore.get('serverbox.gpu', 'prefs', 'remoteOnly'))!),
      'from-peer',
    );

    // Because local kept a strictly newer KV key (`localNewer` @ 9000 > 2000),
    // that plugin's data is sent, so peers converge. The state is the peer's
    // and is not.
    String? stampOf(String id) => SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, id),
    ])[(PluginBackup.syncCollection, id)];
    const dataId = '${PluginBackup.syncDataPrefix}serverbox.gpu';
    final stampAfterMerge = stampOf(dataId);
    expect(stampAfterMerge, isNotNull);
    expect(stampAfterMerge!.compareTo(winningHlc), greaterThan(0));
    expect(stampOf(PluginBackup.syncRecordId), winningHlc);
    PluginBackup.stamp();
    expect(stampOf(PluginBackup.syncRecordId), winningHlc);
    expect(stampOf(dataId), stampAfterMerge);

    // When a peer receives that converged snapshot (no local-only or newer KV
    // keys survive the merge), installSyncOps records the received HLC without
    // echoing a new stamp back.
    final convergedPayload = await PluginBackup.exportSnapshot(rootDir: dir);
    final peerDir = await Directory.systemTemp.createTemp('plugin_sync_peer_');
    addTearDown(() => peerDir.delete(recursive: true));
    PluginBackup.syncRootDirForTest = peerDir;
    final peerHlc = syncTick(
      device: BigInt.from(8),
      last: stampAfterMerge,
      nowMs: BigInt.from(20000),
    );
    await PluginBackup.installSyncOps([
      (
        c: PluginBackup.syncCollection,
        id: PluginBackup.syncRecordId,
        h: peerHlc,
        d: convergedPayload,
      ),
    ]);
    final peerStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, PluginBackup.syncRecordId),
    ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)];
    expect(peerStamp, peerHlc);
    PluginBackup.stamp();
    expect(stampOf(PluginBackup.syncRecordId), peerHlc);
    expect(stampOf(dataId), stampAfterMerge);
  });

  test('a plugin that writes data does not put back what another device set', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_sync_busy_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(() => PluginBackup.syncRootDirForTest = null);
    addTearDown(PluginBackup.resetForTest);

    var woken = 0;
    void wake() => woken++;
    SyncRecorder.onLocal.add(wake);
    addTearDown(() => SyncRecorder.onLocal.remove(wake));
    String? stampOf(String id) => SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, id),
    ])[(PluginBackup.syncCollection, id)];

    Stores.setting.pluginAutoUpdate.put(false);
    PluginBackup.touchUpdatedAt();
    final set = stampOf(PluginBackup.syncRecordId)!;
    final setAt = Stores.setting.pluginStateUpdatedAtMs.fetch();

    // A page left open, writing at each poll.
    woken = 0;
    final store = PluginStore(dir, onNonSensitiveChanged: PluginBackup.touchData);
    for (var i = 0; i < 40; i++) {
      await store.set('serverbox.process', 'kv', 'prev_io', Uint8List.fromList([i]));
    }
    expect(woken, lessThan(10));
    expect(stampOf(PluginBackup.syncRecordId), set);
    expect(Stores.setting.pluginStateUpdatedAtMs.fetch(), setAt);

    // So another device's later change is the newer one, and is taken.
    final state = await PluginBackup.readSyncRecord(PluginBackup.syncRecordId);
    expect(state, isA<Map<String, Object?>>().having((m) => m.containsKey('store'), 'data in it', isFalse));
    final data = await PluginBackup.readSyncRecord(
      '${PluginBackup.syncDataPrefix}serverbox.process',
    );
    expect((data! as Map).keys, ['serverbox.process']);
  });

  test('data written before it had its own record is recorded once', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_sync_seed_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(() => PluginBackup.syncRootDirForTest = null);
    addTearDown(PluginBackup.resetForTest);
    await PluginStore(dir).set('serverbox.gpu', 'prefs', 'unit', Uint8List.fromList([1]));

    String? recorded() => SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, '${PluginBackup.syncDataPrefix}serverbox.gpu'),
    ]).values.firstOrNull;
    expect(recorded(), isNull);
    await PluginBackup.seedData();
    final first = recorded();
    expect(first, isNotNull);
    await PluginBackup.seedData();
    expect(recorded(), first);
  });

  test('syncAfterBackupRestore stamps forced restore of older archive and suppresses non-forced echo', () async {
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();

    // Non-forced merge records under SyncRecorder.applying without echoing.
    Stores.setting.pluginStateUpdatedAtMs.put(4200);
    PluginBackup.syncAfterBackupRestore(force: false);
    final mergedStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, PluginBackup.syncRecordId),
    ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)];
    expect(mergedStamp, isNotNull);
    PluginBackup.stamp();
    expect(
      SyncRecorder.stampsOf([
        (PluginBackup.syncCollection, PluginBackup.syncRecordId),
      ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)],
      mergedStamp,
    );

    // Recorded at the time of what was merged, not of the merge: a change made
    // elsewhere in between is the newer one.
    expect(SyncRecorder.msOf(mergedStamp!), 4200);

    // State newer than the backup's is not recorded as the backup's.
    Stores.setting.pluginStateUpdatedAtMs.put(4300);
    PluginBackup.syncAfterBackupRestore(force: false, restoredAt: 4200);
    expect(
      SyncRecorder.stampsOf([
        (PluginBackup.syncCollection, PluginBackup.syncRecordId),
      ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)],
      mergedStamp,
    );

    // Non-forced restore leaves data stamp untouched when no plugin data
    // changed, and records outgoing data ops only for changed plugins without
    // disturbing the separate metadata freshness guard.
    addTearDown(PluginBackup.resetForTest);
    const dataRecordId = '${PluginBackup.syncDataPrefix}serverbox.gpu';
    SyncRecorder.applying(
      () => SyncRecorder.record(PluginBackup.syncCollection, dataRecordId, at: 4200),
    );
    final priorDataStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, dataRecordId),
    ])[(PluginBackup.syncCollection, dataRecordId)];
    expect(priorDataStamp, isNotNull);

    PluginBackup.syncAfterBackupRestore(
      force: false,
      restoredAt: 4200,
    );
    expect(
      SyncRecorder.stampsOf([
        (PluginBackup.syncCollection, dataRecordId),
      ])[(PluginBackup.syncCollection, dataRecordId)],
      priorDataStamp,
    );

    PluginBackup.syncAfterBackupRestore(
      force: false,
      restoredAt: 4200,
      restoredDataIds: const ['serverbox.gpu'],
    );
    expect(
      SyncRecorder.stampsOf([
        (PluginBackup.syncCollection, PluginBackup.syncRecordId),
      ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)],
      mergedStamp,
    );
    final mergedDataStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, dataRecordId),
    ])[(PluginBackup.syncCollection, dataRecordId)];
    expect(mergedDataStamp, isNotNull);
    expect(mergedDataStamp, isNot(priorDataStamp));

    // Forced restore advances both pluginStateUpdatedAtMs and
    // pluginDataUpdatedAtMs and stamps outgoing ops for settings and restored
    // plugin data even when restoring an older archive.
    final beforeTs = Stores.setting.pluginStateUpdatedAtMs.fetch();
    final beforeDataTs = Stores.setting.pluginDataUpdatedAtMs.fetch();
    PluginBackup.syncAfterBackupRestore(
      force: true,
      restoredDataIds: const ['serverbox.gpu', 'serverbox.gpu', ''],
    );
    expect(Stores.setting.pluginStateUpdatedAtMs.fetch(), greaterThan(beforeTs));
    expect(
      Stores.setting.pluginDataUpdatedAtMs.fetch(),
      greaterThan(beforeDataTs),
    );
    final forcedStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, PluginBackup.syncRecordId),
    ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)];
    expect(forcedStamp, isNotNull);
    expect(forcedStamp, isNot(mergedStamp));
    final forcedDataStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, dataRecordId),
    ])[(PluginBackup.syncCollection, dataRecordId)];
    expect(forcedDataStamp, isNotNull);
    expect(forcedDataStamp, isNot(mergedDataStamp));
  });

  test('seedData skips plugins with a pending retry op and retry replays both state and data', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_sync_retry_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(() => PluginBackup.syncRootDirForTest = null);
    addTearDown(PluginBackup.resetForTest);

    // Local has pre-existing data for two plugins.
    final store = PluginStore(dir, now: () => DateTime.fromMillisecondsSinceEpoch(1000));
    await store.set('serverbox.gpu', 'prefs', 'unit', Uint8List.fromList(utf8.encode('old-gpu')));
    await store.set('serverbox.cpu', 'prefs', 'unit', Uint8List.fromList(utf8.encode('old-cpu')));

    // Break writes to serverbox.gpu so incoming data op fails and enters retry.
    final gpuFile = File('${dir.path}/store/serverbox.gpu.json');
    await gpuFile.delete();
    await Directory(gpuFile.path).create();

    final remoteDataHlc = syncTick(
      device: BigInt.from(9),
      last: '',
      nowMs: BigInt.from(5000),
    );
    const gpuDataId = '${PluginBackup.syncDataPrefix}serverbox.gpu';
    const cpuDataId = '${PluginBackup.syncDataPrefix}serverbox.cpu';
    await PluginBackup.installSyncOps([
      (
        c: PluginBackup.syncCollection,
        id: gpuDataId,
        h: remoteDataHlc,
        d: {
          'serverbox.gpu': {
            'global': {
              'prefs': {
                'unit': {'v': base64Encode(utf8.encode('new-gpu')), 'u': 5000},
              },
            },
          },
        },
      ),
    ]);
    expect(LocalSyncState.readString('retry:plugin:$gpuDataId'), isNotNull);

    // Restore serverbox.gpu file so seedData can see local data on disk.
    await Directory(gpuFile.path).delete();
    await store.set('serverbox.gpu', 'prefs', 'unit', Uint8List.fromList(utf8.encode('old-gpu')));

    // seedData must skip serverbox.gpu (pending retry) while seeding serverbox.cpu.
    await PluginBackup.seedData();
    final stamps = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, gpuDataId),
      (PluginBackup.syncCollection, cpuDataId),
    ]);
    expect(stamps[(PluginBackup.syncCollection, gpuDataId)], isNull);
    expect(stamps[(PluginBackup.syncCollection, cpuDataId)], isNotNull);

    // Expire the retry backoff and verify retry() replays the failed data op.
    final rawRetry = LocalSyncState.readString('retry:plugin:$gpuDataId')!;
    final decoded = Map<String, Object?>.from(jsonDecode(rawRetry) as Map);
    decoded['t'] = 0;
    LocalSyncState.writeString('retry:plugin:$gpuDataId', jsonEncode(decoded));

    await PluginBackup.retry();
    expect(LocalSyncState.readString('retry:plugin:$gpuDataId'), isNull);
    expect(
      utf8.decode((await PluginStore(dir).get('serverbox.gpu', 'prefs', 'unit'))!),
      'new-gpu',
    );
    expect(
      SyncRecorder.stampsOf([(PluginBackup.syncCollection, gpuDataId)])[(
        PluginBackup.syncCollection,
        gpuDataId,
      )],
      remoteDataHlc,
    );
  });

  test('legacy state op with embedded store does not advance state timestamp when data merge fails', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_sync_legacy_fail_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(() => PluginBackup.syncRootDirForTest = null);
    addTearDown(PluginBackup.resetForTest);

    Stores.setting.pluginStateUpdatedAtMs.put(1000);
    PluginBackup.stamp();
    final initialStateStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, PluginBackup.syncRecordId),
    ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)];

    // Force _mergeData to fail with a directory at the plugin's JSON file path.
    final blocked = Directory('${dir.path}/store/serverbox.gpu.json');
    await blocked.create(recursive: true);

    final legacyHlc = syncTick(
      device: BigInt.from(11),
      last: initialStateStamp ?? '',
      nowMs: BigInt.from(8000),
    );
    await PluginBackup.installSyncOps([
      (
        c: PluginBackup.syncCollection,
        id: PluginBackup.syncRecordId,
        h: legacyHlc,
        d: {
          'schema': PluginBackup.schemaVersion,
          'updatedAtMs': 8000,
          'autoUpdate': true,
          'store': {
            'serverbox.gpu': {
              'global': {
                'prefs': {
                  'unit': {'v': base64Encode(utf8.encode('F')), 'u': 8000},
                },
              },
            },
          },
        },
      ),
    ]);

    // pluginStateUpdatedAtMs stayed at 1000, stamp() does not echo, and retry
    // holds the op.
    expect(Stores.setting.pluginStateUpdatedAtMs.fetch(), 1000);
    PluginBackup.stamp();
    expect(
      SyncRecorder.stampsOf([
        (PluginBackup.syncCollection, PluginBackup.syncRecordId),
      ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)],
      initialStateStamp,
    );
    final retryKey = 'retry:plugin:${PluginBackup.syncRecordId}';
    final rawRetry = LocalSyncState.readString(retryKey);
    expect(rawRetry, isNotNull);

    // Clear the I/O block, expire backoff, and retry: both state and embedded
    // store apply cleanly.
    await blocked.delete();
    final decoded = Map<String, Object?>.from(jsonDecode(rawRetry!) as Map);
    decoded['t'] = 0;
    LocalSyncState.writeString(retryKey, jsonEncode(decoded));
    await PluginBackup.retry();

    expect(LocalSyncState.readString(retryKey), isNull);
    expect(Stores.setting.pluginAutoUpdate.fetch(), isTrue);
    expect(Stores.setting.pluginStateUpdatedAtMs.fetch(), 8000);
    expect(
      utf8.decode((await PluginStore(dir).get('serverbox.gpu', 'prefs', 'unit'))!),
      'F',
    );
    expect(
      SyncRecorder.stampsOf([
        (PluginBackup.syncCollection, PluginBackup.syncRecordId),
      ])[(PluginBackup.syncCollection, PluginBackup.syncRecordId)],
      legacyHlc,
    );
  });

  test('installSyncOps for data/<pluginId> converges newer local keys and does not echo when equal', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_sync_data_op_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(() => PluginBackup.syncRootDirForTest = null);
    addTearDown(PluginBackup.resetForTest);

    const dataId = '${PluginBackup.syncDataPrefix}serverbox.gpu';
    final store = PluginStore(dir, now: () => DateTime.fromMillisecondsSinceEpoch(9000));
    await store.set('serverbox.gpu', 'prefs', 'local', Uint8List.fromList(utf8.encode('mine')));

    final peerHlc = syncTick(
      device: BigInt.from(12),
      last: '',
      nowMs: BigInt.from(10000),
    );
    await PluginBackup.installSyncOps([
      (
        c: PluginBackup.syncCollection,
        id: dataId,
        h: peerHlc,
        d: {
          'serverbox.gpu': {
            'global': {
              'prefs': {
                'local': {'v': base64Encode(utf8.encode('stale')), 'u': 2000},
                'remote': {'v': base64Encode(utf8.encode('theirs')), 'u': 5000},
              },
            },
          },
        },
      ),
    ]);
    final reloaded = PluginStore(dir);
    expect(utf8.decode((await reloaded.get('serverbox.gpu', 'prefs', 'local'))!), 'mine');
    expect(utf8.decode((await reloaded.get('serverbox.gpu', 'prefs', 'remote'))!), 'theirs');
    final convergedStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, dataId),
    ])[(PluginBackup.syncCollection, dataId)];
    expect(convergedStamp, isNotNull);
    expect(convergedStamp!.compareTo(peerHlc), greaterThan(0));

    // Receiving the converged payload emits no echo stamp.
    final exported = await reloaded.exportSnapshot(pluginId: 'serverbox.gpu');
    final peerHlc2 = syncTick(
      device: BigInt.from(13),
      last: convergedStamp,
      nowMs: BigInt.from(20000),
    );
    await PluginBackup.installSyncOps([
      (
        c: PluginBackup.syncCollection,
        id: dataId,
        h: peerHlc2,
        d: exported,
      ),
    ]);
    expect(
      SyncRecorder.stampsOf([(PluginBackup.syncCollection, dataId)])[(
        PluginBackup.syncCollection,
        dataId,
      )],
      peerHlc2,
    );
  });

  test('PluginBackup.lacksLocal tracks data-only edits separately and readSyncRecord isolates per-plugin budget', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_sync_lacks_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(() => PluginBackup.syncRootDirForTest = null);
    addTearDown(PluginBackup.resetForTest);

    Stores.setting.pluginStateUpdatedAtMs.put(1000);
    expect(PluginBackup.lacksLocal({'updatedAtMs': 1000}), isFalse);

    // Data-only write bumps pluginDataUpdatedAtMs without touching
    // pluginStateUpdatedAtMs, and lacksLocal reports dirty against a snapshot
    // with the same metadata timestamp.
    final store = PluginStore(dir, onNonSensitiveChanged: PluginBackup.touchData);
    await store.set('serverbox.gpu', 'prefs', 'unit', Uint8List.fromList(utf8.encode('C')));
    expect(Stores.setting.pluginStateUpdatedAtMs.fetch(), 1000);
    expect(Stores.setting.pluginDataUpdatedAtMs.fetch(), greaterThan(0));
    expect(PluginBackup.lacksLocal({'updatedAtMs': 1000}), isTrue);

    // Once the remote snapshot includes the exported dataUpdatedAtMs (or legacy
    // store timestamps >= local), lacksLocal returns false.
    final exported = await PluginBackup.exportSnapshot(rootDir: dir);
    expect(PluginBackup.lacksLocal(exported), isFalse);
    final legacyRemote = {
      'updatedAtMs': 1000,
      'store': {
        'serverbox.gpu': {
          'global': {
            'prefs': {
              'unit': {
                'v': base64Encode(utf8.encode('C')),
                'u': Stores.setting.pluginDataUpdatedAtMs.fetch(),
              },
            },
          },
        },
      },
    };
    expect(PluginBackup.lacksLocal(legacyRemote), isFalse);

    // Single-plugin readSyncRecord only reads the requested plugin and ignores
    // data belonging to other plugins.
    await store.set('serverbox.aaa', 'prefs', 'big', Uint8List.fromList(List.filled(4096, 65)));
    final gpuRecord = await PluginBackup.readSyncRecord(
      '${PluginBackup.syncDataPrefix}serverbox.gpu',
    );
    expect((gpuRecord! as Map).keys, ['serverbox.gpu']);
    final stateRecord =
        await PluginBackup.readSyncRecord(PluginBackup.syncRecordId) as Map<String, Object?>;
    expect(stateRecord.containsKey('store'), isFalse);
    expect(stateRecord.containsKey('dataUpdatedAtMs'), isFalse);
  });

  test('BackupV2.restoreStores propagates changed plugin KV data for force and non-force restores', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_backup_v2_restore_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    addTearDown(PluginBackup.resetForTest);

    final store = PluginStore(dir, now: () => DateTime.fromMillisecondsSinceEpoch(10000));
    final bindingOwner = Object();
    PluginBackup.attachBinding((
      owner: bindingOwner,
      rootDir: () => dir,
      store: () => store,
      list: () async => const [],
      setEnabled: (id, {required enabled, required touchBackup}) async {},
      scrubRestoredSettings: () async {},
    ));
    addTearDown(() => PluginBackup.detachBinding(bindingOwner));

    await store.set('serverbox.gpu', 'prefs', 'unit', Uint8List.fromList(utf8.encode('local-new')));
    const gpuDataId = '${PluginBackup.syncDataPrefix}serverbox.gpu';
    SyncRecorder.applying(
      () => SyncRecorder.record(PluginBackup.syncCollection, gpuDataId, at: 5000),
    );
    final initialStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, gpuDataId),
    ])[(PluginBackup.syncCollection, gpuDataId)];

    BackupV2 makeBackup(String val, int entryTs, int metaTs) => BackupV2(
      version: BackupV2.formatVer,
      date: metaTs,
      spis: const {},
      snippets: const {},
      keys: const {},
      container: const {},
      history: const {},
      settings: const {},
      plugins: {
        'schema': PluginBackup.schemaVersion,
        'updatedAtMs': metaTs,
        'store': {
          'serverbox.gpu': {
            'global': {
              'prefs': {
                'unit': {'v': base64Encode(utf8.encode(val)), 'u': entryTs},
              },
            },
          },
        },
      },
    );

    // Non-forced restore with older entry does not change data or stamp data op.
    await makeBackup('older', 2000, 3000).restoreStores(force: false);
    expect(utf8.decode((await store.get('serverbox.gpu', 'prefs', 'unit'))!), 'local-new');
    expect(
      SyncRecorder.stampsOf([(PluginBackup.syncCollection, gpuDataId)])[(
        PluginBackup.syncCollection,
        gpuDataId,
      )],
      initialStamp,
    );

    // Non-forced restore with newer entry updates KV and stamps outgoing data op.
    await makeBackup('remote-newer', 12000, 3000).restoreStores(force: false);
    expect(utf8.decode((await store.get('serverbox.gpu', 'prefs', 'unit'))!), 'remote-newer');
    final mergedStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, gpuDataId),
    ])[(PluginBackup.syncCollection, gpuDataId)];
    expect(mergedStamp, isNot(initialStamp));

    // Forced restore of an older backup overwrites local KV, advances its entry
    // timestamp past the newer value so peers accept it, and stamps outgoing op.
    await makeBackup('older-forced', 2000, 1000).restoreStores(force: true);
    expect(utf8.decode((await store.get('serverbox.gpu', 'prefs', 'unit'))!), 'older-forced');
    final forcedExport = await store.exportSnapshot(pluginId: 'serverbox.gpu');
    final forcedEntry =
        (((forcedExport['serverbox.gpu']! as Map)['global']! as Map)['prefs']! as Map)['unit']!
            as Map;
    expect(forcedEntry['u'] as int, greaterThan(12000));
    final forcedStamp = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, gpuDataId),
    ])[(PluginBackup.syncCollection, gpuDataId)];
    expect(forcedStamp, isNot(mergedStamp));
  });

  test('PluginBackupBinding exposes nullable rootDir/store before PluginService.init without StateError', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_backup_cold_');
    addTearDown(() => dir.delete(recursive: true));

    final svc = PluginService(ffiAdapter: _OneWithdrawn(), rootDir: dir);
    addTearDown(svc.dispose);
    final binding = svc.backupBinding;
    expect(binding.rootDir(), isNull);
    expect(binding.store(), isNull);

    final store = PluginStore(dir);
    await store.set(
      'acme.notes',
      'prefs',
      'theme',
      Uint8List.fromList(utf8.encode('dark')),
    );

    final snap = await PluginBackup.exportSnapshot(
      rootDir: dir,
      binding: binding,
    );
    expect(
      ((snap['store']! as Map)['acme.notes']! as Map)['global'],
      isNotNull,
    );
  });

  test('seedData seeds plugins past the 4 MiB exportSnapshot cap and skips sensitive-only or TTL-only plugins', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_seed_cap_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(() => PluginBackup.syncRootDirForTest = null);
    addTearDown(PluginBackup.resetForTest);

    final store = PluginStore(dir);
    final payload = Uint8List.fromList(List<int>.filled(350 * 1024, 0x61));
    for (var i = 0; i < 10; i++) {
      await store.set('acme.p0$i', 'data', 'blob', payload);
    }
    await store.set(
      'acme.secret',
      'auth',
      'api_token',
      Uint8List.fromList(utf8.encode('shh')),
    );
    await store.set(
      'acme.cache',
      'cache',
      'temp',
      Uint8List.fromList(utf8.encode('ephemeral')),
      ttlSecs: 300,
    );
    // Scoped-only plugin (no global <pluginId>.json) and tombstone-only plugin
    // must both be discovered and seeded.
    await store.set(
      'acme.scoped',
      'prefs',
      'flag',
      Uint8List.fromList(utf8.encode('on')),
      scope: 'srv-1',
    );
    await store.set(
      'acme.tombstone',
      'prefs',
      'removed',
      Uint8List.fromList(utf8.encode('bye')),
    );
    await store.delete('acme.tombstone', 'prefs', 'removed');

    // Sanity check: the aggregate snapshot exceeds exportSnapshot's 4 MiB cap
    // so acme.p09 is omitted from a full snapshot export.
    final fullSnap = await store.exportSnapshot();
    expect(fullSnap.containsKey('acme.p09'), isFalse);

    await PluginBackup.seedData();
    final stamps = SyncRecorder.stampsOf([
      for (var i = 0; i < 10; i++)
        (PluginBackup.syncCollection, '${PluginBackup.syncDataPrefix}acme.p0$i'),
      (PluginBackup.syncCollection, '${PluginBackup.syncDataPrefix}acme.scoped'),
      (PluginBackup.syncCollection, '${PluginBackup.syncDataPrefix}acme.tombstone'),
      (PluginBackup.syncCollection, '${PluginBackup.syncDataPrefix}acme.secret'),
      (PluginBackup.syncCollection, '${PluginBackup.syncDataPrefix}acme.cache'),
    ]);
    for (var i = 0; i < 10; i++) {
      expect(
        stamps[(
          PluginBackup.syncCollection,
          '${PluginBackup.syncDataPrefix}acme.p0$i',
        )],
        isNotNull,
        reason: 'acme.p0$i should be seeded despite 4 MiB exportSnapshot cap',
      );
    }
    expect(
      stamps[(
        PluginBackup.syncCollection,
        '${PluginBackup.syncDataPrefix}acme.scoped',
      )],
      isNotNull,
    );
    expect(
      stamps[(
        PluginBackup.syncCollection,
        '${PluginBackup.syncDataPrefix}acme.tombstone',
      )],
      isNotNull,
    );
    expect(
      stamps[(
        PluginBackup.syncCollection,
        '${PluginBackup.syncDataPrefix}acme.secret',
      )],
      isNull,
    );
    expect(
      stamps[(
        PluginBackup.syncCollection,
        '${PluginBackup.syncDataPrefix}acme.cache',
      )],
      isNull,
    );
  });

  test('installSyncOps does not bounce local TTL cache entries back to peers, but still converges TTL overwriting a remote persistent key', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_ttl_merge_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);
    SyncRecorder.resetForTest();
    installAppSyncRecords();
    PluginBackup.syncRootDirForTest = dir;
    addTearDown(() => PluginBackup.syncRootDirForTest = null);
    addTearDown(PluginBackup.resetForTest);

    const pluginId = 'acme.metrics';
    const recordId = '${PluginBackup.syncDataPrefix}$pluginId';
    final store = PluginStore(dir);
    // Pure local TTL cache entries (one shared with remote TTL, one local-only
    // absent on remote) must never trigger reverse touchData on merge.
    await store.set(
      pluginId,
      'cache',
      'poll',
      Uint8List.fromList(utf8.encode('cached')),
      ttlSecs: 300,
    );
    await store.set(
      pluginId,
      'cache',
      'local_only',
      Uint8List.fromList(utf8.encode('only-here')),
      ttlSecs: 300,
    );

    final remoteNow = DateTime.now().millisecondsSinceEpoch;
    final op1H = SyncRecorder.record(PluginBackup.syncCollection, 'other')!;
    await PluginBackup.installSyncOps([
      (
        c: PluginBackup.syncCollection,
        id: recordId,
        h: op1H,
        d: {
          pluginId: {
            'global': {
              'prefs': {
                'unit': {
                  'v': base64Encode(utf8.encode('C')),
                  'u': remoteNow,
                },
              },
              'cache': {
                'poll': {
                  'v': base64Encode(utf8.encode('remote-old')),
                  'u': remoteNow - 5000,
                  'e': remoteNow + 60000,
                },
              },
            },
          },
        },
      ),
    ]);
    // Local TTL entry must not trigger a reverse touchData stamp.
    expect(
      SyncRecorder.stampsOf([(PluginBackup.syncCollection, recordId)])[(
        PluginBackup.syncCollection,
        recordId,
      )],
      op1H,
    );

    // Overwriting a previously persistent key with a newer TTL entry must still
    // converge when a peer sends its older persistent value.
    await store.set(
      pluginId,
      'prefs',
      'unit',
      Uint8List.fromList(utf8.encode('F')),
      ttlSecs: 300,
    );
    final op2H = SyncRecorder.record(PluginBackup.syncCollection, 'other2')!;
    await PluginBackup.installSyncOps([
      (
        c: PluginBackup.syncCollection,
        id: recordId,
        h: op2H,
        d: {
          pluginId: {
            'global': {
              'prefs': {
                'unit': {
                  'v': base64Encode(utf8.encode('C')),
                  'u': remoteNow - 1000,
                },
              },
            },
          },
        },
      ),
    ]);
    final afterClearedNonTtl = SyncRecorder.stampsOf([
      (PluginBackup.syncCollection, recordId),
    ])[(PluginBackup.syncCollection, recordId)];
    expect(afterClearedNonTtl, isNotNull);
    expect(afterClearedNonTtl!.compareTo(op2H), greaterThan(0));
  });

  test('restoreSnapshot with force advances pluginDataUpdatedAtMs to the forced written entry timestamp', () async {
    final dir = await Directory.systemTemp.createTemp('plugin_force_ts_');
    addTearDown(() => dir.delete(recursive: true));
    await openTestDb();
    addTearDown(closeTestDb);

    final futureTs = DateTime.now().millisecondsSinceEpoch + 60000;
    final store = PluginStore(
      dir,
      now: () => DateTime.fromMillisecondsSinceEpoch(futureTs),
    );
    await store.set(
      'serverbox.gpu',
      'prefs',
      'unit',
      Uint8List.fromList(utf8.encode('new')),
    );
    Stores.setting.pluginDataUpdatedAtMs.put(0);

    await PluginBackup.restoreSnapshot(
      {
        'schema': PluginBackup.schemaVersion,
        'updatedAtMs': 1000,
        'store': {
          'serverbox.gpu': {
            'global': {
              'prefs': {
                'unit': {
                  'v': base64Encode(utf8.encode('old-archive')),
                  'u': 500,
                },
              },
            },
          },
        },
      },
      force: true,
      rootDir: dir,
    );

    expect(Stores.setting.pluginDataUpdatedAtMs.fetch(), greaterThan(futureTs));
  });
}
