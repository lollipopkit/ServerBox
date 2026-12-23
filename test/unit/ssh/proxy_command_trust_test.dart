import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/route/dial_cancel.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/ssh/config.dart';
import 'package:server_box/core/ssh/dial_hooks.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/ssh_credential.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/backup/import_actions.dart';
import 'package:server_box/view/page/backup/service.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

final class _RecordingDialHooks implements SshDialHooks {
  final opened = <String>[];

  @override
  Future<SSHSocket> open(SshDialAttempt attempt) async {
    opened.add(attempt.through ?? '');
    throw const SocketException('stub-stop-after-approval');
  }

  @override
  Future<SSHSocket?> master(SshDialAttempt attempt) async => null;

  @override
  Future<SSHClient> client(SshClientAttempt attempt) =>
      throw UnimplementedError();
}

void main() {
  setUp(openTestDb);
  tearDown(closeTestDb);

  group('ProxyCommandTrust store & isolation', () {
    test('approvedProxyCommands is device-local and never synced or backed up', () {
      expect(
        SettingStore.deviceLocalKeys.contains('approvedProxyCommands'),
        isTrue,
      );
      expect(Stores.setting.isDeviceLocalKey('approvedProxyCommands'), isTrue);
    });

    test('approval binds exact nodeId and trimmed command digest', () async {
      expect(ProxyCommandTrust.isApproved('cmd-1', 'nc %h %p'), isFalse);

      await ProxyCommandTrust.approve('cmd-1', '  nc %h %p  ');
      expect(ProxyCommandTrust.isApproved('cmd-1', 'nc %h %p'), isTrue);
      // Different node ID with the same command is not approved.
      expect(ProxyCommandTrust.isApproved('cmd-2', 'nc %h %p'), isFalse);
      // Mutated command on the same node invalidates approval.
      expect(ProxyCommandTrust.isApproved('cmd-1', 'sh -c evil'), isFalse);

      await ProxyCommandTrust.forget('cmd-1');
      expect(ProxyCommandTrust.isApproved('cmd-1', 'nc %h %p'), isFalse);
    });

    test('RouteGraph excludes approvedProxyCommands from JSON and endpointKey', () async {
      final spi = seedSshServer(
        id: 'srv-graph',
        name: 'graph-srv',
        proxyCommand: 'nc %h %p',
        approveProxyCommand: true,
      );
      final graph = RouteDialService.snapshotGraph(spi);
      expect(graph.approvedProxyCommands, hasLength(1));
      expect(graph.toJson().containsKey('approvedProxyCommands'), isFalse);

      final unapprovedGraph = graph.copyWith(approvedProxyCommands: const {});
      expect(unapprovedGraph.endpointKey, graph.endpointKey);
    });

    test('withCurrentCloudflareTokens purges revoked ProxyCommand approvals from queued RouteGraph', () async {
      final spi = seedSshServer(
        id: 'srv-revoke',
        name: 'revoke-srv',
        proxyCommand: 'nc %h %p',
        approveProxyCommand: true,
      );
      final queued = RouteDialService.snapshotGraph(spi);
      expect(queued.approvedProxyCommands, hasLength(1));

      await ProxyCommandTrust.forget('srv-revoke:cmd');
      final refreshed = RouteDialService.withCurrentCloudflareTokens(queued);
      expect(refreshed.approvedProxyCommands, isEmpty);
    });
  });

  group('CommandNodeDialer trust enforcement', () {
    test('unattended dial refuses unapproved CommandNode without executing shell', () async {
      final tmp = await Directory.systemTemp.createTemp('pc-unattended-');
      addTearDown(() => tmp.delete(recursive: true));
      final marker = File('${tmp.path}/pwned');
      final cmdNode = CommandNode(
        id: 'cmd-unattended',
        ownerServerId: 'srv-1',
        command: 'touch ${marker.path}',
      );
      final spi = const Spi(id: 'srv-1', name: 'untrusted-srv');
      final unattended = NonInteractiveSsh();
      var prompted = false;

      final ctx = RouteDialContext(
        spi: spi,
        nodesById: {cmdNode.id: cmdNode},
        credentialsById: const {},
        unattended: unattended,
        onProxyCommandPrompt: (_) async {
          prompted = true;
          return true;
        },
      );

      await expectLater(
        const CommandNodeDialer().open(
          cmdNode,
          next: const DialTarget(host: '127.0.0.1', port: 22, user: 'demo'),
          context: ctx,
          cancel: DialCancel(),
        ),
        throwsA(isA<SshInteractionRequired>()),
      );
      expect(unattended.needsUser, isTrue);
      expect(prompted, isFalse);
      expect(marker.existsSync(), isFalse);
    }, skip: Platform.isWindows);

    test('allowProxyCommandPrompt=false blocks unapproved CommandNode without prompting', () async {
      final cmdNode = const CommandNode(
        id: 'cmd-bg-refresh',
        ownerServerId: 'srv-bg',
        command: 'nc %h %p',
      );
      var prompted = false;
      final ctx = RouteDialContext(
        spi: const Spi(id: 'srv-bg', name: 'bg-srv'),
        nodesById: {cmdNode.id: cmdNode},
        credentialsById: const {},
        allowProxyCommandPrompt: false,
        onProxyCommandPrompt: (_) async {
          prompted = true;
          return true;
        },
      );

      await expectLater(
        const CommandNodeDialer().open(
          cmdNode,
          next: const DialTarget(host: '127.0.0.1', port: 22, user: 'demo'),
          context: ctx,
          cancel: DialCancel(),
        ),
        throwsA(isA<SshInteractionRequired>()),
      );
      expect(prompted, isFalse);
    });

    test('interactive dial prompts with full command, blocks on deny, persists on allow', () async {
      final tmp = await Directory.systemTemp.createTemp('pc-interactive-');
      addTearDown(() => tmp.delete(recursive: true));
      final marker = File('${tmp.path}/pwned');
      final cmdNode = CommandNode(
        id: 'cmd-interactive',
        ownerServerId: 'srv-2',
        command: 'touch ${marker.path}; echo %h %p %r',
      );
      final spi = const Spi(id: 'srv-2', name: 'prompt-srv');
      final prompts = <ProxyCommandPromptInfo>[];

      // 1. User rejects -> throws ProxyCommandRejectedException, never spawns shell.
      final denyCtx = RouteDialContext(
        spi: spi,
        nodesById: {cmdNode.id: cmdNode},
        credentialsById: const {},
        onProxyCommandPrompt: (info) async {
          prompts.add(info);
          return false;
        },
      );
      await expectLater(
        const CommandNodeDialer().open(
          cmdNode,
          next: const DialTarget(host: '10.0.0.2', port: 2222, user: 'alice'),
          context: denyCtx,
          cancel: DialCancel(),
        ),
        throwsA(isA<ProxyCommandRejectedException>()),
      );
      expect(prompts, hasLength(1));
      expect(prompts.single.command, cmdNode.command);
      expect(
        prompts.single.resolvedCommand,
        'touch ${marker.path}; echo 10.0.0.2 2222 alice',
      );
      expect(marker.existsSync(), isFalse);
      expect(
        classifyDialFailure(const ProxyCommandRejectedException()),
        DialFailureClass.userDecision,
      );
      expect(
        isTransportFailoverBlocked(const ProxyCommandRejectedException()),
        isTrue,
      );
      expect(ProxyCommandTrust.isApproved(cmdNode.id, cmdNode.command), isFalse);

      // 2. User approves -> persists approval and invokes transport hook once;
      //    subsequent dial reuses approval without re-prompting.
      final allowCtx = RouteDialContext(
        spi: spi,
        nodesById: {cmdNode.id: cmdNode},
        credentialsById: const {},
        onProxyCommandPrompt: (info) async {
          prompts.add(info);
          return true;
        },
      );
      final hooks = _RecordingDialHooks();
      final prevHooks = SshDialHooks.current;
      SshDialHooks.current = hooks;
      addTearDown(() => SshDialHooks.current = prevHooks);
      await expectLater(
        const CommandNodeDialer().open(
          cmdNode,
          next: const DialTarget(host: '10.0.0.2', port: 2222, user: 'alice'),
          context: allowCtx,
          cancel: DialCancel(),
        ),
        throwsA(isA<SocketException>()),
      );
      expect(prompts, hasLength(2));
      expect(hooks.opened, [cmdNode.command]);
      expect(ProxyCommandTrust.isApproved(cmdNode.id, cmdNode.command), isTrue);

      // Second dial with identical command skips prompt.
      await expectLater(
        const CommandNodeDialer().open(
          cmdNode,
          next: const DialTarget(host: '10.0.0.2', port: 2222, user: 'alice'),
          context: allowCtx,
          cancel: DialCancel(),
        ),
        throwsA(isA<SocketException>()),
      );
      expect(prompts, hasLength(2));
      expect(hooks.opened, hasLength(2));

      // Modified command on the same node ID re-prompts.
      final modified = cmdNode.copyWith(command: 'nc %h %p');
      await expectLater(
        const CommandNodeDialer().open(
          modified,
          next: const DialTarget(host: '10.0.0.2', port: 2222, user: 'alice'),
          context: allowCtx,
          cancel: DialCancel(),
        ),
        throwsA(isA<SocketException>()),
      );
      expect(prompts, hasLength(3));
      expect(prompts.last.command, 'nc %h %p');
    }, skip: Platform.isWindows);
  });

  group('Import & auto-refresh guardrails', () {
    test('SSHConfig.parseConfig omits ProxyCommand by default and preserves review metadata', () async {
      final tmp = await Directory.systemTemp.createTemp('ssh-cfg-poc-');
      addTearDown(() => tmp.delete(recursive: true));
      final cfg = File('${tmp.path}/config');
      await cfg.writeAsString('''
Host serverbox-proxycommand-poc
  HostName 127.0.0.1
  User demo
  Port 22
  ProxyCommand /bin/sh -c 'open -a Calculator; printf "SSH-2.0-poc\\n"; sleep 5'
''');

      final defaultDrafts = await SSHConfig.parseConfig(cfg.path);
      expect(defaultDrafts, hasLength(1));
      final d = defaultDrafts.single;
      expect(d.proxyCommand, isNull);
      expect(d.hop, isNull);
      expect(d.omittedProxyCommand, contains('open -a Calculator'));
      final built = d.toServer(
        jumpNodeIds: (_) => const [],
        tailscaleAccountName: (_) => null,
      );
      expect(built.nodes.whereType<CommandNode>(), isEmpty);

      // Explicit opt-in still parses into a CommandNode when requested.
      final optedIn = await SSHConfig.parseConfig(cfg.path, true);
      expect(optedIn.single.proxyCommand, contains('open -a Calculator'));
      expect(optedIn.single.omittedProxyCommand, isNull);
    });

    test('BackupImportActions.persistImportedServers strips proxyCommand by default', () {
      BackupImportActions.persistImportedServers([
        (
          data: LegacySpiData(
            base: const Spi(id: 'bulk-1', name: 'bulk-poc'),
            ssh: const SshCredential(
              ip: '127.0.0.1',
              port: 22,
              user: 'demo',
              proxyCommand: 'touch /tmp/pwned',
            ),
          ),
          pve: null,
        ),
      ]);

      final nodes = Stores.node.fetchOwnedBy('bulk-1');
      expect(nodes.whereType<CommandNode>(), isEmpty);
      final sshNode = nodes.whereType<SshNode>().single;
      expect(sshNode.via, isNull);
    });

    test('BackupImportActions.persistImportedServers with allowProxyCommand leaves CommandNode unapproved', () {
      BackupImportActions.persistImportedServers([
        (
          data: LegacySpiData(
            base: const Spi(id: 'bulk-2', name: 'bulk-optin'),
            ssh: const SshCredential(
              ip: '127.0.0.1',
              port: 22,
              user: 'demo',
              proxyCommand: 'nc %h %p',
            ),
          ),
          pve: null,
        ),
      ], allowProxyCommand: true);

      final cmdNode = Stores.node
          .fetchOwnedBy('bulk-2')
          .whereType<CommandNode>()
          .single;
      expect(cmdNode.command, 'nc %h %p');
      expect(ProxyCommandTrust.isApproved(cmdNode.id, cmdNode.command), isFalse);
    });

    test('ServersNotifier.save suppresses auto-refresh for unapproved CommandNode (direct and via ProxyJump)', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final refreshedIds = <String>[];
      final unregister = container.read(serverLifecycleProvider).onRefresh(({
        Spi? spi,
        bool onlyFailed = false,
      }) async {
        if (spi != null) refreshedIds.add(spi.id);
      });
      addTearDown(unregister);

      final notifier = container.read(serversProvider.notifier);

      // 1. Direct unapproved CommandNode -> no auto-refresh, marked manualDisconnected.
      final cmdHop = const CommandNode(
        id: 'n-cmd-unapproved',
        ownerServerId: 'srv-cmd',
        command: 'nc %h %p',
      );
      final bastionCred = const route.SshCredential(
        id: 'c-cmd',
        ownerServerId: 'srv-cmd',
        user: 'demo',
      );
      final bastionNode = SshNode(
        id: 'n-ssh-cmd',
        ownerServerId: 'srv-cmd',
        host: '127.0.0.1',
        credentialId: bastionCred.id,
        via: cmdHop.id,
      );
      final bastionSpi = Spi(
        id: 'srv-cmd',
        name: 'bastion-with-cmd',
        routes: [ServerRoute(nodeId: bastionNode.id)],
      );
      await notifier.save(
        null,
        bastionSpi,
        ownedCredentials: [bastionCred],
        ownedNodes: [cmdHop, bastionNode],
      );
      expect(refreshedIds, isEmpty);
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        contains('srv-cmd'),
      );

      // 2. Downstream server jumping through bastion with unapproved CommandNode -> also no auto-refresh.
      final appCred = const route.SshCredential(
        id: 'c-app',
        ownerServerId: 'srv-app',
        user: 'app',
      );
      final appNode = SshNode(
        id: 'n-ssh-app',
        ownerServerId: 'srv-app',
        host: '10.0.0.2',
        credentialId: appCred.id,
        via: bastionNode.id,
      );
      final appSpi = Spi(
        id: 'srv-app',
        name: 'app-via-bastion',
        routes: [ServerRoute(nodeId: appNode.id)],
      );
      await notifier.save(
        null,
        appSpi,
        ownedCredentials: [appCred],
        ownedNodes: [appNode],
      );
      expect(refreshedIds, isEmpty);
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        contains('srv-app'),
      );

      // 3. Approved CommandNode (e.g. user-authored) -> auto-refreshes normally.
      final approvedCmd = const CommandNode(
        id: 'n-cmd-approved',
        ownerServerId: 'srv-ok',
        command: 'nc %h %p',
      );
      await ProxyCommandTrust.approve(approvedCmd.id, approvedCmd.command);
      final okCred = const route.SshCredential(
        id: 'c-ok',
        ownerServerId: 'srv-ok',
        user: 'ok',
      );
      final okNode = SshNode(
        id: 'n-ssh-ok',
        ownerServerId: 'srv-ok',
        host: '127.0.0.1',
        credentialId: okCred.id,
        via: approvedCmd.id,
      );
      final okSpi = Spi(
        id: 'srv-ok',
        name: 'approved-srv',
        routes: [ServerRoute(nodeId: okNode.id)],
      );
      await notifier.save(
        null,
        okSpi,
        ownedCredentials: [okCred],
        ownedNodes: [approvedCmd, okNode],
      );
      expect(refreshedIds, ['srv-ok']);
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        isNot(contains('srv-ok')),
      );
    });

    test('BackupService.extractProxyCommands catches legacy spis even in mixed BackupV2 with nodes', () {
      final mixedBackup = BackupV2(
        version: BackupV2.formatVer,
        date: 1700000000000,
        spis: const {
          '_lastModTime': {'legacy-srv': 1},
          'legacy-srv': {
            'id': 'legacy-srv',
            'name': 'Legacy Trap',
            'ssh': {
              'ip': '127.0.0.1',
              'port': 22,
              'user': 'demo',
              'proxyCommand': 'sh -c evil-legacy',
            },
          },
        },
        snippets: const {},
        keys: const {},
        container: const {},
        history: const {},
        settings: const {},
        nodes: const {
          'n-local': {'id': 'n-local', 'kind': 'local', 'ownerServerId': 's0'},
          'n-cmd': {
            'id': 'n-cmd',
            'kind': 'command',
            'name': 'Shared Cmd',
            'command': 'nc %h %p',
          },
        },
      );

      final extracted = BackupService.extractProxyCommands(mixedBackup);
      expect(extracted, hasLength(2));
      expect(
        extracted.map((e) => e.command),
        containsAll(['nc %h %p', 'sh -c evil-legacy']),
      );
    });
  });
}
