import 'dart:math' as math;
import 'dart:ui';

/// A card that wants to sit near a point on the globe.
typedef GlobeAnchor = ({String id, Offset at, double depth, Size size});

/// Where it ended up, and the point it still belongs to.
/// [depth] rides along from the anchor so the caller can fade a card and its
/// leader with the same curve the dot uses — see [GlobePoint.horizonFade].
/// Layout itself has no opinion about it.
typedef GlobePlacement = ({String id, Rect rect, Offset anchor, double depth});

/// Deterministic front-to-back ordering for globe card anchors, lifting
/// [prioritizedId] ahead of everything else when present.
int compareGlobeAnchors(
  GlobeAnchor a,
  GlobeAnchor b, {
  String? prioritizedId,
}) {
  if (prioritizedId != null && a.id != b.id) {
    if (a.id == prioritizedId) return -1;
    if (b.id == prioritizedId) return 1;
  }
  final byDepth = b.depth.compareTo(a.depth);
  return byDepth != 0 ? byDepth : a.id.compareTo(b.id);
}

/// Places cards near their anchors without overlapping each other or covering
/// any visible globe markers.
///
/// Cards are allowed over the globe's face where there is empty map space, but
/// fan outward around dense marker clusters along each point's local cluster
/// radial direction and keep a clear buffer around every marker in [markers]
/// so dots and leader lines stay readable without stretching cards far off the
/// sphere.
///
/// Uses a deterministic, synchronous (Jacobi) continuous relaxation solver so
/// card positions are independent of iteration order and vary smoothly as the
/// globe rotates.
///
/// [bounds] is the area cards must stay inside.
///
/// [reserved] is anything else already occupying part of [bounds] — a control
/// floating over the globe. Cards push clear of it without carving a whole
/// band out of [bounds].
List<GlobePlacement> layoutGlobeCards({
  required List<GlobeAnchor> anchors,
  required Rect bounds,
  required Offset globeCenter,
  List<Offset> markers = const [],
  List<Rect> reserved = const [],
  String? prioritizedId,
  Map<String, Offset>? previousCenters,
  Map<String, Offset>? previousAnchors,
  double gap = 6,
}) {
  if (anchors.isEmpty) return const [];

  // Deterministic ordering independent of caller iteration order.
  final ordered = [...anchors]
    ..sort((a, b) => compareGlobeAnchors(a, b, prioritizedId: prioritizedId));

  final n = ordered.length;
  final allMarkers = markers.isNotEmpty
      ? markers
      : [for (final a in ordered) a.at];

  // Compute each card's smooth radial direction & ideal spot around its local
  // marker cluster (falling back to the globe outward ray for isolated points).
  final radialDirs = List<Offset>.filled(n, const Offset(0, -1));
  final ideals = List<Offset>.generate(n, (i) {
    final (:dir, :center) = _idealForAnchor(
      ordered[i],
      globeCenter,
      allMarkers,
      gap,
    );
    radialDirs[i] = dir;
    return _clampCenter(center, ordered[i].size, bounds);
  });

  // Warm-start surviving cards from their previous centre shifted by the
  // anchor's own movement, plus a gentle bounded step toward the current ideal
  // so disappearing neighbours let cards glide back smoothly over several
  // frames instead of snapping in one frame.
  final isWarm = previousCenters != null && previousCenters.isNotEmpty;
  final isExisting = List<bool>.filled(n, false);
  final centers = List<Offset>.generate(n, (i) {
    final anchor = ordered[i];
    final prev = previousCenters?[anchor.id];
    if (prev == null) return ideals[i];
    isExisting[i] = true;
    final prevAnchor = previousAnchors?[anchor.id];
    final shifted = _clampCenter(
      prevAnchor == null ? prev : prev + (anchor.at - prevAnchor),
      anchor.size,
      bounds,
    );
    final toIdeal = ideals[i] - shifted;
    final dist = toIdeal.distance;
    if (dist <= 1e-3) return shifted;
    final isPinned = prioritizedId != null && anchor.id == prioritizedId;
    final maxStep = isPinned ? 14.0 : 4.5;
    final gain = isPinned ? 0.35 : 0.12;
    final step = math.min(dist * gain, maxStep);
    return _clampCenter(shifted + toIdeal * (step / dist), anchor.size, bounds);
  });

  // Break exact coincidence deterministically (e.g. multiple servers in the
  // same city) so pairwise separation always has a well-defined direction.
  _breakExactCoincidence(ordered, centers, bounds, prioritizedId, isExisting);

  final inflatedReserved = [
    for (final r in reserved) r.inflate(gap / 2),
  ];

  // When warm-starting, place each newly entering card into the closest free
  // spot around its ideal position that avoids all already-settled cards,
  // reserved rects, and visible marker dots.
  if (isWarm && isExisting.any((e) => !e)) {
    final obstacles = <Rect>[
      ...reserved,
      for (var i = 0; i < n; i++)
        if (isExisting[i])
          Rect.fromCenter(
            center: centers[i],
            width: ordered[i].size.width,
            height: ordered[i].size.height,
          ),
    ];
    for (var i = 0; i < n; i++) {
      if (isExisting[i]) continue;
      final size = ordered[i].size;
      final spot = _findNearestFreeCenter(
        ideals[i],
        size,
        obstacles,
        allMarkers,
        bounds,
        gap,
      );
      centers[i] = spot;
      obstacles.add(
        Rect.fromCenter(center: spot, width: size.width, height: size.height),
      );
    }
  }

  // Single C¹-continuous force model throughout — paired with synchronous
  // (Jacobi) accumulation so depth crossings never cause order-dependent jumps.
  final pullIterations = isWarm ? 0 : 20;
  final markerClearIterations = isWarm ? 14 : 36;
  const maxIterations = 120;
  const normBlendBand = 0.25;
  const markerClearance = 14.0;

  final forces = List<Offset>.filled(n, Offset.zero);
  final hits = List<int>.filled(n, 0);

  for (var iter = 0; iter < maxIterations; iter++) {
    for (var i = 0; i < n; i++) {
      forces[i] = Offset.zero;
      hits[i] = 0;
    }

    var hadOverlap = false;
    var hadMarkerOverlap = false;

    // 1. Cold-frame spring pull toward ideal (fades smoothly to zero).
    if (iter < pullIterations) {
      final idealGain = 0.14 * (1.0 - iter / pullIterations);
      for (var i = 0; i < n; i++) {
        final isPinned =
            prioritizedId != null && ordered[i].id == prioritizedId;
        final strength = isPinned ? math.min(idealGain * 2.5, 0.45) : idealGain;
        forces[i] += (ideals[i] - centers[i]) * strength;
      }
    }

    // 2. Smooth pairwise separation (Jacobi: accumulate symmetrically, then
    //    average per hit so dense crowds never overshoot or oscillate).
    for (var i = 0; i < n; i++) {
      final ai = ordered[i];
      for (var j = i + 1; j < n; j++) {
        final aj = ordered[j];
        final minDx = (ai.size.width + aj.size.width) / 2 + gap;
        final minDy = (ai.size.height + aj.size.height) / 2 + gap;
        final dx = centers[j].dx - centers[i].dx;
        final dy = centers[j].dy - centers[i].dy;
        final ox = minDx - dx.abs();
        final oy = minDy - dy.abs();
        if (ox <= 0 || oy <= 0) continue;
        hadOverlap = true;

        final Offset push;
        if (dx.abs() < 1e-4 && dy.abs() < 1e-4) {
          // Canonical antisymmetric fallback direction so swapping `i` and `j`
          // when depths cross never flips the separation vector.
          final forward = ai.id.compareTo(aj.id) < 0;
          final lo = forward ? ai.id : aj.id;
          final hi = forward ? aj.id : ai.id;
          final angle = _stablePairHash(lo, hi) * 2.39996322972865332;
          final sign = forward ? 1.0 : -1.0;
          push = Offset(
            math.cos(angle) * ox * 0.5 * sign,
            math.sin(angle) * oy * 0.5 * sign,
          );
        } else {
          final sx = dx >= 0 ? 1.0 : -1.0;
          final sy = dy >= 0 ? 1.0 : -1.0;
          // Normalised overlap ratio keeps wide (~3:1) cards fanning out into
          // a compact arc instead of stacking into tall vertical columns.
          final rx = ox / minDx;
          final ry = oy / minDy;
          final t = ((ry - rx) / (2 * normBlendBand) + 0.5).clamp(0.0, 1.0);
          final wx = t * t * (3 - 2 * t);
          final wy = 1.0 - wx;
          // Only divert separation vertically when *both* sides lack horizontal
          // room to absorb `ox` (e.g. a narrow viewport filled wall-to-wall).
          // Scaling by `ox` rather than `oy` prevents a 0.5px horizontal graze
          // against one edge from ejecting a card vertically by its full height.
          final roomLeft = sx > 0
              ? math.max(0.0, centers[i].dx - ai.size.width / 2 - bounds.left)
              : math.max(0.0, centers[j].dx - aj.size.width / 2 - bounds.left);
          final roomRight = sx > 0
              ? math.max(0.0, bounds.right - (centers[j].dx + aj.size.width / 2))
              : math.max(0.0, bounds.right - (centers[i].dx + ai.size.width / 2));
          final totalRoomX = roomLeft + roomRight;
          var extraY = 0.0;
          if (totalRoomX < ox) {
            final trapped = ox - totalRoomX;
            extraY = math.min(trapped, oy);
          } else if (iter >= 60) {
            // If a multi-card horizontal chain is still deadlocked against the
            // left/right walls late in the solve, add a gentle vertical release
            // proportional to `ox` so the chain can slip into two rows.
            extraY = math.min(ox * 0.4, oy);
          }
          push = Offset(sx * ox * wx, sy * (oy * wy + extraY));
        }

        final (wi, wj) = _yieldWeights(
          ai,
          aj,
          prioritizedId,
          existingA: isExisting[i],
          existingB: isExisting[j],
        );
        // If one card is pinned against a viewport wall on X or Y, shift its
        // blocked share onto the partner that still has room so wall-hugging
        // cards separate cleanly without getting stuck or flipping axes.
        var fxI = -push.dx * wi;
        var fxJ = push.dx * wj;
        final minXI = bounds.left + ai.size.width / 2;
        final maxXI = bounds.right - ai.size.width / 2;
        final minXJ = bounds.left + aj.size.width / 2;
        final maxXJ = bounds.right - aj.size.width / 2;
        if (minXI <= maxXI && minXJ <= maxXJ) {
          final clampedXI = (centers[i].dx + fxI).clamp(minXI, maxXI);
          final blockedXI = (centers[i].dx + fxI) - clampedXI;
          final clampedXJ = (centers[j].dx + fxJ).clamp(minXJ, maxXJ);
          final blockedXJ = (centers[j].dx + fxJ) - clampedXJ;
          fxI = (clampedXI - centers[i].dx) - blockedXJ;
          fxJ = (clampedXJ - centers[j].dx) - blockedXI;
        }
        var fyI = -push.dy * wi;
        var fyJ = push.dy * wj;
        final minYI = bounds.top + ai.size.height / 2;
        final maxYI = bounds.bottom - ai.size.height / 2;
        final minYJ = bounds.top + aj.size.height / 2;
        final maxYJ = bounds.bottom - aj.size.height / 2;
        if (minYI <= maxYI && minYJ <= maxYJ) {
          final clampedYI = (centers[i].dy + fyI).clamp(minYI, maxYI);
          final blockedYI = (centers[i].dy + fyI) - clampedYI;
          final clampedYJ = (centers[j].dy + fyJ).clamp(minYJ, maxYJ);
          final blockedYJ = (centers[j].dy + fyJ) - clampedYJ;
          fyI = (clampedYI - centers[i].dy) - blockedYJ;
          fyJ = (clampedYJ - centers[j].dy) - blockedYI;
        }
        forces[i] += Offset(fxI, fyI);
        forces[j] += Offset(fxJ, fyJ);
        hits[i]++;
        hits[j]++;
      }
    }

    // 3. Keep cards clear of every visible marker dot (both their own anchor
    //    and every neighbour's dot) so dense clusters fan out around the dots
    //    instead of covering them. Fades out after `markerClearIterations` so
    //    card-vs-card de-overlap always wins in ultra-tight viewports.
    if (iter < markerClearIterations) {
      final clearGain = (isWarm ? 0.45 : 0.78) *
          (1.0 - iter / markerClearIterations);
      for (var i = 0; i < n; i++) {
        final size = ordered[i].size;
        final halfW = size.width / 2 + markerClearance;
        final halfH = size.height / 2 + markerClearance;
        for (final m in allMarkers) {
          final dx = centers[i].dx - m.dx;
          final dy = centers[i].dy - m.dy;
          final ox = halfW - dx.abs();
          final oy = halfH - dy.abs();
          if (ox <= 0 || oy <= 0) continue;
          hadMarkerOverlap = true;
          if (dx.abs() < 1e-3 && dy.abs() < 1e-3) {
            forces[i] += radialDirs[i] * (markerClearance * clearGain);
          } else {
            final sx = dx >= 0 ? 1.0 : -1.0;
            final sy = dy >= 0 ? 1.0 : -1.0;
            final rx = ox / halfW;
            final ry = oy / halfH;
            final t = ((ry - rx) / (2 * normBlendBand) + 0.5).clamp(0.0, 1.0);
            final wx = t * t * (3 - 2 * t);
            final wy = 1.0 - wx;
            forces[i] += Offset(sx * ox * wx, sy * oy * wy) * clearGain;
          }
          hits[i]++;
        }
      }
    }

    // 4. Reserved-rect avoidance (e.g. top-right corner control).
    if (inflatedReserved.isNotEmpty) {
      for (var i = 0; i < n; i++) {
        final size = ordered[i].size;
        for (final res in inflatedReserved) {
          final escape = _reservedEscapeDelta(centers[i], size, res, bounds, gap);
          if (escape != null) {
            forces[i] += escape;
            hits[i]++;
            hadOverlap = true;
          }
        }
      }
    }

    // 5. Apply averaged synchronous step and clamp into bounds.
    final damping = iter < pullIterations ? 0.72 : 0.85;
    for (var i = 0; i < n; i++) {
      final divisor = hits[i] > 1 ? (1.0 + (hits[i] - 1) * 0.65) : 1.0;
      final step = forces[i] * (damping / divisor);
      centers[i] = _clampCenter(centers[i] + step, ordered[i].size, bounds);
    }

    if (iter >= pullIterations && !hadOverlap && !hadMarkerOverlap) break;
  }

  return [
    for (var i = 0; i < n; i++)
      (
        id: ordered[i].id,
        rect: Rect.fromCenter(
          center: centers[i],
          width: ordered[i].size.width,
          height: ordered[i].size.height,
        ),
        anchor: ordered[i].at,
        depth: ordered[i].depth,
      ),
  ];
}

