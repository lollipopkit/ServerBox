import 'dart:math' as math;

import 'package:meta/meta.dart';
import 'package:server_box/core/route/dial_trace.dart';
import 'package:server_box/data/model/server/connection_stat.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

/// One flattened hop row for the waterfall timeline view.
@immutable
final class TraceTimelineRow {
  const TraceTimelineRow({
    required this.attemptIndex,
    required this.routeIndex,
    required this.hop,
    required this.startMs,
    required this.transportMs,
    required this.verifyMs,
    required this.authMs,
  });

  final int attemptIndex;
  final int routeIndex;
  final DialHopTrace hop;
  final int startMs;
  final int transportMs;
  final int verifyMs;
  final int authMs;

  int get totalMs => transportMs + verifyMs + authMs;
}

/// Flattens [trace] into timeline rows preserving parallel (`race`) overlap
/// (including `startOffsetMs`) and sequential (`sequential`) ordering.
({List<TraceTimelineRow> rows, int maxEndMs}) buildTraceTimelineRows(
  DialTrace trace,
) {
  final isRace = trace.mode == DialMode.race;
  final rows = <TraceTimelineRow>[];
  var cursor = 0;
  var maxEnd = math.max(trace.totalDurationMs, 0);

  for (var aIdx = 0; aIdx < trace.attempts.length; aIdx++) {
    final attempt = trace.attempts[aIdx];
    final attemptStart = isRace ? math.max(attempt.startOffsetMs, 0) : cursor;
    var hopCursor = attemptStart;
    for (final hop in attempt.hops) {
      final tMs = math.max(hop.transportMs ?? 0, 0);
      final vMs = math.max(hop.verifyMs ?? 0, 0);
      final aMs = math.max(hop.authMs ?? 0, 0);
      rows.add(
        TraceTimelineRow(
          attemptIndex: aIdx,
          routeIndex: attempt.routeIndex,
          hop: hop,
          startMs: hopCursor,
          transportMs: tMs,
          verifyMs: vMs,
          authMs: aMs,
        ),
      );
      hopCursor += tMs + vMs + aMs;
      if (hopCursor > maxEnd) maxEnd = hopCursor;
    }
    final attemptEnd = math.max<int>(
      attemptStart + math.max<int>(attempt.durationMs, 0),
      hopCursor,
    );
    if (attemptEnd > maxEnd) maxEnd = attemptEnd;
    if (!isRace) {
      cursor = attemptEnd;
    }
  }

  return (rows: rows, maxEndMs: math.max(maxEnd, 1));
}

/// Matches [stat] to the closest in-memory [DialTrace] with the same outcome
/// whose dial start time aligns with [stat.timestamp] (recorded when the
/// connection attempt began), or `null` when none matches.
DialTrace? matchTraceForConnectionStat(
  ConnectionStat stat,
  List<DialTrace> traces,
) {
  final statStartMs = stat.timestamp.toUtc().millisecondsSinceEpoch;
  final statDurationMs = math.max(stat.durationMs, 0);
  final expectSuccess = stat.result.isSuccess;
  DialTrace? best;
  var bestOffset = 0;
  var bestDurDiff = 0;

  for (final trace in traces) {
    if (trace.succeeded != expectSuccess) continue;
    final traceStartMs = trace.timestamp.toUtc().millisecondsSinceEpoch;
    final offsetMs = traceStartMs - statStartMs;
    if (offsetMs < -5000 || offsetMs > statDurationMs + 5000) continue;
    final absOffset = offsetMs.abs();
    final durDiff = (math.max(trace.totalDurationMs, 0) - statDurationMs).abs();
    if (best == null ||
        absOffset < bestOffset ||
        (absOffset == bestOffset && durDiff < bestDurDiff)) {
      best = trace;
      bestOffset = absOffset;
      bestDurDiff = durDiff;
    }
  }
  return best;
}

/// Chooses the default highlighted attempt and hop when opening [trace]: the
/// winning attempt when succeeded, otherwise the first non-cancelled failure.
({int attemptIndex, int hopPosition})? defaultSelectedTraceTarget(
  DialTrace trace,
) {
  if (trace.attempts.isEmpty) return null;
  var targetAttemptIdx = -1;
  if (trace.succeeded) {
    targetAttemptIdx = trace.attempts.indexWhere((a) => a.succeeded);
  }
  if (targetAttemptIdx < 0) {
    targetAttemptIdx = trace.attempts.indexWhere(
      (a) => !a.succeeded && !a.cancelled && !a.verifiedOnly,
    );
  }
  if (targetAttemptIdx < 0) targetAttemptIdx = 0;
  final attempt = trace.attempts[targetAttemptIdx];
  if (attempt.hops.isEmpty) {
    return (attemptIndex: targetAttemptIdx, hopPosition: 0);
  }
  if (attempt.failingHopPosition case final failPos?) {
    if (attempt.hops.any((h) => h.position == failPos)) {
      return (attemptIndex: targetAttemptIdx, hopPosition: failPos);
    }
  }
  final failedHop = attempt.hops
      .where((h) => h.outcome == DialHopOutcome.failed)
      .firstOrNull;
  return (
    attemptIndex: targetAttemptIdx,
    hopPosition: failedHop?.position ?? attempt.hops.last.position,
  );
}

/// Formats a millisecond duration concisely for trace chips and rows.
String formatTraceDuration(int ms) {
  final clamped = math.max(ms, 0);
  if (clamped >= 1000) {
    return '${(clamped / 1000).toStringAsFixed(2)}s';
  }
  return '${clamped}ms';
}
