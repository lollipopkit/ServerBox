import 'package:dartssh2/dartssh2.dart' show SSHClient;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/server.dart';
import 'package:server_box/data/terminal/terminal_session.dart';

/// Snapshot of a server's current connection hints plus guarded callbacks for
/// recording newly probed agent capabilities and active transports back into
/// `serverProvider` without throwing if the server was deleted concurrently.
final class PresentServerTerminalHints {
  const PresentServerTerminalHints({
    required this.server,
    required this.onAgentCapabilities,
    required this.onTransportConnected,
  });

  final ServerState? server;
  final void Function(MonitorCapabilities caps) onAgentCapabilities;
  final void Function(
    ServerTransport transport, {
    Set<ServerTransport> excluded,
  })
  onTransportConnected;

  MonitorAccess? get granted => server?.agentAccess;
  MonitorCapabilities? get agentCapabilities => server?.agentCapabilities;
  ServerTransport? get activeTransport => server?.activeTransport;

  /// Adopts the poller's live connection (or Monitor grant) into [session].
  ///
  /// Pass [clientOverride] when the caller awaited an in-flight SSH client;
  /// pass [allowAdoptMonitor] = false to avoid re-adopting a failing Monitor
  /// grant when falling back to SSH.
  bool adoptInto(
    TerminalSession session, {
    SSHClient? clientOverride,
    bool allowAdoptMonitor = true,
  }) {
    final s = server;
    final client = clientOverride ?? s?.client;
    session.adopt(
      client,
      granted: allowAdoptMonitor ? s?.agentAccess : null,
      agentCapabilities: allowAdoptMonitor ? s?.agentCapabilities : null,
      activeTransport: allowAdoptMonitor
          ? s?.activeTransport
          : (client != null ? ServerTransport.ssh : null),
      viaHop: s?.clientViaHop ?? false,
      activeRouteNodeId: s?.activeRouteNodeId,
    );
    return session.backend != null;
  }
}

extension PresentServerX on WidgetRef {
  /// [serverProvider] for [id], or null once that server is gone.
  ///
  /// A terminal outlives its server: the route carries a snapshot, and a tab
  /// restored after the server was deleted — here or by a sync — has nothing
  /// behind it. Asked anyway, the provider's first build throws "not found"
  /// (SERVERBOX-D). Nothing connected is what a missing server has, and
  /// connecting from the snapshot then fails the ordinary way, on screen.
  ServerState? readPresentServer(String id) {
    if (!GetIt.I.isRegistered<ServerStore>()) return null;
    return read(serversProvider).servers[id] == null
        ? null
        : read(serverProvider(id));
  }

  /// Captures [spi]'s live [ServerState] snapshot and guarded capability and
  /// active-transport reporting callbacks (with consistent `primaryFailed`
  /// calculation).
  PresentServerTerminalHints presentServerTerminalHints(
    Spi spi, {
    required bool Function() isActive,
  }) {
    final server = readPresentServer(spi.id);
    final initialActiveTransport = server?.activeTransport;
    final fallback = SpiRouteQuery.fallbackTransportOf(spi);
    return PresentServerTerminalHints(
      server: server,
      onAgentCapabilities: (caps) {
        if (!isActive() || readPresentServer(spi.id) == null) return;
        read(serverProvider(spi.id).notifier).recordAgentCapabilities(spi, caps);
      },
      onTransportConnected: (
        transport, {
        Set<ServerTransport> excluded = const {},
      }) {
        if (!isActive() || readPresentServer(spi.id) == null) return;
        read(serverProvider(spi.id).notifier).recordActiveTransport(
          spi,
          transport,
          primaryFailed:
              fallback != null &&
              transport == fallback &&
              (excluded.isNotEmpty || initialActiveTransport != fallback),
        );
      },
    );
  }

  /// Watches [ServerState.conn] for [id] when the server is still registered,
  /// or returns [ServerConn.disconnected] otherwise without throwing.
  ServerConn watchPresentServerConn(String id) {
    if (!GetIt.I.isRegistered<ServerStore>()) return ServerConn.disconnected;
    final present = watch(serversProvider.select((s) => s.servers.containsKey(id)));
    if (!present) return ServerConn.disconnected;
    return watch(serverProvider(id).select((s) => s.conn));
  }

  /// Watches [ServerState.effectiveTransport] for [id] when the server is
  /// still registered, or returns null otherwise without throwing.
  ServerTransport? watchPresentEffectiveTransport(String id) {
    if (!GetIt.I.isRegistered<ServerStore>()) return null;
    final present = watch(serversProvider.select((s) => s.servers.containsKey(id)));
    if (!present) return null;
    return watch(serverProvider(id).select((s) => s.effectiveTransport));
  }

  /// Watches [ServerState.transportLabel] for [id] when the server is still
  /// registered, or returns null otherwise without throwing.
  String? watchPresentTransportLabel(String id) {
    if (!GetIt.I.isRegistered<ServerStore>()) return null;
    final present = watch(serversProvider.select((s) => s.servers.containsKey(id)));
    if (!present) return null;
    return watch(serverProvider(id).select((s) => s.transportLabel));
  }
}
