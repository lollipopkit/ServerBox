import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/diag.dart';
import 'package:server_box/core/monitor/detached_run.dart'
    show MonitorClientRunner;
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/route/connection.dart';
import 'package:server_box/core/route/dial_trace.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/hop_pool.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/route/route_dialer.dart';
import 'package:server_box/core/route/route_planner.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/dial_hooks.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/loopback_bridge.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/host_cert_authority.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/res/default.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:sqlite3/sqlite3.dart' show Database;

export 'package:server_box/core/route/dial_context.dart' show RouteDialOptions;

/// Reference-counted lease on a route-dialed [MonitorHttpClient] shared across
/// status polling, `ensureExec`, history seeding, and `ServerTcpDialer` so a
/// Monitor agent is logged into once per server (#2107).
final class RouteMonitorLease {
  RouteMonitorLease._(this._lease);

  final HopLease<MonitorConnection> _lease;

  MonitorConnection get connection => _lease.value;
  MonitorHttpClient get client => _lease.value.client;
  ServerRoute get route => _lease.value.route;
  MonitorNode get destination => _lease.value.destination;
  String get configDigest => _lease.key.configDigest;

  bool get isReleased => _lease.isReleased;
  bool get isSuperseded => _lease.isSuperseded;
  bool get isAlive =>
      !_lease.isReleased && !_lease.isSuperseded && client.isAlive;

  /// Retains an independent lease on the exact same pooled connection until
  /// released, even if the originating holder replaces or releases its lease.
  RouteMonitorLease retain() => RouteMonitorLease._(_lease.retain());

  /// Evicts this lease's pooled connection (for example after a transport
  /// error when leaving a LAN) so the next [RouteDialService.acquireMonitor]
  /// dials fresh across all Monitor routes; other holders keep their session
  /// until they release it.
  void invalidate() => _lease.invalidate();

  void release() => _lease.release();
}

/// Lazily acquired, single-flight holder for a [RouteMonitorLease] (#2107).
///
/// Reuses the live pooled lease across calls, automatically invalidates it on
/// transport errors (so the next call fails over to another Monitor route),
/// and re-acquires transparently after network changes or invalidations.
final class RouteMonitorHolder implements MonitorClientRunner {
  RouteMonitorHolder(this._acquire);

  final Future<RouteMonitorLease> Function(DialCancel cancel) _acquire;
  RouteMonitorLease? _lease;
  Future<RouteMonitorLease>? _opening;
  DialCancel? _openCancel;
  var _released = false;

  /// Bumped by [dropLease]: an acquisition started under an older one is
  /// discarded rather than becoming [_lease].
  var _generation = 0;

  /// Currently held live lease, or null if not yet acquired or stale.
  RouteMonitorLease? get currentLease {
    final held = _lease;
    return (!_released && held != null && held.isAlive) ? held : null;
  }

  @override
  String? get currentNodeId => currentLease?.route.nodeId;

  /// Acquires (or reuses) a live [RouteMonitorLease], sharing one in-flight
  /// acquisition across concurrent callers.
  Future<RouteMonitorLease> current() async {
    while (true) {
      if (_released) throw StateError('RouteMonitorHolder used after release');
      final held = _lease;
      if (held != null && held.isAlive) return held;
      final generation = _generation;
      final opening = _opening ??= _open(generation).whenComplete(() {
        if (generation == _generation) {
          _opening = null;
          _openCancel = null;
        }
      });
      try {
        final lease = await opening;
        if (_released) {
          throw StateError('RouteMonitorHolder used after release');
        }
        if (generation == _generation) return lease;
      } on DialCancelledException {
        if (_released || generation == _generation) rethrow;
      }
      // Dropped while acquiring: start again under the new generation.
    }
  }

  /// Acquires a live lease and immediately retains an independent reference on
  /// its exact pool entry, so a concurrent failover or holder release cannot
  /// dispose the client while the caller's operation is still running.
  Future<RouteMonitorLease> retainCurrent() async {
    while (true) {
      if (_released) throw StateError('RouteMonitorHolder used after release');
      final lease = await current();
      if (_released) throw StateError('RouteMonitorHolder used after release');
      if (!lease.isReleased && !lease.isSuperseded) return lease.retain();
    }
  }

  Future<RouteMonitorLease> _open(int generation) async {
    final cancel = _openCancel = DialCancel();
    final lease = await _acquire(cancel);
    if (_released || generation != _generation) {
      lease.release();
      if (_released) {
        throw StateError('RouteMonitorHolder used after release');
      }
      throw const DialCancelledException();
    }
    _lease?.release();
    return _lease = lease;
  }

  /// Runs [action] on the live [MonitorHttpClient] while holding an
  /// independent retained lease on its pool entry, evicting the entry if
  /// [action] throws a Monitor transport error.
  Future<T> run<T>(
    Future<T> Function(MonitorHttpClient client) action, {
    void Function(RouteMonitorLease lease)? onLease,
  }) async {
    final retained = await retainCurrent();
    try {
      onLease?.call(retained);
      return await action(retained.client);
    } catch (e) {
      if (RouteDialService.isMonitorTransportError(e)) retained.invalidate();
      rethrow;
    } finally {
      retained.release();
    }
  }

  @override
  Future<T> runOnClient<T>(
    Future<T> Function(MonitorHttpClient client) action, {
    void Function(String nodeId)? onNodeId,
  }) => run(
    action,
    onLease: onNodeId == null ? null : (lease) => onNodeId(lease.route.nodeId),
  );

  /// Lets go of the lease held now, keeping this holder usable: the next
  /// [current] acquires afresh.
  @override
  void dropLease() {
    _generation++;
    _openCancel?.cancel();
    _openCancel = null;
    _opening = null;
    _lease?.release();
    _lease = null;
  }

  @override
  void release() {
    _released = true;
    _openCancel?.cancel();
    _openCancel = null;
    _lease?.release();
    _lease = null;
  }
}

/// High-level entry points connecting `Spi` / `Stores` / `RouteGraph` snapshots
/// to [RouteDialer] (#2107).
abstract final class RouteDialService {
  static const defaultDialer = RouteDialer();

  /// Process-wide pool for shared SSH hop connections (#2107) — unified with
  /// [RouteDialContext.sharedSshHopPool].
  static HopPool<SSHClient> get sharedSshHopPool =>
      RouteDialContext.sharedSshHopPool;

  /// Process-wide pool for shared Monitor hop connections (#2107) — unified
  /// with [RouteDialContext.sharedMonitorHopPool].
  static HopPool<MonitorHttpClient> get sharedMonitorHopPool =>
      RouteDialContext.sharedMonitorHopPool;

  /// Process-wide pool for route-dialed destination Monitor connections
  /// shared across status polling, `ensureExec`, history seeding, and
  /// `ServerTcpDialer` (#2107).
  static final HopPool<MonitorConnection> _sharedRouteMonitorPool =
      HopPool<MonitorConnection>(
        idleTimeout: const Duration(seconds: 60),
        timerZone: Zone.root,
      );

  /// Invalidates all pooled route Monitor and hop sessions on a device network
  /// change so the next dial starts fresh from the top of `Spi.routes` while
  /// allowing active leases to finish cleanly (#2107).
  static void onNetworkChanged() {
    DialNetworkProbe.invalidate();
    _sharedRouteMonitorPool.invalidateAll();
    sharedSshHopPool.invalidateAll();
    sharedMonitorHopPool.invalidateAll();
  }

  /// Closes and resets shared hop and Monitor pools (for tests or full teardown).
  @visibleForTesting
  static int activeMonitorLeasesForTesting(String serverId) =>
      _sharedRouteMonitorPool.activeLeasesFor(serverId);

  static Future<void> resetPoolsForTesting() {
    _monitorRefused.clear();
    _digestMemo.clear();
    _digestMemoDb = null;
    DialTraceBuffer.shared.clear();
    return Future.wait([
      _sharedRouteMonitorPool.closeAll(),
      sharedSshHopPool.closeAll(),
      sharedMonitorHopPool.closeAll(),
    ]);
  }

