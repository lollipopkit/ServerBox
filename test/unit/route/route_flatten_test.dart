import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/view/page/server/edit/route_draft.dart';

void main() {
  String Function() seqIds() {
    var next = 0;
    return () => 'gen-${++next}';
  }

  group('RouteDraftState.flattenRouteForSimple', () {
    test('strips via, legacyAlgorithms, controlPath, and dialMode while keeping owned IDs', () {
      const jump = SshNode(
        id: 'n-jump',
        name: 'Bastion',
        ownerServerId: 'srv-jump',
        host: '1.2.3.4',
        port: 22,
        credentialId: 'c-jump',
      );
      const ssh = SshNode(
        id: 'n-ssh',
        ownerServerId: 'srv-1',
        host: '10.0.0.8',
        port: 2222,
        credentialId: 'c-ssh',
        via: 'n-jump',
        legacyAlgorithms: true,
        controlPath: '~/.ssh/cm-%r@%h:%p',
      );
      const cred = rc.SshCredential(
        id: 'c-ssh',
        ownerServerId: 'srv-1',
        user: 'ops',
        pwd: 'pw',
        keyIds: ['k-1'],
        identityFiles: ['/tmp/id_ed25519'],
        forwardAgent: true,
      );
      final source = RouteDraftState(
        routes: const [ServerRoute(nodeId: 'n-ssh')],
        ownedNodes: const {'n-ssh': ssh},
        ownedCredentials: const {'c-ssh': cred},
        dialMode: DialMode.race,
      );
      final allNodes = <String, Node>{'n-jump': jump, 'n-ssh': ssh};
      final allCreds = <String, rc.Credential>{'c-ssh': cred};

      final res = RouteDraftState.flattenRouteForSimple(
        serverId: 'srv-1',
        sourceDraft: source,
        route: source.routes.single,
        allNodes: allNodes,
        allCreds: allCreds,
        idGenerator: seqIds(),
      );

      expect(res.needsDirectHost, isFalse);
      expect(res.clonedFromCredId, isNull);
      expect(res.draft.dialMode, isNull);
      expect(res.draft.routes, const [ServerRoute(nodeId: 'n-ssh')]);
      expect(res.draft.clearedPendingViaNodeIds, {'n-ssh'});

      final nextNode = res.draft.ownedNodes['n-ssh']! as SshNode;
      expect(nextNode.via, isNull);
      expect(nextNode.legacyAlgorithms, isFalse);
      expect(nextNode.controlPath, isNull);
      expect(nextNode.host, '10.0.0.8');
      expect(nextNode.port, 2222);

      final nextCred = res.draft.ownedCredentials['c-ssh']! as rc.SshCredential;
      expect(nextCred.keyIds, ['k-1']);
      expect(nextCred.identityFiles, isEmpty);
      expect(nextCred.forwardAgent, isFalse);

      expect(res.changes.map((c) => c.kind).toSet(), {
        RouteFlattenChangeKind.clearedDialMode,
        RouteFlattenChangeKind.removedVia,
        RouteFlattenChangeKind.clearedLegacyAlgorithms,
        RouteFlattenChangeKind.clearedControlPath,
        RouteFlattenChangeKind.trimmedIdentityFiles,
        RouteFlattenChangeKind.clearedForwardAgent,
      });
      expect(
        RouteDraftState.isSimple(
          serverId: 'srv-1',
          routes: res.draft.routes,
          dialMode: res.draft.dialMode,
          allNodes: res.draft.ownedNodes,
          allCreds: res.draft.ownedCredentials,
        ),
        isTrue,
      );
    });

    test('clears Tailcat placeholder host and flags needsDirectHost', () {
      const tc = TailcatNode(
        id: 'n-tc',
        ownerServerId: 'srv-1',
        address: 'tc123456',
      );
      const ssh = SshNode(
        id: 'n-ssh',
        ownerServerId: 'srv-1',
        host: TailcatNode.displayHost,
        port: 22,
        credentialId: 'c-ssh',
        via: 'n-tc',
      );
      const cred = rc.SshCredential(
        id: 'c-ssh',
        ownerServerId: 'srv-1',
        user: 'admin',
      );
      final source = RouteDraftState(
        routes: const [ServerRoute(nodeId: 'n-ssh')],
        ownedNodes: const {'n-tc': tc, 'n-ssh': ssh},
        ownedCredentials: const {'c-ssh': cred},
      );

      final res = RouteDraftState.flattenRouteForSimple(
        serverId: 'srv-1',
        sourceDraft: source,
        route: source.routes.single,
        allNodes: source.ownedNodes,
        allCreds: source.ownedCredentials,
        idGenerator: seqIds(),
      );

      expect(res.needsDirectHost, isTrue);
      final nextNode = res.draft.ownedNodes['n-ssh']! as SshNode;
      expect(nextNode.host, isEmpty);
      expect(nextNode.via, isNull);
      expect(res.changes.map((c) => c.kind), [
        RouteFlattenChangeKind.replacedTailcatHost,
      ]);
    });

    test('clones shared MonitorNode and shared credential without mutating originals', () {
      final mon = MonitorNode(
        id: 'n-mon-shared',
        name: 'Shared Mon',
        url: Uri.parse('https://mon.example.com:3770'),
        credentialId: 'c-mon-shared',
        via: 'n-ts',
      );
      const cred = rc.MonitorCredential(
        id: 'c-mon-shared',
        name: 'Shared Cred',
        pwd: 'secret',
      );
      const ts = TailscaleNode(id: 'n-ts', accountId: 'acc-1');
      final source = RouteDraftState(
        routes: const [ServerRoute(nodeId: 'n-mon-shared', enabled: false)],
      );

      final res = RouteDraftState.flattenRouteForSimple(
        serverId: 'srv-1',
        sourceDraft: source,
        route: source.routes.single,
        allNodes: {'n-mon-shared': mon, 'n-ts': ts},
        allCreds: const {'c-mon-shared': cred},
        idGenerator: seqIds(),
      );

      expect(res.clonedFromCredId, 'c-mon-shared');
      final nextCred =
          res.draft.ownedCredentials.values.single as rc.MonitorCredential;
      final nextNode = res.draft.ownedNodes.values.single as MonitorNode;
      expect(nextCred.id, 'gen-1');
      expect(nextCred.ownerServerId, 'srv-1');
      expect(nextCred.name, isNull);
      expect(nextCred.pwd, 'secret');
      expect(nextNode.id, 'gen-2');
      expect(nextNode.ownerServerId, 'srv-1');
      expect(nextNode.name, isNull);
      expect(nextNode.credentialId, 'gen-1');
      expect(nextNode.via, isNull);
      expect(res.changes.map((c) => c.kind).toSet(), {
        RouteFlattenChangeKind.removedVia,
        RouteFlattenChangeKind.clonedSharedCredential,
        RouteFlattenChangeKind.clonedSharedNode,
        RouteFlattenChangeKind.enabledRoute,
      });
      expect(res.draft.routes.single.enabled, isTrue);
      expect(
        RouteDraftState.isSimple(
          serverId: 'srv-1',
          routes: res.draft.routes,
          dialMode: res.draft.dialMode,
          allNodes: res.draft.ownedNodes,
          allCreds: res.draft.ownedCredentials,
        ),
        isTrue,
      );
    });

    test('enables disabled LocalNode and clears empty-route dialMode', () {
      const local = LocalNode(id: 'n-local', ownerServerId: 'srv-1');
      final localRes = RouteDraftState.flattenRouteForSimple(
        serverId: 'srv-1',
        sourceDraft: const RouteDraftState(
          routes: [ServerRoute(nodeId: 'n-local', enabled: false)],
          ownedNodes: {'n-local': local},
        ),
        route: const ServerRoute(nodeId: 'n-local', enabled: false),
        allNodes: const {'n-local': local},
        allCreds: const {},
        idGenerator: seqIds(),
      );
      expect(localRes.draft.routes.single.enabled, isTrue);
      expect(localRes.changes.map((c) => c.kind), [
        RouteFlattenChangeKind.enabledRoute,
      ]);

      final emptyRes = RouteDraftState.flattenRouteForSimple(
        serverId: 'srv-1',
        sourceDraft: const RouteDraftState(dialMode: DialMode.sequential),
        route: null,
        allNodes: const {},
        allCreds: const {},
        idGenerator: seqIds(),
      );
      expect(emptyRes.draft.routes, isEmpty);
      expect(emptyRes.draft.dialMode, isNull);
      expect(emptyRes.changes.map((c) => c.kind), [
        RouteFlattenChangeKind.clearedDialMode,
      ]);
    });

    test('trims multiple identityFiles to the first entry', () {
      const ssh = SshNode(
        id: 'n-ssh',
        ownerServerId: 'srv-1',
        host: '10.0.0.9',
        port: 22,
        credentialId: 'c-ssh',
      );
      const cred = rc.SshCredential(
        id: 'c-ssh',
        ownerServerId: 'srv-1',
        user: 'root',
        identityFiles: ['/a', '/b'],
      );
      final res = RouteDraftState.flattenRouteForSimple(
        serverId: 'srv-1',
        sourceDraft: const RouteDraftState(
          routes: [ServerRoute(nodeId: 'n-ssh')],
          ownedNodes: {'n-ssh': ssh},
          ownedCredentials: {'c-ssh': cred},
        ),
        route: const ServerRoute(nodeId: 'n-ssh'),
        allNodes: const {'n-ssh': ssh},
        allCreds: const {'c-ssh': cred},
        idGenerator: seqIds(),
      );
      expect(
        (res.draft.ownedCredentials['c-ssh']! as rc.SshCredential)
            .identityFiles,
        ['/a'],
      );
      expect(res.changes.map((c) => c.kind), [
        RouteFlattenChangeKind.trimmedIdentityFiles,
      ]);
    });

    test('clears Monitor certSha256 when removing via and resets missing credential', () {
      final mon = MonitorNode(
        id: 'n-mon',
        ownerServerId: 'srv-1',
        url: Uri.parse('https://mon.example.com:3770'),
        credentialId: 'c-missing',
        certSha256: 'deadbeef',
        via: 'n-jump',
      );
      const jump = TailscaleNode(id: 'n-jump', accountId: 'acc-1');
      final res = RouteDraftState.flattenRouteForSimple(
        serverId: 'srv-1',
        sourceDraft: RouteDraftState(
          routes: const [ServerRoute(nodeId: 'n-mon')],
          ownedNodes: {'n-mon': mon},
        ),
        route: const ServerRoute(nodeId: 'n-mon'),
        allNodes: {'n-mon': mon, 'n-jump': jump},
        allCreds: const {},
        idGenerator: seqIds(),
      );
      final nextNode = res.draft.ownedNodes['n-mon']! as MonitorNode;
      expect(nextNode.via, isNull);
      expect(nextNode.certSha256, isNull);
      expect(res.changes.map((c) => c.kind).toSet(), {
        RouteFlattenChangeKind.removedVia,
        RouteFlattenChangeKind.clearedCertPin,
        RouteFlattenChangeKind.resetMissingCredential,
      });
    });

    test(
      'treats missing Tailcat via with placeholder host as needsDirectHost',
      () {
        const ssh = SshNode(
          id: 'n-ssh',
          ownerServerId: 'srv-1',
          host: TailcatNode.displayHost,
          port: 22,
          credentialId: 'c-ssh',
          via: 'n-tc-missing',
        );
        const cred = rc.SshCredential(
          id: 'c-ssh',
          ownerServerId: 'srv-1',
          user: 'admin',
        );
        final res = RouteDraftState.flattenRouteForSimple(
          serverId: 'srv-1',
          sourceDraft: const RouteDraftState(
            routes: [ServerRoute(nodeId: 'n-ssh')],
            ownedNodes: {'n-ssh': ssh},
            ownedCredentials: {'c-ssh': cred},
          ),
          route: const ServerRoute(nodeId: 'n-ssh'),
          allNodes: const {'n-ssh': ssh},
          allCreds: const {'c-ssh': cred},
          idGenerator: seqIds(),
        );
        expect(res.needsDirectHost, isTrue);
        expect((res.draft.ownedNodes['n-ssh']! as SshNode).host, isEmpty);
        expect(res.changes.map((c) => c.kind), [
          RouteFlattenChangeKind.replacedTailcatHost,
        ]);
      },
    );

    test('resets unsupported top-level node safely', () {
      const cmd = CommandNode(
        id: 'n-cmd',
        ownerServerId: 'srv-1',
        command: 'ssh -W %h:%p bastion',
      );
      final res = RouteDraftState.flattenRouteForSimple(
        serverId: 'srv-1',
        sourceDraft: const RouteDraftState(
          routes: [ServerRoute(nodeId: 'n-cmd')],
          ownedNodes: {'n-cmd': cmd},
        ),
        route: const ServerRoute(nodeId: 'n-cmd'),
        allNodes: const {'n-cmd': cmd},
        allCreds: const {},
        idGenerator: seqIds(),
      );
      expect(res.draft.routes, isEmpty);
      expect(res.changes.map((c) => c.kind), [
        RouteFlattenChangeKind.unsupportedRoute,
      ]);
    });
  });
}
