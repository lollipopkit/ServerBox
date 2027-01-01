import 'dart:async';
import 'dart:io';

import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/route/connection.dart';
import 'package:server_box/core/route/dial_trace.dart';
import 'package:server_box/core/route/dial_trace_exporter.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/route/server_route.dart';
import 'package:server_box/data/res/build_data.dart';

/// Custom destination verification/authentication hooks for unit testing race
/// semantics cleanly without requiring live SSH/HTTP daemons.
typedef SshCandidateVerifier =
    Future<VerifiedSshHandle> Function(
      RouteCandidate candidate, {
      required RouteDialContext context,
      required Set<String> siblingNodeIds,
      required DialCancel cancel,
      Future<void> Function()? beforeFirstContactPrompt,
    });

typedef SshCandidateAuthenticator =
    Future<SshConnection> Function(
      RouteCandidate candidate,
      VerifiedSshHandle verified, {
      required DialCancel cancel,
    });

typedef MonitorCandidateVerifier =
    Future<MonitorHttpClient> Function(
      RouteCandidate candidate, {
      required DialCancel cancel,
    });

typedef MonitorCandidateAuthenticator =
    Future<MonitorConnection> Function(
      RouteCandidate candidate,
      MonitorHttpClient client, {
      required DialCancel cancel,
    });

/// Executes [RouteCandidate] lists sequentially or via Happy Eyeballs racing
/// (#2107 Strategy & Failures).
///
/// Key invariants:
/// - Consecutive same-protocol runs (`SshNode`, `MonitorNode`, `LocalNode`) run
///   in order; racing occurs only within a same-protocol run so a less capable
///   protocol never wins on a faster handshake.
/// - Races verify up to host-key check (SSH) or TLS + `/health` (Monitor)
///   without sending credentials; authentication runs once on the winner.
/// - First-contact candidates wait while any recorded-key candidate is in
///   flight, then prompt one at a time in route order.
/// - `CommandNode` and hops requiring user interaction never race; they run
///   sequentially only after all raceable candidates fail.
/// - Slow-start device hops (`TailcatNode` or cold `TailscaleNode`) launch
///   after fast candidates in a race.
/// - Failures prune remaining candidates by typed class: host key mismatch /
///   proxy denial / a command awaiting approval exclude by node; auth failure excludes by credential; user
///   decision / configuration stop immediately.
final class RouteDialer {
  /// Every SSH destination among [candidates]: a host key one of them pins is
  /// accepted on the others, since the KEX signature proves the same private
  /// key (#2107 Strategy).
  static Set<String> sshSiblingIdsOf(Iterable<RouteCandidate> candidates) => {
    for (final c in candidates)
      if (c.destinationOrNull case final SshNode n) n.id,
  };

  const RouteDialer({
    this.raceStagger = const Duration(milliseconds: 250),
    this.verifySsh,
    this.authenticateSsh,
    this.verifyMonitor,
    this.authenticateMonitor,
  });

  /// RFC 8305 Happy Eyeballs stagger interval between consecutive race launches.
  final Duration raceStagger;

  final SshCandidateVerifier? verifySsh;
  final SshCandidateAuthenticator? authenticateSsh;
  final MonitorCandidateVerifier? verifyMonitor;
  final MonitorCandidateAuthenticator? authenticateMonitor;

