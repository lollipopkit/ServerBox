import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/widget/server_picker_sort.dart';

import '../../helpers/test_db.dart';

Spi _spi(String id, String name, {int? createdAt}) =>
    Spi(id: id, name: name, createdAt: createdAt);

void main() {
  final servers = {
    '1': _spi('1', 'Beta', createdAt: 3000),
    '2': _spi('2', 'alpha', createdAt: 1000),
    '3': _spi('3', 'gamma', createdAt: 2000),
    '4': _spi('4', 'Alpha', createdAt: 1000),
  };
  const order = ['1', '2', '3', '4'];

  test('manual sort preserves serverOrder regardless of direction flag', () {
    const asc = ServerPickerSortOrder(
      ServerPickerSortField.manual,
      ascending: true,
    );
    const desc = ServerPickerSortOrder(
      ServerPickerSortField.manual,
      ascending: false,
    );

    expect(ServerPickerSortField.manual.directional, isFalse);
    expect(asc, desc);
    expect(asc.hashCode, desc.hashCode);
    expect(asc.apply(order, servers), order);
    expect(desc.apply(order, servers), order);
  });

  test(
    'name sort compares case-insensitively in both directions with rank tie-breaker',
    () {
      const asc = ServerPickerSortOrder(
        ServerPickerSortField.name,
        ascending: true,
      );
      const desc = ServerPickerSortOrder(
        ServerPickerSortField.name,
        ascending: false,
      );

      expect(ServerPickerSortField.name.directional, isTrue);
      expect(asc.apply(order, servers), ['2', '4', '1', '3']);
      expect(desc.apply(order, servers), ['3', '1', '2', '4']);
    },
  );

  test(
    'added sort orders by createdAt timestamp, ShortId fallback, and legacy records',
    () {
      const asc = ServerPickerSortOrder(
        ServerPickerSortField.added,
        ascending: true,
      );
      const desc = ServerPickerSortOrder(
        ServerPickerSortField.added,
        ascending: false,
      );

      expect(ServerPickerSortField.added.directional, isTrue);
      // Equal timestamps ('2' and '4' at 1000) break ties by order rank.
      expect(asc.apply(order, servers), ['2', '4', '3', '1']);
      expect(desc.apply(order, servers), ['1', '3', '4', '2']);

      // Mix of legacy non-ShortId (null), ShortId-decoded, and explicit createdAt.
      final shortId = ShortId.generate();
      final decodedMs = Spi.tryDecodeShortIdCreatedAtMs(shortId)!;
      final mixed = {
        'newer': _spi('newer', 'Newer', createdAt: decodedMs + 5000),
        'legacy-b': _spi('root@10.0.0.2:22', 'Legacy B'),
        shortId: _spi(shortId, 'ShortId Server'),
        'legacy-a': _spi('srv-1', 'Legacy A'),
      };
      final mixedOrder = ['newer', 'legacy-b', shortId, 'legacy-a'];

      // Legacy records without timestamps sort before timestamped ones in asc,
      // and after them in desc.
      expect(asc.apply(mixedOrder, mixed), [
        'legacy-b',
        'legacy-a',
        shortId,
        'newer',
      ]);
      expect(desc.apply(mixedOrder, mixed), [
        'newer',
        shortId,
        'legacy-a',
        'legacy-b',
      ]);

      // Order containing an ID missing from servers does not throw and sorts
      // as null-timestamp legacy.
      expect(asc.apply(['newer', 'missing-id'], mixed), [
        'missing-id',
        'newer',
      ]);
    },
  );

  test('tryDecodeShortIdCreatedAtMs rejects non-ShortId and future-dated strings', () {
    final generated = ShortId.generate();
    final decoded = Spi.tryDecodeShortIdCreatedAtMs(generated);
    expect(decoded, isNotNull);
    expect(
      (decoded! - DateTime.now().millisecondsSinceEpoch).abs(),
      lessThan(5000),
    );

    // Explicit createdAt takes precedence over ShortId timestamp.
    expect(
      Spi(id: generated, name: 'x', createdAt: 12345).effectiveCreatedAtMs,
      12345,
    );

    // Non-ShortId slugs (including 9-char slugs that previously decoded into
    // far-future years like 2031-2088) must be rejected.
    expect(Spi.tryDecodeShortIdCreatedAtMs('srv-1'), isNull);
    expect(Spi.tryDecodeShortIdCreatedAtMs('root@10.0.0.1:22'), isNull);
    expect(Spi.tryDecodeShortIdCreatedAtMs('local'), isNull);
    expect(Spi.tryDecodeShortIdCreatedAtMs(''), isNull);
    expect(Spi.tryDecodeShortIdCreatedAtMs('000000000'), isNull);
    expect(Spi.tryDecodeShortIdCreatedAtMs('0++++++++'), isNull);
    expect(Spi.tryDecodeShortIdCreatedAtMs('a@b.c:222'), isNull);
    expect(
      Spi.tryDecodeShortIdCreatedAtMs(
        'server-01',
        nowMs: DateTime.utc(2026, 12, 21).millisecondsSinceEpoch,
      ),
      isNull,
    );
    expect(
      Spi.tryDecodeShortIdCreatedAtMs(
        'ubuntu-24',
        nowMs: DateTime.utc(2026, 12, 21).millisecondsSinceEpoch,
      ),
      isNull,
    );
    expect(
      Spi.tryDecodeShortIdCreatedAtMs(
        'web-app-1',
        nowMs: DateTime.utc(2026, 12, 21).millisecondsSinceEpoch,
      ),
      isNull,
    );
    expect(
      Spi.tryDecodeShortIdCreatedAtMs(
        'Staging01',
        nowMs: DateTime.utc(2026, 12, 21).millisecondsSinceEpoch,
      ),
      isNull,
    );
    // Rejects timestamps more than 1 day ahead of nowMs.
    expect(
      Spi.tryDecodeShortIdCreatedAtMs(
        generated,
        nowMs: decoded - Duration.millisecondsPerDay * 2,
      ),
      isNull,
    );
  });

  test('all exposes sequence, name (A-Z/Z-A), and join time (asc/desc)', () {
    expect(ServerPickerSortOrder.all, const [
      ServerPickerSortOrder(ServerPickerSortField.manual, ascending: true),
      ServerPickerSortOrder(ServerPickerSortField.name, ascending: true),
      ServerPickerSortOrder(ServerPickerSortField.name, ascending: false),
      ServerPickerSortOrder(ServerPickerSortField.added, ascending: true),
      ServerPickerSortOrder(ServerPickerSortField.added, ascending: false),
    ]);
  });

  test(
    'fromStored decodes names and legacy indices and falls back to manual',
    () {
      expect(
        ServerPickerSortField.fromStored('manual'),
        ServerPickerSortField.manual,
      );
      expect(
        ServerPickerSortField.fromStored('name'),
        ServerPickerSortField.name,
      );
      expect(
        ServerPickerSortField.fromStored('added'),
        ServerPickerSortField.added,
      );
      expect(ServerPickerSortField.fromStored(0), ServerPickerSortField.name);
      expect(ServerPickerSortField.fromStored(1), ServerPickerSortField.added);
      expect(
        ServerPickerSortField.fromStored('unknown'),
        ServerPickerSortField.manual,
      );
      expect(
        ServerPickerSortField.fromStored(null),
        ServerPickerSortField.manual,
      );
      expect(
        ServerPickerSortField.fromStored(-1),
        ServerPickerSortField.manual,
      );
      expect(
        ServerPickerSortField.fromStored(99),
        ServerPickerSortField.manual,
      );
    },
  );

  group('ServerPickerSortPref', () {
    setUp(openTestDb);
    tearDown(closeTestDb);

    test('defaults to manual and normalizes ascending for manual field', () {
      final pref = ServerPickerSortPref(
        sortBy: Stores.setting.sshPageSortBy,
        sortAsc: Stores.setting.sshPageSortAsc,
      );

      expect(
        pref.read(),
        const ServerPickerSortOrder(
          ServerPickerSortField.manual,
          ascending: true,
        ),
      );

      pref.write(
        const ServerPickerSortOrder(
          ServerPickerSortField.added,
          ascending: false,
        ),
      );
      expect(
        pref.read(),
        const ServerPickerSortOrder(
          ServerPickerSortField.added,
          ascending: false,
        ),
      );

      // Switching back to non-directional manual normalizes ascending to true.
      pref.write(
        const ServerPickerSortOrder(
          ServerPickerSortField.manual,
          ascending: false,
        ),
      );
      expect(Stores.setting.sshPageSortBy.fetch(), ServerPickerSortField.manual);
      expect(Stores.setting.sshPageSortAsc.fetch(), isTrue);
    });

    test('filePageSort settings are independent from sshPageSort and sanitize invalid stored values', () {
      final filePref = ServerPickerSortPref.file;
      final sshPref = ServerPickerSortPref.ssh;
      final rdPref = ServerPickerSortPref.remoteDesktop;

      var notifications = 0;
      final listenable = filePref.listenable();
      void listener() => notifications++;
      listenable.addListener(listener);
      addTearDown(() => listenable.removeListener(listener));

      expect(
        filePref.read(),
        const ServerPickerSortOrder(
          ServerPickerSortField.manual,
          ascending: true,
        ),
      );

      filePref.write(
        const ServerPickerSortOrder(
          ServerPickerSortField.name,
          ascending: false,
        ),
      );
      expect(notifications, greaterThanOrEqualTo(1));
      expect(Stores.setting.filePageSortBy.fetch(), ServerPickerSortField.name);
      expect(Stores.setting.filePageSortAsc.fetch(), isFalse);
      expect(sshPref.read().field, ServerPickerSortField.manual);
      expect(rdPref.read().field, ServerPickerSortField.manual);

      // Corrupt or future-version stored values fall back cleanly to manual.
      Stores.setting.set(
        'filePageSortBy',
        'future_field',
        updateLastUpdateTsOnSet: false,
      );
      expect(filePref.read().field, ServerPickerSortField.manual);

      // Non-string values (e.g. unexpected sync payloads) normalize via fromObj.
      Stores.setting.set('filePageSortBy', 99, updateLastUpdateTsOnSet: false);
      expect(
        Stores.setting.filePageSortBy.fetch(),
        ServerPickerSortField.manual,
      );
      expect(filePref.read().field, ServerPickerSortField.manual);
    });
  });
}
