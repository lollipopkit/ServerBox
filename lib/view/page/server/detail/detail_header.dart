import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/scripts/cmd_types.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/page/server/detail/detail_providers.dart';
import 'package:server_box/view/page/server/detail/metric_model.dart';
import 'package:server_box/view/widget/chart/metric_chart.dart';
import 'package:server_box/view/widget/chart/mini_charts.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

/// Compact top host identity strip surfacing live transport/latency, OS,
/// hostname, and uptime right above telemetry.
class DetailHostStrip extends StatelessWidget {
  const DetailHostStrip({
    super.key,
    required this.srv,
  });

  final ServerState srv;

  @override
  Widget build(BuildContext context) {
    final ss = srv.status;
    final os = ss.more[StatusCmdType.sys];
    final uptime = ss.more[StatusCmdType.uptime];
    final host = ss.more[StatusCmdType.host];
    final latency = srv.latencyMs;

    final facts = <String>[
      if (os != null && os.isNotEmpty) os,
      if (host != null && host.isNotEmpty && host != srv.spi.name) host,
      if (uptime != null && uptime.isNotEmpty) uptime,
      srv.transportBadge,
    ];
    if (facts.isEmpty && latency == null) {
      return UIs.placeholder;
    }

    final stale = serverStaleSince(srv) != null;
    final statusColor = stale ? StatePalette.warn : StatePalette.running;

    final latencyBadge = latency == null
        ? null
        : Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: statusColor.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(30),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: statusColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 5),
                Text(
                  '${latency}ms',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: statusColor,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ],
            ),
          );

    final row = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 4,
      children: [
        ?latencyBadge,
        if (facts.isNotEmpty)
          Text(
            facts.join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: UIs.text12Grey.copyWith(fontFeatures: kTabularFigures),
          ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 10),
      child: row,
    );
  }
}

/// 4-up live KPI strip (4 columns on desktop, 2×2 on tablet/phone).
/// Clicking any tile promotes that metric into the main focus chart.
class DetailKpiStrip extends StatelessWidget {
  const DetailKpiStrip({
    super.key,
    required this.metrics,
    required this.selected,
    required this.onSelect,
    this.status,
    this.staleAt,
    this.times,
    this.windowOf,
  });

  final List<DetailMetric> metrics;
  final ServerMetricKind selected;
  final ValueChanged<ServerMetricKind> onSelect;
  final ServerStatus? status;
  final DateTime? staleAt;
  final List<int>? times;
  final ({int from, int to})? Function(DetailMetric m)? windowOf;

  static List<DetailMetric> pickTop4(List<DetailMetric> views) {
    final byKind = {for (final m in views) m.kind: m};
    final order = <ServerMetricKind>[
      ServerMetricKind.cpu,
      ServerMetricKind.mem,
      if (byKind.containsKey(ServerMetricKind.diskIo))
        ServerMetricKind.diskIo
      else
        ServerMetricKind.disk,
      ServerMetricKind.netSpeed,
    ];
    final out = <DetailMetric>[
      for (final k in order) ?byKind[k],
    ];
    for (final m in views) {
      if (out.length >= 4) break;
      if (!out.any((e) => e.kind == m.kind)) out.add(m);
    }
    return out.take(4).toList();
  }

  String _kpiSubtitle(DetailMetric m, String? staleClock) {
    if (m.error != null) return m.note;
    if (staleClock != null) return staleClock;
    final ss = status;
    if (ss != null) {
      switch (m.kind) {
        case ServerMetricKind.cpu:
          final cores = ss.cpu.coresCount;
          final load = ss.loadAvg;
          if (load != null && load.isNotEmpty && load.first.isFinite) {
            return [
              if (cores > 0) '${cores}t',
              l10n.loadFmt(load.first.toStringAsFixed(2)),
            ].join(' · ');
          }
          break;
        case ServerMetricKind.mem:
          final mem = ss.mem;
          if (mem.total > 0) {
            final avail = (mem.avail == 0 ? mem.free : mem.avail).clamp(
              0,
              mem.total,
            );
            final used = (mem.total - avail).clamp(0, mem.total);
            final freeShare = avail >= mem.free
                ? mem.free.clamp(0, avail)
                : avail;
            final cache = (avail - freeShare).clamp(0, avail);
            final usedStr = (used * 1024).bytes2Str;
            final totalStr = (mem.total * 1024).bytes2Str;
            return [
              '$usedStr/$totalStr',
              if (cache > 0) '${l10n.cache} ${(cache * 1024).bytes2Str}',
            ].join(' · ');
          }
          break;
        case ServerMetricKind.diskIo:
          if (ss.disk.isNotEmpty) {
            final base = m.bigNote.isNotEmpty ? m.bigNote : m.note;
            return [
              if (base.isNotEmpty) base,
              l10n.mountsFmt(ss.disk.length),
            ].join(' · ');
          }
          break;
        case ServerMetricKind.netSpeed:
          final estab = ss.tcpStates
              .firstWhereOrNull((e) => e.state == 'ESTAB')
              ?.count;
          if (estab != null && estab > 0) {
            final base = m.bigNote.isNotEmpty ? m.bigNote : m.note;
            return [
              if (base.isNotEmpty) base,
              '$estab ESTAB',
            ].join(' · ');
          }
          break;
        default:
          break;
      }
    }
    return m.bigNote.isNotEmpty ? m.bigNote : m.note;
  }