  /// Dials [candidates] according to [mode] and returns the winning
  /// [RouteDialResult], or throws [RouteDialException] with every typed failure.
  Future<RouteDialResult> dial(
    List<RouteCandidate> candidates, {
    required RouteDialContext context,
    DialMode mode = DialMode.sequential,
    DialCancel? cancel,
    DialTraceBuffer? traceBuffer,
  }) async {
    final rootCancel = cancel ?? DialCancel();
    // Do not pollute the ring buffer when the caller cancelled before dialing.
    rootCancel.throwIfCancelled();

    final targetBuffer = traceBuffer ?? DialTraceBuffer.shared;
    final startServerGen = targetBuffer.generationOf(context.spi.id);
    final startGlobalGen = targetBuffer.globalGeneration;
    final dialStarted = DateTime.now().toUtc();
    final dialStopwatch = Stopwatch()..start();
    final probeEpoch = DialNetworkProbe.epoch;
    List<DialNetworkKind>? resolvedNetworks;
    unawaited(
      DialNetworkProbe.detect().then(
        (v) {
          if (DialNetworkProbe.epoch == probeEpoch) {
            resolvedNetworks = v;
          }
        },
        onError: (Object _) {},
      ),
    );
    final attemptTraces = <DialAttemptTrace>[];
    final routeIndexOf = <RouteCandidate, int>{
      for (var i = 0; i < candidates.length; i++) candidates[i]: i,
    };

    Future<void> emitTrace({required bool succeeded}) async {
      dialStopwatch.stop();
      if (resolvedNetworks == null && DialNetworkProbe.epoch == probeEpoch) {
        await Future<void>.microtask(() {});
      }
      final networks = DialNetworkProbe.epoch != probeEpoch
          ? DialNetworkProbe.cachedOrUnknown
          : (resolvedNetworks ?? DialNetworkProbe.cachedOrUnknown);
      final rawTrace = DialTrace(
        serverId: context.spi.id,
        timestamp: dialStarted,
        mode: mode,
        totalDurationMs: dialStopwatch.elapsedMilliseconds,
        succeeded: succeeded,
        networks: networks,
        appVersion: '1.0.${BuildData.build}',
        platform: Platform.operatingSystem,
        osVersion: Platform.operatingSystemVersion,
        attempts: List.unmodifiable(attemptTraces),
      );
      final redacted = DialTraceExporter.redactTraceForContext(
        rawTrace,
        spi: context.spi,
        nodes: context.nodesById.values,
        credentials: context.credentialsById.values,
        tailscaleAccounts: context.tailscaleAccountsById.values,
        privateKeyPems: context.privateKeysByKeyId?.values ?? const [],
        cloudflareTokensByHost: context.cloudflareTokens,
      );
      targetBuffer.record(
        redacted,
        expectedGeneration: startServerGen,
        expectedGlobalGeneration: startGlobalGen,
      );
    }

    var succeeded = false;
    try {
      if (candidates.isEmpty) {
        final err = RouteConfigurationException(
          'No enabled routes for server ${context.spi.name}',
        );
        attemptTraces.add(
          DialAttemptTrace(
            routeIndex: 0,
            hops: const [],
            durationMs: 0,
            succeeded: false,
            failureClass: DialFailureClass.configuration,
            failingStage: DialStage.config,
            error: err.toString(),
          ),
        );
        throw RouteDialException(const []);
      }

      final session = _DialSession(
        sshSiblingIds: sshSiblingIdsOf(candidates),
        parentCancel: rootCancel,
        routeIndexOf: routeIndexOf,
        attemptTraces: attemptTraces,
        dialStopwatch: dialStopwatch,
      );

      // Partition into consecutive same-protocol runs (#2107 Strategy).
      final runs = _partitionProtocolRuns(candidates);
      // The pending candidate dialing stopped at, reported after any recovery.
      RouteCandidate? stoppedAt;

      for (var runIdx = 0; runIdx < runs.length; runIdx++) {
        final run = runs[runIdx];
        final isLastRun = runIdx == runs.length - 1;
        rootCancel.throwIfCancelled();

        // A pending/invalid candidate fails closed when dialing reaches it
        // (#2107 Failures): the routes before it are tried, none after it.
        final pendingIdx = run.indexWhere((c) => c.isPending);
        final reachable = pendingIdx < 0 ? run : run.sublist(0, pendingIdx);

        final eligible = _filterEligible(reachable, session);
        if (eligible.isEmpty) {
          if (pendingIdx >= 0) {
            stoppedAt = run[pendingIdx];
            break;
          }
          continue;
        }

        final Connection? winner;
        if (mode == DialMode.race &&
            eligible.length > 1 &&
            eligible.first.destination is! LocalNode) {
          winner = await _dialRunRace(
            eligible,
            context: context,
            session: session,
            allowImmediateMismatchPrompt: isLastRun,
          );
        } else {
          winner = await _dialRunSequential(
            eligible,
            context: context,
            session: session,
            allowImmediateMismatchPrompt: isLastRun,
          );
        }

        if (winner != null) {
          succeeded = true;
          return RouteDialResult(
            connection: winner,
            priorFailures: List.unmodifiable(session.failures),
          );
        }
        if (pendingIdx >= 0) {
          stoppedAt = run[pendingIdx];
          break;
        }
      }

      rootCancel.throwIfCancelled();

      // Interactive recovery when every route failed and at least one SSH node
      // (destination or upstream bastion hop) hit a host-key mismatch (e.g.
      // reinstalled server/bastion): prompt once to confirm key replacement
      // instead of stranding the user, while skipping any candidate whose chain
      // references a credential already excluded after an auth failure.
      if (context.unattended == null && context.returnHostKeyMismatchDirectly) {
        RouteCandidate? retryCandidate;
        for (final failure in session.failures) {
          if (failure.failureClass != DialFailureClass.verificationMismatch) {
            continue;
          }
          final failingNodeId = failure.failingNodeId;
          final match = candidates.where((c) {
            if (c.isPending || c.route.nodeId != failure.route.nodeId) {
              return false;
            }
            final hasMismatchedSshNode = c.chain.any(
              (n) =>
                  n is SshNode &&
                  (failingNodeId == null || n.id == failingNodeId),
            );
            if (!hasMismatchedSshNode) return false;
            // Only the mismatched node's own exclusion is lifted.
            return !c.chain.any(
              (n) =>
                  (n.id != failingNodeId &&
                      session.excludedNodes.contains(n.id)) ||
                  (n.credentialId != null &&
                      session.excludedCredentials.contains(n.credentialId!)),
            );
          }).firstOrNull;
          if (match != null) {
            retryCandidate = match;
            break;
          }
        }
        if (retryCandidate != null) {
          final attemptCancel = DialCancel.child(rootCancel);
          var tracker = session.newTracker(retryCandidate);
          try {
            final conn = await _dialSingleCandidate(
              retryCandidate,
              context: context.withMismatchPrompt(),
              session: session,
              cancel: attemptCancel,
              trace: tracker,
              onTrackerReplaced: (next) => tracker = next,
            );
            session.attemptTraces.add(tracker.finishSuccess());
            succeeded = true;
            return RouteDialResult(
              connection: conn,
              priorFailures: List.unmodifiable(session.failures),
            );
          } catch (e, s) {
            attemptCancel.cancel();
            _recordAndApplyFailure(
              retryCandidate,
              e,
              s,
              session: session,
              tracker: tracker,
            );
          } finally {
            attemptCancel.detach();
          }
        }
      }

      if (stoppedAt != null) {
        _recordPending(stoppedAt, session);
      }
      throw RouteDialException(session.failures);
    } finally {
      await emitTrace(succeeded: succeeded);
    }
  }

  static void _recordPending(RouteCandidate c, _DialSession session) {
    final err = RouteConfigurationException(
      'Route ${c.route.nodeId} has unresolved reference ${c.pendingRefNodeId}',
      nodeId: c.pendingRefNodeId,
    );
    session.failures.add(
      RouteAttemptFailure(
        route: c.route,
        failingNodeId: c.pendingRefNodeId,
        failureClass: DialFailureClass.configuration,
        error: err,
        stackTrace: StackTrace.current,
      ),
    );
    session.attemptTraces.add(
      session.newTracker(c).finishFailure(
        failingNodeId: c.pendingRefNodeId,
        failureClass: DialFailureClass.configuration,
        error: err,
        stage: DialStage.config,
      ),
    );
  }

  /// Splits [candidates] into consecutive runs of the same destination kind.
  static List<List<RouteCandidate>> _partitionProtocolRuns(
    List<RouteCandidate> candidates,
  ) {
    final runs = <List<RouteCandidate>>[];
    NodeKind? currentKind;
    for (final c in candidates) {
      final kind = c.destinationOrNull?.kind;
      if (runs.isEmpty || kind != currentKind || kind == null) {
        runs.add([c]);
        currentKind = kind;
      } else {
        runs.last.add(c);
      }
    }
    return runs;
  }

  List<RouteCandidate> _filterEligible(
    List<RouteCandidate> run,
    _DialSession session,
  ) => [
    for (final c in run)
      if (!_isExcluded(c, session)) c,
  ];

  bool _isExcluded(RouteCandidate c, _DialSession session) {
    for (final n in c.chain) {
      if (session.excludedNodes.contains(n.id)) return true;
      final credId = n.credentialId;
      if (credId != null && session.excludedCredentials.contains(credId)) {
        return true;
      }
    }
    return false;
  }