  /// Computes the deterministic configuration digest of [spi]'s enabled
  /// Monitor routes (and their full `via` / credential / Tailscale closures).
  ///
  /// Asked on every reuse of a polled Monitor source, so it is remembered per
  /// server until the database connection changes, the database is written
  /// (`total_changes()`), or [spi]'s routes do.
  static String monitorConfigDigest(Spi spi) {
    final db = Stores.isRegistered ? SqliteDb.instance : null;
    if (!identical(db, _digestMemoDb)) {
      _digestMemo.clear();
      _digestMemoDb = db;
    }
    final changes = db != null ? Stores.totalChanges : null;
    final memo = _digestMemo[spi.id];
    if (changes != null &&
        memo != null &&
        memo.changes == changes &&
        memo.dialMode == spi.dialMode &&
        listEquals(memo.routes, spi.routes)) {
      return memo.digest;
    }
    final (:effectiveSpi, :planner, serverNames: _, hookServers: _) =
        _prepareFromSpi(spi);
    final digest = _monitorPoolKey(effectiveSpi, planner).configDigest;
    if (changes != null) {
      _digestMemo[spi.id] = (
        changes: changes,
        routes: spi.routes,
        dialMode: spi.dialMode,
        digest: digest,
      );
    }
    return digest;
  }

  static Database? _digestMemoDb;
  static final _digestMemo =
      <
        String,
        ({
          int changes,
          List<ServerRoute> routes,
          DialMode? dialMode,
          String digest,
        })
      >{};

  /// Whether [error] indicates a Monitor transport/network failure that should
  /// evict the active pooled route connection so the next dial fails over to
  /// another Monitor route (e.g. LAN -> WAN). A relay's `targetUnreachable`
  /// is not one: the agent answered, only the address it was asked for did not.
  static bool isMonitorTransportError(Object error) {
    if (error is MonitorHttpErr) return error.type == MonitorHttpErrType.net;
    if (error is NodeDialFailure) {
      return error.failureClass == DialFailureClass.unreachable;
    }
    return error is SocketException ||
        error is TimeoutException ||
        error is HandshakeException ||
        error is HttpException;
  }

  /// Diagnostic transport-hop label for [spi]'s leading enabled SSH route.
  static String diagViaForSpi(Spi spi) {
    if (spi.routes.isNotEmpty && Stores.isRegistered) {
      for (final r in spi.routes) {
        if (!r.enabled) continue;
        final dest = Stores.node.fetchOne(r.nodeId);
        if (dest is! SshNode) continue;
        final viaId = dest.via;
        if (viaId == null) return 'direct';
        final hop = Stores.node.fetchOne(viaId);
        return switch (hop) {
          SshNode() || MonitorNode() => 'jump',
          ProxyNode() => 'ssh_proxy',
          TailscaleNode() => 'tailscale',
          CommandNode() => 'proxy',
          TailcatNode() => 'tailcat',
          CloudflareNode() => 'cloudflare',
          _ => 'direct',
        };
      }
    }
    return 'direct';
  }

  /// Converts a [RouteDialException] from an SSH dial into a non-retryable
  /// [SSHErr] (for configuration/proxy denials) or rethrows the primary error
  /// with its original stack trace, strictly via typed fields (#2107).
  static Never rethrowSshDialException(RouteDialException e, {Spi? spi}) {
    final primary = e.primaryError;
    if (primary is RouteConfigurationException) {
      throw SSHErr(
        type: SSHErrType.connect,
        message: primary.message,
        cause: primary,
        retryable: false,
      );
    }
    if (primary is ProxyDenialException) {
      throw SSHErr(
        type: SSHErrType.auth,
        message: primary.message,
        cause: primary.cause,
        retryable: false,
      );
    }
    Error.throwWithStackTrace(primary, e.primaryStackTrace);
  }

  /// Unified SSH dial entry point shared by `ServerNotifier` and
  /// `TerminalSession` (#2107):
  /// - emits `Diag.crumb` telemetry,
  /// - wires `conn.client.done` to release underlying hop leases / transports,
  /// - converts `RouteDialException` (`RouteConfigurationException` /
  ///   `ProxyDenialException`) into non-retryable `SSHErr` strictly via typed
  ///   fields (never string matching).
  static Future<SshConnection> dialSsh(
    Spi spi, {
    String? preferNodeId,
    DialMode? mode,
    DialCancel? cancel,
    Map<String, String>? privateKeysByKeyId,
    Map<String, TailscaleAccount>? tailscaleAccountsById,
    Map<String, String>? knownHostFingerprints,
    List<HostCertAuthority>? hostCertAuthorities,
    RouteDialOptions options = const RouteDialOptions(),
    RouteDialer dialer = defaultDialer,
  }) async {
    final via = diagViaForSpi(spi);
    if (Diag.enabled) {
      final primaryNode = SpiRouteQuery.primarySshNodeOf(spi);
      final viaNode = primaryNode?.via != null && Stores.isRegistered
          ? Stores.node.fetchOne(primaryNode!.via!)
          : null;
      Diag.crumb(
        SbDiag.server,
        'ssh connect',
        data: {
          'server': Redact.id(spi.id),
          'host': viaNode is TailcatNode
              ? TailcatNode.displayHost
              : Redact.host(primaryNode?.host ?? spi.name),
          'via': via,
        },
      );
    }

    // When test dial hooks are active, isolate the hop pool per call unless
    // the caller supplied one so mock jump clients never bleed across tests.
    final isolatedPool =
        options.sshHopPool == null && SshDialHooks.current != null
        ? HopPool<SSHClient>(idleTimeout: const Duration(seconds: 30))
        : null;
    final effectiveOptions = options.copyWith(
      sshHopPool: () => options.sshHopPool ?? isolatedPool ?? sharedSshHopPool,
    );

    final effectiveMode = resolveDialMode(mode, spi.dialMode);
    try {
      final result = await dialSpi(
        spi,
        allowed: const {NodeKind.ssh},
        preferNodeId: preferNodeId,
        mode: effectiveMode,
        cancel: cancel,
        privateKeysByKeyId: privateKeysByKeyId,
        tailscaleAccountsById: tailscaleAccountsById,
        knownHostFingerprints: knownHostFingerprints,
        hostCertAuthorities: hostCertAuthorities,
        options: effectiveOptions,
        dialer: dialer,
      );
      final conn = result.connection as SshConnection;
      unawaited(
        conn.client.done.catchError((_) {}).whenComplete(() {
          conn.release();
          isolatedPool?.dispose();
        }),
      );
      return conn;
    } on RouteDialException catch (e) {
      isolatedPool?.dispose();
      final primary = e.primaryError;
      if (Diag.enabled) {
        Diag.crumb(
          SbDiag.server,
          'ssh connect failed',
          level: DiagLevel.warning,
          data: {'via': via, 'at': 'route', 'error': Redact.error(primary)},
        );
      }
      rethrowSshDialException(e, spi: spi);
    } catch (e) {
      isolatedPool?.dispose();
      if (Diag.enabled) {
        Diag.crumb(
          SbDiag.server,
          'ssh connect failed',
          level: DiagLevel.warning,
          data: {'via': via, 'at': 'route', 'error': Redact.error(e)},
        );
      }
      rethrow;
    }
  }

  /// Canonical JSON signature of [nodeId]'s full route chain inside [graph]
  /// (destination, upstream hops, credentials, Tailscale accounts, and pending
  /// refs), or null if [nodeId] is absent or disabled in [graph].
  static String? routeChainSignatureFor(RouteGraph graph, String nodeId) {
    if (!graph.routes.any((r) => r.enabled && r.nodeId == nodeId)) {
      return null;
    }
    final dest = graph.nodes[nodeId];
    if (dest == null) return null;
    return jsonEncode(
      routeChainPayload(
        dest,
        nodesById: graph.nodes,
        credentialsById: graph.credentials,
        tailscaleAccountsById: graph.tailscaleAccounts,
        pendingNodeVias: graph.pendingNodeVias,
        pendingNodeCreds: graph.pendingNodeCreds,
      ),
    );
  }