  static Color _sparkColor(
    DetailMetric m,
    ColorScheme scheme,
    DateTime? staleAt,
    Color? fallback,
  ) {
    if (m.error != null) return scheme.error;
    if (staleAt != null) return StatePalette.idle;
    return switch (m.kind) {
      ServerMetricKind.cpu => const Color(0xFF4F46E5),
      ServerMetricKind.mem => const Color(0xFF22C55E),
      ServerMetricKind.netSpeed ||
      ServerMetricKind.netTraffic => const Color(0xFF9333EA),
      _ => fallback ?? ChartPalette.accent,
    };
  }

  @override
  Widget build(BuildContext context) {
    final items = pickTop4(metrics);
    if (items.isEmpty) return UIs.placeholder;
    final scheme = Theme.of(context).colorScheme;
    final staleClock = staleAt == null
        ? null
        : l10n.atTimeFmt(ReadingFmt.clock(staleAt!.millisecondsSinceEpoch));

    Widget tile(DetailMetric m) {
      final active = m.kind == selected;
      final primarySeries = m.series.firstOrNull;
      final samples =
          m.sparkSamples ?? primarySeries?.values ?? const <double?>[];
      final hasSpark = MiniSparkline.hasDrawableSamplesIn(
        samples,
        maxSamples: null,
        times: times,
      );
      final lineColor = _sparkColor(m, scheme, staleAt, primarySeries?.color);
      final sub = _kpiSubtitle(m, staleClock);

      final Widget footer;
      if (hasSpark) {
        footer = SizedBox(
          height: 28,
          child: MiniSparkline(
            samples: samples,
            times: times,
            timeWindow: windowOf?.call(m),
            color: lineColor,
            strokeWidth: 1.5,
            fill: true,
            maxSamples: null,
            ceiling: m.format == ReadingFmt.pct ? 100.0 : null,
            binary: m.binary,
          ),
        );
      } else if (m.percent case final p?) {
        footer = Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: MiniProgressBar(
            value: p,
            height: 4,
            over: p * 100 >= kServerAlertPercent,
            stale: staleAt != null,
            color: lineColor,
          ),
        );
      } else {
        footer = const SizedBox(height: 28);
      }

      return StatTile(
        label: m.label,
        value: m.value,
        subtitle: sub.isEmpty ? ' ' : sub,
        valueColor: m.error != null
            ? scheme.error
            : staleAt != null
            ? UIs.textGrey.color
            : null,
        subtitleColor: m.error != null ? scheme.error : null,
        footer: footer,
        onTap: () => onSelect(m.kind),
        selected: active,
        labelFontSize: 10.5,
        valueFontSize: 24,
        padding: const EdgeInsets.fromLTRB(14, 11, 14, 10),
      );
    }

    return LayoutBuilder(
      builder: (_, cons) {
        final fourCols = cons.maxWidth >= 680;
        if (fourCols) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final m in items) Expanded(child: tile(m)),
            ],
          );
        }
        final rows = <Widget>[];
        for (var i = 0; i < items.length; i += 2) {
          final second = i + 1 < items.length ? items[i + 1] : null;
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: tile(items[i])),
                if (second != null)
                  Expanded(child: tile(second))
                else
                  const Expanded(child: SizedBox.shrink()),
              ],
            ),
          );
        }
        return Column(children: rows);
      },
    );
  }
}

