/// What the `setting` store's rows actually look like in the `kv` table.
///
/// `SqliteStore.set` encodes whatever it is handed, so a `toObj` that returns
/// an already-encoded string gets it encoded twice and the `value` column ends
/// up holding a quoted, escaped JSON document. It reads back — the decoder
/// accepted a string — so nothing ever failed; it just cost twice the bytes
/// and rendered as one unbreakable line in the raw settings editor.
///
/// These assert both halves of the fix: new writes are objects, and a row
/// written the old way is still read.
library;

import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/app/tray.dart';
import 'package:server_box/data/store/setting.dart';

import '../../helpers/test_db.dart';

/// The `value` column exactly as stored, with no decoding of any kind.
String? _rawValue(String store, String key) {
  final rows = SqliteDb.instance.select(
    'SELECT value FROM kv WHERE store = ? AND key = ?;',
    [store, key],
  );
  return rows.isEmpty ? null : rows.first['value'] as String?;
}

void main() {
  late SettingStore store;

  setUp(() async {
    await openTestDb();
    store = SettingStore('setting_test');
  });

  tearDown(closeTestDb);

  group('windowState', () {
    const state = WindowState(Size(1323, 817), Offset(605, 268));

    test('is stored as an object, not as a string holding one', () async {
      await store.windowState.set(state);

      final raw = _rawValue('setting_test', 'windowState');
      expect(raw, isNotNull);

      // The whole point: one decode reaches the fields. Two decodes were
      // needed before, because the first only unwrapped a string.
      final decoded = jsonDecode(raw!);
      expect(
        decoded,
        isA<Map<String, dynamic>>(),
        reason: 'a second encode would make this a String',
      );
      expect((decoded as Map)['size'], {'width': 1323.0, 'height': 817.0});
      expect(decoded['position'], {'dx': 605.0, 'dy': 268.0});
    });

    test('round trips', () async {
      await store.windowState.set(state);

      final read = store.windowState.get();
      expect(read?.size, state.size);
      expect(read?.position, state.position);
    });

    test('still reads a row written the old, double-encoded way', () async {
      // Exactly what shipped builds wrote: `jsonEncode(state.toJson())` handed
      // to `set`, which encoded it again.
      final legacy = jsonEncode(state.toJson());
      expect(store.set('windowState', legacy), isTrue);
      expect(
        _rawValue('setting_test', 'windowState'),
        startsWith('"{'),
        reason: 'the fixture has to be the doubly-encoded shape',
      );

      final read = store.windowState.get();
      expect(read?.size, state.size);
      expect(read?.position, state.position);
    });

    test('and rewrites it as an object on the next write', () async {
      store.set('windowState', jsonEncode(state.toJson()));

      await store.windowState.set(
        const WindowState(Size(800, 600), Offset.zero),
      );

      expect(
        jsonDecode(_rawValue('setting_test', 'windowState')!),
        isA<Map<String, dynamic>>(),
      );
    });

    test('an unreadable value is null rather than a crash', () async {
      store.set('windowState', 42);
      expect(store.windowState.get(), isNull);
    });

    test('malformed JSON string, non-map JSON, and invalid map fields return null', () async {
      store.set('windowState', '{not valid json');
      expect(store.windowState.get(), isNull);

      store.set('windowState', '[1, 2, 3]');
      expect(store.windowState.get(), isNull);

      store.set('windowState', '42');
      expect(store.windowState.get(), isNull);

      store.set('windowState', '"plain"');
      expect(store.windowState.get(), isNull);

      store.set('windowState', {'size': 'bad', 'position': 'bad'});
      expect(store.windowState.get(), isNull);

      store.set('windowState', {
        'size': {'width': 'oops', 'height': 600},
        'position': {'dx': 0, 'dy': 0},
      });
      expect(store.windowState.get(), isNull);
    });
  });

  group('unified map settings', () {
    test('string map settings preserve valid maps and safely drop malformed inputs or non-string entries', () {
      final props = <(String, SqlitePropDefault<Map<String, String>>)>[
        ('sshKnownHostFingerprints', store.sshKnownHostFingerprints),
        ('approvedProxyCommands', store.approvedProxyCommands),
        ('linuxMirrors', store.linuxMirrors),
        ('keybindings', store.keybindings),
        ('distNameMap', store.distNameMap),
        ('serverCardMetric', store.serverCardMetric),
        ('serverListDensity', store.serverListDensity),
        ('serverListSort', store.serverListSort),
        ('serverListGroup', store.serverListGroup),
      ];

      for (final (key, prop) in props) {
        // Valid persisted map remains intact.
        expect(store.set(key, {'a': 'one', 'b': 'two'}), isTrue);
        final valid = prop.fetch();
        expect(valid, {'a': 'one', 'b': 'two'}, reason: key);
        // Returned map is mutable.
        valid['c'] = 'three';
        expect(valid['c'], 'three', reason: key);

        // Non-string values are dropped instead of coerced with toString().
        expect(
          store.set(key, {
            'ok': 'value',
            'intVal': 123,
            'boolVal': true,
            'nullVal': null,
            'listVal': ['x'],
            'mapVal': {'nested': 'y'},
          }),
          isTrue,
        );
        expect(prop.fetch(), {'ok': 'value'}, reason: key);

        // Non-map payloads yield an empty mutable map without throwing.
        for (final bad in <Object>['not-a-map', 42, true, ['a', 'b']]) {
          expect(store.set(key, bad), isTrue);
          final empty = prop.fetch();
          expect(empty, isEmpty, reason: '$key with $bad');
          empty['mutated'] = 'ok';
          expect(empty['mutated'], 'ok', reason: '$key mutability');
        }
      }
    });

    test('serverCardExpandedOverride preserves valid bool maps and safely drops malformed inputs or non-bool entries', () {
      const key = 'serverCardExpandedOverride';
      final prop = store.serverCardExpandedOverride;

      expect(store.set(key, {'s1': true, 's2': false}), isTrue);
      final valid = prop.fetch();
      expect(valid, {'s1': true, 's2': false});
      valid['s3'] = true;
      expect(valid['s3'], isTrue);

      expect(
        store.set(key, {
          'okTrue': true,
          'okFalse': false,
          'strVal': 'true',
          'intVal': 1,
          'nullVal': null,
          'listVal': [true],
          'mapVal': {'a': true},
        }),
        isTrue,
      );
      expect(prop.fetch(), {'okTrue': true, 'okFalse': false});

      for (final bad in <Object>['not-a-map', 42, false, [true]]) {
        expect(store.set(key, bad), isTrue);
        final empty = prop.fetch();
        expect(empty, isEmpty, reason: '$key with $bad');
        empty['s4'] = false;
        expect(empty['s4'], isFalse);
      }
    });
  });

  group('the appearance styles', () {
    // Both were plain strings before they were enums. A property that read the
    // old row as unreadable would answer its default, which resets an
    // install's icon set and background on upgrade with nothing failing — an
    // enum is stored by name for the same reason.
    test('read a row written as a bare name', () async {
      store.set('appIconStyle', 'mingcute');
      store.set('appBackgroundStyle', 'gradient');

      expect(_rawValue('setting_test', 'appIconStyle'), '"mingcute"');
      expect(store.appIconStyle.fetch(), IconStyle.mingcute);
      expect(store.appBackgroundStyle.fetch(), BackgroundStyle.gradient);
    });

    test('are written back as that name', () async {
      await store.appIconStyle.set(IconStyle.classic);
      await store.appBackgroundStyle.set(BackgroundStyle.image);

      expect(jsonDecode(_rawValue('setting_test', 'appIconStyle')!), 'classic');
      expect(
        jsonDecode(_rawValue('setting_test', 'appBackgroundStyle')!),
        'image',
      );
    });

    test('read a name this build does not know as the default', () async {
      store.set('appIconStyle', 'wired');

      expect(store.appIconStyle.fetch(), IconStyle.classic);
    });
  });

  group('dockIconMode', () {
    test('round-trips enum values as names and falls back to show on invalid values', () async {
      expect(store.dockIconMode.fetch(), DockIconMode.show);

      await store.dockIconMode.set(DockIconMode.hideWhenClosed);
      expect(jsonDecode(_rawValue('setting_test', 'dockIconMode')!), 'hideWhenClosed');
      expect(store.dockIconMode.fetch(), DockIconMode.hideWhenClosed);

      store.dockIconMode.put(DockIconMode.hide);
      expect(jsonDecode(_rawValue('setting_test', 'dockIconMode')!), 'hide');
      expect(store.dockIconMode.fetch(), DockIconMode.hide);

      store.set('dockIconMode', 'unknownMode');
      expect(store.dockIconMode.fetch(), DockIconMode.show);

      store.set('dockIconMode', 42);
      expect(store.dockIconMode.fetch(), DockIconMode.show);
    });
  });

  group('the last-update timestamps', () {
    test('are stored as an object, not as a string holding one', () async {
      // Any ordinary write stamps the map.
      await store.timeout.set(9);

      final raw = _rawValue(
        'setting_test',
        StoreDefaults.defaultLastUpdateTsKey,
      );
      expect(raw, isNotNull);

      final decoded = jsonDecode(raw!);
      expect(
        decoded,
        isA<Map<String, dynamic>>(),
        reason: 'a second encode would make this a String',
      );
      expect((decoded as Map)['timeOut'], isA<int>());
    });

    test('still read a map written the old, double-encoded way', () async {
      store.set(
        StoreDefaults.defaultLastUpdateTsKey,
        jsonEncode({'timeOut': 1787551595420}),
        updateLastUpdateTsOnSet: false,
      );
      expect(
        _rawValue('setting_test', StoreDefaults.defaultLastUpdateTsKey),
        startsWith('"{'),
      );

      expect(store.lastUpdateTs, {'timeOut': 1787551595420});
    });

    test('and carry the old entries forward when rewritten', () async {
      store.set(
        StoreDefaults.defaultLastUpdateTsKey,
        jsonEncode({'oldKey': 1787551595420}),
        updateLastUpdateTsOnSet: false,
      );

      await store.timeout.set(9);

      // Losing these would tell the next sync every one of those keys had
      // never been written, which is how a peer's copy wins over a newer one.
      expect(store.lastUpdateTs?['oldKey'], 1787551595420);
      expect(store.lastUpdateTs?['timeOut'], isA<int>());
    });
  });
}