  /// Canonical hash of the upstream `via` hop path (routing targets without
  /// credentials) for [node] on [spi] (or [graph] when provided), or null when
  /// [node] is direct (`node.via == null`).
  ///
  /// Used by `RemoteAgentTasks` to distinguish independent Monitor nodes that
  /// share a loopback URL (e.g. `http://127.0.0.1:3779`) reached through
  /// different upstream SSH/relay/Tailscale hops.
  static String? monitorViaRoutingKeyFor(
    Spi spi,
    MonitorNode node, {
    RouteGraph? graph,
  }) {
    if (node.via == null) return null;
    final Map<String, Node> nodesById;
    final Map<String, String> pendingNodeVias;
    final Map<String, TailscaleAccount> tailscaleAccountsById;
    if (graph != null) {
      nodesById = graph.nodes;
      pendingNodeVias = graph.pendingNodeVias;
      tailscaleAccountsById = graph.tailscaleAccounts;
    } else {
      final (:planner, effectiveSpi: _, serverNames: _, hookServers: _) =
          _prepareFromSpi(spi);
      nodesById = planner.nodesById;
      pendingNodeVias = planner.pendingNodeVias;
      tailscaleAccountsById = planner.tailscaleAccountsById;
    }
    final hops = <Map<String, Object?>>[];
    final visited = <String>{node.id};
    String? curId = node.via;
    while (curId != null && visited.add(curId)) {
      final hop = nodesById[curId];
      if (hop == null) {
        hops.add({
          'kind': 'missing',
          'id': curId,
          'pending': ?pendingNodeVias[curId],
        });
        break;
      }
      hops.add(switch (hop) {
        SshNode() => {
          'kind': 'ssh',
          'host': hop.host.trim().toLowerCase(),
          'port': hop.port,
        },
        MonitorNode() => {
          'kind': 'monitor',
          'url': hop.url
              .replace(
                scheme: hop.url.scheme.toLowerCase(),
                host: hop.url.host.toLowerCase(),
              )
              .toString()
              .trim(),
        },
        TailscaleNode() => () {
          final accountId = hop.accountId.trim();
          final account = tailscaleAccountsById[accountId];
          final rawControl = account?.controlUrl?.trim() ?? '';
          String? controlUrl;
          if (account != null) {
            if (rawControl.isEmpty) {
              controlUrl = '';
            } else {
              final uri = Uri.tryParse(rawControl);
              controlUrl = uri != null
                  ? uri
                        .replace(
                          scheme: uri.scheme.toLowerCase(),
                          host: uri.host.toLowerCase(),
                        )
                        .toString()
                        .replaceFirst(RegExp(r'/+$'), '')
                  : rawControl.replaceFirst(RegExp(r'/+$'), '');
            }
          }
          return <String, Object?>{
            'kind': 'tailscale',
            'accountId': accountId,
            'controlUrl': ?controlUrl,
          };
        }(),
        ProxyNode() => {
          'kind': 'proxy',
          'type': hop.type.name,
          'host': hop.host.trim().toLowerCase(),
          'port': hop.port,
        },
        CommandNode() => {
          'kind': 'command',
          'command': hop.command,
        },
        TailcatNode() => {
          'kind': 'tailcat',
          'address': hop.address,
          'derpMapUrl': hop.derpMapUrl,
        },
        CloudflareNode() => {
          'kind': 'cloudflare',
          'hostname': hop.hostname,
        },
        LocalNode() => {'kind': 'local'},
      });
      curId = hop.via;
    }
    return routeConfigDigest({'hops': hops});
  }

  /// Computes a deterministic digest of the host-trust (`knownHostFingerprints`)
  /// and private-key PEM inputs effective for SSH hops along enabled Monitor
  /// routes in [effectiveSpi]/[planner], or empty string when no SSH hop exists.
  static String _monitorSshTrustAndKeyDigest(
    Spi effectiveSpi,
    RoutePlanner planner, {
    required Map<String, String> knownHostFingerprints,
    required Map<String, String> privateKeysByKeyId,
    Set<String>? allowedNodeIds,
  }) {
    final sshHops = <SshNode>[];
    final visited = <String>{};
    for (final r in effectiveSpi.routes) {
      if (!r.enabled) continue;
      if (allowedNodeIds != null && !allowedNodeIds.contains(r.nodeId)) {
        continue;
      }
      final dest = planner.nodesById[r.nodeId];
      if (dest is! MonitorNode) continue;
      String? curId = dest.via;
      while (curId != null && visited.add(curId)) {
        final hop = planner.nodesById[curId];
        if (hop == null) break;
        if (hop is SshNode) sshHops.add(hop);
        curId = hop.via;
      }
    }
    if (sshHops.isEmpty) return '';
    sshHops.sort((a, b) => a.id.compareTo(b.id));
    final hostEntries = <String, String>{};
    final keyEntries = <String, String>{};
    for (final hop in sshHops) {
      for (final entry in knownHostFingerprints.entries) {
        if (splitHostKeyStorageKey(entry.key).$1 == hop.id) {
          hostEntries[entry.key] = entry.value;
        }
      }
      final cred = planner.credentialsById[hop.credentialId];
      if (cred is SshCredential) {
        for (final ref in cred.keyRefsAt(hop.id)) {
          keyEntries[ref] = privateKeysByKeyId[ref] ?? '';
        }
      }
    }
    final sortedHosts = hostEntries.keys.toList()..sort();
    final sortedKeys = keyEntries.keys.toList()..sort();
    return routeConfigDigest({
      'hosts': [for (final k in sortedHosts) [k, hostEntries[k]]],
      'keys': [for (final k in sortedKeys) [k, keyEntries[k]]],
    });
  }