  /// Whether [candidate] must NEVER run in parallel during a race (traverses a
  /// `CommandNode`, an SSH hop requiring user interaction, or an interactive
  /// `CloudflareNode` with no service token and no cached device token).
  bool _isNeverRace(RouteCandidate candidate, RouteDialContext context) {
    final registry = context.dialers ?? NodeDialerRegistry.shared;
    for (var i = 0; i < candidate.hops.length; i++) {
      final hop = candidate.hops[i];
      if (hop is CommandNode) return true;
      if (hop is SshNode && context.sshHopRequiresInteraction(hop)) return true;
      if (hop is CloudflareNode &&
          context.allowsInteractiveBrowserAuth &&
          hop.credentialId == null) {
        final carried = candidate.chain[i];
        final carriedHost = carried is SshNode ? carried.host : '';
        final targetHost = hop.effectiveHostname(carriedHost);
        if (!registry.hasCloudflareToken(targetHost)) return true;
      }
    }
    return false;
  }

  /// Whether [candidate] has a cold-start / relay device hop that should start
  /// in the second slot behind fast direct routes in a race.
  bool _isSlowStart(RouteCandidate candidate, RouteDialContext context) {
    final registry = context.dialers ?? NodeDialerRegistry.shared;
    for (final hop in candidate.hops) {
      if (hop is TailcatNode || hop is CloudflareNode) return true;
      if (hop is TailscaleNode) {
        final acc = context.tailscaleAccountsById[hop.accountId];
        if (acc == null || !registry.isTailscaleRunning(acc)) return true;
      }
    }
    return false;
  }

  /// Whether [candidate] already has a recorded verification key/pin.
  bool _hasRecordedVerificationKey(
    RouteCandidate candidate,
    RouteDialContext context,
  ) {
    final dest = candidate.destination;
    switch (dest) {
      case SshNode():
        // Check whether THIS node itself has a recorded host-key pin or
        // matching Host CA trust (not sibling nodes: a sibling presenting the
        // same key is accepted silently in NodeHostKeyVerifier before reaching
        // the first-contact gate, whereas an unrecorded node presenting a new
        // key must wait for recorded-key candidates and confirm in route order).
        return context.hasRecordedHostKeyOrCertTrust(dest);
      case MonitorNode():
        if (dest.url.isScheme('http')) return true;
        return dest.certSha256 != null && dest.certSha256!.isNotEmpty;
      case LocalNode():
        return true;
      default:
        return false;
    }
  }

  Future<Connection?> _dialRunSequential(
    List<RouteCandidate> candidates, {
    required RouteDialContext context,
    required _DialSession session,
    bool allowImmediateMismatchPrompt = false,
  }) async {
    final totalEligible = _filterEligible(candidates, session).length;
    for (final candidate in candidates) {
      session.parentCancel.throwIfCancelled();
      if (_isExcluded(candidate, session)) {
        continue;
      }
      final attemptCancel = DialCancel.child(session.parentCancel);
      var tracker = session.newTracker(candidate);
      // Single-candidate interactive dial with no remaining runs/candidates
      // can prompt immediately on host key mismatch (on the destination or any
      // SSH bastion hop) since there is no other candidate to fail over to.
      final attemptContext =
          allowImmediateMismatchPrompt &&
              totalEligible == 1 &&
              context.unattended == null &&
              context.returnHostKeyMismatchDirectly
          ? context.withMismatchPrompt()
          : context;
      try {
        final conn = await _dialSingleCandidate(
          candidate,
          context: attemptContext,
          session: session,
          cancel: attemptCancel,
          trace: tracker,
          onTrackerReplaced: (next) => tracker = next,
        );
        session.attemptTraces.add(tracker.finishSuccess());
        return conn;
      } catch (e, s) {
        attemptCancel.cancel();
        final shouldStop = _recordAndApplyFailure(
          candidate,
          e,
          s,
          session: session,
          tracker: tracker,
        );
        if (shouldStop) {
          throw RouteDialException(session.failures);
        }
      } finally {
        attemptCancel.detach();
      }
    }
    return null;
  }

  Future<Connection?> _dialRunRace(
    List<RouteCandidate> candidates, {
    required RouteDialContext context,
    required _DialSession session,
    bool allowImmediateMismatchPrompt = false,
  }) async {
    final raceableRaw = <RouteCandidate>[];
    final deferredSeq = <RouteCandidate>[];
    for (final c in candidates) {
      if (_isNeverRace(c, context)) {
        deferredSeq.add(c);
      } else {
        raceableRaw.add(c);
      }
    }

    // Reorder slow-start candidates behind fast candidates while preserving
    // relative route order within each tier (#2107 Strategy).
    final fast = <RouteCandidate>[];
    final slow = <RouteCandidate>[];
    for (final c in raceableRaw) {
      if (_isSlowStart(c, context)) {
        slow.add(c);
      } else {
        fast.add(c);
      }
    }
    final launchOrder = <RouteCandidate>[...fast, ...slow];

    // Map route index for deterministic first-contact confirmation order.
    final routeOrderOf = <RouteCandidate, int>{
      for (var i = 0; i < raceableRaw.length; i++) raceableRaw[i]: i,
    };

    // A cached Access token may be revoked: a raced route finds out without
    // opening a browser, and signs in below only if no route won.
    final raceContext = context.allowsInteractiveBrowserAuth
        ? context.deferringBrowserSignIn()
        : context;

    final raceFailureStart = session.failures.length;
    if (launchOrder.isNotEmpty) {
      final winner = await _executeHappyEyeballs(
        launchOrder,
        routeOrderOf: routeOrderOf,
        context: raceContext,
        session: session,
        allowImmediateMismatchPrompt:
            allowImmediateMismatchPrompt && deferredSeq.isEmpty,
      );
      if (winner != null) return winner;
    }

    if (!identical(raceContext, context)) {
      final signInRoutes = <String>{};
      final signInFixedCfNodes = <String>{};
      for (var i = raceFailureStart; i < session.failures.length; i++) {
        final f = session.failures[i];
        if (CloudflareAccessErr.loginRequiredIn(f.error) == null) continue;
        signInRoutes.add(f.route.nodeId);
        if (f.failingNodeId case final nodeId?) {
          final node = context.nodesById[nodeId];
          if (node is CloudflareNode &&
              node.credentialId == null &&
              (node.hostname?.trim().isNotEmpty ?? false)) {
            signInFixedCfNodes.add(nodeId);
          }
        }
      }
      final signIn = [
        for (final c in raceableRaw)
          if (c.hops.any(
            (h) =>
                h is CloudflareNode &&
                h.credentialId == null &&
                (signInRoutes.contains(c.route.nodeId) ||
                    signInFixedCfNodes.contains(h.id)),
          ))
            c,
      ];
      if (signIn.isNotEmpty) {
        final order = {for (var i = 0; i < candidates.length; i++) candidates[i]: i};
        deferredSeq
          ..addAll(signIn)
          ..sort((a, b) => order[a]!.compareTo(order[b]!));
      }
    }

    if (deferredSeq.isNotEmpty) {
      return _dialRunSequential(
        deferredSeq,
        context: context,
        session: session,
        allowImmediateMismatchPrompt: allowImmediateMismatchPrompt,
      );
    }
    return null;
  }

