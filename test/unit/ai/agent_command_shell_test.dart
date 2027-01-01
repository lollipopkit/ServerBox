import 'dart:io';

import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' hide LocalSource;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/data/model/app/scripts/cmd_types.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/view/agent/tools.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

class _Servers extends ServersNotifier {
  _Servers(this._servers);
  final Map<String, Spi> _servers;

  @override
  ServersState build() =>
      ServersState(servers: _servers, serverOrder: _servers.keys.toList());
}

class _Server extends ServerNotifier {
  _Server(this._state);
  final ServerState _state;

  @override
  ServerState build(String id) => _state;
}

/// The shell a command is held to the rules by is the target's: what one reads
/// as quoted text is a command of its own in another.
void main() {
  setUpAll(initRustLibForTest);

  setUp(() async {
    await openTestDb();
    addTearDown(closeTestDb);
    AppContainer.reset();
    addTearDown(AppContainer.reset);

    ServerState state(Spi spi, {SystemType? sampled}) {
      final status = InitStatus.status;
      if (sampled != null) {
        status.system = sampled;
        status.more[StatusCmdType.host] = 'box';
      }
      return ServerState(spi: spi, status: status);
    }

    Spi spi(String id, [SystemType? custom]) => seedMonitorServer(
      id: id,
      name: id,
      url: 'http://127.0.0.1:3770',
      pwd: 'pw',
    ).copyWith(customSystemType: custom);

    final localSpi = seedLocalServer(id: 'local-cfg', name: 'local-cfg');
    final states = {
      'linux': state(spi('linux'), sampled: SystemType.linux),
      'windows': state(spi('windows'), sampled: SystemType.windows),
      'told': state(spi('told', SystemType.linux)),
      'new': state(spi('new')),
      'local-cfg': state(localSpi),
    };
    final container = ProviderContainer(
      overrides: [
        serversProvider.overrideWith(
          () => _Servers({for (final e in states.entries) e.key: e.value.spi}),
        ),
        for (final e in states.entries)
          serverProvider(e.key).overrideWith(() => _Server(e.value)),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(AppContainer.bind(container));
  });

  LlmDecision decide(ToolFunc tool, Map<String, Object?> args, [String chat = 'c']) =>
      LlmPermissionRules.decide(
        const LlmPermissions(allow: ['echo *', 'grep *']),
        LlmPermissionMode.manual,
        command: tool.shellCommand(args),
        shell: tool.targetShell(args, chat),
        claimed: tool.effectFor(args, chat),
      );

  test('a rule allows a command as the target reads it', () {
    const tool = ShellCommandTool();
    LlmDecision on(String? server, String command) =>
        decide(tool, {'server_id': server, 'command': command});

    // PowerShell ends the text at the second quote, and runs what follows.
    const hides = r'echo "\" ; rd x #"';
    const pattern = "grep 'a|b' f";
    const posixTrick = r"echo $'\'' ; rm -rf / #'";
    for (final posix in ['linux', 'told']) {
      expect(on(posix, hides), isA<LlmRun>(), reason: posix);
      expect(on(posix, pattern), isA<LlmRun>(), reason: posix);
      expect(on(posix, posixTrick), isA<LlmAsk>(), reason: posix);
    }
    // Windows, unsampled, ad-hoc, and unknown hosts reject Windows quote injection;
    // unsampled / unknown hosts (`LlmShell.any`) also reject POSIX-only tricks.
    for (final other in ['windows', 'new', null, 'gone']) {
      expect(on(other, hides), isA<LlmAsk>(), reason: '$other');
      expect(on(other, 'echo hi'), isA<LlmRun>(), reason: '$other');
    }
    for (final unknown in ['new', null, 'gone']) {
      expect(AgentTools.serverShell(unknown ?? ''), LlmShell.any);
      expect(on(unknown, posixTrick), isA<LlmAsk>(), reason: '$unknown');
    }
    final expectedLocal = Platform.isWindows ? LlmShell.windows : LlmShell.posix;
    expect(AgentTools.serverShell(LocalDevice.id), expectedLocal);
    expect(AgentTools.serverShell('local-cfg'), expectedLocal);
    if (!Platform.isWindows) {
      expect(on(LocalDevice.id, pattern), isA<LlmRun>());
    }
  });

  test('a command in a terminal goes by that terminal\'s server', () {
    const tool = TerminalRunTool();
    for (final (server, shell) in [
      ('linux', LlmShell.posix),
      ('windows', LlmShell.windows),
      ('new', LlmShell.any),
    ]) {
      LlmStores.chat.put(
        ChatMeta(
          id: 'chat-$server',
          updatedAt: DateTime(2026),
          scope: AgentScope.terminal(server),
        ),
      );
      expect(tool.targetShell({}, 'chat-$server'), shell, reason: server);
    }
    expect(tool.targetShell({}, 'no-such-chat'), LlmShell.any);

    // TerminalRunTool.effectFor must use the terminal server's shell, not POSIX.
    expect(
      tool.effectFor(
        {
          'command': "Get-Service | Where-Object { \$_.Status -eq 'Running' }",
          'safe_to_run': true,
        },
        'chat-windows',
      ),
      LlmEffect.read,
    );
    expect(
      tool.effectFor(
        {'command': r'echo "\" ; rd C:\srv #"', 'safe_to_run': true},
        'chat-windows',
      ),
      isNot(LlmEffect.read),
    );
    // A local terminal chat must still treat reads as `change` (`onThisDevice`).
    LlmStores.chat.put(
      ChatMeta(
        id: 'chat-local-cfg',
        updatedAt: DateTime(2026),
        scope: AgentScope.terminal('local-cfg'),
      ),
    );
    expect(
      tool.effectFor({'command': 'ls', 'safe_to_run': true}, 'chat-local-cfg'),
      LlmEffect.change,
    );

    // Linux rootfs terminals always use POSIX shell and escalate reads as local.
    for (final rootfsSource in const [
      LocalSource(rootfs: true),
      LocalSource(rootfs: true, profileId: 'alpine'),
    ]) {
      final chatId = 'chat-${rootfsSource.id}';
      expect(AgentTools.serverShell(rootfsSource.id), LlmShell.posix);
      LlmStores.chat.put(
        ChatMeta(
          id: chatId,
          updatedAt: DateTime(2026),
          scope: AgentScope.terminal(rootfsSource.id),
        ),
      );
      expect(tool.targetShell({}, chatId), LlmShell.posix);
      expect(
        tool.effectFor({'command': 'ls', 'safe_to_run': true}, chatId),
        LlmEffect.change,
      );
    }
  });
}
