/// Unit tests for file send-to and transfer orchestration:
/// - `FileTransportCoordinator` browser route resolution & destination backend
///   open-time failover,
/// - `settleTakenAtWith` open-time & stat-time dual-transport failover,
/// - `isStatTransportFailure` error classification,
/// - `StaleDestinationException` and route-change invalidation
///   (`sameFileEndpoint`, `fileEndpointRouteDigest`, `verifyMonitorSnapshotRoutes`),
/// - Monitor `runPinned` route-signature TOCTOU verification and file-vs-dir
///   overwrite blocking in `settleTakenNamesPinnedWith`,
/// - `transferEntriesToDirectoryWith` POSIX EXDEV (18) & Windows
///   ERROR_NOT_SAME_DEVICE (17) cross-device rename fallback.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/server_capabilities.dart';
import 'package:server_box/data/file/backend/monitor.dart';
import 'package:server_box/data/file/file_transport_coordinator.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/file/transfer_refs.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/file/file_workspace_scope.dart';
import 'package:server_box/view/page/file/send_to_backend.dart';
import 'package:server_box/view/page/file/send_to_conflicts.dart';
import 'package:server_box/view/page/file/send_to_dir_transfer.dart';
import 'package:server_box/view/page/file/send_to_rules.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/rust_lib_helper.dart';
import '../../helpers/test_db.dart';

