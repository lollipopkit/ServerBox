import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_bundled.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/core/plugin/plugin_store.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

import '../../helpers/test_db.dart';

/// Two plugins that are off, the first of them withdrawn since the backup.
final class _OneWithdrawn implements PluginFfiAdapter {
  final turnedOn = <String>[];

  @override
  Future<void> init(String rootDir) async {}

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

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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

    // lacksLocal compares pluginStateUpdatedAtMs against remote updatedAtMs.
    setting.pluginStateUpdatedAtMs.put(1000);
    expect(PluginBackup.lacksLocal({'updatedAtMs': 500}), isTrue);
    expect(PluginBackup.lacksLocal({'updatedAtMs': 1500}), isFalse);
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
      service: service,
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
}