/// Smoothly shares separation between two overlapping cards so crossing depths
/// never trigger an abrupt swap. A user-selected card ([prioritizedId]) holds
/// its spot while neighbours yield around it, and newly entering cards yield
/// around already-settled cards so appearing cards never shove existing ones.
(double, double) _yieldWeights(
  GlobeAnchor a,
  GlobeAnchor b,
  String? prioritizedId, {
  bool existingA = false,
  bool existingB = false,
}) {
  if (prioritizedId != null) {
    if (a.id == prioritizedId) return (0.0, 1.0);
    if (b.id == prioritizedId) return (1.0, 0.0);
  }
  if (existingA != existingB) {
    return existingA ? (0.22, 0.78) : (0.78, 0.22);
  }
  final diff = (b.depth - a.depth) * 3.0;
  final bias = 0.32 * diff / (1.0 + diff.abs());
  final wa = (0.5 + bias).clamp(0.18, 0.82);
  return (wa, 1.0 - wa);
}

/// Spreads cards whose starting centres land on the same pixel along a tiny
/// deterministic ring keyed by id order (not depth) so co-located racks always
/// separate cleanly without flipping when depths cross. Already-placed cards
/// ([isExisting]) stay anchored ahead of newly entering cards.
void _breakExactCoincidence(
  List<GlobeAnchor> ordered,
  List<Offset> centers,
  Rect bounds,
  String? prioritizedId,
  List<bool> isExisting,
) {
  final n = ordered.length;
  if (n < 2) return;
  final visited = List<bool>.filled(n, false);
  for (var i = 0; i < n; i++) {
    if (visited[i]) continue;
    final group = <int>[i];
    for (var j = i + 1; j < n; j++) {
      if (visited[j]) continue;
      if ((centers[j] - centers[i]).distanceSquared <= 1.0) {
        group.add(j);
        visited[j] = true;
      }
    }
    if (group.length < 2) continue;
    visited[i] = true;
    // Order by priority, then already-existing cards, then id so a newly
    // appearing co-located server offsets itself instead of kicking a settled
    // card sideways.
    group.sort((a, b) {
      if (prioritizedId != null) {
        if (ordered[a].id == prioritizedId) return -1;
        if (ordered[b].id == prioritizedId) return 1;
      }
      if (isExisting[a] != isExisting[b]) {
        return isExisting[a] ? -1 : 1;
      }
      return ordered[a].id.compareTo(ordered[b].id);
    });
    const goldenAngle = 2.39996322972865332;
    for (var k = 1; k < group.length; k++) {
      final idx = group[k];
      final angle = k * goldenAngle;
      // Spread proportionally to the card's aspect so co-located racks fan out
      // horizontally as well as vertically instead of forming a tall column.
      final scale = math.sqrt(k.toDouble());
      final rx = ordered[idx].size.width * 0.22 * scale;
      final ry = ordered[idx].size.height * 0.28 * scale;
      centers[idx] = _clampCenter(
        centers[idx] + Offset(math.cos(angle) * rx, math.sin(angle) * ry),
        ordered[idx].size,
        bounds,
      );
    }
  }
}

