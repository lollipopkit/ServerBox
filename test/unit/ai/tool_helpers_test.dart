import 'dart:async';

import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/ai/tool_helpers.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/view/agent/tools.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

class _FakeServersNotifier extends ServersNotifier {
  _FakeServersNotifier(this._servers);
  final Map<String, Spi> _servers;

  @override
  ServersState build() => ServersState(
    servers: _servers,
    serverOrder: _servers.keys.toList(),
  );
}

void main() {
  setUp(() async {
    await openTestDb();
    addTearDown(closeTestDb);
    AppContainer.reset();
    addTearDown(AppContainer.reset);
  });

  test('sanitizeDisplayLabel strips control and BiDi characters', () {
    const raw = 'prod\u202E\u0007\n\t\u0085\u2066web';
    expect(sanitizeDisplayLabel(raw), 'prod web');
    expect(AgentTools.sanitizeDisplayLabel(raw), 'prod web');
  });

  test('serverDisplayName resolves local device, unique, duplicate, and fallback names', () {
    final container = ProviderContainer(
      overrides: [
        serversProvider.overrideWith(
          () => _FakeServersNotifier({
            'a1': seedSshServer(id: 'a1', name: 'prod', host: '10.0.0.1'),
            'b1': seedSshServer(id: 'b1', name: 'dup', host: '10.0.0.2'),
            'b2': seedSshServer(id: 'b2', name: 'dup', host: '10.0.0.3'),
            'ctrl': seedSshServer(id: 'ctrl', name: '\u202E\u0000', host: '10.0.0.4'),
          }),
        ),
      ],
    );
    final unbind = AppContainer.bind(container);
    addTearDown(() {
      unbind();
      container.dispose();
    });

    expect(serverDisplayName(LocalDevice.id), l10n.agentThisDevice);
    expect(serverDisplayName('a1'), 'prod');
    expect(serverDisplayName('b1'), 'dup (b1)');
    expect(serverDisplayName('ctrl'), 'ctrl');
    expect(serverDisplayName('unknown'), 'unknown');
    expect(AgentTools.serverDisplayName('b2'), 'dup (b2)');
  });

  test('cancellable races task completion against cancel token', () async {
    final token = LlmCancelToken();
    final pending = Completer<int>();
    final call = cancellable(token, () => pending.future);
    token.cancel();
    await expectLater(call, throwsA(isA<LlmException>()));
    pending.completeError(StateError('late'));
    await pumpEventQueue();
  });
}