void main() {
  setUpAll(initRustLibForTest);

  setUp(openTestDb);

  tearDown(closeTestDb);

  FileServerSnapshot snapshotFor(
    Spi spi, {
    MonitorAccess? agentAccess,
    ServerTransport? activeTransport,
    String? activeRouteNodeId,
  }) => (
    spi: spi,
    agentAccess: agentAccess,
    activeTransport: activeTransport,
    activeRouteNodeId: activeRouteNodeId,
    capabilities: SpiCapabilities.ofSpi(spi, granted: agentAccess),
  );

  group('isStatTransportFailure', () {
    test('returns true for transport and connection failures', () {
      for (final err in <Object>[
        const MonitorHttpErr(type: MonitorHttpErrType.net),
        const MonitorHttpErr(type: MonitorHttpErrType.loginFailed),
        const MonitorHttpErr(type: MonitorHttpErrType.auth),
        const MonitorHttpErr(type: MonitorHttpErrType.invalidResponse),
        const MonitorHttpErr(type: MonitorHttpErrType.notGranted),
        const MonitorHttpErr(type: MonitorHttpErrType.agentTooOld),
        const MonitorHttpErr(type: MonitorHttpErrType.clientTooOld),
        const MonitorHttpErr(type: MonitorHttpErrType.unknown),
        const SocketException('connection reset'),
        TimeoutException('timed out'),
        SSHStateError('ssh channel closed'),
        const SSHErr(type: SSHErrType.connect, message: 'connect failed'),
        const ProcessException('ssh', []),
        SftpAbortError('sftp closed'),
      ]) {
        expect(
          isStatTransportFailure(err),
          isTrue,
          reason: '$err should trigger transport failover',
        );
      }
    });

    test('returns false for failover-blocked, path-level, and local errors', () {
      for (final err in <Object>[
        const MonitorHttpErr(type: MonitorHttpErrType.certChanged),
        const MonitorHttpErr(type: MonitorHttpErrType.certUnconfirmed),
        const MonitorHttpErr(type: MonitorHttpErrType.cancelled),
        const MonitorHttpErr(type: MonitorHttpErrType.forbidden),
        const MonitorHttpErr(type: MonitorHttpErrType.notFound),
        const MonitorHttpErr(type: MonitorHttpErrType.conflict),
        const MonitorHttpErr(type: MonitorHttpErrType.modified),
        const MonitorHttpErr(type: MonitorHttpErrType.reauth),
        const MonitorHttpErr(type: MonitorHttpErrType.badRequest),
        const MonitorHttpErr(type: MonitorHttpErrType.sudoRefused),
        SSHHostkeyMismatch(
          SSHHostkeyType.ed25519,
          Uint8List.fromList([1, 2, 3]),
        ),
        SSHHostkeyRejected('declined'),
        const ServerChangedConcurrently(),
        const SSHErr(type: SSHErrType.passwordChangeRequired),
        const FileSystemException('permission denied'),
        StateError('unrelated'),
      ]) {
        expect(
          isStatTransportFailure(err),
          isFalse,
          reason: '$err must not trigger transport failover',
        );
      }
    });
  });

  group('route-change invalidation and StaleDestinationException', () {
    test('sameFileEndpoint detects id, routes, dialMode, and fileTransport changes', () {
      final base = seedDualServer(id: 'srv-eq', name: 'Box');
      expect(sameFileEndpoint(base, base), isTrue);
      expect(sameFileEndpoint(base, base.copyWith(name: 'Renamed')), isTrue);
      expect(sameFileEndpoint(base, base.copyWith(id: 'other')), isFalse);
      expect(
        sameFileEndpoint(
          base,
          base.copyWith(routes: base.routes.reversed.toList()),
        ),
        isFalse,
      );
      expect(
        sameFileEndpoint(base, base.copyWith(dialMode: DialMode.race)),
        isFalse,
      );
      expect(
        sameFileEndpoint(
          base,
          base.copyWith(
            sshUsage: const SshUsage(fileTransport: SshFileTransport.scp),
          ),
        ),
        isFalse,
      );
    });

    test('fileEndpointRouteDigest changes on in-place node and credential edits', () {
      final spi = seedDualServer(
        id: 'srv-digest',
        name: 'Box',
        host: '10.0.0.10',
        monitorUrl: 'https://10.0.0.10:3770',
        monitorPwd: 'pw1',
      );
      final before = fileEndpointRouteDigest(spi);
      expect(before, computeFileEndpointRouteDigest(spi));

      // Edit MonitorNode URL in place without changing `Spi.routes`.
      final monNode = Stores.node.fetchOne('srv-digest:mon')! as MonitorNode;
      Stores.node.put(
        monNode.copyWith(url: Uri.parse('https://10.0.0.99:3770')),
      );
      final afterUrl = fileEndpointRouteDigest(spi);
      expect(afterUrl, isNot(before));

      // Edit MonitorCredential password in place.
      final cred =
          Stores.credential.fetchOne('srv-digest:mon-cred')!
              as route.MonitorCredential;
      Stores.credential.put(cred.copyWith(pwd: () => 'pw2'));
      final afterCred = fileEndpointRouteDigest(spi);
      expect(afterCred, isNot(afterUrl));
    });

    test('verifyMonitorSnapshotRoutes throws StaleDestinationException when pinned or unpinned Monitor route changes', () {
      final spi = seedMonitorServer(
        id: 'srv-snap',
        name: 'SnapBox',
        url: 'https://10.0.0.10:3770',
        fallbackUrl: 'https://10.0.0.11:3770',
        pwd: 'pw',
      );
      final pinnedRef = TransferRefs.monitorForServer(
        spi,
        '/data/a.txt',
        pinnedNodeId: 'srv-snap:mon',
      );
      final unpinnedRef = TransferRefs.monitorForServer(spi, '/data/a.txt');

      expect(() => verifyMonitorSnapshotRoutes(spi, pinnedRef), returnsNormally);
      expect(() => verifyMonitorSnapshotRoutes(spi, unpinnedRef), returnsNormally);

      // Edit the secondary Monitor node only: unpinned changes, pinned to primary stays valid.
      final altNode = Stores.node.fetchOne('srv-snap:mon-alt')! as MonitorNode;
      Stores.node.put(
        altNode.copyWith(url: Uri.parse('https://10.0.0.22:3770')),
      );
      expect(() => verifyMonitorSnapshotRoutes(spi, pinnedRef), returnsNormally);
      expect(
        () => verifyMonitorSnapshotRoutes(spi, unpinnedRef),
        throwsA(
          isA<StaleDestinationException>().having(
            (e) => e.name,
            'name',
            'SnapBox',
          ),
        ),
      );

      // Edit the pinned primary Monitor node: now pinned check also rejects.
      final primaryNode = Stores.node.fetchOne('srv-snap:mon')! as MonitorNode;
      Stores.node.put(
        primaryNode.copyWith(url: Uri.parse('https://10.0.0.88:3770')),
      );
      expect(
        () => verifyMonitorSnapshotRoutes(spi, pinnedRef),
        throwsA(isA<StaleDestinationException>()),
      );
    });
  });

  group('FileTransportCoordinator direct tests', () {
    test('resolveBrowserRoute falls back Monitor -> SSH on transport error but blocks fallback on certChanged', () async {
      final spi = seedDualServer(
        id: 'dual-browser',
        name: 'Dual',
        monitorFirst: true,
      );
      var probeError = const MonitorHttpErr(
        type: MonitorHttpErrType.net,
        message: 'unreachable',
      );
      final recorded = <ServerTransport>[];

      final coord = FileTransportCoordinator(
        readServer: (id) => id == spi.id ? snapshotFor(spi) : null,
        ensureSshClient: (_) async => _FakeSshClient(),
        recordActiveTransport: (_, t, {primaryFailed = false}) =>
            recorded.add(t),
        probeMonitorCapabilities: (_, {preferNodeId, onlyNodeId}) async =>
            throw probeError,
      );

      final emissions = <FileBrowserRoute>[];
      final res = await coord.resolveBrowserRoute(
        spi,
        gen: 1,
        isCurrent: () => true,
        onResolution: (r) => emissions.add(r.route),
      );
      expect(emissions, [FileBrowserRoute.probing, FileBrowserRoute.sftp]);
      expect(res?.route, FileBrowserRoute.sftp);

      // certChanged is failover-blocked: must remain on monitor route.
      probeError = const MonitorHttpErr(type: MonitorHttpErrType.certChanged);
      emissions.clear();
      final blockedRes = await coord.resolveBrowserRoute(
        spi,
        gen: 2,
        isCurrent: () => true,
        onResolution: (r) => emissions.add(r.route),
      );
      expect(emissions, [FileBrowserRoute.probing, FileBrowserRoute.monitor]);
      expect(blockedRes?.route, FileBrowserRoute.monitor);
      expect(blockedRes?.allowMonitorFallback, isFalse);
      expect(recorded, isEmpty);
    });

    test('fallbackBrowserSshToMonitor succeeds on reachable Monitor and blocks on SSHHostkeyMismatch', () async {
      final spi = seedDualServer(id: 'dual-fb', name: 'DualFb');
      final recorded = <(ServerTransport, bool)>[];
      final coord = FileTransportCoordinator(
        readServer: (id) => id == spi.id ? snapshotFor(spi) : null,
        ensureSshClient: (_) async => _FakeSshClient(),
        recordActiveTransport: (_, t, {primaryFailed = false}) =>
            recorded.add((t, primaryFailed)),
        probeMonitorCapabilities: (_, {preferNodeId, onlyNodeId}) async => (
          caps: const MonitorCapabilities(access: MonitorAccess.granted),
          nodeId: 'dual-fb:mon',
          graph: RouteDialService.snapshotGraph(spi),
        ),
      );

      expect(
        await coord.fallbackBrowserSshToMonitor(
          spi,
          error: SSHHostkeyMismatch(
            SSHHostkeyType.ed25519,
            Uint8List.fromList([1, 2, 3]),
          ),
          isCurrent: () => true,
        ),
        isFalse,
      );
      expect(recorded, isEmpty);

      expect(
        await coord.fallbackBrowserSshToMonitor(
          spi,
          error: const SocketException('refused'),
          isCurrent: () => true,
        ),
        isTrue,
      );
      expect(recorded, [(ServerTransport.monitorHttp, true)]);
    });

    test('openDestinationBackend throws StaleDestinationException and closes SSH backend if server changed mid-dial', () async {
      final spi = seedDualServer(id: 'mid-edit', name: 'MidEdit');
      final sshRef = TransferRefs.sshForServer(spi, '/tmp/file.txt');
      final sshBackend = _FakeFileBackend();

      final coord = FileTransportCoordinator(
        readServer: (id) =>
            id == spi.id ? snapshotFor(Stores.server.fetchOneRaw(id)!) : null,
        ensureSshClient: (_) async {
          // Mutate the SSH node host in place while dialing.
          final node = Stores.node.fetchOne('mid-edit:ssh')! as SshNode;
          Stores.node.put(node.copyWith(host: '10.0.0.200'));
          return _FakeSshClient();
        },
        openSshBackend: (_, {required transport, required timeout}) async =>
            sshBackend,
      );

      await expectLater(
        coord.openDestinationBackend(sshRef),
        throwsA(isA<StaleDestinationException>()),
      );
      expect(sshBackend.closed, isTrue);
    });
  });

  group('settleTakenAtWith open-time and stat-time dual-transport failover', () {
    test('open-time failover Monitor -> SSH settles names on SSH and closes backend', () async {
      final spi = seedDualServer(
        id: 'ot-mon-ssh',
        name: 'Dual',
        monitorFirst: true,
      );
      final dest = TransferRefs.monitorForServer(spi, '/srv/a.txt');
      final sshBackend = _FakeFileBackend();
      final recorded = <(ServerTransport, bool)>[];

      final coord = FileTransportCoordinator(
        readServer: (id) => id == spi.id ? snapshotFor(spi) : null,
        ensureSshClient: (_) async => _FakeSshClient(),
        recordActiveTransport: (_, t, {primaryFailed = false}) =>
            recorded.add((t, primaryFailed)),
        probeMonitorCapabilities: (_, {preferNodeId, onlyNodeId}) async =>
            throw const MonitorHttpErr(
              type: MonitorHttpErrType.net,
              message: 'down',
            ),
        openSshBackend: (_, {required transport, required timeout}) async =>
            sshBackend,
      );

      final result = await settleTakenAtWith(
        coordinator: coord,
        destination: dest,
        items: const [(name: 'a.txt', isDir: false, path: '/srv/a.txt')],
        confirmReplace: (_) async => false,
        onError: (t, {body}) => fail('unexpected error: $t $body'),
      );

      expect(result, isNotNull);
      expect(result!.resolvedRef, isA<SshFileRef>());
      expect(result.settled.go, {'/srv/a.txt'});
      expect(sshBackend.closed, isTrue);
      expect(recorded, [(ServerTransport.ssh, true)]);
    });

    test('open-time failover SSH -> Monitor propagates pinnedNodeId and graph onto resolvedRef', () async {
      final spi = seedDualServer(id: 'ot-ssh-mon', name: 'Dual');
      final dest = TransferRefs.sshForServer(spi, '/srv/b.txt');
      final graph = RouteDialService.snapshotGraph(spi);
      final monBackend = _FakeMonitorBackend(
        spi: spi,
        nodeId: 'ot-ssh-mon:mon',
        graph: graph,
      );

      final coord = FileTransportCoordinator(
        readServer: (id) => id == spi.id ? snapshotFor(spi) : null,
        ensureSshClient: (_) async => throw const SocketException('ssh down'),
        probeMonitorCapabilities: (_, {preferNodeId, onlyNodeId}) async => (
          caps: const MonitorCapabilities(access: MonitorAccess.granted),
          nodeId: 'ot-ssh-mon:mon',
          graph: graph,
        ),
        openMonitorBackend: (_) => monBackend,
      );

      final result = await settleTakenAtWith(
        coordinator: coord,
        destination: dest,
        items: const [(name: 'b.txt', isDir: false, path: '/srv/b.txt')],
        confirmReplace: (_) async => false,
        onError: (t, {body}) => fail('unexpected error: $t $body'),
      );

      expect(result, isNotNull);
      final monRef = result!.resolvedRef as MonitorFileRef;
      expect(monRef.pinnedNodeId, 'ot-ssh-mon:mon');
      expect(monRef.routeGraph, same(graph));
      expect(result.settled.go, {'/srv/b.txt'});
      expect(monBackend.closed, isTrue);
    });

    test('stat-time failover Monitor -> SSH retries on transport failure and closes both backends', () async {
      final spi = seedDualServer(
        id: 'st-mon-ssh',
        name: 'Dual',
        monitorFirst: true,
      );
      final dest = TransferRefs.monitorForServer(spi, '/srv/c.txt');
      final graph = RouteDialService.snapshotGraph(spi);
      final monBackend = _FakeMonitorBackend(
        spi: spi,
        nodeId: 'st-mon-ssh:mon',
        graph: graph,
        onStat: (_) async => throw const MonitorHttpErr(
          type: MonitorHttpErrType.net,
          message: 'reset mid-stat',
        ),
      );
      final sshBackend = _FakeFileBackend(
        onStat: (_) async => const FileEntry(name: 'c.txt', kind: FileKind.file),
      );

      final coord = FileTransportCoordinator(
        readServer: (id) => id == spi.id ? snapshotFor(spi) : null,
        ensureSshClient: (_) async => _FakeSshClient(),
        probeMonitorCapabilities: (_, {preferNodeId, onlyNodeId}) async => (
          caps: const MonitorCapabilities(access: MonitorAccess.granted),
          nodeId: 'st-mon-ssh:mon',
          graph: graph,
        ),
        openMonitorBackend: (_) => monBackend,
        openSshBackend: (_, {required transport, required timeout}) async =>
            sshBackend,
      );

      final result = await settleTakenAtWith(
        coordinator: coord,
        destination: dest,
        items: const [(name: 'c.txt', isDir: false, path: '/srv/c.txt')],
        confirmReplace: (_) async => true,
        onError: (t, {body}) => fail('unexpected error: $t $body'),
      );

      expect(result, isNotNull);
      expect(result!.resolvedRef, isA<SshFileRef>());
      expect(result.settled.go, {'/srv/c.txt'});
      expect(result.settled.replacing.keys, {'/srv/c.txt'});
      expect(monBackend.closed, isTrue);
      expect(sshBackend.closed, isTrue);
    });

    test('stat-time failover aborts and resets remembered destination when route changed mid-stat', () async {
      final spi = seedDualServer(
        id: 'st-stale',
        name: 'StaleBox',
        monitorFirst: true,
      );
      final dest = TransferRefs.monitorForServer(spi, '/srv/d.txt');
      final graph = RouteDialService.snapshotGraph(spi);
      var resetCalled = false;
      var sshOpened = false;
      final errors = <String>[];

      final monBackend = _FakeMonitorBackend(
        spi: spi,
        nodeId: 'st-stale:mon',
        graph: graph,
        onStat: (_) async {
          // Mutate the server's SSH host while Monitor stat is in flight.
          final sshNode = Stores.node.fetchOne('st-stale:ssh')! as SshNode;
          Stores.node.put(sshNode.copyWith(host: '10.9.9.9'));
          throw const MonitorHttpErr(
            type: MonitorHttpErrType.net,
            message: 'dropped',
          );
        },
      );

      final coord = FileTransportCoordinator(
        readServer: (id) =>
            id == spi.id ? snapshotFor(Stores.server.fetchOneRaw(id)!) : null,
        ensureSshClient: (_) async {
          sshOpened = true;
          return _FakeSshClient();
        },
        probeMonitorCapabilities: (_, {preferNodeId, onlyNodeId}) async => (
          caps: const MonitorCapabilities(access: MonitorAccess.granted),
          nodeId: 'st-stale:mon',
          graph: graph,
        ),
        openMonitorBackend: (_) => monBackend,
      );

      final result = await settleTakenAtWith(
        coordinator: coord,
        destination: dest,
        items: const [(name: 'd.txt', isDir: false, path: '/srv/d.txt')],
        confirmReplace: (_) async => true,
        onError: (title, {body}) => errors.add('$title:$body'),
        onResetLast: () => resetCalled = true,
      );

      expect(result, isNull);
      expect(resetCalled, isTrue);
      expect(sshOpened, isFalse);
      expect(errors, isNotEmpty);
      expect(monBackend.closed, isTrue);
    });

    test('allowTransportFallback false resets last destination on stat transport error without failing over', () async {
      final spi = seedDualServer(
        id: 'st-no-fb',
        name: 'PinnedBox',
        monitorFirst: true,
      );
      final dest = TransferRefs.monitorForServer(
        spi,
        '/srv/e.txt',
        pinnedNodeId: 'st-no-fb:mon',
      );
      final graph = RouteDialService.snapshotGraph(spi);
      var resetCalled = false;
      var sshOpened = false;
      final errors = <String>[];

      final monBackend = _FakeMonitorBackend(
        spi: spi,
        nodeId: 'st-no-fb:mon',
        graph: graph,
        onStat: (_) async => throw const SocketException('broken pipe'),
      );

      final coord = FileTransportCoordinator(
        readServer: (id) => id == spi.id ? snapshotFor(spi) : null,
        ensureSshClient: (_) async {
          sshOpened = true;
          return _FakeSshClient();
        },
        probeMonitorCapabilities: (_, {preferNodeId, onlyNodeId}) async => (
          caps: const MonitorCapabilities(access: MonitorAccess.granted),
          nodeId: 'st-no-fb:mon',
          graph: graph,
        ),
        openMonitorBackend: (_) => monBackend,
      );

      final result = await settleTakenAtWith(
        coordinator: coord,
        destination: dest,
        items: const [(name: 'e.txt', isDir: false, path: '/srv/e.txt')],
        allowTransportFallback: false,
        confirmReplace: (_) async => true,
        onError: (title, {body}) => errors.add('$title:$body'),
        onResetLast: () => resetCalled = true,
      );

      expect(result, isNull);
      expect(resetCalled, isTrue);
      expect(sshOpened, isFalse);
      expect(errors, isNotEmpty);
    });
  });

  group('settleTakenNamesPinnedWith conflict & TOCTOU rules', () {
    test('blocks file-vs-directory and directory-vs-file overwrites while allowing free and approved same-kind entries', () async {
      final backend = _FakeFileBackend(
        onStat: (path) async => switch (path) {
          '/dst/file-over-dir' => const FileEntry(
            name: 'file-over-dir',
            kind: FileKind.dir,
          ),
          '/dst/dir-over-file' => const FileEntry(
            name: 'dir-over-file',
            kind: FileKind.file,
          ),
          '/dst/same-file' => const FileEntry(
            name: 'same-file',
            kind: FileKind.file,
            size: 12,
          ),
          _ => null,
        },
      );
      final errors = <String>[];
      var promptedNames = <String>[];

      final res = await settleTakenNamesPinnedWith(
        backend,
        const [
          (name: 'file-over-dir', isDir: false, path: '/dst/file-over-dir'),
          (name: 'dir-over-file', isDir: true, path: '/dst/dir-over-file'),
          (name: 'same-file', isDir: false, path: '/dst/same-file'),
          (name: 'fresh.txt', isDir: false, path: '/dst/fresh.txt'),
        ],
        onError: (title, {body}) => errors.add(title),
        confirmReplace: (taken) async {
          promptedNames = [for (final (item, _) in taken) item.name];
          return true;
        },
      );

      expect(errors, [
        l10n.nameAlreadyExistsFmt('file-over-dir'),
        l10n.nameAlreadyExistsFmt('dir-over-file'),
      ]);
      expect(promptedNames, ['same-file']);
      expect(res.settled?.go, {'/dst/fresh.txt', '/dst/same-file'});
      expect(res.settled?.replacing.keys, {'/dst/same-file'});
    });

    test('Monitor runPinned TOCTOU verification rejects replacement if route changed while confirmation sheet was open', () async {
      final spi = seedMonitorServer(
        id: 'toctou-mon',
        name: 'ToctouBox',
        url: 'https://10.0.0.10:3770',
        pwd: 'pw',
      );
      final initialGraph = RouteDialService.snapshotGraph(spi);
      var pinnedCalls = 0;
      final backend = _FakeMonitorBackend(
        spi: spi,
        nodeId: 'toctou-mon:mon',
        graph: initialGraph,
        onRunPinned: () => pinnedCalls++,
        onStat: (_) async =>
            const FileEntry(name: 'config.toml', kind: FileKind.file),
      );

      // Case 1: route unchanged -> approval succeeds and returns pinned node/graph.
      final okRes = await settleTakenNamesPinnedWith(
        backend,
        const [(name: 'config.toml', isDir: false, path: '/etc/config.toml')],
        confirmReplace: (_) async => true,
        onError: (t, {body}) => fail('unexpected error: $t $body'),
      );
      expect(pinnedCalls, 1);
      expect(okRes.settled?.go, {'/etc/config.toml'});
      expect(okRes.pinnedNodeId, 'toctou-mon:mon');
      expect(okRes.pinnedGraph, same(initialGraph));

      // Case 2: MonitorNode URL changes in Stores while user is deciding in sheet.
      final errors = <(String, String?)>[];
      final confirmGate = Completer<bool?>();
      final pending = settleTakenNamesPinnedWith(
        backend,
        const [(name: 'config.toml', isDir: false, path: '/etc/config.toml')],
        confirmReplace: (_) => confirmGate.future,
        onError: (title, {body}) => errors.add((title, body)),
      );
      // Let statAll finish before editing the node mid-prompt.
      await Future<void>.delayed(Duration.zero);

      final node = Stores.node.fetchOne('toctou-mon:mon')! as MonitorNode;
      Stores.node.put(node.copyWith(url: Uri.parse('https://10.0.0.99:3770')));
      confirmGate.complete(true);

      final rejected = await pending;
      expect(pinnedCalls, 2);
      expect(rejected.settled, isNull);
      expect(rejected.pinnedNodeId, isNull);
      expect(rejected.pinnedGraph, isNull);
      expect(errors, hasLength(1));
      expect(errors.single.$2, contains('Destination changed: ToctouBox'));
    });

    test('declining replacement keeps free entries while unmounted aborts entire batch', () async {
      final backend = _FakeFileBackend(
        onStat: (path) async => path == '/dst/taken.txt'
            ? const FileEntry(name: 'taken.txt', kind: FileKind.file)
            : null,
      );

      final declined = await settleTakenNamesPinnedWith(
        backend,
        const [
          (name: 'free.txt', isDir: false, path: '/dst/free.txt'),
          (name: 'taken.txt', isDir: false, path: '/dst/taken.txt'),
        ],
        confirmReplace: (_) async => false,
      );
      expect(declined.settled?.go, {'/dst/free.txt'});
      expect(declined.settled?.replacing, isEmpty);

      final unmounted = await settleTakenNamesPinnedWith(
        backend,
        const [
          (name: 'free.txt', isDir: false, path: '/dst/free.txt'),
          (name: 'taken.txt', isDir: false, path: '/dst/taken.txt'),
        ],
        isMounted: () => false,
        confirmReplace: (_) async => fail('must not prompt when unmounted'),
      );
      expect(unmounted.settled, isNull);
    });
  });

  group('transferEntriesToDirectoryWith EXDEV & rename orchestration', () {
    test('isCrossDeviceRenameError matches POSIX EXDEV (18) and Windows ERROR_NOT_SAME_DEVICE (17) only', () {
      expect(
        isCrossDeviceRenameError(
          const FileSystemException('rename', '/a', OSError('EXDEV', 18)),
        ),
        isTrue,
      );
      expect(
        isCrossDeviceRenameError(
          const FileSystemException(
            'rename',
            '/a',
            OSError('ERROR_NOT_SAME_DEVICE', 17),
          ),
        ),
        isTrue,
      );
      expect(
        isCrossDeviceRenameError(
          const FileSystemException('rename', '/a', OSError('EACCES', 13)),
        ),
        isFalse,
      );
      expect(
        isCrossDeviceRenameError(const FileSystemException('rename', '/a')),
        isFalse,
      );
      expect(isCrossDeviceRenameError(StateError('nope')), isFalse);
    });

    for (final (label, osCode) in [
      ('POSIX EXDEV (18)', 18),
      ('Windows ERROR_NOT_SAME_DEVICE (17)', 17),
    ]) {
      test('falls back to queued FileTransfer move on $label', () async {
        final sourceBackend = _FakeFileBackend(
          onRename: (_, _, {required replace}) async => throw FileSystemException(
            'cross-device link',
            '/src/a.txt',
            OSError(label, osCode),
          ),
        );
        final targetBackend = _FakeFileBackend();
        final queued = <FileTransfer>[];
        final announced = <List<int>>[];
        var sourceRefreshed = false;
        var targetRefreshed = false;

        await transferEntriesToDirectoryWith(
          entries: const [
            FileDragEntry(name: 'a.txt', fullPath: '/src/a.txt', isDir: false),
          ],
          sourceRefOf: LocalFileRef.new,
          sourceBackend: sourceBackend,
          refreshSource: () => sourceRefreshed = true,
          targetBackend: targetBackend,
          targetRefOf: LocalFileRef.new,
          targetDir: '/dst',
          refreshTarget: () => targetRefreshed = true,
          move: true,
          enqueueTransfer: (t) {
            queued.add(t);
            return queued.length;
          },
          confirmReplace: (_) async => false,
          onError: (t, {body}) => fail('unexpected error: $t $body'),
          onQueued: (ids) async => announced.add(ids),
        );

        expect(queued, hasLength(1));
        expect(queued.single.move, isTrue);
        expect(queued.single.replace, isFalse);
        expect(queued.single.from, const LocalFileRef('/src/a.txt'));
        expect(queued.single.to, const LocalFileRef('/dst/a.txt'));
        expect(announced, [
          [1],
        ]);
        expect(sourceRefreshed, isFalse);
        expect(targetRefreshed, isFalse);
      });
    }

    test('non-EXDEV rename failures surface error without silently queuing copy-then-delete', () async {
      final errors = <(String, String?)>[];
      final queued = <FileTransfer>[];
      final sourceBackend = _FakeFileBackend(
        onRename: (from, _, {required replace}) async {
          if (from == '/src/exists.txt') {
            throw const DestinationExistsException('/dst/exists.txt');
          }
          throw const FileSystemException(
            'permission denied',
            '/src/denied.txt',
            OSError('EACCES', 13),
          );
        },
      );
      final targetBackend = _FakeFileBackend();

      await transferEntriesToDirectoryWith(
        entries: const [
          FileDragEntry(
            name: 'exists.txt',
            fullPath: '/src/exists.txt',
            isDir: false,
          ),
          FileDragEntry(
            name: 'denied.txt',
            fullPath: '/src/denied.txt',
            isDir: false,
          ),
        ],
        sourceRefOf: LocalFileRef.new,
        sourceBackend: sourceBackend,
        refreshSource: () {},
        targetBackend: targetBackend,
        targetRefOf: LocalFileRef.new,
        targetDir: '/dst',
        refreshTarget: () {},
        move: true,
        enqueueTransfer: (t) {
          queued.add(t);
          return queued.length;
        },
        confirmReplace: (_) async => false,
        onError: (title, {body}) => errors.add((title, body)),
      );

      expect(queued, isEmpty);
      expect(errors, hasLength(2));
      expect(errors[0].$1, l10n.nameAlreadyExistsFmt('exists.txt'));
      expect(errors[1].$2, contains('permission denied'));
    });

    test('same-filesystem direct move refreshes panes and skips rename on approved overwrite', () async {
      final renamed = <(String, String, bool)>[];
      final queued = <FileTransfer>[];
      var sourceRefreshes = 0;
      var targetRefreshes = 0;
      var successToasts = 0;

      final existingEntry = const FileEntry(
        name: 'replace.txt',
        kind: FileKind.file,
        size: 9,
      );
      final backend = _FakeFileBackend(
        onStat: (path) async => path == '/dst/replace.txt' ? existingEntry : null,
        onRename: (from, to, {required replace}) async =>
            renamed.add((from, to, replace)),
      );

      // Direct move (no conflict) -> rename only, refreshes both panes.
      await transferEntriesToDirectoryWith(
        entries: const [
          FileDragEntry(name: 'fast.txt', fullPath: '/src/fast.txt', isDir: false),
        ],
        sourceRefOf: LocalFileRef.new,
        sourceBackend: backend,
        refreshSource: () => sourceRefreshes++,
        targetBackend: backend,
        targetRefOf: LocalFileRef.new,
        targetDir: '/dst',
        refreshTarget: () => targetRefreshes++,
        move: true,
        enqueueTransfer: (t) {
          queued.add(t);
          return queued.length;
        },
        confirmReplace: (_) async => false,
        onSuccess: (_) => successToasts++,
      );
      expect(renamed, [('/src/fast.txt', '/dst/fast.txt', false)]);
      expect(queued, isEmpty);
      expect(sourceRefreshes, 1);
      expect(targetRefreshes, 1);
      expect(successToasts, 1);

      // Approved overwrite on move -> bypasses direct rename and queues FileTransfer.
      renamed.clear();
      await transferEntriesToDirectoryWith(
        entries: const [
          FileDragEntry(
            name: 'replace.txt',
            fullPath: '/src/replace.txt',
            isDir: false,
          ),
        ],
        sourceRefOf: LocalFileRef.new,
        sourceBackend: backend,
        refreshSource: () => sourceRefreshes++,
        targetBackend: backend,
        targetRefOf: LocalFileRef.new,
        targetDir: '/dst',
        refreshTarget: () => targetRefreshes++,
        move: true,
        samePane: true,
        enqueueTransfer: (t) {
          queued.add(t);
          return queued.length;
        },
        confirmReplace: (_) async => true,
      );
      expect(renamed, isEmpty);
      expect(queued, hasLength(1));
      expect(queued.single.move, isTrue);
      expect(queued.single.replace, isTrue);
      expect(queued.single.approved, same(existingEntry));
    });

    test('pinned Monitor move renames via pinned backend and closes both preflight and rename backends', () async {
      final spi = seedMonitorServer(
        id: 'mon-move',
        name: 'MonMove',
        url: 'https://10.0.0.50:3770',
        pwd: 'pw',
      );
      final graph = RouteDialService.snapshotGraph(spi);
      final openedBackends = <_FakeMonitorBackend>[];
      final renames = <(String, String, bool)>[];

      final targetBrowserBackend = _FakeMonitorBackend(
        spi: spi,
        nodeId: 'mon-move:mon',
        graph: graph,
      );

      await transferEntriesToDirectoryWith(
        entries: const [
          FileDragEntry(name: 'doc.md', fullPath: '/a/doc.md', isDir: false),
        ],
        sourceRefOf: (p) => TransferRefs.monitorFromGraph(
          spi,
          p,
          routeGraph: graph,
          pinnedNodeId: 'mon-move:mon',
        ),
        sourceBackend: targetBrowserBackend,
        refreshSource: () {},
        targetBackend: targetBrowserBackend,
        targetRefOf: (p) => TransferRefs.monitorFromGraph(
          spi,
          p,
          routeGraph: graph,
          pinnedNodeId: 'mon-move:mon',
        ),
        targetDir: '/b',
        refreshTarget: () {},
        move: true,
        enqueueTransfer: (_) => fail('should direct-rename on same pinned route'),
        confirmReplace: (_) async => false,
        openMonitorBackend: (ref) {
          final b = _FakeMonitorBackend(
            spi: ref.spi,
            nodeId: ref.pinnedNodeId,
            graph: ref.effectiveRouteGraph,
            onRename: (from, to, {required replace}) async =>
                renames.add((from, to, replace)),
          );
          openedBackends.add(b);
          return b;
        },
        onError: (t, {body}) => fail('unexpected error: $t $body'),
        onSuccess: (_) {},
      );

      expect(renames, [('/a/doc.md', '/b/doc.md', false)]);
      // Preflight backend + rename backend both opened and closed cleanly.
      expect(openedBackends, hasLength(2));
      expect(openedBackends.every((b) => b.closed), isTrue);
    });

    test('skips invalid Windows entry names on windowsPaths target backend', () async {
      final errors = <String>[];
      final queued = <FileTransfer>[];
      final sourceBackend = _FakeFileBackend();
      final windowsTarget = _FakeFileBackend(
        traits: const FileBackendTraits(windowsPaths: true),
      );

      await transferEntriesToDirectoryWith(
        entries: const [
          FileDragEntry(name: 'CON.txt', fullPath: '/src/CON.txt', isDir: false),
          FileDragEntry(name: 'ok.txt', fullPath: '/src/ok.txt', isDir: false),
        ],
        sourceRefOf: LocalFileRef.new,
        sourceBackend: sourceBackend,
        refreshSource: () {},
        targetBackend: windowsTarget,
        targetRefOf: LocalFileRef.new,
        targetDir: '/dst',
        refreshTarget: () {},
        move: false,
        enqueueTransfer: (t) {
          queued.add(t);
          return queued.length;
        },
        confirmReplace: (_) async => false,
        onError: (title, {body}) => errors.add(title),
      );

      expect(errors, hasLength(1));
      expect(queued, hasLength(1));
      expect(queued.single.to, const LocalFileRef('/dst/ok.txt'));
    });
  });
}

