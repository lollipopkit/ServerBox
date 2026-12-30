part of 'single.dart';

/// Status from a `monitor` agent's HTTP API.
mixin _MonitorStatus on _ScriptStatus {
  /// The agent's source, cached: it owns a `Dio` session and a login token,
  /// so reusing it across refreshes avoids re-authenticating. Rebuilt when the
  /// agent's connection config changes. SSH and local read through a
  /// [ScriptDataSource] made per refresh, as what it reads through is this
  /// notifier's.
  MonitorHttpDataSource? _monitorSource;
  final Map<
    ({bool unattended, bool allowPrompt}),
    ({
      Future<MonitorHttpDataSource> future,
      List<ServerRoute> routes,
      String digest,
    })
  >
  _openingMonitorSources = {};
  final Set<DialCancel> _openingMonitorCancels = {};

  /// How often a connected monitor agent's `/capabilities` is re-queried.
  ///
  /// Capabilities describe agent permissions, version, and platform — config
  /// that rarely changes. Querying on every 3s metrics poll doubled monitor
  /// HTTP traffic and triggered a second full `ServerState` emission per tick.
  static const _capabilitiesRefreshInterval = Duration(minutes: 2);

  DateTime? _lastCapabilitiesAt;

  /// Clears the `/capabilities` refresh throttle so the next monitor poll
  /// re-queries version, access, and features immediately (e.g. after an
  /// in-place Monitor upgrade).
  void invalidateAgentCapabilities() {
    _lastCapabilitiesAt = null;
  }

  /// When a fallback Monitor route's lease next checks the routes ahead of it.
  DateTime? _monitorRecheckAt;
  Future<void>? _monitorRecheck;

  /// Resolves the live [MonitorHttpDataSource] for [spi], acquiring a
  /// single-flight pooled [RouteMonitorLease] via
  /// [RouteDialService.acquireMonitor] so `MonitorHttpClient.transportOpener`,
  /// shared logins, and multi-URL/via-hop route failover are always used (#2107).
  Future<MonitorHttpDataSource> _ensureMonitorSource(
    Spi spi, {
    bool interactive = false,
    NonInteractiveSsh? unattended,
  }) async {
    final existing = _monitorSource;
    if (existing != null && existing.matches(spi)) {
      _maybeRecheckMonitorPrimary(spi, existing);
      return existing;
    }

    final isUnattended = unattended != null;
    final allowPrompt = !isUnattended && interactive;
    final policy = (unattended: isUnattended, allowPrompt: allowPrompt);
    final targetDigest = RouteDialService.monitorConfigDigest(spi);
    final inFlight = _openingMonitorSources[policy];
    if (inFlight != null &&
        inFlight.digest == targetDigest &&
        listEquals(inFlight.routes, spi.routes)) {
      return inFlight.future;
    }

    final openGen = _operationGeneration;
    final dialCancel = DialCancel();
    _openingMonitorCancels.add(dialCancel);
    late final Future<MonitorHttpDataSource> opening;
    opening = () async {
      Future<RouteMonitorLease> acquire() => RouteDialService.acquireMonitor(
        spi,
        preferNodeId: state.activeRouteNodeId,
        cancel: dialCancel,
        options: RouteDialOptions(
          timeout: _timeout,
          unattended: unattended,
          allowProxyCommandPrompt: allowPrompt,
        ),
      );
      try {
        var lease = await acquire();
        // Superseded while this waited (a network change): never installed,
        // and avoid dialing again if the notifier was disposed or edited.
        if (!lease.isAlive) {
          lease.release();
          if (dialCancel.isCancelled ||
              !ref.mounted ||
              openGen != _operationGeneration) {
            throw const ServerChangedConcurrently();
          }
          lease = await acquire();
        }
        if (dialCancel.isCancelled ||
            !ref.mounted ||
            openGen != _operationGeneration ||
            !lease.isAlive) {
          lease.release();
          throw const ServerChangedConcurrently();
        }
        final current = _monitorSource;
        if (current != null && current.matches(spi)) {
          lease.release();
          return current;
        }
        final src = MonitorHttpDataSource.fromRouteLease(
          lease,
          spi: spi,
          clock: _clock,
        );
        _monitorSource = src;
        _lastCapabilitiesAt = null;
        _monitorRecheckAt = null;
        current?.close();
        return src;
      } on DialCancelledException {
        if (!ref.mounted || openGen != _operationGeneration) {
          throw const ServerChangedConcurrently();
        }
        rethrow;
      } finally {
        _openingMonitorCancels.remove(dialCancel);
      }
    }();
    _openingMonitorSources[policy] = (
      future: opening,
      routes: spi.routes,
      digest: targetDigest,
    );
    try {
      return await opening;
    } finally {
      if (identical(_openingMonitorSources[policy]?.future, opening)) {
        _openingMonitorSources.remove(policy);
      }
    }
  }

  /// Once per [ServerNotifier.primaryRetryCooldown] while a fallback Monitor
  /// route's lease is in use, dials the routes ahead of it; the lease is kept
  /// until one is signed in, which then replaces it for every holder.
  void _maybeRecheckMonitorPrimary(Spi spi, MonitorHttpDataSource source) {
    final lease = source.routeLease;
    if (_monitorRecheck != null) return;
    final now = _clock();
    final due = _monitorRecheckAt;
    _monitorRecheckAt ??= now.add(ServerNotifier.primaryRetryCooldown);
    if (due == null || now.isBefore(due)) return;
    _monitorRecheckAt = now.add(ServerNotifier.primaryRetryCooldown);
    _monitorRecheck = () async {
      try {
        await RouteDialService.promoteMonitorAhead(
          spi,
          lease,
          timeout: _timeout,
          now: now,
        );
      } catch (e, s) {
        Loggers.app.warning('Recheck Monitor routes of ${spi.name}', e, s);
      } finally {
        _monitorRecheck = null;
      }
    }();
  }

  /// Publishes the active Monitor route after a successful status poll or exec.
  void _recordWinningMonitorRoute(Spi spi, MonitorHttpDataSource source) {
    final conn = source.routeConnection;
    recordActiveRoute(spi, conn.route, conn.destination);
  }

  /// Status polling via a `monitor` instance's HTTP API over the route layer.
  ///
  /// Returns [_RefreshFailed] on error so [_refreshStatus] can fall back to the
  /// server's other configured transport before counting a retry failure.
  Future<_RefreshOutcome> _refreshStatusMonitorHttp(
    int operation, {
    bool approveCommands = false,
  }) async {
    final spi = state.spi;
    final sid = spi.id;

    if (state.conn < ServerConn.connecting) {
      updateConnection(ServerConn.connecting);
    }

    try {
      final source = await _ensureMonitorSource(
        spi,
        interactive: approveCommands,
      );
      if (!_isRefreshCurrent(operation, spi)) return const _RefreshStopped();
      if (state.conn != ServerConn.finished) {
        updateConnection(ServerConn.loading);
      }
      final status = await source.fetchStatus(_copyStatus(state.status));
      if (!_isRefreshCurrent(operation, spi)) return const _RefreshStopped();
      // Timed by the source, which is the only place that can tell the request
      // apart from the mapping it does on the answer. Timed from here it would
      // be the sum of the two, plus — had the stopwatch run past this line —
      // a synchronous SQLite write and a full rebuild pass.
      updateStatus(
        status,
        latency: switch (source.lastRequestMs) {
          final ms? => (ms: ms, transport: ServerTransport.monitorHttp),
          null => null,
        },
        transport: ServerTransport.monitorHttp,
        publishMetrics: true,
      );
      // Alongside the status rather than once at connect: what the agent
      // allows is its own config, which can change under a running app, so we
      // re-check on a slower cadence rather than on every 3s metrics poll.
      final now = _clock();
      final lastCapsAt = _lastCapabilitiesAt;
      final elapsed = lastCapsAt == null ? null : now.difference(lastCapsAt);
      final capsDue =
          state.agentCapabilities == null ||
          elapsed == null ||
          elapsed.isNegative ||
          elapsed >= _capabilitiesRefreshInterval;
      if (capsDue) {
        try {
          final caps = await source.capabilities();
          // The server may have been edited while this was in flight, in which
          // case this answer describes the agent it used to point at — and the
          // platform it reports decides which script gets installed.
          if (!_isRefreshCurrent(operation, spi)) return const _RefreshStopped();
          _lastCapabilitiesAt = _clock();
          if (state.agentAccess != caps.access ||
              state.agentVersion != caps.version ||
              state.agentCapabilities != caps) {
            state = state.copyWith(
              agentAccess: caps.access,
              agentVersion: caps.version,
              agentCapabilities: caps,
            );
          }
          // The agent knows what it is running on. Over SSH this takes a
          // command and its output; here it arrives with the answer the app
          // was already asking for, and it decides which script gets
          // installed on the machine.
          final platform = caps.platform;
          if (platform != null && state.status.system != platform) {
            // The script that was written is the other platform's, and the
            // command about to run it is this platform's.
            _forgetInstalledScript(extended: false);
            updateStatus(_copyStatus(state.status, system: platform));
          }
        } catch (e, s) {
          Loggers.app.warning('Ask ${spi.name} what it allows', e, s);
        }
      }

      if (!_isRefreshCurrent(operation, spi)) return const _RefreshStopped();
      _recordWinningMonitorRoute(spi, source);
      _finishRefreshOver(ServerTransport.monitorHttp);
      TryLimiter.reset(sid);
      _registerMonitorSession(spi);
      return const _RefreshSucceeded();
    } catch (e, s) {
      // A failure belongs to the server it was fetched for. Edit a server's
      // address and the poll still running against the old one eventually
      // times out; without this it counted that timeout against the retry
      // limiter and marked the server failed — overwriting the answer the
      // corrected address had already produced, so a fixed server went back
      // to looking broken a few seconds later.
      if (!ref.mounted || !_isRefreshCurrent(operation, spi)) {
        return const _RefreshStopped();
      }
      final primary = e is RouteDialException ? e.primaryError : e;
      if (primary is SshInteractionRequired ||
          primary is ProxyCommandRejectedException) {
        return _RefreshFailed(
          err: SSHErr(
            type: SSHErrType.interactiveAuth,
            message: primary.toString(),
            cause: primary,
          ),
          cause: primary,
          stack: s,
          countAttempt: false,
          logMessage: 'Get status via monitor for ${spi.name} awaits approval',
        );
      }
      final err = primary is MonitorHttpErr
          ? primary
          : MonitorHttpErr(
              type: MonitorHttpErrType.unknown,
              message: primary.toString(),
              cause: primary,
            );
      return _RefreshFailed(
        err: err,
        cause: primary,
        stack: s,
        logMessage: 'Get status via monitor for ${spi.name} failed',
      );
    }
  }

  /// Lists the agent's connection with the SSH ones, once it answers.
  void _registerMonitorSession(Spi spi) {
    final id = _statusSessionId;
    final subtitle = SpiRouteQuery.displayAddrOf(spi);
    if (TermSessionManager.contains(id)) {
      // One address for the row whichever transport answers.
      TermSessionManager.updateStatus(
        id,
        TermSessionStatus.connected,
        title: spi.name,
        subtitle: subtitle,
      );
      return;
    }
    TermSessionManager.add(
      id: id,
      title: spi.name,
      subtitle: subtitle,
      serverId: spi.id,
      startTimeMs: DateTime.now().millisecondsSinceEpoch,
      disconnect: () => _disconnectStatusSession(spi.id),
      status: TermSessionStatus.connected,
      hasTerminal: false,
    );
  }
}