  /// Acquires a single-flight, reference-counted [RouteMonitorLease] for
  /// [spi]'s Monitor routes (#2107):
  /// - concurrent callers (status poll, `ensureExec`, history, `ServerTcpDialer`)
  ///   share one dial and one login per agent;
  /// - reads `/capabilities` once after dialing so `supportsStreamHalfClose`
  ///   is populated before tunneling;
  /// - callers call `lease.invalidate()` on transport errors to evict stale
  ///   routes (e.g. LAN -> WAN failover).
  static Future<RouteMonitorLease> acquireMonitor(
    Spi spi, {
    RouteGraph? graph,
    Map<String, String>? privateKeysByKeyId,
    String? preferNodeId,
    String? onlyNodeId,
    Set<String>? allowedNodeIds,
    DialMode? mode,
    DialCancel? cancel,
    Map<String, TailscaleAccount>? tailscaleAccountsById,
    RouteDialOptions options = const RouteDialOptions(),
    RouteDialer dialer = defaultDialer,
  }) async {
    final effectiveTimeout = resolveTimeout(options.timeout);
    final Set<String>? effectiveAllowed = onlyNodeId != null
        ? (allowedNodeIds == null
            ? {onlyNodeId}
            : allowedNodeIds.intersection({onlyNodeId}))
        : allowedNodeIds;
    final ({
      Spi effectiveSpi,
      RoutePlanner planner,
      Map<String, String> serverNames,
      Map<String, Spi> hookServers,
    })
    prepared;
    if (graph != null) {
      final effectiveSpi = Spi(
        id: graph.serverId,
        name: graph.serverName,
        routes: graph.routes,
        dialMode: graph.dialMode,
        sshUsage: graph.sshUsage,
      );
      prepared = (
        effectiveSpi: effectiveSpi,
        planner: RoutePlanner(
          nodesById: graph.nodes,
          credentialsById: graph.credentials,
          tailscaleAccountsById: graph.tailscaleAccounts,
          pendingNodeVias: graph.pendingNodeVias,
          pendingNodeCreds: graph.pendingNodeCreds,
        ),
        serverNames: graph.serverNames,
        hookServers: {spi.id: spi},
      );
    } else {
      prepared = _prepareFromSpi(
        spi,
        tailscaleAccountsById: tailscaleAccountsById,
      );
    }
    final (:effectiveSpi, :planner, :serverNames, :hookServers) = prepared;

    final Map<String, String>? preloadedKeyMap = privateKeysByKeyId != null
        ? Map<String, String>.of(privateKeysByKeyId)
        : null;
    final Map<String, String>? capturedStoredKeyMap =
        preloadedKeyMap == null && graph != null
        ? <String, String>{
            for (final e in graph.privateKeys.entries)
              SshCredential.keyRefForId(e.key): e.value.key,
          }
        : null;

    final liveHostKeys = loadKnownHostFingerprints();
    final liveStoredKeys = Stores.isRegistered
        ? <String, String>{
            for (final k in Stores.key.fetch())
              SshCredential.keyRefForId(k.id): k.key,
          }
        : const <String, String>{};
    final effectiveHostKeys = graph?.knownHostFingerprints ?? liveHostKeys;
    final effectiveKeysForPool =
        preloadedKeyMap ?? capturedStoredKeyMap ?? liveStoredKeys;
    final effectiveApproved = Stores.isRegistered
        ? ProxyCommandTrust.loadAll()
        : (graph?.approvedProxyCommands ?? const <String, String>{});
    final effectiveAllowPrompt =
        options.allowProxyCommandPrompt ?? (options.unattended == null);
    final noProxyCommandPrompt =
        options.unattended == null &&
        !effectiveAllowPrompt &&
        _monitorReachesUnapprovedCommandNode(
          effectiveSpi,
          planner,
          allowedNodeIds: effectiveAllowed,
          approvedSnapshot: effectiveApproved,
        );

    final baseKey = _monitorPoolKey(
      effectiveSpi,
      planner,
      allowedNodeIds: effectiveAllowed,
      knownHostFingerprints: effectiveHostKeys,
      privateKeysByKeyId: effectiveKeysForPool,
      unattended: options.unattended != null,
      noProxyCommandPrompt: noProxyCommandPrompt,
    );
    final HopPoolKey key;
    if (graph != null || preloadedKeyMap != null) {
      final liveSpi = Stores.isRegistered
          ? Stores.server.fetchOne(effectiveSpi.id)
          : spi;
      final matchesLive =
          liveSpi != null &&
          monitorConfigDigest(liveSpi) == baseKey.configDigest;
      // When a frozen snapshot (or explicit key override) differs from live
      // store config, host-key trust, or SSH keys, isolate its pool nodeId so
      // queued transfers never reuse a differently-authenticated warm lease or
      // evict live connections.
      key = matchesLive
          ? baseKey
          : HopPoolKey(
              nodeId: 'snap:${effectiveSpi.id}:${baseKey.configDigest}',
              configDigest: baseKey.configDigest,
              partition: baseKey.partition,
            );
    } else {
      key = baseKey;
    }
    final token = cancel ?? DialCancel();
    final lease = await _sharedRouteMonitorPool.acquire(
      key,
      dial: (flightCancel) async {
        final candidates = [
          for (final c in planner.candidates(
            effectiveSpi,
            preferNodeId: preferNodeId,
            allowed: const {NodeKind.monitor},
          ))
            if (effectiveAllowed == null ||
                effectiveAllowed.contains(c.route.nodeId))
              c,
        ];
        if (candidates.isEmpty) {
          throw RouteConfigurationException(
            'No enabled Monitor routes for server ${spi.name}',
          );
        }
        final hostKeys = graph != null
            ? Map<String, String>.of(graph.knownHostFingerprints)
            : loadKnownHostFingerprints();
        final dialSnapshot =
            graph ??
            _buildDialSnapshot(
              planner,
              effectiveSpi,
              knownHostFingerprints: hostKeys,
              serverNames: serverNames,
            );
        final context = _buildContext(
          spi: effectiveSpi,
          nodesById: planner.nodesById,
          credentialsById: planner.credentialsById,
          tailscaleAccountsById: planner.tailscaleAccountsById,
          privateKeysByKeyId: preloadedKeyMap,
          storedPrivateKeysByKeyId: capturedStoredKeyMap,
          knownHostFingerprints: hostKeys,
          approvedProxyCommands: dialSnapshot.approvedProxyCommands,
          serverNamesById: serverNames,
          hookServersById: hookServers,
          cloudflareTokens: dialSnapshot.cloudflareTokens,
          options: options.copyWith(timeout: () => effectiveTimeout),
          defaultAllowBrowserAuth: false,
        );
        final MonitorConnection conn;
        try {
          final res = await dialer.dial(
            candidates,
            context: context,
            mode: resolveDialMode(mode, effectiveSpi.dialMode),
            cancel: flightCancel,
          );
          conn = res.connection as MonitorConnection;
          conn.dialedGraph = dialSnapshot;
          _monitorRefused.remove(conn.route.nodeId);
        } on RouteDialException catch (e) {
          final err = e.primaryError;
          // Nothing but the link failing, whichever hop (SSH, Tailscale, a
          // proxy) said so: what a Monitor caller knows as a network error.
          if (err is! MonitorHttpErr &&
              err is! ProxyCommandApprovalRequiredException &&
              CloudflareAccessErr.loginRequiredIn(err) == null &&
              e.failures.every(
                (f) =>
                    f.failureClass == DialFailureClass.unreachable ||
                    f.failureClass == DialFailureClass.unapprovedCommand,
              )) {
            Error.throwWithStackTrace(
              MonitorHttpErr(
                type: MonitorHttpErrType.net,
                message: '$err',
                cause: err,
              ),
              e.primaryStackTrace,
            );
          }
          Error.throwWithStackTrace(err, e.primaryStackTrace);
        }

        // Aborts promptly if every waiter cancels mid-request.
        final disposeCapsCancel = flightCancel.listen(conn.release);
        try {
          await _readMonitorCapabilities(
            conn,
            timeout: effectiveTimeout,
            cancel: flightCancel,
          );
        } finally {
          disposeCapsCancel();
        }
        if (flightCancel.isCancelled) {
          conn.release();
          throw const DialCancelledException();
        }
        return conn;
      },
      isAlive: (conn) => conn.client.isAlive,
      close: (conn) => conn.release(),
      cancel: token,
    );
    return RouteMonitorLease._(lease);
  }

  /// Acquires a pooled Monitor lease for [spi], reads `/api/v1/capabilities`
  /// (reusing any capabilities snapshot captured during dialing), invalidates
  /// the lease on transport failure, and releases the lease before returning.
  static Future<MonitorCapabilities> probeMonitorCapabilities(
    Spi spi, {
    String? preferNodeId,
    DialMode? mode,
    DialCancel? cancel,
    Duration? timeout,
  }) async => (await probeMonitorCapabilitiesWithNode(
    spi,
    preferNodeId: preferNodeId,
    mode: mode,
    cancel: cancel,
    timeout: timeout,
  )).caps;