class _FakeSshClient implements SSHClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFileBackend extends FileBackend {
  _FakeFileBackend({
    this.onStat,
    this.onRename,
    this.traits = const FileBackendTraits(),
  });

  final Future<FileEntry?> Function(String path)? onStat;
  final Future<void> Function(String from, String to, {required bool replace})?
  onRename;
  bool closed = false;

  @override
  final FileBackendTraits traits;

  @override
  Future<FileEntry?> stat(String path, {bool followLinks = false}) async =>
      onStat?.call(path);

  @override
  Future<void> rename(String from, String to, {bool replace = true}) async {
    if (onRename != null) {
      await onRename!(from, to, replace: replace);
    }
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  Future<List<String>> reachableRoots() async => const ['/'];

  @override
  Future<List<FileEntry>> list(String path) async => const [];

  @override
  Future<String> resolvePath(String path) async => path;

  @override
  FileBackend withoutEscalation() => this;

  @override
  Future<void> mkdir(String path) async {}

  @override
  Future<void> remove(String path, {bool recursive = false}) async {}

  @override
  Future<void> chmod(String path, int mode) async {}

  @override
  Stream<List<int>> read(String path, {int offset = 0}) => const Stream.empty();

  @override
  Future<void> write(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    void Function(String staging)? onStaging,
    void Function(FileEntry entry)? onWrittenEntry,
    bool replace = true,
  }) async {}
}

class _FakeMonitorBackend extends _FakeFileBackend
    implements MonitorFileBackend {
  _FakeMonitorBackend({
    required this.spi,
    required this.nodeId,
    required this.graph,
    this.onRunPinned,
    super.onStat,
    super.onRename,
  });

  final Spi? spi;
  final String? nodeId;
  final RouteGraph? graph;
  final void Function()? onRunPinned;

  @override
  Spi? get serverSpi => spi;

  @override
  String? get activeNodeId => nodeId;

  @override
  RouteGraph? get activeRouteGraph => graph;

  @override
  String? get activeRouteSignature {
    if (nodeId == null || graph == null) return null;
    return RouteDialService.routeChainSignatureFor(graph!, nodeId!);
  }

  @override
  Future<T> runPinned<T>(
    Future<T> Function(MonitorFileBackend pinned) action,
  ) async {
    onRunPinned?.call();
    return action(this);
  }

  @override
  Future<String?> versionOf(String path) async => null;

  @override
  Future<String?> writeIfUnchanged(
    String path,
    List<int> bytes,
    String? version,
  ) async => null;
}