  Future<Connection?> _executeHappyEyeballs(
    List<RouteCandidate> launchOrder, {
    required Map<RouteCandidate, int> routeOrderOf,
    required RouteDialContext context,
    required _DialSession session,
    bool allowImmediateMismatchPrompt = false,
  }) async {
    // Remaining pool we may still attempt if the first verified winner fails
    // authentication with a different credential available.
    var remaining = List<RouteCandidate>.of(launchOrder);

    while (remaining.isNotEmpty) {
      remaining = _filterEligible(remaining, session);
      if (remaining.isEmpty) return null;
      if (remaining.length == 1) {
        return _dialRunSequential(
          remaining,
          context: context,
          session: session,
          allowImmediateMismatchPrompt: allowImmediateMismatchPrompt,
        );
      }

      final waveResult = await _raceWave(
        remaining,
        routeOrderOf: routeOrderOf,
        context: context,
        session: session,
      );
      if (waveResult.stopError) {
        throw RouteDialException(session.failures);
      }
      if (waveResult.winner == null) {
        return null;
      }

      // Authenticate ONCE on the verified winner (#2107 Strategy).
      final winner = waveResult.winner!;
      final authCancel = DialCancel.child(session.parentCancel);
      try {
        final conn = await _authenticateVerified(
          winner,
          context: context,
          session: session,
          cancel: authCancel,
        );
        if (winner.trace case final tracker?) {
          session.attemptTraces.add(tracker.finishSuccess());
        }
        return conn;
      } catch (e, s) {
        authCancel.cancel();
        winner.destroy();
        final shouldStop = _recordAndApplyFailure(
          winner.candidate,
          e,
          s,
          session: session,
          tracker: winner.trace,
        );
        if (shouldStop) {
          throw RouteDialException(session.failures);
        }
        // Remove the failed winner (and any candidates already failed in the
        // wave) and retry remaining eligible candidates if any exist.
        remaining = [
          for (final c in remaining)
            if (c != winner.candidate &&
                !waveResult.failedCandidates.contains(c))
              c,
        ];
      } finally {
        authCancel.detach();
      }
    }
    return null;
  }

  Future<
    ({
      _VerifiedCandidate? winner,
      Set<RouteCandidate> failedCandidates,
      bool stopError,
    })
  >
  _raceWave(
    List<RouteCandidate> wave, {
    required Map<RouteCandidate, int> routeOrderOf,
    required RouteDialContext context,
    required _DialSession session,
  }) => _RaceWave(
    dialer: this,
    wave: wave,
    routeOrderOf: routeOrderOf,
    context: context,
    session: session,
  ).run();

  Future<Connection> _dialSingleCandidate(
    RouteCandidate candidate, {
    required RouteDialContext context,
    required _DialSession session,
    required DialCancel cancel,
    required CandidateTraceTracker trace,
    void Function(CandidateTraceTracker)? onTrackerReplaced,
  }) async {
    final verified = await _verifyCandidate(
      candidate,
      context: context,
      sshSiblingIds: session.sshSiblingIds,
      cancel: cancel,
      trace: trace,
    );
    try {
      return await _authenticateVerified(
        verified,
        context: context,
        session: session,
        cancel: cancel,
        onTrackerReplaced: onTrackerReplaced,
      );
    } catch (_) {
      verified.destroy();
      rethrow;
    }
  }

  Future<T> _timedVerifyStage<T>(
    Node dest,
    CandidateTraceTracker? trace,
    Future<T> Function() run, {
    void Function()? onBeforeError,
    bool skipTraceIfDestFailed = false,
    bool wrapUnknownAsNodeFailure = false,
    String? credentialId,
  }) async {
    final sw = Stopwatch()..start();
    try {
      final result = await run();
      sw.stop();
      trace?.recordStage(
        nodeId: dest.id,
        kind: dest.kind,
        stage: DialStage.verify,
        durationMs: sw.elapsedMilliseconds,
        succeeded: true,
      );
      return result;
    } catch (e, s) {
      sw.stop();
      onBeforeError?.call();
      final failureClass = e is NodeDialFailure
          ? e.failureClass
          : classifyDialFailure(e);
      final failingNodeId = e is NodeDialFailure ? e.nodeId : dest.id;
      final shouldRecord =
          !skipTraceIfDestFailed ||
          (failingNodeId == dest.id && !(trace?.hasFailed(dest.id) ?? false));
      if (shouldRecord) {
        trace?.recordStage(
          nodeId: failingNodeId,
          kind: dest.kind,
          stage: e is NodeDialFailure
              ? (e.stage ?? DialStage.verify)
              : DialStage.verify,
          durationMs: sw.elapsedMilliseconds,
          succeeded: false,
          failureClass: failureClass,
          error: e is NodeDialFailure ? e.error : e,
        );
      }
      if (!wrapUnknownAsNodeFailure || e is NodeDialFailure) rethrow;
      throw NodeDialFailure(
        nodeId: dest.id,
        failureClass: failureClass,
        error: e,
        stackTrace: s,
        credentialId: credentialId,
      );
    }
  }

