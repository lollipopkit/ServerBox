import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/view/page/server/detail/metric_model.dart';

/// What the chart's place holds when the reading's section of the status
/// failed: that it did, what the machine said, what to do about it, and the
/// way to all of what it said.
///
/// Not a banner over the page — the other readings are fine, and a failure
/// that takes the page with it hides everything that worked. And not the
/// height of the chart it replaces: it was a line of grey monospace centred
/// in 216 points of nothing, which read as a chart that had not loaded yet
/// rather than as something having gone wrong.
///
/// What the machine said is cut to a few lines here. A missing command is
/// one line and a Python traceback is forty, and the card is for knowing
/// which; the whole of it is a press away, where it can be selected.
class ServerDetailReadingFailed extends StatelessWidget {
  const ServerDetailReadingFailed({
    super.key,
    required this.label,
    required this.error,
    required this.wide,
  });

  /// The reading's name, which is what the whole of [error] is shown under.
  final String label;

  /// What the reading's section of the status said instead of a reading.
  final String error;

  final bool wide;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    const mono = TextStyle(fontSize: 12, height: 1.5, fontFamily: 'monospace');

    return Padding(
      padding: EdgeInsets.only(top: wide ? 17 : 13, bottom: wide ? 9 : 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error, size: 18, color: scheme.error),
              UIs.width7,
              Text(
                libL10n.fail,
                style: TextStyle(
                  fontSize: 13,
                  height: 1,
                  fontWeight: FontWeight.w500,
                  color: scheme.error,
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Container(
            // As wide as what it says where there is room, and the card's
            // width on a phone, where what it says is wider than that anyway.
            width: wide ? null : double.infinity,
            padding: wide
                ? const EdgeInsets.symmetric(horizontal: 13, vertical: 9)
                : const EdgeInsets.all(9),
            decoration: BoxDecoration(
              color: UIs.halfAlpha,
              borderRadius: BorderRadius.circular(7),
            ),
            child: Text(
              error.trim(),
              style: mono,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(height: 9),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Text(l10n.metricUnavailableTip, style: UIs.text13Grey),
          ),
          const SizedBox(height: 9),
          Btn.row(
            icon: const Icon(Icons.bug_report_outlined, size: 17),
            text: l10n.viewError,
            mainAxisSize: MainAxisSize.min,
            onTap: () => context.showSheet(
              title: label,
              child: SingleChildScrollView(
                child: SelectableText(error.trim(), style: mono),
              ),
              // Closed through the dialog's own context rather than this
              // card's: a poll that brings the reading back replaces the card
              // with the chart while the dialog is still open, and a context
              // that is no longer mounted has no navigator to pop.
              actionsBuilder: (ctx) => [
                Btn.text(
                  onTap: () => Pfs.copy(error.trim()),
                  text: libL10n.copy,
                ),
                Btn.text(
                  onTap: () => ctx.popSheet(),
                  text: libL10n.close,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The chart's place, holding a sentence instead of a chart.
///
/// The same block either way — a request in flight and a metric with nothing
/// stored are both "no line yet", and the card is one height whatever it is
/// showing. [waiting] adds the progress line: an indeterminate 3pt rule
/// rather than a spinner, because what is waiting is this strip and not the
/// page.
class ServerDetailChartNotice extends StatelessWidget {
  const ServerDetailChartNotice({
    super.key,
    required this.height,
    required this.text,
    this.waiting = false,
  });

  final double height;
  final String text;
  final bool waiting;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: Column(
        children: [
          if (waiting)
            const LinearProgressIndicator(minHeight: 3, backgroundColor: Colors.transparent),
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 17),
                child: Text(
                  text,
                  textAlign: TextAlign.center,
                  style: UIs.text12Grey,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// What goes with the headline where there is one column: what the number
/// is out of, then each of [stats], all written the way the first is.
///
/// Wrapped rather than cut short. A rate's line is a rate, its direction,
/// the other direction, a peak and a window, which is more than a phone is
/// wide — and the last of those is the one that says what the chart under
/// it covers. The number is about two of these lines tall, so a second run
/// still ends level with it.
class ServerDetailFacts extends StatelessWidget {
  const ServerDetailFacts({super.key, required this.note, required this.stats});

  final String note;
  final List<MetricStat> stats;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 13,
      runSpacing: 1,
      crossAxisAlignment: WrapCrossAlignment.end,
      children: [
        for (final fact in [
          if (note.isNotEmpty) note,
          for (final s in stats) '${s.v} ${s.k}',
        ])
          Text(
            fact,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: UIs.text13Grey,
          ),
      ],
    );
  }
}

/// The control in the focus card's header that says how many devices a
/// metric has, and opens them.
class ServerDetailDeviceButton extends StatelessWidget {
  const ServerDetailDeviceButton({
    super.key,
    required this.label,
    required this.onTap,
    this.open,
  });

  final String label;
  final VoidCallback onTap;

  /// Whether what it opens is open, for one that unfolds in place rather
  /// than opening a sheet. Null for a sheet.
  final bool? open;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(7),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.list, size: 15, color: UIs.textGrey.color),
            UIs.width7,
            // The count is as long as the language makes it, and everything
            // in this header is competing for one line.
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: UIs.text12Grey,
              ),
            ),
            if (open case final open?)
              Icon(
                open ? Icons.expand_less : Icons.expand_more,
                size: 15,
                color: UIs.textGrey.color,
              ),
          ],
        ),
      ),
    );
  }
}
