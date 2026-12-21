import 'dart:async';
import 'dart:collection';

typedef ServerRefreshTask = Future<void> Function(String serverId);

/// Concurrency lane for a server refresh request.
///
/// Healthy, already-connected servers use [fast] so periodic polls keep landing
/// on cadence even while offline or unreachable servers occupy [dial] waiting
/// on connect/handshake timeouts.
enum ServerRefreshLane { fast, dial }

/// Coordinates server refresh work across every caller.
///
/// A per-call worker pool is not enough: startup, lifecycle handling and the
/// timer may all ask for a refresh while an earlier request is still running.
/// Each pool can then skip the servers already refreshing and start a different
/// set, making their combined concurrency much larger than any one pool's cap.
///
/// This scheduler owns the single queue instead. Requests for a server that is
/// already queued or active share its future, while requests for other servers
/// wait for one of their lane's global slots.
class ServerRefreshScheduler {
  ServerRefreshScheduler({
    required this.maxConcurrent,
    int? maxFastConcurrent,
    int? maxDialConcurrent,
    int? maxTotalConcurrent,
    required this._refresh,
  }) : assert(maxConcurrent > 0),
       maxFastConcurrent = maxFastConcurrent ?? maxConcurrent,
       maxDialConcurrent = maxDialConcurrent ?? maxConcurrent,
       maxTotalConcurrent =
           maxTotalConcurrent ??
           ((maxFastConcurrent ?? maxConcurrent) +
               (maxDialConcurrent ?? maxConcurrent)),
       assert((maxFastConcurrent ?? maxConcurrent) > 0),
       assert((maxDialConcurrent ?? maxConcurrent) > 0),
       assert(
         (maxTotalConcurrent ??
                 ((maxFastConcurrent ?? maxConcurrent) +
                     (maxDialConcurrent ?? maxConcurrent))) >
             0,
       );

  final int maxConcurrent;
  final int maxFastConcurrent;
  final int maxDialConcurrent;
  final int maxTotalConcurrent;
  final ServerRefreshTask _refresh;

  final Queue<_ServerRefreshJob> _pendingFast = Queue<_ServerRefreshJob>();
  final Queue<_ServerRefreshJob> _pendingDial = Queue<_ServerRefreshJob>();
  final Map<String, _ServerRefreshJob> _jobs = <String, _ServerRefreshJob>{};
  int _activeFast = 0;
  int _activeDial = 0;
  bool _disposed = false;

  /// Whether [serverId] already has a queued or running refresh job.
  bool isInFlight(String serverId) => _jobs.containsKey(serverId);

  /// Cancels a queued (not yet started) refresh job for [serverId], completing
  /// its waiters immediately.
  void cancel(String serverId) {
    final job = _jobs[serverId];
    if (job == null || job.started) return;
    _jobs.remove(serverId);
    (job.lane == ServerRefreshLane.fast ? _pendingFast : _pendingDial).remove(
      job,
    );
    job.complete();
  }

  /// Drops every queued (not yet started) job and prevents future scheduling.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final job in [..._pendingFast, ..._pendingDial]) {
      if (identical(_jobs[job.serverId], job)) {
        _jobs.remove(job.serverId);
      }
      job.complete();
    }
    _pendingFast.clear();
    _pendingDial.clear();
  }

  /// Refreshes [serverIds], sharing work already queued by another request.
  ///
  /// When [laneOf] is supplied, each server is scheduled into its lane so slow
  /// dials never starve already-connected polls, while preserving strict
  /// single-flight deduplication per `serverId` across both lanes.
  Future<void> refresh(
    Iterable<String> serverIds, {
    ServerRefreshLane Function(String serverId)? laneOf,
  }) {
    if (_disposed) return Future<void>.value();
    final futures = <Future<void>>[];
    final requested = <String>{};

    for (final serverId in serverIds) {
      if (!requested.add(serverId)) continue;

      var job = _jobs[serverId];
      if (job == null) {
        final lane = laneOf?.call(serverId) ?? ServerRefreshLane.dial;
        job = _ServerRefreshJob(serverId, lane);
        _jobs[serverId] = job;
        (lane == ServerRefreshLane.fast ? _pendingFast : _pendingDial).add(job);
      }
      futures.add(job.future);
    }

    _drain();
    if (futures.isEmpty) return Future<void>.value();
    return Future.wait(futures);
  }

  void _drain() {
    if (_disposed) return;
    while (_activeFast < maxFastConcurrent &&
        _activeFast + _activeDial < maxTotalConcurrent &&
        _pendingFast.isNotEmpty) {
      final job = _pendingFast.removeFirst();
      job.started = true;
      _activeFast++;
      unawaited(_run(job));
    }
    while (_activeDial < maxDialConcurrent &&
        _activeFast + _activeDial < maxTotalConcurrent &&
        _pendingDial.isNotEmpty) {
      final job = _pendingDial.removeFirst();
      job.started = true;
      _activeDial++;
      unawaited(_run(job));
    }
  }

  Future<void> _run(_ServerRefreshJob job) async {
    try {
      await _refresh(job.serverId);
      job.complete();
    } catch (error, stackTrace) {
      job.completeError(error, stackTrace);
    } finally {
      if (job.lane == ServerRefreshLane.fast) {
        _activeFast--;
      } else {
        _activeDial--;
      }
      if (identical(_jobs[job.serverId], job)) {
        _jobs.remove(job.serverId);
      }
      _drain();
    }
  }
}

class _ServerRefreshJob {
  _ServerRefreshJob(this.serverId, this.lane);

  final String serverId;
  final ServerRefreshLane lane;
  bool started = false;
  final Completer<void> _completer = Completer<void>();

  Future<void> get future => _completer.future;

  void complete() {
    if (!_completer.isCompleted) _completer.complete();
  }

  void completeError(Object error, StackTrace stackTrace) {
    if (!_completer.isCompleted) _completer.completeError(error, stackTrace);
  }
}
