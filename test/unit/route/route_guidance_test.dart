import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/view/page/server/edit/route_guidance.dart';

void main() {
  group('isPrivateLanHost & isPrivateLanMonitorUrl', () {
    test('detects RFC 1918 IPv4 and non-Tailscale IPv6 ULA literals', () {
      expect(isPrivateLanHost('10.0.0.1'), isTrue);
      expect(isPrivateLanHost('10.255.255.254'), isTrue);
      expect(isPrivateLanHost('172.16.0.1'), isTrue);
      expect(isPrivateLanHost('172.31.255.1'), isTrue);
      expect(isPrivateLanHost('192.168.1.50'), isTrue);
      expect(isPrivateLanHost('fd12:3456:789a::1'), isTrue);
      expect(isPrivateLanHost('[fd12::1]'), isTrue);
      expect(isPrivateLanHost('[fc00::5%en0]'), isTrue);
      expect(isPrivateLanMonitorUrl('https://192.168.1.50:3770'), isTrue);
      expect(isPrivateLanMonitorUrl('10.0.1.8:3770'), isTrue);
    });

    test('excludes public IPs, domains, and Tailscale addresses', () {
      expect(isPrivateLanHost(''), isFalse);
      expect(isPrivateLanHost('example.com'), isFalse);
      expect(isPrivateLanHost('8.8.8.8'), isFalse);
      expect(isPrivateLanHost('172.15.0.1'), isFalse);
      expect(isPrivateLanHost('172.32.0.1'), isFalse);
      expect(isPrivateLanHost('100.64.0.1'), isFalse);
      expect(isPrivateLanHost('100.127.255.254'), isFalse);
      expect(isPrivateLanHost('fd7a:115c:a1e0::1'), isFalse);
      expect(isPrivateLanHost('home-nas.tailnet.ts.net'), isFalse);
      expect(isPrivateLanMonitorUrl('https://100.88.24.5:3770'), isFalse);
    });
  });

  group('suggestRouteActionForFailedConnection', () {
    Spi spiWithRoutes(List<ServerRoute> routes) =>
        Spi(id: 'srv-1', name: 'srv-1', routes: routes);

    test('suggests tailscale for direct Tailnet SSH connect failure', () {
      const node = SshNode(
        id: 'n-ssh',
        ownerServerId: 'srv-1',
        host: '100.88.24.5',
        port: 22,
        credentialId: 'c1',
      );
      final action = suggestRouteActionForFailedConnection(
        err: const SSHErr(type: SSHErrType.connect, message: 'timeout'),
        spi: spiWithRoutes(const [ServerRoute(nodeId: 'n-ssh')]),
        nodesById: const {'n-ssh': node},
      );
      expect(action, RouteQuickAction.tailscale);
    });

    test('suggests multiRoute for direct private LAN connect failure', () {
      const node = SshNode(
        id: 'n-ssh',
        ownerServerId: 'srv-1',
        host: '192.168.1.50',
        port: 22,
        credentialId: 'c1',
      );
      final action = suggestRouteActionForFailedConnection(
        err: const SSHErr(type: SSHErrType.connect, message: 'timeout'),
        spi: spiWithRoutes(const [ServerRoute(nodeId: 'n-ssh')]),
        nodesById: const {'n-ssh': node},
      );
      expect(action, RouteQuickAction.multiRoute);
    });

    test('suggests multiRoute for Monitor network failure on private LAN', () {
      final node = MonitorNode(
        id: 'n-mon',
        ownerServerId: 'srv-1',
        url: Uri.parse('https://10.0.1.8:3770'),
        credentialId: 'c1',
      );
      final action = suggestRouteActionForFailedConnection(
        err: const MonitorHttpErr(type: MonitorHttpErrType.net),
        spi: spiWithRoutes(const [ServerRoute(nodeId: 'n-mon')]),
        nodesById: {'n-mon': node},
      );
      expect(action, RouteQuickAction.multiRoute);
    });

    test('suggests via for direct public host connect failure', () {
      const node = SshNode(
        id: 'n-ssh',
        ownerServerId: 'srv-1',
        host: '45.33.12.8',
        port: 22,
        credentialId: 'c1',
      );
      final action = suggestRouteActionForFailedConnection(
        err: const SSHErr(type: SSHErrType.connect, message: 'timeout'),
        spi: spiWithRoutes(const [ServerRoute(nodeId: 'n-ssh')]),
        nodesById: const {'n-ssh': node},
      );
      expect(action, RouteQuickAction.via);
    });

    test('returns null when hop already configured, local, or non-network err', () {
      const hopped = SshNode(
        id: 'n-ssh',
        ownerServerId: 'srv-1',
        host: '192.168.1.50',
        port: 22,
        credentialId: 'c1',
        via: 'hop-1',
      );
      expect(
        suggestRouteActionForFailedConnection(
          err: const SSHErr(type: SSHErrType.connect),
          spi: spiWithRoutes(const [ServerRoute(nodeId: 'n-ssh')]),
          nodesById: const {'n-ssh': hopped},
        ),
        isNull,
      );

      const direct = SshNode(
        id: 'n-ssh',
        ownerServerId: 'srv-1',
        host: '192.168.1.50',
        port: 22,
        credentialId: 'c1',
      );
      expect(
        suggestRouteActionForFailedConnection(
          err: const SSHErr(type: SSHErrType.auth),
          spi: spiWithRoutes(const [ServerRoute(nodeId: 'n-ssh')]),
          nodesById: const {'n-ssh': direct},
        ),
        isNull,
      );

      const local = LocalNode(id: 'n-local', ownerServerId: 'srv-1');
      expect(
        suggestRouteActionForFailedConnection(
          err: const SSHErr(type: SSHErrType.connect),
          spi: spiWithRoutes(const [ServerRoute(nodeId: 'n-local')]),
          nodesById: const {'n-local': local},
        ),
        isNull,
      );
    });
  });
}
