import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/hop_pool.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/ssh/config.dart';
import 'package:server_box/core/ssh/dial_hooks.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/prompt_queue.dart';
import 'package:server_box/core/transport/route_transport.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/ssh_credential.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/backup/import_actions.dart';
import 'package:server_box/view/page/backup/service.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

final class _BlockingCommandDialer implements NodeDialer {
  _BlockingCommandDialer({this.onOpen});

  final Future<RouteTransport> Function(
    CommandNode node,
    RouteDialContext context,
    DialCancel cancel,
  )?
  onOpen;

  @override
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  }) {
    if (onOpen != null) {
      return onOpen!(node as CommandNode, context, cancel);
    }
    return const CommandNodeDialer().open(
      node,
      next: next,
      context: context,
      via: via,
      cancel: cancel,
    );
  }
}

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
  TestWidgetsFlutterBinding.ensureInitialized();
  // The binding answers every request 400; some of these make real ones.
  HttpOverrides.global = null;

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
        options: RouteDialOptions(
          unattended: unattended,
          onProxyCommandPrompt: (_) async {
            prompted = true;
            return true;
          },
        ),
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
      // Says nothing of the routes after it.
      expect(unattended.needsUser, isFalse);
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
        options: RouteDialOptions(
          allowProxyCommandPrompt: false,
          onProxyCommandPrompt: (_) async {
            prompted = true;
            return true;
          },
        ),
      );

      await expectLater(
        const CommandNodeDialer().open(
          cmdNode,
          next: const DialTarget(host: '127.0.0.1', port: 22, user: 'demo'),
          context: ctx,
          cancel: DialCancel(),
        ),
        throwsA(
          isA<ProxyCommandApprovalRequiredException>()
              .having((e) => e.nodeId, 'nodeId', cmdNode.id)
              .having(
                (e) => e.commandDigest,
                'commandDigest',
                ProxyCommandTrust.digestOf(cmdNode.command),
              ),
        ),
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
        options: RouteDialOptions(
          onProxyCommandPrompt: (info) async {
            prompts.add(info);
            return false;
          },
        ),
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
        options: RouteDialOptions(
          onProxyCommandPrompt: (info) async {
            prompts.add(info);
            return true;
          },
        ),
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
            ssh: const LegacySshCredential(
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
            ssh: const LegacySshCredential(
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
        bool approveCommands = true,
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
        routes: OwnedRouteCommit(
          credentials: [bastionCred],
          nodes: [cmdHop, bastionNode],
        ),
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
        routes: OwnedRouteCommit(
          credentials: [appCred],
          nodes: [appNode],
        ),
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
        routes: OwnedRouteCommit(
          credentials: [okCred],
          nodes: [approvedCmd, okNode],
        ),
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

  group('HopPool prompt-policy isolation & approval-parking lifecycle', () {
    test('HopPoolKey & declinesProxyCommandPromptFor split non-prompting flights from prompting ones', () async {
      final cmdHop = const CommandNode(
        id: 'hop-cmd-1',
        name: 'Shared Cmd',
        command: 'nc %h %p',
      );
      final sshHop = const SshNode(
        id: 'hop-ssh-1',
        name: 'Bastion',
        host: '10.0.0.1',
        credentialId: 'cred-1',
        via: 'hop-cmd-1',
      );
      final cred = const route.SshCredential(
        id: 'cred-1',
        name: 'Bastion Cred',
        user: 'demo',
      );
      final nodes = <String, Node>{cmdHop.id: cmdHop, sshHop.id: sshHop};
      final creds = <String, route.Credential>{cred.id: cred};

      final bgCtx = RouteDialContext(
        spi: const Spi(id: 's1', name: 's1'),
        nodesById: nodes,
        credentialsById: creds,
        options: const RouteDialOptions(allowProxyCommandPrompt: false),
      );
      final fgCtx = RouteDialContext(
        spi: const Spi(id: 's1', name: 's1'),
        nodesById: nodes,
        credentialsById: creds,
        options: const RouteDialOptions(allowProxyCommandPrompt: true),
      );

      expect(bgCtx.declinesProxyCommandPromptFor(sshHop), isTrue);
      expect(fgCtx.declinesProxyCommandPromptFor(sshHop), isFalse);

      final bgKey = HopPoolKey.forNode(
        sshHop,
        nodesById: nodes,
        credentialsById: creds,
        tailscaleAccountsById: const {},
        noProxyCommandPrompt: bgCtx.declinesProxyCommandPromptFor(sshHop),
      );
      final fgKey = HopPoolKey.forNode(
        sshHop,
        nodesById: nodes,
        credentialsById: creds,
        tailscaleAccountsById: const {},
        noProxyCommandPrompt: fgCtx.declinesProxyCommandPromptFor(sshHop),
      );
      expect(bgKey.configDigest, fgKey.configDigest);
      expect(bgKey, isNot(fgKey));
      expect(bgKey.partition, 'no-proxy-cmd');
      expect(fgKey.partition, isEmpty);

      // Once approved, background and interactive collapse back to the same key.
      await ProxyCommandTrust.approve(cmdHop.id, cmdHop.command);
      expect(bgCtx.declinesProxyCommandPromptFor(sshHop), isFalse);
      final bgKeyApproved = HopPoolKey.forNode(
        sshHop,
        nodesById: nodes,
        credentialsById: creds,
        tailscaleAccountsById: const {},
        noProxyCommandPrompt: bgCtx.declinesProxyCommandPromptFor(sshHop),
      );
      expect(bgKeyApproved, fgKey);
    });

    test('interactive acquireMonitor does not join pending background non-prompting flight', () async {
      await RouteDialService.resetPoolsForTesting();
      addTearDown(RouteDialService.resetPoolsForTesting);

      final cmdHop = const CommandNode(
        id: 'mon-cmd-hop',
        ownerServerId: 'srv-mon-flight',
        command: 'nc %h %p',
      );
      final sshHopCred = const route.SshCredential(
        id: 'mon-ssh-cred',
        ownerServerId: 'srv-mon-flight',
        user: 'demo',
      );
      final sshHop = const SshNode(
        id: 'mon-ssh-hop',
        ownerServerId: 'srv-mon-flight',
        host: '127.0.0.1',
        credentialId: 'mon-ssh-cred',
        via: 'mon-cmd-hop',
      );
      final monCred = const route.MonitorCredential(
        id: 'mon-cred',
        ownerServerId: 'srv-mon-flight',
        pwd: 'secret',
      );
      final monNode = MonitorNode(
        id: 'mon-node',
        ownerServerId: 'srv-mon-flight',
        url: Uri.parse('https://127.0.0.1:3770'),
        credentialId: monCred.id,
        via: sshHop.id,
      );
      final spi = Spi(
        id: 'srv-mon-flight',
        name: 'mon-flight',
        routes: [ServerRoute(nodeId: monNode.id)],
      );
      Stores.server.saveWithOwned(
        spi,
        commit: OwnedRouteCommit(
          credentials: [sshHopCred, monCred],
          nodes: [cmdHop, sshHop, monNode],
        ),
      );

      final bgStarted = Completer<void>();
      final releaseBg = Completer<void>();
      final seenPolicies = <bool>[];
      final dialers = NodeDialerRegistry(
        command: _BlockingCommandDialer(
          onOpen: (node, ctx, cancel) async {
            seenPolicies.add(ctx.allowsInteractiveProxyCommandPrompt);
            if (!ctx.allowsInteractiveProxyCommandPrompt) {
              if (!bgStarted.isCompleted) bgStarted.complete();
              await releaseBg.future;
              throw ProxyCommandApprovalRequiredException(
                node.id,
                ProxyCommandTrust.digestOf(node.command),
              );
            }
            throw const ProxyCommandRejectedException();
          },
        ),
      );

      final bgFuture = RouteDialService.acquireMonitor(
        spi,
        options: RouteDialOptions(
          allowProxyCommandPrompt: false,
          dialers: dialers,
        ),
      );
      await bgStarted.future;

      // Interactive acquire starts concurrently while background dial is pending:
      // must NOT join the background flight and must run with prompting enabled.
      await expectLater(
        RouteDialService.acquireMonitor(
          spi,
          options: RouteDialOptions(
            allowProxyCommandPrompt: true,
            dialers: dialers,
          ),
        ),
        throwsA(isA<ProxyCommandRejectedException>()),
      );
      expect(seenPolicies, [false, true]);

      releaseBg.complete();
      await expectLater(
        bgFuture,
        throwsA(isA<ProxyCommandApprovalRequiredException>()),
      );
    });

    group('an unapproved command beside another way in', () {
      late ProviderContainer container;
      late _RecordingDialHooks hooks;
      late Map<String, bool> refreshed;

      setUp(() {
        container = ProviderContainer();
        addTearDown(container.dispose);
        refreshed = {};
        addTearDown(
          container.read(serverLifecycleProvider).onRefresh(({
            Spi? spi,
            bool onlyFailed = false,
            bool approveCommands = true,
          }) async {
            if (spi != null) refreshed[spi.id] = approveCommands;
          }),
        );
        hooks = _RecordingDialHooks();
        final previous = SshDialHooks.current;
        SshDialHooks.current = hooks;
        addTearDown(() => SshDialHooks.current = previous);
      });

      /// A server reached through a command first, then as [direct] says.
      Future<Spi> save({required bool direct}) async {
        const cred = route.SshCredential(
          id: 'c-x',
          ownerServerId: 'x',
          user: 'demo',
        );
        const cmd = CommandNode(
          id: 'cmd-x',
          ownerServerId: 'x',
          command: 'nc %h %p',
        );
        const proxied = SshNode(
          id: 'proxied-x',
          ownerServerId: 'x',
          host: '10.0.0.2',
          credentialId: 'c-x',
          via: 'cmd-x',
        );
        const plain = SshNode(
          id: 'plain-x',
          ownerServerId: 'x',
          host: '10.0.0.1',
          credentialId: 'c-x',
        );
        final spi = Spi(
          id: 'x',
          name: 'x',
          routes: [
            const ServerRoute(nodeId: 'proxied-x'),
            if (direct) const ServerRoute(nodeId: 'plain-x'),
          ],
          dialMode: DialMode.sequential,
        );
        await container.read(serversProvider.notifier).save(
          null,
          spi,
          routes: OwnedRouteCommit(
            credentials: [cred],
            nodes: [cmd, proxied, if (direct) plain],
          ),
        );
        return spi;
      }

      bool parked() =>
          container.read(serversProvider).manualDisconnectedIds.contains('x');

      test('is polled over that one, never asking', () async {
        final spi = await save(direct: true);
        expect(parked(), isFalse);
        expect(refreshed, {'x': false});

        // What failed is the way that was tried: polling goes on, where an
        // approval nobody gave would end it.
        await expectLater(
          RouteDialService.dialSsh(
            spi,
            options: const RouteDialOptions(allowProxyCommandPrompt: false),
          ),
          throwsA(isNot(isA<SshInteractionRequired>())),
        );
        expect(hooks.opened, ['']);
        hooks.opened.clear();
        final unattended = NonInteractiveSsh();
        await expectLater(
          RouteDialService.dialSsh(
            spi,
            options: RouteDialOptions(unattended: unattended),
          ),
          throwsA(isNot(isA<SshInteractionRequired>())),
        );
        expect(hooks.opened, ['']);
        expect(unattended.needsUser, isFalse);
      });

      test('waits when there is no other', () async {
        final spi = await save(direct: false);
        expect(parked(), isTrue);
        expect(refreshed, isEmpty);
        await expectLater(
          RouteDialService.dialSsh(
            spi,
            options: const RouteDialOptions(allowProxyCommandPrompt: false),
          ),
          throwsA(isA<ProxyCommandApprovalRequiredException>()),
        );
        expect(hooks.opened, isEmpty);
      });

      test('a refresh after an edit may ask, but not to approve it', () async {
        final spi = await save(direct: false);
        var asked = 0;
        final sheet = ProxyCommandSheet.show;
        addTearDown(() => ProxyCommandSheet.show = sheet);
        ProxyCommandSheet.show = (_, _) async {
          asked++;
          return false;
        };
        final notifier = container.read(serverProvider(spi.id).notifier);

        // It shows it is connecting, and waits for the frame that does.
        Future<void> refresh({required bool approveCommands}) {
          final done = notifier.refresh(
            interactive: true,
            approveCommands: approveCommands,
          );
          SchedulerBinding.instance.handleBeginFrame(Duration.zero);
          SchedulerBinding.instance.handleDrawFrame();
          return done;
        }

        await refresh(approveCommands: false);
        expect(asked, 0);
        final err = container.read(serverProvider(spi.id)).status.err;
        expect((err as SSHErr).cause, isA<ProxyCommandApprovalRequiredException>());

        await refresh(approveCommands: true);
        expect(asked, 1);
        expect(hooks.opened, isEmpty);
      });

      test('goes on to the other transport, whose failure is the one told', () async {
        const approval = ProxyCommandApprovalRequiredException('cmd-x', 'd');
        const both = [ServerTransport.ssh, ServerTransport.monitorHttp];
        final reached = await tryServerTransports<String>(
          both,
          run: (transport, {required hasNext}) async =>
              transport == ServerTransport.ssh ? throw approval : 'agent',
        );
        expect(reached.value, 'agent');

        const down = SocketException('agent down');
        await expectLater(
          tryServerTransports<String>(
            both,
            run: (transport, {required hasNext}) async =>
                throw transport == ServerTransport.ssh ? approval : down,
          ),
          throwsA(same(down)),
        );
        // A person's refusal still ends it.
        var tried = 0;
        await expectLater(
          tryServerTransports<String>(
            both,
            run: (transport, {required hasNext}) async {
              tried++;
              throw const ProxyCommandRejectedException();
            },
          ),
          throwsA(isA<ProxyCommandRejectedException>()),
        );
        expect(tried, 1);
      });
    });

    test('approval-derived parking clears on route removal or approval while preserving manual disconnects', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final refreshedIds = <String>[];
      final unregister = container.read(serverLifecycleProvider).onRefresh(({
        Spi? spi,
        bool onlyFailed = false,
        bool approveCommands = true,
      }) async {
        if (spi != null) refreshedIds.add(spi.id);
      });
      addTearDown(unregister);

      final notifier = container.read(serversProvider.notifier);

      // Seed an existing direct server.
      final credA = const route.SshCredential(
        id: 'c-a',
        ownerServerId: 'srv-a',
        user: 'demo',
      );
      final sshDirectA = SshNode(
        id: 'n-ssh-a',
        ownerServerId: 'srv-a',
        host: '127.0.0.1',
        credentialId: credA.id,
      );
      final spiA = Spi(
        id: 'srv-a',
        name: 'srv-a',
        routes: [ServerRoute(nodeId: sshDirectA.id)],
      );
      await notifier.save(
        null,
        spiA,
        routes: OwnedRouteCommit(
          credentials: [credA],
          nodes: [sshDirectA],
        ),
      );
      expect(refreshedIds, ['srv-a']);
      refreshedIds.clear();

      // 1. Update srv-a to route through an unapproved CommandNode -> parks srv-a.
      final cmdA = const CommandNode(
        id: 'n-cmd-a',
        ownerServerId: 'srv-a',
        command: 'nc %h %p',
      );
      final sshViaCmdA = sshDirectA.copyWith(via: () => cmdA.id);
      await notifier.save(
        spiA,
        spiA,
        routes: OwnedRouteCommit(
          expectedCredentials: {credA.id: credA},
          expectedNodes: {sshDirectA.id: sshDirectA},
          credentials: [credA],
          nodes: [cmdA, sshViaCmdA],
        ),
      );
      expect(refreshedIds, isEmpty);
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        contains('srv-a'),
      );

      // 2. Remove the CommandNode and save -> approval parking clears and refresh resumes!
      await notifier.save(
        spiA,
        spiA,
        routes: OwnedRouteCommit(
          expectedCredentials: {credA.id: credA},
          expectedNodes: {cmdA.id: cmdA, sshViaCmdA.id: sshViaCmdA},
          credentials: [credA],
          nodes: [sshDirectA],
        ),
      );
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        isNot(contains('srv-a')),
      );
      expect(refreshedIds, ['srv-a']);
      refreshedIds.clear();

      // 3. Re-add unapproved CommandNode, then approve it -> approval parking clears automatically!
      await notifier.save(
        spiA,
        spiA,
        routes: OwnedRouteCommit(
          expectedCredentials: {credA.id: credA},
          expectedNodes: {sshDirectA.id: sshDirectA},
          credentials: [credA],
          nodes: [cmdA, sshViaCmdA],
        ),
      );
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        contains('srv-a'),
      );
      await ProxyCommandTrust.approve(cmdA.id, cmdA.command);
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        isNot(contains('srv-a')),
      );

      // 4. User-requested disconnect must stay parked across adding & removing an unapproved command.
      notifier.markManualDisconnected('srv-a');
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        contains('srv-a'),
      );
      final cmdA2 = const CommandNode(
        id: 'n-cmd-a2',
        ownerServerId: 'srv-a',
        command: 'nc -w 5 %h %p',
      );
      final sshViaCmdA2 = sshDirectA.copyWith(via: () => cmdA2.id);
      await notifier.save(
        spiA,
        spiA,
        routes: OwnedRouteCommit(
          expectedCredentials: {credA.id: credA},
          expectedNodes: {cmdA.id: cmdA, sshViaCmdA.id: sshViaCmdA},
          credentials: [credA],
          nodes: [cmdA2, sshViaCmdA2],
        ),
      );
      await notifier.save(
        spiA,
        spiA,
        routes: OwnedRouteCommit(
          expectedCredentials: {credA.id: credA},
          expectedNodes: {cmdA2.id: cmdA2, sshViaCmdA2.id: sshViaCmdA2},
          credentials: [credA],
          nodes: [sshDirectA],
        ),
      );
      expect(
        container.read(serversProvider).manualDisconnectedIds,
        contains('srv-a'),
      );
      expect(refreshedIds, isEmpty);
    });

    test('closeConnection cancels superseded interactive SSH dial before ProxyCommand runs', () async {
      final spi = seedSshServer(
        id: 'srv-cancel-ssh',
        name: 'cancel-ssh',
        proxyCommand: 'nc %h %p',
        approveProxyCommand: false,
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final promptEntered = Completer<void>();
      final promptCancelled = Completer<void>();
      final hooks = _RecordingDialHooks();
      final prevHooks = SshDialHooks.current;
      final prevSheet = ProxyCommandSheet.show;
      SshDialHooks.current = hooks;
      ProxyCommandSheet.show = (info, _) {
        final completer = Completer<bool>();
        if (!promptEntered.isCompleted) promptEntered.complete();
        info.cancel?.listen(() {
          if (!promptCancelled.isCompleted) promptCancelled.complete();
          if (!completer.isCompleted) completer.complete(false);
        });
        return completer.future;
      };
      addTearDown(() {
        SshDialHooks.current = prevHooks;
        ProxyCommandSheet.show = prevSheet;
      });

      final serverNotifier = container.read(serverProvider(spi.id).notifier);
      final dialFuture = serverNotifier.ensureShellClient();
      final dialExpectation = expectLater(
        dialFuture,
        throwsA(isA<ServerChangedConcurrently>()),
      );
      await promptEntered.future;

      // Disconnect while prompt is open: must cancel the in-flight dial.
      serverNotifier.closeConnection();
      await promptCancelled.future;
      await dialExpectation;

      expect(hooks.opened, isEmpty);
      expect(ProxyCommandTrust.isApproved('srv-cancel-ssh:cmd', 'nc %h %p'), isFalse);
    });

    test('closeConnection cancels superseded interactive Monitor acquisition before ProxyCommand runs', () async {
      await RouteDialService.resetPoolsForTesting();
      addTearDown(RouteDialService.resetPoolsForTesting);

      final cmdHop = const CommandNode(
        id: 'mon-cancel-cmd',
        ownerServerId: 'srv-cancel-mon',
        command: 'nc %h %p',
      );
      final sshHopCred = const route.SshCredential(
        id: 'mon-cancel-ssh-cred',
        ownerServerId: 'srv-cancel-mon',
        user: 'demo',
      );
      final sshHop = const SshNode(
        id: 'mon-cancel-ssh',
        ownerServerId: 'srv-cancel-mon',
        host: '127.0.0.1',
        credentialId: 'mon-cancel-ssh-cred',
        via: 'mon-cancel-cmd',
      );
      final monCred = const route.MonitorCredential(
        id: 'mon-cancel-cred',
        ownerServerId: 'srv-cancel-mon',
        pwd: 'secret',
      );
      final monNode = MonitorNode(
        id: 'mon-cancel-node',
        ownerServerId: 'srv-cancel-mon',
        url: Uri.parse('https://127.0.0.1:3770'),
        credentialId: monCred.id,
        via: sshHop.id,
      );
      final spi = Spi(
        id: 'srv-cancel-mon',
        name: 'cancel-mon',
        routes: [ServerRoute(nodeId: monNode.id)],
      );
      Stores.server.saveWithOwned(
        spi,
        commit: OwnedRouteCommit(
          credentials: [sshHopCred, monCred],
          nodes: [cmdHop, sshHop, monNode],
        ),
      );

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final promptEntered = Completer<void>();
      final promptCancelled = Completer<void>();
      final hooks = _RecordingDialHooks();
      final prevHooks = SshDialHooks.current;
      final prevSheet = ProxyCommandSheet.show;
      SshDialHooks.current = hooks;
      ProxyCommandSheet.show = (info, _) {
        final completer = Completer<bool>();
        if (!promptEntered.isCompleted) promptEntered.complete();
        info.cancel?.listen(() {
          if (!promptCancelled.isCompleted) promptCancelled.complete();
          if (!completer.isCompleted) completer.complete(false);
        });
        return completer.future;
      };
      addTearDown(() {
        SshDialHooks.current = prevHooks;
        ProxyCommandSheet.show = prevSheet;
      });

      final serverNotifier = container.read(serverProvider(spi.id).notifier);
      final execFuture = serverNotifier.ensureExec();
      final execExpectation = expectLater(
        execFuture,
        throwsA(isA<ServerChangedConcurrently>()),
      );
      await promptEntered.future;

      serverNotifier.closeConnection();
      await promptCancelled.future;
      await execExpectation;

      expect(hooks.opened, isEmpty);
      expect(ProxyCommandTrust.isApproved(cmdHop.id, cmdHop.command), isFalse);
    });

    test('CommandNodeDialer cancels immediately while waiting behind another PromptQueue item', () async {
      final queue = PromptQueue();
      final headEntered = Completer<void>();
      final releaseHead = Completer<void>();
      final headFuture = queue.add(() async {
        headEntered.complete();
        await releaseHead.future;
      });
      await headEntered.future;

      var secondPromptShown = false;
      final cmdNode = const CommandNode(
        id: 'cmd-queued-cancel',
        ownerServerId: 'srv-q',
        command: 'nc %h %p',
      );
      final ctx = RouteDialContext(
        spi: const Spi(id: 'srv-q', name: 'queued-srv'),
        nodesById: {cmdNode.id: cmdNode},
        credentialsById: const {},
        options: RouteDialOptions(
          promptQueue: queue,
          onProxyCommandPrompt: (_) async {
            secondPromptShown = true;
            return true;
          },
        ),
      );
      final cancel = DialCancel();
      final openFuture = const CommandNodeDialer().open(
        cmdNode,
        next: const DialTarget(host: '127.0.0.1', port: 22, user: 'demo'),
        context: ctx,
        cancel: cancel,
      );
      final openExpectation = expectLater(
        openFuture,
        throwsA(isA<DialCancelledException>()),
      );

      // Cancel while head prompt is still open; openFuture must complete immediately.
      cancel.cancel();
      await openExpectation;
      expect(secondPromptShown, isFalse);

      releaseHead.complete();
      await headFuture;
    });

    test('ServerNotifier.updateSpi clears stale ProxyCommand interactiveAuth error when route changes', () async {
      final spi = seedSshServer(
        id: 'srv-stale-err',
        name: 'stale-err',
        proxyCommand: 'nc %h %p',
        approveProxyCommand: false,
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final serverNotifier = container.read(serverProvider(spi.id).notifier);
      // Background refresh hits unapproved CommandNode -> interactiveAuth error.
      await serverNotifier.refresh(interactive: false);
      final failedErr = container.read(serverProvider(spi.id)).status.err;
      expect(failedErr, isA<SSHErr>());
      expect((failedErr as SSHErr).type, SSHErrType.interactiveAuth);
      expect(failedErr.cause, isA<ProxyCommandApprovalRequiredException>());

      // Route changed to direct -> updateSpi(reconnect: true) must clear stale error.
      final sshNode = Stores.node
          .fetchOwnedBy(spi.id)
          .whereType<SshNode>()
          .single;
      final directNode = sshNode.copyWith(via: () => null);
      Stores.node.update(sshNode, directNode);
      serverNotifier.updateSpi(spi);
      expect(container.read(serverProvider(spi.id)).status.err, isNull);
    });

    test('revoked approval cannot be authorized by a retained RouteGraph snapshot when SettingStore is registered', () async {
      await RouteDialService.resetPoolsForTesting();
      addTearDown(RouteDialService.resetPoolsForTesting);

      final cmdHop = const CommandNode(
        id: 'mon-stale-cmd',
        ownerServerId: 'srv-stale-graph',
        command: 'nc %h %p',
      );
      final sshCred = const route.SshCredential(
        id: 'mon-stale-ssh-cred',
        ownerServerId: 'srv-stale-graph',
        user: 'demo',
      );
      final sshHop = const SshNode(
        id: 'mon-stale-ssh',
        ownerServerId: 'srv-stale-graph',
        host: '127.0.0.1',
        credentialId: 'mon-stale-ssh-cred',
        via: 'mon-stale-cmd',
      );
      final monCred = const route.MonitorCredential(
        id: 'mon-stale-cred',
        ownerServerId: 'srv-stale-graph',
        pwd: 'secret',
      );
      final monNode = MonitorNode(
        id: 'mon-stale-node',
        ownerServerId: 'srv-stale-graph',
        url: Uri.parse('https://127.0.0.1:3770'),
        credentialId: monCred.id,
        via: sshHop.id,
      );
      final spi = Spi(
        id: 'srv-stale-graph',
        name: 'stale-graph',
        routes: [ServerRoute(nodeId: monNode.id)],
      );
      Stores.server.saveWithOwned(
        spi,
        commit: OwnedRouteCommit(
          credentials: [sshCred, monCred],
          nodes: [cmdHop, sshHop, monNode],
        ),
      );
      await ProxyCommandTrust.approve(cmdHop.id, cmdHop.command);
      final retainedGraph = RouteDialService.snapshotGraph(spi);
      expect(retainedGraph.approvedProxyCommands[cmdHop.id], isNotNull);

      // Revoke live approval; stale graph snapshot must NOT authorize execution.
      await ProxyCommandTrust.forget(cmdHop.id);
      expect(
        ProxyCommandTrust.isApproved(
          cmdHop.id,
          cmdHop.command,
          snapshot: retainedGraph.approvedProxyCommands,
        ),
        isFalse,
      );

      final hooks = _RecordingDialHooks();
      final prevHooks = SshDialHooks.current;
      SshDialHooks.current = hooks;
      addTearDown(() => SshDialHooks.current = prevHooks);

      await expectLater(
        RouteDialService.acquireMonitor(
          spi,
          graph: retainedGraph,
          options: const RouteDialOptions(allowProxyCommandPrompt: false),
        ),
        throwsA(isA<ProxyCommandApprovalRequiredException>()),
      );
      expect(hooks.opened, isEmpty);
    });

    test('ProxyCommandTrust.showPrompt keeps shared sheet open when one of two waiters cancels', () async {
      final cmdNode = const CommandNode(
        id: 'shared-cmd-node',
        name: 'Shared Cmd',
        command: 'nc %h %p',
      );
      final sheetDecision = Completer<bool>();
      var sheetOpenCount = 0;
      var sheetCancelCount = 0;
      final prevSheet = ProxyCommandSheet.show;
      ProxyCommandSheet.show = (info, _) {
        sheetOpenCount++;
        info.cancel?.listen(() {
          sheetCancelCount++;
          if (!sheetDecision.isCompleted) sheetDecision.complete(false);
        });
        return sheetDecision.future;
      };
      addTearDown(() => ProxyCommandSheet.show = prevSheet);

      final cancelA = DialCancel();
      final cancelB = DialCancel();
      final futureA = ProxyCommandTrust.showPrompt(
        ProxyCommandPromptInfo(
          spi: const Spi(id: 'srv-a', name: 'srv-a'),
          node: cmdNode,
          command: cmdNode.command,
          resolvedCommand: 'nc 10.0.0.1 22',
          cancel: cancelA,
        ),
      );
      final futureB = ProxyCommandTrust.showPrompt(
        ProxyCommandPromptInfo(
          spi: const Spi(id: 'srv-b', name: 'srv-b'),
          node: cmdNode,
          command: cmdNode.command,
          resolvedCommand: 'nc 10.0.0.2 22',
          cancel: cancelB,
        ),
      );

      expect(sheetOpenCount, 1);

      // Server A disconnects: only A resolves false; sheet stays open for B.
      cancelA.cancel();
      expect(await futureA, isFalse);
      expect(sheetCancelCount, 0);

      // User approves the sheet -> B receives true.
      sheetDecision.complete(true);
      expect(await futureB, isTrue);

      // Now verify cancelling the sole waiter closes the sheet immediately.
      final soloDecision = Completer<bool>();
      var soloCancelled = false;
      ProxyCommandSheet.show = (info, _) {
        info.cancel?.listen(() {
          soloCancelled = true;
          if (!soloDecision.isCompleted) soloDecision.complete(false);
        });
        return soloDecision.future;
      };
      final cancelC = DialCancel();
      final futureC = ProxyCommandTrust.showPrompt(
        ProxyCommandPromptInfo(
          spi: const Spi(id: 'srv-c', name: 'srv-c'),
          node: cmdNode,
          command: cmdNode.command,
          resolvedCommand: 'nc 10.0.0.3 22',
          cancel: cancelC,
        ),
      );
      cancelC.cancel();
      expect(await futureC, isFalse);
      expect(soloCancelled, isTrue);
    });

    test('approval parking advances manualDisconnectGeneration to invalidate pending refreshes', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final notifier = container.read(serversProvider.notifier);
      final cred = const route.SshCredential(
        id: 'c-gen',
        ownerServerId: 'srv-gen',
        user: 'demo',
      );
      final directNode = SshNode(
        id: 'n-ssh-gen',
        ownerServerId: 'srv-gen',
        host: '127.0.0.1',
        credentialId: cred.id,
      );
      final spi = Spi(
        id: 'srv-gen',
        name: 'srv-gen',
        routes: [ServerRoute(nodeId: directNode.id)],
      );
      await notifier.save(
        null,
        spi,
        routes: OwnedRouteCommit(
          credentials: [cred],
          nodes: [directNode],
        ),
      );
      final genBefore = notifier.manualDisconnectGeneration(spi.id);

      final cmdNode = const CommandNode(
        id: 'n-cmd-gen',
        ownerServerId: 'srv-gen',
        command: 'nc %h %p',
      );
      final viaNode = directNode.copyWith(via: () => cmdNode.id);
      await notifier.save(
        spi,
        spi,
        routes: OwnedRouteCommit(
          expectedCredentials: {cred.id: cred},
          expectedNodes: {directNode.id: directNode},
          credentials: [cred],
          nodes: [cmdNode, viaNode],
        ),
      );
      final genAfterPark = notifier.manualDisconnectGeneration(spi.id);
      expect(genAfterPark, genBefore + 1);

      // Saving again while already parked does not advance generation again.
      final cmdNode2 = cmdNode.copyWith(command: 'nc -w 2 %h %p');
      await notifier.save(
        spi,
        spi,
        routes: OwnedRouteCommit(
          expectedCredentials: {cred.id: cred},
          expectedNodes: {cmdNode.id: cmdNode, viaNode.id: viaNode},
          credentials: [cred],
          nodes: [cmdNode2, viaNode],
        ),
      );
      expect(notifier.manualDisconnectGeneration(spi.id), genAfterPark);
    });
  });
}