  /// Like [probeMonitorCapabilities], also returning the [MonitorNode.id] and
  /// dial-time [RouteGraph] of the agent that answered so callers can pin
  /// follow-up writes/transfers/PTY opens to that exact route.
  static Future<({MonitorCapabilities caps, String nodeId, RouteGraph? graph})>
  probeMonitorCapabilitiesWithNode(
    Spi spi, {
    String? preferNodeId,
    String? onlyNodeId,
    DialMode? mode,
    DialCancel? cancel,
    Duration? timeout,
  }) async {
    final lease = await acquireMonitor(
      spi,
      preferNodeId: preferNodeId,
      onlyNodeId: onlyNodeId,
      mode: mode,
      cancel: cancel,
      options: RouteDialOptions(timeout: timeout),
    );
    try {
      if (cancel?.isCancelled == true) throw const DialCancelledException();
      if (lease.connection.takeInitialCapabilities(
            maxAge: const Duration(seconds: 30),
          )
          case final cached?) {
        return (
          caps: cached,
          nodeId: lease.route.nodeId,
          graph: lease.connection.dialedGraph,
        );
      }
      final capsFuture = lease.client.capabilities();
      if (cancel == null) {
        return (
          caps: await capsFuture,
          nodeId: lease.route.nodeId,
          graph: lease.connection.dialedGraph,
        );
      }
      // Keep cancellation active during the capability HTTP request without
      // disposing the shared pooled client.
      final raced = Completer<MonitorCapabilities>();
      final disposeCancel = cancel.listen(() {
        if (!raced.isCompleted) {
          raced.completeError(const DialCancelledException());
        }
      });
      unawaited(
        capsFuture.then(
          (caps) {
            if (!raced.isCompleted) raced.complete(caps);
          },
          onError: (Object e, StackTrace s) {
            if (isMonitorTransportError(e)) lease.invalidate();
            if (!raced.isCompleted) raced.completeError(e, s);
          },
        ),
      );
      try {
        return (
          caps: await raced.future,
          nodeId: lease.route.nodeId,
          graph: lease.connection.dialedGraph,
        );
      } finally {
        disposeCancel();
      }
    } catch (e) {
      if (isMonitorTransportError(e)) lease.invalidate();
      rethrow;
    } finally {
      lease.release();
    }
  }

  /// Initial backoff after a Monitor route refuses credentials before
  /// [promoteMonitorAhead] retries it with an unchanged local config digest.
  static const monitorRefusalInitialBackoff = Duration(minutes: 5);

  /// Cap on exponential backoff for repeated Monitor credential refusals.
  static const monitorRefusalMaxBackoff = Duration(hours: 1);

  /// Dials the enabled Monitor routes ahead of [lease]'s, in route order, and
  /// on success makes that connection the server's pooled one: every holder
  /// of the old lease moves to it on its next acquisition. Signed in before
  /// anything switches; a route whose credential the agent refused backs off
  /// exponentially (and resets immediately if its configuration changes) so
  /// primary failback retries automatically once the remote credential
  /// recovers without spamming the agent. Returns whether it switched.
  static Future<bool> promoteMonitorAhead(
    Spi spi,
    RouteMonitorLease lease, {
    Duration? timeout,
    DateTime? now,
  }) async {
    final effectiveTimeout = resolveTimeout(timeout);
    final currentTime = now ?? DateTime.now();
    final (:effectiveSpi, :planner, :serverNames, :hookServers) =
        _prepareFromSpi(spi);
    final baseKey = _monitorPoolKey(effectiveSpi, planner);
    final leaseKey = lease._lease.key;
    final promotablePartition =
        leaseKey.partition.isEmpty ||
        leaseKey.partition == 'unattended' ||
        leaseKey.partition == 'no-proxy-cmd';
    if (leaseKey.nodeId != baseKey.nodeId ||
        leaseKey.configDigest != baseKey.configDigest ||
        !promotablePartition) {
      return false;
    }
    String refusalKey(RouteCandidate c) => routeConfigDigest(
      routeChainPayload(
        c.destination,
        nodesById: planner.nodesById,
        credentialsById: planner.credentialsById,
        tailscaleAccountsById: planner.tailscaleAccountsById,
      ),
    );
    final ahead = <RouteCandidate>[];
    for (final c in planner.candidates(
      effectiveSpi,
      allowed: const {NodeKind.monitor},
    )) {
      if (c.route.nodeId == lease.route.nodeId) break;
      // A fresh dial in route order stops at the first pending route, so never
      // promote a lower route past an unresolved higher-priority route.
      if (c.isPending) break;
      final refused = _monitorRefused[c.route.nodeId];
      if (refused != null &&
          refused.digest == refusalKey(c) &&
          currentTime.isBefore(refused.until)) {
        continue;
      }
      ahead.add(c);
    }
    if (ahead.isEmpty) return false;

    void recordMonitorRefusals(Iterable<RouteAttemptFailure> failures) {
      for (final f in failures) {
        if (f.failureClass != DialFailureClass.authentication) continue;
        for (final c in ahead) {
          // Record only the Monitor destination's own credential refusal, not
          // an upstream SSH bastion's authentication failure.
          if (c.route.nodeId == f.route.nodeId &&
              f.failingNodeId == c.destination.id) {
            final digest = refusalKey(c);
            final prev = _monitorRefused[c.route.nodeId];
            final attempts = (prev != null && prev.digest == digest)
                ? prev.attempts + 1
                : 1;
            final shift = (attempts - 1).clamp(0, 6);
            final rawDelay = Duration(
              milliseconds: monitorRefusalInitialBackoff.inMilliseconds << shift,
            );
            final delay = rawDelay > monitorRefusalMaxBackoff
                ? monitorRefusalMaxBackoff
                : rawDelay;
            _monitorRefused[c.route.nodeId] = (
              digest: digest,
              until: currentTime.add(delay),
              attempts: attempts,
            );
          }
        }
      }
    }

    final pool = _sharedRouteMonitorPool;
    final dialEpoch = pool.epoch;
    final cancel = DialCancel();
    final hostKeys = loadKnownHostFingerprints();
    final dialSnapshot = _buildDialSnapshot(
      planner,
      effectiveSpi,
      knownHostFingerprints: hostKeys,
      serverNames: serverNames,
    );
    final MonitorConnection conn;
    try {
      final res = await defaultDialer.dial(
        ahead,
        context: _buildContext(
          spi: effectiveSpi,
          nodesById: planner.nodesById,
          credentialsById: planner.credentialsById,
          tailscaleAccountsById: planner.tailscaleAccountsById,
          knownHostFingerprints: hostKeys,
          approvedProxyCommands: dialSnapshot.approvedProxyCommands,
          serverNamesById: serverNames,
          hookServersById: hookServers,
          cloudflareTokens: dialSnapshot.cloudflareTokens,
          options: RouteDialOptions(
            timeout: effectiveTimeout,
            unattended: NonInteractiveSsh(),
          ),
        ),
        cancel: cancel,
      );
      recordMonitorRefusals(res.priorFailures);
      conn = res.connection as MonitorConnection;
      conn.dialedGraph = dialSnapshot;
    } on RouteDialException catch (e) {
      recordMonitorRefusals(e.failures);
      return false;
    }
    _monitorRefused.remove(conn.route.nodeId);
    await _readMonitorCapabilities(
      conn,
      timeout: effectiveTimeout,
      cancel: cancel,
    );
    return pool.install(
      leaseKey,
      conn,
      dialEpoch: dialEpoch,
      isAlive: (c) => c.client.isAlive,
      close: (c) => c.release(),
      replacing: lease._lease,
    );
  }

  /// Monitor routes whose credential the agent refused, by route node id, with
  /// the refused digest, backoff expiry time, and consecutive refusal count.
  static final _monitorRefused =
      <String, ({String digest, DateTime until, int attempts})>{};

  /// Populates `client.supportsStreamHalfClose` and caches the fetched
  /// `MonitorCapabilities` on [conn] once per pooled connection without
  /// failing on older agents or transient errors.
  static Future<void> _readMonitorCapabilities(
    MonitorConnection conn, {
    required Duration timeout,
    required DialCancel cancel,
  }) async {
    try {
      await Future.any<void>([
        conn.client.capabilities().timeout(timeout).then((caps) {
          conn.initialCapabilities = caps;
          conn.initialCapabilitiesAt = DateTime.now();
        }),
        cancel.onCancel,
      ]);
    } catch (_) {}
  }

