import 'dart:math' as math;

/// One stretch of a chart's window that no sample falls in.
///
/// [leading] says which end it is against, which is what decides where the
/// hairline goes: a gap at the start of the window has the data on its right.
typedef WindowGap = ({int from, int to, bool leading});

/// The stretches of `from`..`to` that the samples do not cover.
///
/// The window a chart draws is the one that was *asked for*, so the samples do
/// not have to reach its ends, and where they stop is the thing worth seeing.
/// Taking the axis from the samples instead makes every window look full: three
/// stored hours drawn on a 24-hour request fill the card.
///
/// [leadTolerance] and [trailTolerance] exist because neither end is exact: a
/// stored window comes back bucketed, so its first and last points sit up to a
/// bucket inside the window, and the live window ends whenever the last poll
/// landed, always a little before now. Without them every chart would carry a
/// band, which is furniture.
///
/// [first] and [last] are the instants of the oldest and newest sample. A
/// window with no samples at all has no gaps *in* it — there is nothing to
/// place them against — and the card says so in words instead.
List<WindowGap> windowGaps({
  required int from,
  required int to,
  required int first,
  required int last,
  required int leadTolerance,
  required int trailTolerance,
}) {
  if (to <= from || last < first) return const [];
  return [
    if (first - from > leadTolerance)
      (from: from, to: first.clamp(from, to), leading: true),
    if (to - last > trailTolerance)
      (from: last.clamp(from, to), to: to, leading: false),
  ];
}

/// How many times further apart than the samples around them two samples are
/// before the time between them counts as not sampled.
const _kBreakFactor = 4;

/// How many distances on each side say what is usual there.
const _kUsualOver = 5;

/// The indices in [times] that nothing was sampled before for far longer than
/// is usual around them: the machine was off, or this app was not looking.
///
/// Against the samples near it rather than one distance for the whole list. A
/// buffer that starts with what an agent stored has its coarser buckets first
/// and the app's own polls after them, and neither is a gap in the other.
Set<int> sampleBreaks(List<int> times) {
  if (times.length < 3) return const {};
  final apart = [
    for (var i = 1; i < times.length; i++) times[i] - times[i - 1],
  ];
  var least = 0;
  for (final d in apart) {
    if (d > 0 && (least == 0 || d < least)) least = d;
  }
  int usual(int from, int to) {
    final near = [
      for (var i = math.max(from, 0); i < math.min(to, apart.length); i++)
        apart[i],
    ]..sort();
    return near.isEmpty ? 0 : near[(near.length - 1) ~/ 2];
  }

  final breaks = <int>{};
  for (var i = 0; i < apart.length; i++) {
    // Nearly every distance ends here, before its neighbours are looked at.
    if (apart[i] <= least * _kBreakFactor) continue;
    // Boundary intervals have neighbors on one side only; if the adjacent
    // interval shares the same cadence, keep the prefix/suffix unbroken.
    if (i == 0 &&
        apart[0] <= apart[1] * _kBreakFactor &&
        apart[1] <= apart[0] * _kBreakFactor) {
      continue;
    }
    if (i == apart.length - 1 &&
        apart[i] <= apart[i - 1] * _kBreakFactor &&
        apart[i - 1] <= apart[i] * _kBreakFactor) {
      continue;
    }
    final around = math.max(
      usual(i - _kUsualOver, i),
      usual(i + 1, i + 1 + _kUsualOver),
    );
    if (around > 0 && apart[i] > around * _kBreakFactor) breaks.add(i + 1);
  }
  return breaks;
}
