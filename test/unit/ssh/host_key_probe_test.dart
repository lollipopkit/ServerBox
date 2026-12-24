import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/ssh/host_key_probe.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/res/default.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

void main() {
  setUpAll(initRustLibForTest);
  setUp(openTestDb);
  tearDown(closeTestDb);

  test('a node whose hop is still pending is not probed around it', () async {
    // Something answers where the node points, so a probe going direct would
    // reach it.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    var connections = 0;
    server.listen((s) {
      connections++;
      s.destroy();
    });
    Stores.credential.put(
      const route.SshCredential(id: 'probe-cred', name: 'probe', user: 'root'),
    );
    final node = SshNode(
      id: 'pending-hop',
      name: 'pending-hop',
      host: '127.0.0.1',
      port: server.port,
      credentialId: 'probe-cred',
    );
    Stores.node.put(node);
    PendingRefs.setNodeVia(Stores.node.db, node.id, 'not-here-yet');

    expect(await probeHostKey(node), isNull);
    expect(connections, 0);
  });

  test('RouteDialService.resolveTimeout respects SettingStore.timeout and fallbacks', () {
    Stores.setting.timeout.put(22);
    expect(RouteDialService.resolveTimeout(), const Duration(seconds: 22));
    expect(
      RouteDialService.resolveTimeout(const Duration(seconds: 9)),
      const Duration(seconds: 9),
    );

    Stores.setting.timeout.put(0);
    expect(RouteDialService.resolveTimeout(), kConnectTimeout);

    Stores.setting.timeout.remove();
    expect(RouteDialService.resolveTimeout(), kConnectTimeout);
  });

  test('the timeout defaults to 60s, stored only once chosen', () {
    expect(RouteDialService.resolveTimeout(), const Duration(seconds: 60));
    expect(Stores.setting.get<int>('timeOut'), isNull);

    Stores.setting.timeout.put(5);
    expect(RouteDialService.resolveTimeout(), const Duration(seconds: 5));
  });
}