  Future<_VerifiedCandidate> _verifyCandidate(
    RouteCandidate candidate, {
    required RouteDialContext context,
    required Set<String> sshSiblingIds,
    required DialCancel cancel,
    Future<void> Function()? beforeFirstContactPrompt,
    CandidateTraceTracker? trace,
  }) async {
    cancel.throwIfCancelled();
    final dest = candidate.destination;
    switch (dest) {
      case LocalNode():
        trace?.recordStage(
          nodeId: dest.id,
          kind: dest.kind,
          stage: DialStage.verify,
          durationMs: 0,
          succeeded: true,
        );
        return _VerifiedLocal(candidate, dest, trace: trace);
      case SshNode():
        if (verifySsh case final customVerify?) {
          final handle = await _timedVerifyStage(
            dest,
            trace,
            () => customVerify(
              candidate,
              context: context,
              siblingNodeIds: sshSiblingIds,
              cancel: cancel,
              beforeFirstContactPrompt: beforeFirstContactPrompt,
            ),
          );
          return _VerifiedSsh(candidate, dest, handle, trace: trace);
        }
        final transport = await openTransportChainForNode(
          dest,
          context: context,
          cancel: cancel,
          onHopTrace: trace?.recordStage,
        );
        final handle = await _timedVerifyStage(
          dest,
          trace,
          () => verifySshOverTransport(
            dest,
            transport: transport,
            context: context,
            siblingNodeIds: sshSiblingIds,
            cancel: cancel,
            beforeFirstContactPrompt: beforeFirstContactPrompt,
            // A race asks for no passphrase before it has a winner.
            interactiveUnlock: beforeFirstContactPrompt == null,
          ),
        );
        return _VerifiedSsh(candidate, dest, handle, trace: trace);
      case MonitorNode():
        if (verifyMonitor case final customVerify?) {
          final client = await _timedVerifyStage(
            dest,
            trace,
            () => customVerify(candidate, cancel: cancel),
          );
          return _VerifiedMonitor(candidate, dest, client, trace: trace);
        }
        HopTraceCallback? activeHopTrace = trace?.recordStage;
        final client = buildMonitorClientForNode(
          dest,
          context: context,
          onHopTrace:
              ({
                required nodeId,
                required kind,
                required stage,
                required durationMs,
                required succeeded,
                failureClass,
                error,
              }) => activeHopTrace?.call(
                nodeId: nodeId,
                kind: kind,
                stage: stage,
                durationMs: durationMs,
                succeeded: succeeded,
                failureClass: failureClass,
                error: error,
              ),
        );
        // Upstream or destination transport failures were already recorded by
        // `openTransportChainForNode`; avoid overwriting them with `verify`.
        await _timedVerifyStage(
          dest,
          trace,
          () => client.probeHealth(cancel: cancel),
          onBeforeError: () {
            activeHopTrace = null;
            client.dispose();
          },
          skipTraceIfDestFailed: true,
          wrapUnknownAsNodeFailure: true,
          credentialId: dest.credentialId,
        );
        return _VerifiedMonitor(
          candidate,
          dest,
          client,
          trace: trace,
          detachHopTrace: () => activeHopTrace = null,
        );
      default:
        throw RouteConfigurationException(
          'Route destination ${dest.id} (${dest.kind.name}) is not dialable',
          nodeId: dest.id,
        );
    }
  }

  Future<Connection> _authenticateVerified(
    _VerifiedCandidate verified, {
    required RouteDialContext context,
    required _DialSession session,
    required DialCancel cancel,
    void Function(CandidateTraceTracker)? onTrackerReplaced,
  }) async {
    cancel.throwIfCancelled();
    final disposeLink = switch (verified.verifyCancel) {
      final verifyCancel? => cancel.listen(verifyCancel.cancel),
      null => null,
    };
    try {
      return await _authenticate(
        verified,
        context: context,
        session: session,
        cancel: cancel,
        onTrackerReplaced: onTrackerReplaced,
      );
    } finally {
      disposeLink?.call();
    }
  }