  static bool _monitorReachesUnapprovedCommandNode(
    Spi spi,
    RoutePlanner planner, {
    Set<String>? allowedNodeIds,
    required Map<String, String> approvedSnapshot,
  }) {
    final visited = <String>{};
    for (final r in spi.routes) {
      if (!r.enabled) continue;
      if (allowedNodeIds != null && !allowedNodeIds.contains(r.nodeId)) {
        continue;
      }
      final dest = planner.nodesById[r.nodeId];
      if (dest is! MonitorNode) continue;
      String? curId = dest.via;
      while (curId != null && visited.add(curId)) {
        final hop = planner.nodesById[curId];
        if (hop == null) break;
        if (hop is CommandNode &&
            !ProxyCommandTrust.isApproved(
              hop.id,
              hop.command,
              snapshot: approvedSnapshot,
            )) {
          return true;
        }
        curId = hop.via;
      }
    }
    return false;
  }

  static HopPoolKey _monitorPoolKey(
    Spi spi,
    RoutePlanner planner, {
    Set<String>? allowedNodeIds,
    Map<String, String>? knownHostFingerprints,
    Map<String, String>? privateKeysByKeyId,
    bool unattended = false,
    bool noProxyCommandPrompt = false,
  }) {
    // Always hash the full enabled Monitor route configuration (plus SSH hop
    // host-key trust and stored key material) regardless of `allowedNodeIds`
    // so pinned and unpinned partitions share one consistent configDigest,
    // while key or host-trust rotations cleanly retire stale warm leases.
    final candidates = planner.candidates(
      spi,
      allowed: const {NodeKind.monitor},
    );
    final effectiveHostKeys =
        knownHostFingerprints ?? loadKnownHostFingerprints();
    final effectiveKeys =
        privateKeysByKeyId ??
        (Stores.isRegistered
            ? <String, String>{
                for (final k in Stores.key.fetch())
                  SshCredential.keyRefForId(k.id): k.key,
              }
            : const <String, String>{});
    final sshTrustDigest = _monitorSshTrustAndKeyDigest(
      spi,
      planner,
      knownHostFingerprints: effectiveHostKeys,
      privateKeysByKeyId: effectiveKeys,
    );
    final payload = {
      'dialMode': spi.dialMode?.name,
      if (sshTrustDigest.isNotEmpty) 'sshTrust': sshTrustDigest,
      'routes': [
        for (final c in candidates)
          {
            'route': c.route.nodeId,
            'pendingRef': ?c.pendingRefNodeId,
            if (!c.isPending)
              'chain': routeChainPayload(
                c.destination,
                nodesById: planner.nodesById,
                credentialsById: planner.credentialsById,
                tailscaleAccountsById: planner.tailscaleAccountsById,
                pendingNodeVias: planner.pendingNodeVias,
                pendingNodeCreds: planner.pendingNodeCreds,
              ),
          },
      ],
    };
    final parts = <String>[
      if (allowedNodeIds != null)
        'pin:${jsonEncode(allowedNodeIds.toList()..sort())}',
      if (unattended)
        'unattended'
      else if (noProxyCommandPrompt)
        'no-proxy-cmd',
    ];
    final partition = parts.join('|');
    return HopPoolKey(
      nodeId: spi.id,
      configDigest: routeConfigDigest(payload),
      partition: partition,
    );
  }

  /// Opens a raw TCP stream to [host]:[port] through [viaNodeId]'s upstream
  /// hop chain (for example, to inspect a Monitor TLS certificate over a proxy
  /// or jump host before saving) and bridges it onto a loopback [Socket]
  /// (#2107).
  static Future<({Socket socket, void Function() abort})> openTcpViaHop({
    required String host,
    required int port,
    required String viaNodeId,
    required Map<String, Node> nodesById,
    required Map<String, Credential> credentialsById,
    Map<String, TailscaleAccount>? tailscaleAccountsById,
    RouteDialOptions options = const RouteDialOptions(),
  }) async {
    final effectiveTimeout = resolveTimeout(options.timeout);
    final accounts = <String, TailscaleAccount>{...?tailscaleAccountsById};
    final hasStores = Stores.isRegistered;
    if (hasStores) {
      for (final a in Stores.tailscaleAccount.fetch()) {
        accounts.putIfAbsent(a.id, () => a);
      }
    }
    final allServers = hasStores ? Stores.server.fetch() : const <Spi>[];
    final serverNames = <String, String>{
      for (final s in allServers) s.id: s.name,
    };
    final hookServers = <String, Spi>{
      for (final s in allServers) s.id: s,
    };
    // Fail closed if any hop along the upstream `via` chain still has an
    // unresolved pending `via` or optional proxy `credential` reference in
    // `sync_state`, so certificate inspection never bypasses a pending hop or
    // dials an authenticated proxy without its pending credentials.
    if (hasStores) {
      final pendingVias = Stores.node.allPendingVias();
      final pendingCreds = Stores.node.allPendingCreds();
      final seen = <String>{};
      String? cur = viaNodeId;
      while (cur != null) {
        if (!seen.add(cur)) {
          throw RouteConfigurationException('Cycle detected at node $cur', nodeId: cur);
        }
        if (pendingVias.containsKey(cur)) {
          throw RouteConfigurationException(
            'Hop node $cur has unresolved pending via reference',
            nodeId: cur,
          );
        }
        if (pendingCreds.containsKey(cur)) {
          throw RouteConfigurationException(
            'Hop node $cur has unresolved pending credential reference',
            nodeId: cur,
          );
        }
        cur = nodesById[cur]?.via;
      }
    }
    final ownerId = nodesById[viaNodeId]?.ownerServerId;
    final contextSpi =
        (ownerId != null ? hookServers[ownerId] : null) ??
        Spi(
          id: ownerId ?? viaNodeId,
          name: (ownerId != null ? serverNames[ownerId] : null) ?? host,
        );
    final context = _buildContext(
      spi: contextSpi,
      nodesById: nodesById,
      credentialsById: credentialsById,
      tailscaleAccountsById: accounts,
      serverNamesById: serverNames,
      hookServersById: hookServers,
      options: options.copyWith(
        timeout: () => effectiveTimeout,
        sshHopPool: () => options.sshHopPool ?? sharedSshHopPool,
        monitorHopPool: () => options.monitorHopPool ?? sharedMonitorHopPool,
      ),
      defaultAllowBrowserAuth: false,
    );
    final cancel = DialCancel();
    final transport = await openTransportViaHop(
      target: DialTarget(host: host, port: port, originalHost: host),
      viaNodeId: viaNodeId,
      context: context,
      cancel: cancel,
    );
    try {
      return await LoopbackSocketBridge.bridge(
        transport,
        timeout: effectiveTimeout,
        cancel: cancel,
      );
    } catch (_) {
      transport.destroy();
      rethrow;
    }
  }

  /// Resolves the effective [DialMode] for [overrideMode] / `spi.dialMode`,
  /// falling back to the global `SettingStore.dialMode` setting.
  static DialMode resolveDialMode(DialMode? overrideMode, DialMode? spiMode) {
    if (overrideMode != null) return overrideMode;
    if (spiMode != null) return spiMode;
    if (Stores.isRegistered) {
      try {
        return Stores.setting.dialMode.get();
      } catch (_) {}
    }
    return DialMode.sequential;
  }

  /// [overrideTimeout], else the global `SettingStore.timeout` setting (when
  /// positive), else [kConnectTimeout].
  static Duration resolveTimeout([Duration? overrideTimeout]) {
    if (overrideTimeout != null) return overrideTimeout;
    if (Stores.isRegistered) {
      try {
        return connectTimeoutOf(Stores.setting.timeout.fetch());
      } catch (_) {}
    }
    return kConnectTimeout;
  }