/// Displacement needed to push [center] clear of [inflatedReserved] along the
/// shortest escape direction that fits inside [bounds], or null if clear.
Offset? _reservedEscapeDelta(
  Offset center,
  Size size,
  Rect inflatedReserved,
  Rect bounds,
  double gap,
) {
  final halfW = size.width / 2;
  final halfH = size.height / 2;
  final padHalfW = halfW + gap / 2;
  final padHalfH = halfH + gap / 2;

  final minDx = padHalfW + inflatedReserved.width / 2;
  final minDy = padHalfH + inflatedReserved.height / 2;
  final dx = center.dx - inflatedReserved.center.dx;
  final dy = center.dy - inflatedReserved.center.dy;
  if (minDx - dx.abs() <= 0 || minDy - dy.abs() <= 0) return null;

  final minCx = bounds.left + halfW;
  final maxCx = bounds.right - halfW;
  final minCy = bounds.top + halfH;
  final maxCy = bounds.bottom - halfH;

  Offset? best;
  var bestDist = double.infinity;

  void consider(Offset candidate) {
    final d = (candidate - center).distance;
    if (d < bestDist) {
      bestDist = d;
      best = candidate;
    }
  }

  final leftX = inflatedReserved.left - padHalfW;
  if (minCx <= maxCx && leftX >= minCx && leftX <= maxCx) {
    consider(Offset(leftX, center.dy));
  }
  final rightX = inflatedReserved.right + padHalfW;
  if (minCx <= maxCx && rightX >= minCx && rightX <= maxCx) {
    consider(Offset(rightX, center.dy));
  }
  final topY = inflatedReserved.top - padHalfH;
  if (minCy <= maxCy && topY >= minCy && topY <= maxCy) {
    consider(Offset(center.dx, topY));
  }
  final bottomY = inflatedReserved.bottom + padHalfH;
  if (minCy <= maxCy && bottomY >= minCy && bottomY <= maxCy) {
    consider(Offset(center.dx, bottomY));
  }

  if (best == null) {
    final away = bounds.center - inflatedReserved.center;
    final len = away.distance;
    final dir = len < 1e-3 ? const Offset(-1, 1) : away / len;
    return dir * (gap + 4);
  }
  return best! - center;
}