  Future<Connection> _authenticate(
    _VerifiedCandidate verified, {
    required RouteDialContext context,
    required _DialSession session,
    required DialCancel cancel,
    void Function(CandidateTraceTracker)? onTrackerReplaced,
  }) async {
    switch (verified) {
      case _VerifiedLocal(:final candidate, :final node):
        return LocalConnection(route: candidate.route, destination: node);
      case _VerifiedSsh(:final candidate, :final node, :final handle):
        if (handle.needsUnlock) {
          // Won without its locked keys: save the verification-only first pass
          // and dial again with a fresh tracker after unlocking.
          verified.destroy();
          if (verified.trace case final firstTracker?) {
            session.attemptTraces.add(firstTracker.finishVerifiedOnly());
          }
          final retryTracker = session.newTracker(candidate);
          verified.trace = retryTracker;
          onTrackerReplaced?.call(retryTracker);
          return _dialSingleCandidate(
            candidate,
            context: context,
            session: session,
            cancel: cancel,
            trace: retryTracker,
            onTrackerReplaced: (next) {
              verified.trace = next;
              onTrackerReplaced?.call(next);
            },
          );
        }
        if (authenticateSsh case final customAuth?) {
          final sw = Stopwatch()..start();
          try {
            final conn = await customAuth(candidate, handle, cancel: cancel);
            sw.stop();
            verified.trace?.recordStage(
              nodeId: node.id,
              kind: node.kind,
              stage: DialStage.auth,
              durationMs: sw.elapsedMilliseconds,
              succeeded: true,
            );
            return conn;
          } catch (e) {
            sw.stop();
            verified.trace?.recordStage(
              nodeId: e is NodeDialFailure ? e.nodeId : node.id,
              kind: node.kind,
              stage: e is NodeDialFailure
                  ? (e.stage ?? DialStage.auth)
                  : DialStage.auth,
              durationMs: sw.elapsedMilliseconds,
              succeeded: false,
              failureClass: e is NodeDialFailure
                  ? e.failureClass
                  : classifyDialFailure(e),
              error: e is NodeDialFailure ? e.error : e,
            );
            rethrow;
          }
        }
        final disposeCancel = cancel.listen(() {
          handle.client.close();
          handle.transport.destroy();
        });
        final sw = Stopwatch()..start();
        try {
          if (!handle.alreadyAuthenticated) {
            handle.client.authenticate();
            await Future.any<void>([
              handle.client.authenticated,
              cancel.onCancel.then<void>((_) {
                throw const DialCancelledException();
              }),
            ]);
            cancel.throwIfCancelled();
            context.unattended?.settle();
          }
          sw.stop();
          verified.trace?.recordStage(
            nodeId: node.id,
            kind: node.kind,
            stage: DialStage.auth,
            durationMs: sw.elapsedMilliseconds,
            succeeded: true,
          );
          return SshConnection(
            route: candidate.route,
            destination: node,
            client: handle.client,
            remoteIp: handle.transport.remoteIp,
            onRelease: handle.transport.destroy,
          );
        } catch (e, s) {
          sw.stop();
          handle.client.close();
          handle.transport.destroy();
          if (cancel.isCancelled) {
            throw const DialCancelledException();
          }
          if (handle.deferredIdentity &&
              classifyDialFailure(e) == DialFailureClass.authentication) {
            final interactionErr = SshInteractionRequired();
            verified.trace?.recordStage(
              nodeId: node.id,
              kind: node.kind,
              stage: DialStage.auth,
              durationMs: sw.elapsedMilliseconds,
              succeeded: false,
              failureClass: DialFailureClass.userDecision,
              error: interactionErr,
            );
            throw NodeDialFailure(
              nodeId: node.id,
              failureClass: DialFailureClass.userDecision,
              error: interactionErr,
              stackTrace: s,
              credentialId: node.credentialId,
            );
          }
          final failureClass = e is NodeDialFailure
              ? e.failureClass
              : classifyDialFailure(e);
          verified.trace?.recordStage(
            nodeId: e is NodeDialFailure ? e.nodeId : node.id,
            kind: node.kind,
            stage: e is NodeDialFailure
                ? (e.stage ?? DialStage.auth)
                : DialStage.auth,
            durationMs: sw.elapsedMilliseconds,
            succeeded: false,
            failureClass: failureClass,
            error: e is NodeDialFailure ? e.error : e,
          );
          if (e is NodeDialFailure) rethrow;
          throw NodeDialFailure(
            nodeId: node.id,
            failureClass: failureClass,
            error: e,
            stackTrace: s,
            credentialId: node.credentialId,
          );
        } finally {
          disposeCancel();
        }
      case _VerifiedMonitor(
        :final candidate,
        :final node,
        :final client,
        :final detachHopTrace,
      ):
        if (authenticateMonitor case final customAuth?) {
          final sw = Stopwatch()..start();
          try {
            final conn = await customAuth(candidate, client, cancel: cancel);
            sw.stop();
            verified.trace?.recordStage(
              nodeId: node.id,
              kind: node.kind,
              stage: DialStage.auth,
              durationMs: sw.elapsedMilliseconds,
              succeeded: true,
            );
            return conn;
          } catch (e) {
            sw.stop();
            final failingNodeId = e is NodeDialFailure ? e.nodeId : node.id;
            if (failingNodeId == node.id &&
                !(verified.trace?.hasFailed(node.id) ?? false)) {
              verified.trace?.recordStage(
                nodeId: node.id,
                kind: node.kind,
                stage: e is NodeDialFailure
                    ? (e.stage ?? DialStage.auth)
                    : DialStage.auth,
                durationMs: sw.elapsedMilliseconds,
                succeeded: false,
                failureClass: e is NodeDialFailure
                    ? e.failureClass
                    : classifyDialFailure(e),
                error: e is NodeDialFailure ? e.error : e,
              );
            }
            rethrow;
          } finally {
            detachHopTrace?.call();
          }
        }
        final disposeCancel = cancel.listen(client.dispose);
        final sw = Stopwatch()..start();
        try {
          await Future.any<void>([
            client.authenticate(),
            cancel.onCancel.then<void>((_) {
              throw const DialCancelledException();
            }),
          ]);
          cancel.throwIfCancelled();
          sw.stop();
          verified.trace?.recordStage(
            nodeId: node.id,
            kind: node.kind,
            stage: DialStage.auth,
            durationMs: sw.elapsedMilliseconds,
            succeeded: true,
          );
          return MonitorConnection(
            route: candidate.route,
            destination: node,
            client: client,
            onRelease: client.dispose,
          );
        } catch (e, s) {
          sw.stop();
          client.dispose();
          if (cancel.isCancelled) {
            throw const DialCancelledException();
          }
          final failureClass = e is NodeDialFailure
              ? e.failureClass
              : classifyDialFailure(e);
          final failingNodeId = e is NodeDialFailure ? e.nodeId : node.id;
          // Preserve transport/upstream hop failures recorded while `/login`
          // opened a fresh connection rather than overwriting them with `auth`.
          if (failingNodeId == node.id &&
              !(verified.trace?.hasFailed(node.id) ?? false)) {
            verified.trace?.recordStage(
              nodeId: node.id,
              kind: node.kind,
              stage: e is NodeDialFailure
                  ? (e.stage ?? DialStage.auth)
                  : DialStage.auth,
              durationMs: sw.elapsedMilliseconds,
              succeeded: false,
              failureClass: failureClass,
              error: e is NodeDialFailure ? e.error : e,
            );
          }
          if (e is NodeDialFailure) rethrow;
          throw NodeDialFailure(
            nodeId: node.id,
            failureClass: failureClass,
            error: e,
            stackTrace: s,
            credentialId: node.credentialId,
          );
        } finally {
          // Detach before the client enters the shared Monitor pool (or after
          // auth failure) so `transportOpener` never retains this tracker.
          detachHopTrace?.call();
          disposeCancel();
        }
    }
  }

  /// Records a classified [RouteAttemptFailure], applies exclusion rules to
  /// [session], and returns true if dialing must stop immediately.
  bool _recordAndApplyFailure(
    RouteCandidate candidate,
    Object error,
    StackTrace stack, {
    required _DialSession session,
    CandidateTraceTracker? tracker,
  }) {
    final String? failingNodeId;
    final DialFailureClass failureClass;
    final Object innerError;
    final StackTrace innerStack;
    final String? failingCredId;

    final bool? excludeFailingNode;

    if (error is NodeDialFailure) {
      failingNodeId = error.nodeId;
      failureClass = error.failureClass;
      innerError = error.error;
      innerStack = error.stackTrace;
      failingCredId = error.credentialId;
      excludeFailingNode = error.excludeNode;
    } else {
      failingNodeId = candidate.destinationOrNull?.id ?? candidate.route.nodeId;
      failureClass = classifyDialFailure(error);
      innerError = error;
      innerStack = stack;
      failingCredId = candidate.destinationOrNull?.credentialId;
      excludeFailingNode = null;
    }

    session.failures.add(
      RouteAttemptFailure(
        route: candidate.route,
        failingNodeId: failingNodeId,
        failureClass: failureClass,
        error: innerError,
        stackTrace: innerStack,
      ),
    );
    if (tracker != null) {
      session.attemptTraces.add(
        tracker.finishFailure(
          failingNodeId: failingNodeId,
          failureClass: failureClass,
          error: innerError,
          stage: error is NodeDialFailure ? error.stage : null,
        ),
      );
    }

    if (excludeFailingNode == true) {
      session.excludedNodes.add(failingNodeId);
    }

    switch (failureClass) {
      case DialFailureClass.userDecision || DialFailureClass.configuration:
        return true;
      case DialFailureClass.verificationMismatch ||
          DialFailureClass.unapprovedCommand:
        session.excludedNodes.add(failingNodeId);
        return false;
      case DialFailureClass.proxyDenial:
        if (excludeFailingNode != false) {
          session.excludedNodes.add(failingNodeId);
        }
        return false;
      case DialFailureClass.authentication:
        if (failingCredId != null) {
          session.excludedCredentials.add(failingCredId);
        } else {
          session.excludedNodes.add(failingNodeId);
        }
        return false;
      case DialFailureClass.firstContact || DialFailureClass.unreachable:
        return false;
    }
  }
}