  /// Builds a [RouteDialContext] with consistent trust, key, approval, and
  /// option resolution across live store dials, probes, and isolate graphs.
  static RouteDialContext _buildContext({
    required Spi spi,
    required Map<String, Node> nodesById,
    required Map<String, Credential> credentialsById,
    Map<String, TailscaleAccount> tailscaleAccountsById = const {},
    Map<String, String>? privateKeysByKeyId,
    Map<String, String>? storedPrivateKeysByKeyId,
    Map<String, String>? knownHostFingerprints,
    Map<String, String>? approvedProxyCommands,
    List<HostCertAuthority>? hostCertAuthorities,
    bool loadHostCertsFromStore = true,
    Map<String, String> serverNamesById = const {},
    Map<String, Spi> hookServersById = const {},
    Map<String, String> cloudflareTokens = const {},
    RouteDialOptions options = const RouteDialOptions(),
    bool? defaultAllowBrowserAuth,
  }) {
    final effectiveHostKeys = knownHostFingerprints != null
        ? Map<String, String>.of(knownHostFingerprints)
        : loadKnownHostFingerprints();
    final effectiveApproved = Map<String, String>.of(
      Stores.isRegistered || approvedProxyCommands == null
          ? ProxyCommandTrust.loadAll()
          : approvedProxyCommands,
    );
    final effectiveCertAuthorities =
        hostCertAuthorities ??
        (loadHostCertsFromStore ? loadHostCertAuthorities() : const []);
    final effectiveOptions = options.copyWith(
      timeout: () => resolveTimeout(options.timeout),
      allowBrowserAuth: defaultAllowBrowserAuth != null
          ? () => options.allowBrowserAuth ?? defaultAllowBrowserAuth
          : null,
    );
    return RouteDialContext(
      spi: spi,
      nodesById: nodesById,
      credentialsById: credentialsById,
      tailscaleAccountsById: tailscaleAccountsById,
      privateKeysByKeyId: privateKeysByKeyId,
      storedPrivateKeysByKeyId: storedPrivateKeysByKeyId,
      knownHostFingerprints: effectiveHostKeys,
      approvedProxyCommands: effectiveApproved,
      hostCertAuthorities: effectiveCertAuthorities,
      serverNamesById: serverNamesById,
      hookServersById: hookServersById,
      cloudflareTokens: cloudflareTokens,
      options: effectiveOptions,
    );
  }

  /// Dials [spi] through [RoutePlanner] + [RouteDialer] using the live stores
  /// (plus any caller-supplied proxy, Tailscale account, or hook-server
  /// overlays).
  /// The candidates and dial context [dialSpi] works from (#2107).
  static ({List<RouteCandidate> candidates, RouteDialContext context})
  _spiDial(
    Spi spi, {
    Set<NodeKind>? allowed,
    String? preferNodeId,
    Map<String, String>? privateKeysByKeyId,
    Map<String, TailscaleAccount>? tailscaleAccountsById,
    Map<String, String>? knownHostFingerprints,
    List<HostCertAuthority>? hostCertAuthorities,
    RouteDialOptions options = const RouteDialOptions(),
  }) {
    final (:effectiveSpi, :planner, :serverNames, :hookServers) =
        _prepareFromSpi(
          spi,
          tailscaleAccountsById: tailscaleAccountsById,
        );

    final candidates = planner.candidates(
      effectiveSpi,
      preferNodeId: preferNodeId,
      allowed: allowed,
    );
    final context = _buildContext(
      spi: effectiveSpi,
      nodesById: planner.nodesById,
      credentialsById: planner.credentialsById,
      tailscaleAccountsById: planner.tailscaleAccountsById,
      privateKeysByKeyId: privateKeysByKeyId,
      knownHostFingerprints: knownHostFingerprints,
      hostCertAuthorities: hostCertAuthorities,
      serverNamesById: serverNames,
      hookServersById: hookServers,
      options: options,
    );

    return (candidates: candidates, context: context);
  }

  static Future<RouteDialResult> dialSpi(
    Spi spi, {
    Set<NodeKind>? allowed,
    String? preferNodeId,
    DialMode? mode,
    DialCancel? cancel,
    Map<String, String>? privateKeysByKeyId,
    Map<String, TailscaleAccount>? tailscaleAccountsById,
    Map<String, String>? knownHostFingerprints,
    List<HostCertAuthority>? hostCertAuthorities,
    RouteDialOptions options = const RouteDialOptions(),
    RouteDialer dialer = defaultDialer,
  }) async {
    final (:candidates, :context) = _spiDial(
      spi,
      allowed: allowed,
      preferNodeId: preferNodeId,
      privateKeysByKeyId: privateKeysByKeyId,
      tailscaleAccountsById: tailscaleAccountsById,
      knownHostFingerprints: knownHostFingerprints,
      hostCertAuthorities: hostCertAuthorities,
      options: options,
    );
    if (candidates.isEmpty) {
      final err = RouteConfigurationException(
        'No enabled routes for server ${spi.name}',
      );
      try {
        await dialer.dial(
          const [],
          context: context,
          mode: resolveDialMode(mode, context.spi.dialMode),
          cancel: cancel,
        );
      } on RouteDialException {
        throw RouteDialException([
          RouteAttemptFailure(
            route: const ServerRoute(nodeId: ''),
            failureClass: DialFailureClass.configuration,
            error: err,
            stackTrace: StackTrace.current,
          ),
        ]);
      }
    }
    return dialer.dial(
      candidates,
      context: context,
      mode: resolveDialMode(mode, context.spi.dialMode),
      cancel: cancel,
    );
  }

  /// The [SSHClient] a dial gives [spi]'s first SSH route (or [preferNodeId]),
  /// over a freshly opened transport, before its handshake: what that route
  /// is configured to authenticate with.
  @visibleForTesting
  static Future<SSHClient> buildSshClient(
    Spi spi, {
    String? preferNodeId,
    Map<String, String>? privateKeysByKeyId,
    Map<String, String>? knownHostFingerprints,
    List<HostCertAuthority>? hostCertAuthorities,
    RouteDialOptions options = const RouteDialOptions(),
  }) async {
    final (:candidates, :context) = _spiDial(
      spi,
      allowed: const {NodeKind.ssh},
      preferNodeId: preferNodeId,
      privateKeysByKeyId: privateKeysByKeyId,
      knownHostFingerprints: knownHostFingerprints,
      hostCertAuthorities: hostCertAuthorities,
      options: options,
    );
    // As a dial does: a pending route ahead fails closed, never skipped.
    final candidate = candidates.firstOrNull;
    if (candidate == null || candidate.isPending) {
      throw RouteConfigurationException(
        'No dialable SSH route for ${spi.name}',
        nodeId: candidate?.pendingRefNodeId,
      );
    }
    final node = candidate.destination as SshNode;
    final cancel = DialCancel();
    final transport = await openTransportChainForNode(
      node,
      context: context,
      cancel: cancel,
    );
    final built = await buildSshClientForNode(
      node,
      transport: transport,
      context: context,
      siblingNodeIds: RouteDialer.sshSiblingIdsOf(candidates),
      cancel: cancel,
    );
    return built.client;
  }

  static RouteGraph _buildDialSnapshot(
    RoutePlanner planner,
    Spi effectiveSpi, {
    required Map<String, String> knownHostFingerprints,
    required Map<String, String> serverNames,
  }) {
    final allKeys = Stores.isRegistered
        ? {for (final k in Stores.key.fetch()) k.id: k}
        : const <String, PrivateKeyInfo>{};
    return planner.snapshot(
      effectiveSpi,
      privateKeysById: allKeys,
      knownHostFingerprints: knownHostFingerprints,
      approvedProxyCommands: ProxyCommandTrust.loadAll(),
      serverNamesById: serverNames,
      cloudflareTokenOf: _lookupCloudflareToken,
    );
  }

  /// Builds a self-contained, isolate-safe [RouteGraph] snapshot for [spi]
  /// from the live route stores (#2107).
  static RouteGraph snapshotGraph(
    Spi spi, {
    Map<String, String>? knownHostFingerprints,
    Map<String, TailscaleAccount>? tailscaleAccountsById,
  }) {
    final (:effectiveSpi, :planner, :serverNames, hookServers: _) =
        _prepareFromSpi(
          spi,
          tailscaleAccountsById: tailscaleAccountsById,
        );
    return _buildDialSnapshot(
      planner,
      effectiveSpi,
      knownHostFingerprints:
          knownHostFingerprints ?? loadKnownHostFingerprints(),
      serverNames: serverNames,
    );
  }