/// Finds the closest centre near [ideal] inside [bounds] whose card rectangle
/// does not overlap any rect in [obstacles] (with [gap] padding) or cover any
/// visible marker dot in [markers].
Offset _findNearestFreeCenter(
  Offset ideal,
  Size size,
  List<Rect> obstacles,
  List<Offset> markers,
  Rect bounds,
  double gap,
) {
  const maxCandidates = 96;
  const goldenAngle = 2.39996322972865332;
  const markerPad = 14.0;
  final halfGap = gap / 2;

  double overlapOf(Offset candidate) {
    final rect = Rect.fromCenter(
      center: candidate,
      width: size.width,
      height: size.height,
    ).inflate(halfGap);
    var total = 0.0;
    for (final other in obstacles) {
      final inter = rect.intersect(other.inflate(halfGap));
      if (inter.width > 0 && inter.height > 0) {
        total += inter.width * inter.height;
      }
    }
    return total;
  }

  double markerPenalty(Offset candidate) {
    final halfW = size.width / 2 + markerPad;
    final halfH = size.height / 2 + markerPad;
    var total = 0.0;
    for (final m in markers) {
      final ox = halfW - (candidate.dx - m.dx).abs();
      final oy = halfH - (candidate.dy - m.dy).abs();
      if (ox > 0 && oy > 0) total += ox * oy;
    }
    return total;
  }

  var best = _clampCenter(ideal, size, bounds);
  var bestOverlap = overlapOf(best);
  var bestMarker = markerPenalty(best);
  if (bestOverlap <= 0 && bestMarker <= 0) return best;

  final strideX = (size.width + gap) * 0.45;
  final strideY = (size.height + gap) * 0.65;
  for (var step = 1; step < maxCandidates; step++) {
    final angle = step * goldenAngle;
    final r = math.sqrt(step.toDouble());
    final candidate = _clampCenter(
      ideal + Offset(math.cos(angle) * strideX * r, math.sin(angle) * strideY * r),
      size,
      bounds,
    );
    final overlap = overlapOf(candidate);
    final marker = markerPenalty(candidate);
    if (overlap <= 0 && marker <= 0) return candidate;
    final better = overlap < bestOverlap - 1e-3 ||
        ((overlap - bestOverlap).abs() <= 1e-3 && marker < bestMarker);
    if (better) {
      bestOverlap = overlap;
      bestMarker = marker;
      best = candidate;
    }
  }
  return best;
}