/// Horizontal metric selector pills inside the focus chart header so every
/// metric reported by the host (including Swap, Disk, Temp, Battery, Net
/// Traffic) is 1 tap away without stacking 9 full-width rows underneath.
class DetailMetricPills extends StatelessWidget {
  const DetailMetricPills({
    super.key,
    required this.metrics,
    required this.selected,
    required this.onSelect,
    this.showValues = true,
  });

  final List<DetailMetric> metrics;
  final ServerMetricKind selected;
  final ValueChanged<ServerMetricKind> onSelect;
  final bool showValues;

  static String shortLabelOf(ServerMetricKind kind) => switch (kind) {
    ServerMetricKind.cpu => 'CPU',
    ServerMetricKind.mem => 'MEM',
    ServerMetricKind.swap => 'SWAP',
    ServerMetricKind.disk => 'DISK',
    ServerMetricKind.diskIo => 'I/O',
    ServerMetricKind.netSpeed => 'NET',
    ServerMetricKind.netTraffic => 'TRAF',
    ServerMetricKind.temp => 'TEMP',
  };

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fadeColor = CardTheme.of(context).color ?? scheme.surfaceContainerLow;

    return EdgeFadeRow(
      fadeColor: fadeColor,
      child: Row(
        children: [
          for (final (i, m) in metrics.indexed) ...[
            if (i > 0) const SizedBox(width: 5),
            _pill(m, scheme),
          ],
        ],
      ),
    );
  }

  Widget _pill(DetailMetric m, ColorScheme scheme) {
    final active = m.kind == selected;
    final radius = BorderRadius.circular(30);
    return Semantics(
      button: true,
      selected: active,
      label: '${m.label} ${m.value}',
      child: Material(
        color: active
            ? scheme.primary.withValues(alpha: 0.16)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(
            color: active
                ? scheme.primary.withValues(alpha: 0.55)
                : Colors.transparent,
            width: 0.8,
          ),
        ),
        child: InkWell(
          borderRadius: radius,
          onTap: () => onSelect(m.kind),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 4.5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  showValues ? m.label : shortLabelOf(m.kind),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: m.error != null
                        ? scheme.error
                        : (active ? scheme.primary : scheme.onSurfaceVariant),
                  ),
                ),
                if (m.error != null) ...[
                  const SizedBox(width: 4),
                  Icon(Icons.error_outline, size: 13, color: scheme.error),
                ] else if (showValues) ...[
                  const SizedBox(width: 5),
                  Text(
                    m.value,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: active ? scheme.primary : scheme.outline,
                      fontFeatures: kTabularFigures,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact single-chart / 2×2 chart mode toggle shown beside the range selector.
class DetailChartModeToggle extends StatelessWidget {
  const DetailChartModeToggle({
    super.key,
    required this.mode,
    required this.onChanged,
  });

  final DetailChartMode mode;
  final ValueChanged<DetailChartMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    Widget btn(DetailChartMode target, IconData icon, String label) {
      final active = mode == target;
      final radius = BorderRadius.circular(30);
      return Semantics(
        button: true,
        selected: active,
        label: label,
        child: Tooltip(
          message: label,
          child: Material(
            color: active ? scheme.secondaryContainer : Colors.transparent,
            borderRadius: radius,
            child: InkWell(
              borderRadius: radius,
              onTap: () => onChanged(target),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                child: Icon(
                  icon,
                  size: 15,
                  color: active
                      ? scheme.onSecondaryContainer
                      : UIs.textGrey.color,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(30),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          btn(DetailChartMode.focus, Icons.show_chart_rounded, l10n.trayChart),
          const SizedBox(width: 2),
          btn(DetailChartMode.matrix, Icons.grid_view_rounded, '2×2'),
        ],
      ),
    );
  }
}

/// 2×2 multi-chart telemetry comparison matrix (collapses to 1 column when the
/// available main column width is under 540pt). Tapping a tile header or its
/// expand icon switches back to single-chart mode on that metric.
class DetailMatrixCharts extends StatelessWidget {
  const DetailMatrixCharts({
    super.key,
    required this.metrics,
    required this.window,
    required this.axisOf,
    required this.onFocus,
    this.loading = false,
    this.neverSampled = false,
    this.isLiveRange = true,
    this.rangeLabel = '',
  });

  final List<DetailMetric> metrics;
  final MetricWindow window;
  final ({({int from, int to})? window, List<ChartBand> bands}) Function(
    DetailMetric,
  )
  axisOf;
  final ValueChanged<ServerMetricKind> onFocus;
  final bool loading;
  final bool neverSampled;
  final bool isLiveRange;
  final String rangeLabel;

  /// Picks up to 4 representative metrics for simultaneous 2×2 observation:
  /// prioritizes metrics with chart data once loaded, preserving the canonical
  /// priority order (`cpu`, `mem`, `netSpeed`, `gpu`, `diskIo`, `disk`, `temp`,
  /// then remaining metrics) and filling any remaining slots with placeholders.
  static List<DetailMetric> pickMatrixMetrics(
    List<DetailMetric> views, {
    bool preferChartable = true,
  }) {
    final byKind = {for (final m in views) m.kind: m};
    const priority = <ServerMetricKind>[
      ServerMetricKind.cpu,
      ServerMetricKind.mem,
      ServerMetricKind.netSpeed,
      ServerMetricKind.diskIo,
      ServerMetricKind.disk,
      ServerMetricKind.temp,
    ];
    final ordered = <DetailMetric>[
      for (final k in priority) ?byKind[k],
    ];
    for (final m in views) {
      if (!ordered.any((e) => e.kind == m.kind)) ordered.add(m);
    }
    if (!preferChartable) return ordered.take(4).toList();
    return [
      for (final m in ordered)
        if (m.hasChart) m,
      for (final m in ordered)
        if (!m.hasChart) m,
    ].take(4).toList();
  }

  @override
  Widget build(BuildContext context) {
    final chosen = pickMatrixMetrics(metrics, preferChartable: !loading);
    if (chosen.isEmpty) return UIs.placeholder;
    final scheme = Theme.of(context).colorScheme;

    Widget noticeBox(String text, {bool waiting = false}) => SizedBox(
      height: 120,
      child: Column(
        children: [
          if (waiting)
            const LinearProgressIndicator(
              minHeight: 2.5,
              backgroundColor: Colors.transparent,
            ),
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  text,
                  maxLines: 2,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: UIs.text11Grey,
                ),
              ),
            ),
          ),
        ],
      ),
    );

    Widget tile(DetailMetric m) {
      final axis = axisOf(m);
      final Widget chart;
      if (m.error case final err?) {
        chart = noticeBox(err);
      } else if (loading) {
        chart = noticeBox(l10n.loadingRangeFmt(rangeLabel), waiting: true);
      } else if (m.hasChart) {
        chart = RepaintBoundary(
          child: MetricChart(
            MetricChartSpec(
              series: m.series,
              format: m.format,
              times: window.times,
              window: axis.window,
              bands: axis.bands,
              binaryScale: m.binary,
              height: 120,
              fill: false,
              animate: false,
              singleLegendExcept: {m.label, libL10n.total},
            ),
          ),
        );
      } else if (neverSampled) {
        chart = noticeBox(l10n.waitingFirstSample, waiting: true);
      } else {
        chart = noticeBox(
          isLiveRange ? l10n.noHistoryYet : l10n.noStoredHistoryFor(m.label),
        );
      }

      final head = InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: () => onFocus(m.kind),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(
            children: [
              Icon(m.icon, size: 15, color: ChartPalette.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  m.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  m.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: m.error != null ? scheme.error : scheme.onSurface,
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
              const SizedBox(width: 2),
              Btn.icon(
                padding: const EdgeInsets.all(5),
                text: m.label,
                icon: Icon(
                  Icons.open_in_full_rounded,
                  size: 15,
                  color: scheme.outline,
                ),
                onTap: () => onFocus(m.kind),
              ),
            ],
          ),
        ),
      );

      final inner = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          head,
          if (m.note.isNotEmpty)
            Text(
              m.note,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: UIs.text11Grey,
            ),
          const SizedBox(height: 4),
          chart,
        ],
      );

      return CardX(
        radius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(13, 10, 13, 8),
          child: inner,
        ),
      );
    }

    return LayoutBuilder(
      builder: (_, cons) {
        final twoCols = cons.maxWidth >= 540;
        if (!twoCols) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final m in chosen) tile(m),
            ],
          );
        }

        final rows = <Widget>[];
        for (var i = 0; i < chosen.length; i += 2) {
          final second = i + 1 < chosen.length ? chosen[i + 1] : null;
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: tile(chosen[i])),
                if (second != null)
                  Expanded(child: tile(second))
                else
                  const Expanded(child: SizedBox.shrink()),
              ],
            ),
          );
        }

        return Column(children: rows);
      },
    );
  }
}