  /// [graph] with current device-local Cloudflare Access tokens and
  /// `ProxyCommand` approvals: a queued transfer dials long after it was
  /// captured, and a sign-in, expiry, or revoked approval since then changes
  /// what it is allowed to use.
  static RouteGraph withCurrentCloudflareTokens(RouteGraph graph) {
    if (!Stores.isRegistered) return graph;
    final tokens = <String, String>{};
    for (final node in graph.nodes.values) {
      if (node is! SshNode) continue;
      final via = node.via == null ? null : graph.nodes[node.via!];
      if (via is! CloudflareNode || via.credentialId != null) continue;
      final target = via.effectiveHostname(node.host);
      final norm = CloudflareNode.normalizeHostname(target);
      if (norm.isEmpty || tokens.containsKey(norm)) continue;
      if (_lookupCloudflareToken(target) case final token?) {
        tokens[norm] = token;
      }
    }

    // Rebuild approvedProxyCommands from scratch against live SettingStore so
    // any approval revoked after the transfer was queued is purged immediately.
    final liveCmdApprovals = ProxyCommandTrust.loadAll();
    final cmdApprovals = <String, String>{};
    for (final node in graph.nodes.values) {
      if (node is CommandNode) {
        final d = liveCmdApprovals[node.id];
        if (d != null) cmdApprovals[node.id] = d;
      }
    }

    return graph.copyWith(
      cloudflareTokens: Map.unmodifiable(tokens),
      approvedProxyCommands: Map.unmodifiable(cmdApprovals),
    );
  }

  static String? _lookupCloudflareToken(String host) {
    if (!Stores.isRegistered) return null;
    return Stores.cloudflareToken.tokenForHost(host)?.appToken;
  }

  /// Dials a self-contained [RouteGraph] snapshot without touching `Stores` —
  /// designed for background/transfer worker isolates (#2107 Dial layer).
  static Future<RouteDialResult> dialGraph(
    RouteGraph graph, {
    Set<NodeKind>? allowed,
    String? preferNodeId,
    DialMode? mode,
    DialCancel? cancel,
    Map<String, String>? privateKeysByKeyId,
    List<HostCertAuthority>? hostCertAuthorities,
    RouteDialOptions options = const RouteDialOptions(),
    RouteDialer dialer = defaultDialer,
  }) async {
    final spi = Spi(
      id: graph.serverId,
      name: graph.serverName,
      routes: graph.routes,
      dialMode: graph.dialMode,
      sshUsage: graph.sshUsage,
    );
    final planner = RoutePlanner(
      nodesById: graph.nodes,
      credentialsById: graph.credentials,
      tailscaleAccountsById: graph.tailscaleAccounts,
      pendingNodeVias: graph.pendingNodeVias,
      pendingNodeCreds: graph.pendingNodeCreds,
    );
    final candidates = planner.candidates(
      spi,
      preferNodeId: preferNodeId,
      allowed: allowed,
    );
    if (candidates.isEmpty) {
      throw RouteDialException([
        RouteAttemptFailure(
          route: const ServerRoute(nodeId: ''),
          failureClass: DialFailureClass.configuration,
          error: RouteConfigurationException(
            'No enabled routes in RouteGraph for ${graph.serverName}',
          ),
          stackTrace: StackTrace.current,
        ),
      ]);
    }

    // When callers supply an explicit unlocked `privateKeysByKeyId` map (e.g.
    // after `SshTransferCreds.unlockKeys()` filtered out locked secondary keys),
    // treat it as authoritative so un-unlocked PEMs from `graph.privateKeys`
    // are never re-injected into a worker isolate without UI.
    final keyMap = privateKeysByKeyId != null
        ? Map<String, String>.of(privateKeysByKeyId)
        : <String, String>{
            for (final e in graph.privateKeys.entries)
              SshCredential.keyRefForId(e.key): e.value.key,
          };

    final context = _buildContext(
      spi: spi,
      nodesById: graph.nodes,
      credentialsById: graph.credentials,
      tailscaleAccountsById: graph.tailscaleAccounts,
      privateKeysByKeyId: keyMap,
      knownHostFingerprints: graph.knownHostFingerprints,
      approvedProxyCommands: graph.approvedProxyCommands,
      hostCertAuthorities: hostCertAuthorities,
      loadHostCertsFromStore: false,
      serverNamesById: {...graph.serverNames, graph.serverId: graph.serverName},
      cloudflareTokens: graph.cloudflareTokens,
      options: options,
      defaultAllowBrowserAuth: false,
    );

    return dialer.dial(
      candidates,
      context: context,
      mode: resolveDialMode(mode, graph.dialMode),
      cancel: cancel,
    );
  }

  static ({
    Spi effectiveSpi,
    RoutePlanner planner,
    Map<String, String> serverNames,
    Map<String, Spi> hookServers,
  })
  _prepareFromSpi(
    Spi spi, {
    Map<String, TailscaleAccount>? tailscaleAccountsById,
  }) {
    final hasStores = Stores.isRegistered;

    // Fast path: canonical route-backed Spi backed by live stores.
    if (spi.routes.isNotEmpty && hasStores) {
      final planner = Stores.server.routePlanner();
      final allServers = Stores.server.fetch();
      final serverNames = <String, String>{
        for (final s in allServers) s.id: s.name,
        spi.id: spi.name,
      };
      final hookServers = <String, Spi>{
        for (final s in allServers) s.id: s,
        spi.id: spi,
      };
      // Overlay any caller-supplied Tailscale accounts.
      if (tailscaleAccountsById != null && tailscaleAccountsById.isNotEmpty) {
        final mergedPlanner = RoutePlanner(
          nodesById: planner.nodesById,
          credentialsById: planner.credentialsById,
          tailscaleAccountsById: {
            ...planner.tailscaleAccountsById,
            ...tailscaleAccountsById,
          },
          heldNodeIds: planner.heldNodeIds,
          heldCredentialIds: planner.heldCredentialIds,
          heldTailscaleAccountIds: planner.heldTailscaleAccountIds,
          pendingNodeVias: planner.pendingNodeVias,
          pendingNodeCreds: planner.pendingNodeCreds,
        );
        return (
          effectiveSpi: spi,
          planner: mergedPlanner,
          serverNames: serverNames,
          hookServers: hookServers,
        );
      }
      return (
        effectiveSpi: spi,
        planner: planner,
        serverNames: serverNames,
        hookServers: hookServers,
      );
    }

    final nodes = <String, Node>{};
    final creds = <String, Credential>{};
    final accounts = <String, TailscaleAccount>{...?tailscaleAccountsById};
    final pendingVias = <String, String>{};
    final serverNames = <String, String>{spi.id: spi.name};
    final hookServers = <String, Spi>{spi.id: spi};

    if (hasStores) {
      for (final n in Stores.node.fetch()) {
        nodes[n.id] = n;
      }
      for (final c in Stores.credential.fetch()) {
        creds[c.id] = c;
      }
      for (final a in Stores.tailscaleAccount.fetch()) {
        accounts.putIfAbsent(a.id, () => a);
      }
      for (final s in Stores.server.fetch()) {
        serverNames.putIfAbsent(s.id, () => s.name);
        hookServers.putIfAbsent(s.id, () => s);
      }
      pendingVias.addAll(Stores.node.allPendingVias());
    }

    final planner = RoutePlanner(
      nodesById: nodes,
      credentialsById: creds,
      tailscaleAccountsById: accounts,
      heldNodeIds: hasStores ? Stores.node.heldIds() : const {},
      heldCredentialIds: hasStores ? Stores.credential.heldIds() : const {},
      heldTailscaleAccountIds: hasStores
          ? Stores.tailscaleAccount.heldIds()
          : const {},
      pendingNodeVias: pendingVias,
      pendingNodeCreds: hasStores ? Stores.node.allPendingCreds() : const {},
    );
    return (
      effectiveSpi: spi,
      planner: planner,
      serverNames: serverNames,
      hookServers: hookServers,
    );
  }
}
