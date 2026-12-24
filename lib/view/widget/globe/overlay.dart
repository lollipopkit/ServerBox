import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/server/geo.dart';
import 'package:server_box/view/widget/globe/layout.dart';
import 'package:server_box/view/widget/globe/projection.dart';

/// One server as the globe needs it: a place, a colour, and a card.
final class GlobeItem {
  const GlobeItem({
    required this.id,
    required this.coord,
    required this.color,
    required this.card,
  });

  final String id;
  final GeoCoord coord;

  /// The status colour, used for the dot and nothing else.
  final Color color;

  /// What floats above the globe. Built by the caller, because a server card
  /// is the caller's business — this widget knows where things are, not what
  /// they say.
  final Widget card;
}

/// How far [GlobeView.action] sits from the two edges it is pinned to.
const kGlobeActionInset = 8.0;

/// Fraction of half the box's shortest side used for the unzoomed globe radius.
const kGlobeBaseRadiusFraction = 0.62;

/// Bounds for the automatic visible-card cap returned by [globeLabelCapacity].
const kMinAutoGlobeLabels = 1;
const kMaxAutoGlobeLabels = 16;

/// Estimates how many cards of [cardSize] fit comfortably around the globe
/// within [size], excluding [unplacedHeight] at the bottom.
///
/// Uses the unzoomed base disc radius rather than the live zoom so zooming
/// never makes cards pop in and out.
int globeLabelCapacity({
  required Size size,
  required Size cardSize,
  double unplacedHeight = 0,
  double gap = 6,
}) {
  if (!size.width.isFinite ||
      !size.height.isFinite ||
      !cardSize.width.isFinite ||
      !cardSize.height.isFinite ||
      !unplacedHeight.isFinite ||
      !gap.isFinite) {
    return kMinAutoGlobeLabels;
  }
  if (size.width <= 0 || size.height <= 0) return kMinAutoGlobeLabels;

  final freeHeight = size.height - math.max(unplacedHeight, 0.0);
  if (freeHeight <= 0) return kMinAutoGlobeLabels;

  if (cardSize.width <= 0 || cardSize.height <= 0) return kMaxAutoGlobeLabels;
  final clampedGap = math.max(gap, 0.0);
  final slotArea =
      (cardSize.width + clampedGap) * (cardSize.height + clampedGap);
  if (slotArea <= 0) return kMaxAutoGlobeLabels;
  if (!slotArea.isFinite) return kMinAutoGlobeLabels;

  final baseRadius = size.shortestSide / 2 * kGlobeBaseRadiusFraction;
  final halfDiscArea = 0.5 * math.pi * baseRadius * baseRadius;
  final usableArea = math.max(size.width * freeHeight - halfDiscArea, 0.0);
  const fillRatio = 0.36;
  final raw = usableArea * fillRatio / slotArea;
  if (!raw.isFinite) return kMinAutoGlobeLabels;
  return raw.floor().clamp(kMinAutoGlobeLabels, kMaxAutoGlobeLabels);
}

/// Depth bonus given to already-labelled cards when applying [maxLabels] so
/// minor globe movement never flickers cards in and out at the cutoff.
const kGlobeCardKeepHysteresis = 0.10;

