import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/uptimer/uptimer.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/provider/uptimer/detail.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/page/uptimer/common.dart';
import 'package:server_box/view/page/uptimer/detail_sections.dart';
import 'package:server_box/view/widget/chart/metric_chart.dart';

/// 24-hour latency line chart card with avg/p95 summary and gap breaking across
/// outages.
final class UptimerLatencyCard extends StatelessWidget {
  final UptimerMonitorCard monitor;
  final UptimerDetailState detail;
  final double chartHeight;
  final VoidCallback onRetry;

  const UptimerLatencyCard({
    super.key,
    required this.monitor,
    required this.detail,
    this.chartHeight = 150,
    required this.onRetry,
  });

  static bool shouldShow(
    UptimerMonitorCard monitor,
    UptimerDetailState detail,
  ) {
    if (monitor.type != UptimerMonitorType.heartbeat) return true;
    final points = detail.latency?.points ?? const [];
    return points.any((p) => p.latencyMs != null);
  }

  static String _formatAxisLatency(double v) {
    if (v >= 1000 || (v - v.roundToDouble()).abs() < 1e-6) {
      return formatLatencyMs(v.round());
    }
    return '${v.toStringAsFixed(1)} ms';
  }

  @override
  Widget build(BuildContext context) {
    final latency = detail.latency;
    final points = latency?.points ?? const [];
    final values = [for (final p in points) p.latencyMs?.toDouble()];
    final times = [for (final p in points) p.checkedAt];
    final hasMeasured = values.any((v) => v != null);

    if (monitor.type == UptimerMonitorType.heartbeat && !hasMeasured) {
      return const SizedBox.shrink();
    }

    final scheme = Theme.of(context).colorScheme;
    final accent = ChartPalette.accent;

    return CardX(
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Flexible(
                  child: Text(
                    '${l10n.uptimerLatency} (24h)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: AnimatedSwitcher(
                      duration: context.motion(Durations.short4),
                      child:
                          latency?.avgLatencyMs != null ||
                              latency?.p95LatencyMs != null
                          ? Text(
                              [
                                if (latency?.avgLatencyMs case final avg?)
                                  'avg ${formatLatencyMs(avg)}',
                                if (latency?.p95LatencyMs case final p95?)
                                  'p95 ${formatLatencyMs(p95)}',
                              ].join(' · '),
                              key: ValueKey(
                                'lat_stats:${latency?.avgLatencyMs}:${latency?.p95LatencyMs}',
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: scheme.onSurfaceVariant,
                                fontFeatures: kTabularFigures,
                              ),
                            )
                          : const SizedBox.shrink(
                              key: ValueKey('lat_stats_empty'),
                            ),
                    ),
                  ),
                ),
              ],
            ),
            if (hasMeasured && detail.latencyError != null) ...[
              const SizedBox(height: 11),
              UptimerInlineError(error: detail.latencyError!, onRetry: onRetry),
            ],
            const SizedBox(height: 13),
            SizedBox(
              height: chartHeight,
              child: AnimatedSwitcher(
                duration: context.motion(Durations.medium1),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                child: !hasMeasured
                    ? Center(
                        key: ValueKey(
                          detail.isLoading
                              ? 'lat_loading'
                              : detail.latencyError != null
                              ? 'lat_error'
                              : 'lat_empty',
                        ),
                        child: detail.isLoading
                            ? const SizedLoading(
                                24,
                                padding: 2,
                                builder: SizedLoading.circularBuilder,
                              )
                            : detail.latencyError != null
                            ? UptimerInlineError(
                                error: detail.latencyError!,
                                onRetry: onRetry,
                              )
                            : Text(
                                libL10n.empty,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                      )
                    : KeyedSubtree(
                        key: const ValueKey('lat_chart'),
                        child: MetricChart(
                          MetricChartSpec(
                            series: [HistorySeries('', accent, values)],
                            times: times,
                            height: chartHeight,
                            fill: true,
                            areaFill: true,
                            breakOnNull: true,
                            showShortRunDots: true,
                            format: _formatAxisLatency,
                            formatX: (x) => formatTimestampUnix(x.round()),
                          ),
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