/// Smooth C∞ half-extent of a card of [size] along unit direction [dir].
double _ellipseReach(Size size, Offset dir) {
  final rx = size.width / 2 * dir.dx;
  final ry = size.height / 2 * dir.dy;
  return math.sqrt(rx * rx + ry * ry);
}

/// Computes an anchor's natural outward direction and ideal centre:
/// - Isolated points radiate outward from [globeCenter] with a crisp leader.
/// - Points inside a local cluster radiate outward from the cluster's smooth
///   weighted centroid and extend slightly farther so cards ring the cluster
///   without covering any dot inside it.
({Offset dir, Offset center}) _idealForAnchor(
  GlobeAnchor anchor,
  Offset globeCenter,
  List<Offset> markers,
  double gap,
) {
  final p = anchor.at;
  final awayGlobe = p - globeCenter;
  final globeDist = awayGlobe.distance;
  final globeDir = globeDist < 0.001
      ? const Offset(0, -1)
      : awayGlobe / globeDist;

  // Smoothly weighted local neighbourhood centroid (zero weight & zero slope
  // at `radius` so points entering/leaving the neighbourhood never cause a
  // sudden jump in direction).
  final radius = anchor.size.longestSide * 1.65;
  var sumX = 0.0;
  var sumY = 0.0;
  var sumW = 0.0;
  var neighborCrowd = 0.0;
  for (final m in markers) {
    final d = (m - p).distance;
    if (d >= radius) continue;
    final u = 1.0 - d / radius;
    final w = u * u * (3 - 2 * u);
    sumX += m.dx * w;
    sumY += m.dy * w;
    sumW += w;
    // Smooth inner ramp (0.5..4.0 px) so co-located markers contribute 0 while
    // neighbouring points crossing near 2 px never cause a step jump.
    final innerT = ((d - 0.5) / 3.5).clamp(0.0, 1.0);
    final innerWeight = innerT * innerT * (3 - 2 * innerT);
    neighborCrowd += w * innerWeight;
  }

  var dir = globeDir;
  if (neighborCrowd > 0.02 && sumW > 0) {
    final centroid = Offset(sumX / sumW, sumY / sumW);
    final awayCluster = p - centroid;
    final cDist = awayCluster.distance;
    if (cDist > 1e-3) {
      final clusterDir = awayCluster / cDist;
      final clusterMix =
          (neighborCrowd / 1.5).clamp(0.0, 1.0) * (cDist / (cDist + 18.0));
      final mixed = globeDir * (1.0 - clusterMix) + clusterDir * clusterMix;
      final mLen = mixed.distance;
      if (mLen > 1e-3) dir = mixed / mLen;
    }
  }

  // Leave enough leader length to keep the dot unobstructed, stretching a bit
  // further when surrounded by nearby points so cards ring the cluster cleanly.
  final leaderClearance = 22.0 + neighborCrowd.clamp(0.0, 4.0) * 10.0 + gap;
  final reach = _ellipseReach(anchor.size, dir) + leaderClearance;
  return (dir: dir, center: p + dir * reach);
}

Offset _clampCenter(Offset center, Size size, Rect bounds) {
  final halfW = size.width / 2;
  final halfH = size.height / 2;
  final double cx;
  if (size.width <= bounds.width) {
    cx = center.dx.clamp(bounds.left + halfW, bounds.right - halfW);
  } else {
    // A card wider than the area has no position that fits; pin its left edge
    // so its text starts on screen.
    cx = bounds.left + halfW;
  }
  final double cy;
  if (size.height <= bounds.height) {
    cy = center.dy.clamp(bounds.top + halfH, bounds.bottom - halfH);
  } else {
    cy = bounds.top + halfH;
  }
  return Offset(cx, cy);
}

/// Deterministic 32-bit FNV-1a hash over two canonically ordered ids, independent
/// of Dart VM / SDK [String.hashCode] implementation.
int _stablePairHash(String lo, String hi) {
  var h = 0x811c9dc5;
  for (final code in lo.codeUnits) {
    h = ((h ^ code) * 0x01000193) & 0xffffffff;
  }
  h = ((h ^ 0x1f) * 0x01000193) & 0xffffffff;
  for (final code in hi.codeUnits) {
    h = ((h ^ code) * 0x01000193) & 0xffffffff;
  }
  return h;
}