/// Computes de-overlapped card placements around the globe, keeping cards out
/// of the unplaced strip along the bottom and the corner action control.
///
/// When [maxLabels] is set, only the frontmost visible items up to that cap
/// get cards; [selectedId] always claims the first slot when visible so
/// tapping an unlabelled dot reveals its card even at [maxLabels] == 0.
///
/// [stickyIds] gives previously-shown cards a small depth hysteresis
/// ([kGlobeCardKeepHysteresis]) so rotating slightly does not flicker the
/// cutoff boundary. [previousCenters] and [previousAnchors] warm-start the
/// relaxation solver so cards stay on the same side of their neighbours.
List<GlobePlacement> placeGlobeItems({
  required List<GlobeItem> items,
  required GlobeProjection projection,
  required Size size,
  required Offset center,
  required Size cardSize,
  required double unplacedHeight,
  required Size actionSize,
  int? maxLabels,
  String? selectedId,
  Set<String> stickyIds = const {},
  Map<String, Offset>? previousCenters,
  Map<String, Offset>? previousAnchors,
}) {
  var anchors = <GlobeAnchor>[];
  final visibleMarkers = <Offset>[];
  for (final item in items) {
    final point = projection.project(item.coord);
    // A card for a server on the far side would sit on the globe pointing at
    // nothing. It comes back when the server rotates into view.
    if (!point.visible) continue;
    visibleMarkers.add(point.offset);
    anchors.add((
      id: item.id,
      at: point.offset,
      depth: point.depth,
      size: cardSize,
    ));
  }
  if (anchors.isEmpty) return const [];

  if (maxLabels != null) {
    anchors.sort((a, b) {
      if (selectedId != null && a.id != b.id) {
        if (a.id == selectedId) return -1;
        if (b.id == selectedId) return 1;
      }
      final da =
          a.depth +
          (stickyIds.contains(a.id)
              ? kGlobeCardKeepHysteresis * horizonFadeAt(a.depth)
              : 0.0);
      final db =
          b.depth +
          (stickyIds.contains(b.id)
              ? kGlobeCardKeepHysteresis * horizonFadeAt(b.depth)
              : 0.0);
      final byScore = db.compareTo(da);
      return byScore != 0 ? byScore : a.id.compareTo(b.id);
    });
    final hasSelected =
        selectedId != null && anchors.first.id == selectedId;
    final cap = maxLabels > 0 ? maxLabels : (hasSelected ? 1 : 0);
    if (cap == 0) return const [];
    if (anchors.length > cap) {
      anchors = anchors.sublist(0, cap);
    }
  }

  // Short of the unplaced strip, which is painted over this — it is the last
  // child of the `Stack` and `Positioned` against the bottom. A card laid out
  // under it was drawn beneath its gradient and its chips: unreadable,
  // untappable, and with its leader line running into the strip and stopping.
  //
  // Only the *cards* are kept out. The dots stay where the projection puts
  // them, because a dot is on the globe rather than beside it, and moving one
  // would be drawing the server somewhere it is not.
  final free = math.max(size.height - unplacedHeight, cardSize.height);
  return layoutGlobeCards(
    anchors: anchors,
    bounds: Rect.fromLTWH(0, 0, size.width, free),
    globeCenter: center,
    markers: visibleMarkers,
    prioritizedId: selectedId,
    previousCenters: previousCenters,
    previousAnchors: previousAnchors,
    // The corner control, as something already sitting there. A corner is
    // not a band, so it is kept off rather than cut out of the bounds — see
    // [layoutGlobeCards].
    reserved: [
      if (!actionSize.isEmpty)
        Rect.fromLTWH(
          size.width - kGlobeActionInset - actionSize.width,
          kGlobeActionInset,
          actionSize.width,
          actionSize.height,
        ),
    ],
  );
}

/// The strip along the bottom for servers with nowhere to be drawn.
///
/// Scrolls horizontally rather than wrapping, so however many there are the
/// globe keeps the height it had — a strip that grew upward would change the
/// radius, which would move every card.
class GlobeUnplacedStrip extends StatelessWidget {
  const GlobeUnplacedStrip({
    super.key,
    required this.unplaced,
    this.label,
    this.action,
  });

  final List<Widget> unplaced;
  final String? label;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        // Fades in rather than sitting on a hard edge, so it reads as being
        // below the globe rather than as a panel over it.
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            scheme.surface.withValues(alpha: 0),
            scheme.surface.withValues(alpha: 0.9),
          ],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 20, 12, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 6),
              child: Row(
                children: [
                  if (label case final label?)
                    Flexible(
                      child: Text(
                        label,
                        style: TextStyle(fontSize: 11, color: scheme.outline),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ?action,
                ],
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                spacing: 8,
                children: unplaced,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