/// Mutable per-dial state shared across sequential, raced, verification,
/// authentication, and failure-recording stages of one [RouteDialer.dial] call.
final class _DialSession {
  _DialSession({
    required this.sshSiblingIds,
    required this.parentCancel,
    required this.routeIndexOf,
    required this.attemptTraces,
    required this.dialStopwatch,
  });

  final Set<String> sshSiblingIds;
  final Set<String> excludedNodes = <String>{};
  final Set<String> excludedCredentials = <String>{};
  final List<RouteAttemptFailure> failures = <RouteAttemptFailure>[];
  final DialCancel parentCancel;
  final Map<RouteCandidate, int> routeIndexOf;
  final List<DialAttemptTrace> attemptTraces;
  final Stopwatch dialStopwatch;

  CandidateTraceTracker newTracker(RouteCandidate candidate) =>
      CandidateTraceTracker(
        routeIndex: routeIndexOf[candidate] ?? 0,
        candidate: candidate,
        startOffsetMs: dialStopwatch.elapsedMilliseconds,
      );
}

sealed class _VerifiedCandidate {
  _VerifiedCandidate(this.candidate, {this.trace});

  final RouteCandidate candidate;
  CandidateTraceTracker? trace;

  /// The cancel it was verified under, when that is not the one it is
  /// authenticated under (a race's branch): cancelled with the latter.
  DialCancel? verifyCancel;

  void destroy();
}

final class _VerifiedLocal extends _VerifiedCandidate {
  _VerifiedLocal(super.candidate, this.node, {super.trace});

  final LocalNode node;

  @override
  void destroy() {}
}

final class _VerifiedSsh extends _VerifiedCandidate {
  _VerifiedSsh(super.candidate, this.node, this.handle, {super.trace});

  final SshNode node;
  final VerifiedSshHandle handle;

  @override
  void destroy() {
    handle.client.close();
    handle.transport.destroy();
  }
}

final class _VerifiedMonitor extends _VerifiedCandidate {
  _VerifiedMonitor(
    super.candidate,
    this.node,
    this.client, {
    super.trace,
    this.detachHopTrace,
  });

  final MonitorNode node;
  final MonitorHttpClient client;
  final void Function()? detachHopTrace;

  @override
  void destroy() {
    detachHopTrace?.call();
    client.dispose();
  }
}

typedef _RaceWaveResult = ({
  _VerifiedCandidate? winner,
  Set<RouteCandidate> failedCandidates,
  bool stopError,
});

/// Owns the Happy-Eyeballs stagger timer, first-contact turn gate, exclusion
/// handling, and branch cancellation for a single raced candidate wave.
final class _RaceWave {
  _RaceWave({
    required this._dialer,
    required this._wave,
    required this._routeOrderOf,
    required this._context,
    required this._session,
  }) : _raceCancel = DialCancel.child(_session.parentCancel) {
    for (final c in _wave) {
      if (_dialer._hasRecordedVerificationKey(c, _context)) {
        _recordedCandidates.add(c);
        _recordedRemaining++;
      } else {
        _unrecordedInOrder.add(c);
      }
    }
    _unrecordedInOrder.sort(
      (a, b) => (_routeOrderOf[a] ?? 0).compareTo(_routeOrderOf[b] ?? 0),
    );
    for (final c in _unrecordedInOrder) {
      _unrecordedTurn[c] = Completer<void>();
    }
    _completeRecordedIfDone();
  }

  final RouteDialer _dialer;
  final List<RouteCandidate> _wave;
  final Map<RouteCandidate, int> _routeOrderOf;
  final RouteDialContext _context;
  final _DialSession _session;

  final DialCancel _raceCancel;
  final _childCancels = <RouteCandidate, DialCancel>{};
  final _activeTrackers = <RouteCandidate, CandidateTraceTracker>{};
  final _failedCandidates = <RouteCandidate>{};
  final _doneCompleter = Completer<_RaceWaveResult>();

  // First-contact gate: unrecorded candidates wait while any recorded-key
  // candidate is still pending/in-flight.
  final _recordedCandidates = <RouteCandidate>{};
  var _recordedRemaining = 0;
  final _recordedAllFailed = Completer<void>();

  // Sequential route-order gate for unrecorded candidates (and any recorded
  // candidate that unexpectedly hits first contact, e.g. server offers a new
  // key algorithm) once all remaining recorded candidates have failed.
  final _unrecordedInOrder = <RouteCandidate>[];
  final _unrecordedTurn = <RouteCandidate, Completer<void>>{};
  final _demotedToFirstContact = <RouteCandidate>{};

  Timer? _staggerTimer;
  var _nextLaunchIdx = 0;
  var _activeCount = 0;
  var _settled = false;

  Future<_RaceWaveResult> run() async {
    final disposeParentCancel = _session.parentCancel.listen(() {
      _finish(stopError: false);
    });

    // Launch candidate 0 immediately, then stagger every `raceStagger`.
    final first = _wave[_nextLaunchIdx++];
    _launchCandidate(first);
    if (_staggerTimer == null) _scheduleNextLaunch();

    try {
      return await _doneCompleter.future;
    } finally {
      disposeParentCancel();
      _staggerTimer?.cancel();
      _raceCancel.detach();
    }
  }

  void _releaseNextUnrecorded() {
    // Only open first-contact turns once no recorded-key candidate remains
    // active; otherwise a higher-priority recorded candidate that later
    // demotes to first contact would be overtaken by a lower-priority route.
    if (!_recordedAllFailed.isCompleted) return;
    // Always scan from index 0 so out-of-order failures (e.g. u2 failing
    // before u1) never release u3 ahead of an earlier pending candidate u1.
    for (final next in _unrecordedInOrder) {
      if (!_failedCandidates.contains(next)) {
        final gate = _unrecordedTurn[next]!;
        if (!gate.isCompleted) gate.complete();
        break;
      }
    }
  }

