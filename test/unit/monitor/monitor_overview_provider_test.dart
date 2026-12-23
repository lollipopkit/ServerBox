/// The Monitor tab's per-agent provider over an agent that offers only what
/// is read when asked (`audit`, `live`): nothing to poll, so nothing is set
/// before the provider has a state.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/provider/server/monitor_overview.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

class _Server extends ServerNotifier {
  _Server([this._version = '0.4.0']);
  final String _version;

  @override
  ServerState build(String id) => ServerState(
    spi: Stores.server.fetch().firstWhere((s) => s.id == id),
    status: InitStatus.status,
    conn: ServerConn.finished,
    agentVersion: _version,
    agentCapabilities: MonitorCapabilities(
      access: MonitorAccess.granted,
      features: const {'audit', 'live'},
      version: _version,
    ),
  );

  void setVersion(String next) {
    state = state.copyWith(
      agentVersion: next,
      agentCapabilities: MonitorCapabilities(
        access: MonitorAccess.granted,
        features: const {'audit', 'live'},
        version: next,
      ),
    );
  }
}

void main() {
  setUp(() async {
    await openTestDb();
  });

  tearDown(() async {
    await getIt.reset();
    await closeTestDb();
  });

  test('an agent with nothing to poll is built without a read', () async {
    seedMonitorServer(
      id: 'a',
      name: 'box',
      // Nothing listens: a read would fail, and none is made.
      url: 'http://127.0.0.1:9',
      pwd: 'pw',
    );
    final container = ProviderContainer(overrides: [serverProvider.overrideWith2((_) => _Server())]);
    addTearDown(container.dispose);

    final state = container.read(monitorOverviewProvider('a'));
    expect(state.features, {'audit', 'live'});
    await container.read(monitorOverviewProvider('a').notifier).refresh();
    await Future<void>.delayed(Duration.zero);
    expect(container.read(monitorOverviewProvider('a')).error, isNull);
  });

  test('rebuilds when reported agent version changes', () {
    seedMonitorServer(
      id: 'b',
      name: 'box-b',
      url: 'http://127.0.0.1:9',
      pwd: 'pw',
    );
    final server = _Server('0.4.0');
    final container = ProviderContainer(overrides: [serverProvider('b').overrideWith(() => server)]);
    addTearDown(container.dispose);

    var emissions = 0;
    container.listen(monitorOverviewProvider('b'), (_, _) => emissions++);
    final initial = container.read(monitorOverviewProvider('b'));
    expect(initial.features, {'audit', 'live'});

    server.setVersion('0.5.1');
    container.read(monitorOverviewProvider('b'));
    expect(emissions, 1);
  });
}
