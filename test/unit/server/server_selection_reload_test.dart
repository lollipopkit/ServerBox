import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/selection.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('sbm-selection-reload-');
    Paths.doc = tempDir.path;
  });

  tearDownAll(() async => tempDir.delete(recursive: true));

  setUp(() => openTestDb(initStores: true));

  tearDown(closeTestDb);

  test('reload clears a selection whose server no longer exists', () async {
    final server = seedSshServer(
      id: 'selected-server',
      name: 'selected',
      host: '10.0.0.1',
    );
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(serversProvider);
    container.read(serverSelectionProvider.notifier).select(server.id);

    Stores.server.deleteById(server.id);
    await container.read(serversProvider.notifier).reload();

    expect(container.read(serverSelectionProvider), isNull);
  });

  test(
    'reload updates an existing child provider without reconnecting',
    () async {
      Stores.key.put(
        const PrivateKeyInfo(id: 'deleted-key', name: 'deleted-key', key: 'KEY'),
      );
      final original = seedSshServer(
        id: 'updated-server',
        name: 'before',
        host: '10.0.0.1',
        keyId: 'deleted-key',
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(serversProvider);
      expect(container.read(serverProvider(original.id)).spi.name, 'before');
      expect(
        SpiRouteQuery.primarySshCredentialOf(
          container.read(serverProvider(original.id)).spi,
        )?.keyIds,
        ['deleted-key'],
      );

      final updated = seedSshServer(
        id: 'updated-server',
        name: 'after',
        host: '10.0.0.1',
      );
      await container
          .read(serversProvider.notifier)
          .reload(refreshConnections: false);

      final afterSpi = container.read(serverProvider(original.id)).spi;
      expect(afterSpi.name, updated.name);
      expect(afterSpi.routes, updated.routes);
      expect(SpiRouteQuery.primarySshCredentialOf(afterSpi)?.keyIds, isEmpty);
      expect(
        container.read(serverProvider(original.id)).conn,
        ServerConn.disconnected,
      );
    },
  );

  test('a stale edit cannot overwrite a newer server value', () async {
    final seeded = seedSshServer(
      id: 'stale-edit-server',
      name: 'original',
      host: '10.0.0.1',
    );
    final newer = sshServerFixture(
      id: 'stale-edit-server',
      name: 'newer',
      host: '10.0.0.1',
    );
    final stale = sshServerFixture(
      id: 'stale-edit-server',
      name: 'stale',
      host: '10.0.0.1',
    );
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(serversProvider.notifier);
    final original = container.read(serversProvider).servers[seeded.id]!;

    await notifier.save(
      original,
      newer.spi,
      ownedCredentials: newer.credentials,
      ownedNodes: newer.nodes,
    );
    await expectLater(
      notifier.save(
        original,
        stale.spi,
        ownedCredentials: stale.credentials,
        ownedNodes: stale.nodes,
      ),
      throwsA(
        isA<ServerChangedConcurrently>().having(
          (error) => error.toString(),
          'toString',
          allOf(contains(libL10n.server), contains(libL10n.retry)),
        ),
      ),
    );

    expect(
      container.read(serversProvider).servers[original.id]!.name,
      'newer',
    );
    expect(
      Stores.server.fetchOneRaw(original.id)!.name,
      'newer',
    );
  });
}