  void _completeRecordedIfDone() {
    if (_recordedRemaining <= 0 && !_recordedAllFailed.isCompleted) {
      _recordedAllFailed.complete();
      _releaseNextUnrecorded();
    }
  }

  void _demoteRecordedToFirstContact(RouteCandidate candidate) {
    if (!_demotedToFirstContact.add(candidate)) return;
    // Insert in route order BEFORE completing `_recordedAllFailed` so this
    // candidate claims its ordered turn ahead of lower-priority unrecorded
    // candidates.
    final order = _routeOrderOf[candidate] ?? 0;
    var insertAt = _unrecordedInOrder.length;
    for (var i = 0; i < _unrecordedInOrder.length; i++) {
      if ((_routeOrderOf[_unrecordedInOrder[i]] ?? 0) > order) {
        insertAt = i;
        break;
      }
    }
    _unrecordedInOrder.insert(insertAt, candidate);
    _unrecordedTurn[candidate] = Completer<void>();
    _recordedRemaining--;
    _completeRecordedIfDone();
    _releaseNextUnrecorded();
  }

  void _cancelAllOthers(RouteCandidate? winner) {
    _staggerTimer?.cancel();
    _staggerTimer = null;
    for (final entry in _childCancels.entries) {
      if (entry.key != winner) {
        entry.value.cancel();
      }
    }
  }

  void _finish({
    _VerifiedCandidate? winner,
    bool stopError = false,
  }) {
    if (_settled) return;
    _settled = true;
    for (final entry in _activeTrackers.entries) {
      if (entry.key != winner?.candidate) {
        _session.attemptTraces.add(entry.value.finishCancelled());
      }
    }
    _activeTrackers.clear();
    _cancelAllOthers(winner?.candidate);
    _raceCancel.detach();
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete((
        winner: winner,
        failedCandidates: _failedCandidates,
        stopError: stopError,
      ));
    }
  }

  void _scheduleNextLaunch() {
    if (_settled || _nextLaunchIdx >= _wave.length) return;
    _staggerTimer?.cancel();
    _staggerTimer = Timer(_dialer.raceStagger, () {
      _staggerTimer = null;
      if (_settled || _nextLaunchIdx >= _wave.length) return;
      final next = _wave[_nextLaunchIdx++];
      _launchCandidate(next);
      if (_staggerTimer == null) _scheduleNextLaunch();
    });
  }

  void _onCandidateDropped(
    RouteCandidate candidate, {
    required bool wasRecorded,
    required bool launchImmediately,
    bool stopError = false,
  }) {
    _failedCandidates.add(candidate);
    if (wasRecorded) {
      _recordedRemaining--;
      _completeRecordedIfDone();
    } else {
      _releaseNextUnrecorded();
    }
    if (stopError) {
      _finish(stopError: true);
      return;
    }
    if (_nextLaunchIdx >= _wave.length && _activeCount == 0) {
      _finish();
    } else if (_nextLaunchIdx < _wave.length &&
        (launchImmediately || _activeCount == 0)) {
      _staggerTimer?.cancel();
      _staggerTimer = null;
      final next = _wave[_nextLaunchIdx++];
      _launchCandidate(next);
      if (_staggerTimer == null) _scheduleNextLaunch();
    } else if (_nextLaunchIdx < _wave.length && _staggerTimer == null) {
      _scheduleNextLaunch();
    }
  }

  void _launchCandidate(RouteCandidate candidate) {
    if (_settled) return;
    final isRecorded = _recordedCandidates.contains(candidate);
    if (_dialer._isExcluded(candidate, _session)) {
      _onCandidateDropped(
        candidate,
        wasRecorded: isRecorded,
        launchImmediately: false,
      );
      return;
    }

    _activeCount++;
    final childCancel = DialCancel.child(_raceCancel);
    _childCancels[candidate] = childCancel;

    Future<void> firstContactGate() async {
      if (isRecorded) {
        _demoteRecordedToFirstContact(candidate);
      }
      if (!_recordedAllFailed.isCompleted) {
        await Future.any([_recordedAllFailed.future, childCancel.onCancel]);
      }
      childCancel.throwIfCancelled();
      final myTurn = _unrecordedTurn[candidate];
      if (myTurn != null && !myTurn.isCompleted) {
        await Future.any([myTurn.future, childCancel.onCancel]);
      }
      childCancel.throwIfCancelled();
    }

    final tracker = _session.newTracker(candidate);
    _activeTrackers[candidate] = tracker;

    unawaited(() async {
      try {
        final verified = await _dialer._verifyCandidate(
          candidate,
          context: _context,
          sshSiblingIds: _session.sshSiblingIds,
          cancel: childCancel,
          beforeFirstContactPrompt: firstContactGate,
          trace: tracker,
        );
        if (_settled || childCancel.isCancelled) {
          verified.destroy();
          return;
        }
        // What verification set up (a keyboard-interactive question for
        // authentication) listens to this, which the race lets go of.
        verified.verifyCancel = childCancel;
        // Recheck exclusions before accepting the winner: a sibling attempt
        // sharing the same proxy/hop may have excluded it while verifying.
        if (_dialer._isExcluded(candidate, _session)) {
          _activeTrackers.remove(candidate);
          _session.attemptTraces.add(tracker.finishCancelled());
          verified.destroy();
          childCancel.cancel();
          _activeCount--;
          _onCandidateDropped(
            candidate,
            wasRecorded:
                isRecorded && !_demotedToFirstContact.contains(candidate),
            launchImmediately: false,
          );
          return;
        }
        _activeTrackers.remove(candidate);
        // Cancel every other branch immediately so their hops/sockets release.
        _finish(winner: verified);
      } catch (e, s) {
        childCancel.cancel();
        if (_settled) return;
        _activeTrackers.remove(candidate);
        _activeCount--;
        final shouldStop = _dialer._recordAndApplyFailure(
          candidate,
          e,
          s,
          session: _session,
          tracker: tracker,
        );
        // On failure, start the next candidate immediately without waiting
        // for the 250 ms stagger timer (RFC 8305).
        _onCandidateDropped(
          candidate,
          wasRecorded:
              isRecorded && !_demotedToFirstContact.contains(candidate),
          launchImmediately: true,
          stopError: shouldStop,
        );
      }
    }());
  }
}
