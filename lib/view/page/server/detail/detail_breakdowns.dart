import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/page/server/detail/metric_model.dart';

typedef _BreakdownSegment = ({String label, double ratio, Color color});

double? _finitePct(double? v) =>
    v != null && v.isFinite ? v.clamp(0.0, 100.0) : null;

({double user, double sys, double io, double other, double idle})?
_linuxCpuBreakdown(ServerStatus status) {
  if (status.system != SystemType.linux) return null;
  final user = _finitePct(status.cpu.user);
  if (user == null) return null;
  final sys = _finitePct(status.cpu.sys) ?? 0.0;
  final io = _finitePct(status.cpu.iowait) ?? 0.0;
  final busy =
      _finitePct(status.cpu.usedPercent()) ??
      (user + sys + io).clamp(0.0, 100.0);
  // Busy time none of the three name (nice, irq, softirq): counted by
  // `usedPercent`, so it is busy here too rather than idle.
  final other = (busy - user - sys - io).clamp(0.0, 100.0);
  final idle = (100.0 - busy).clamp(0.0, 100.0);
  return (user: user, sys: sys, io: io, other: other, idle: idle);
}

({int used, int cache, int freeShare, int total})? _memoryShares(
  ServerStatus status,
) {
  final mem = status.mem;
  if (mem.total <= 0) return null;
  final avail = (mem.avail == 0 ? mem.free : mem.avail).clamp(0, mem.total);
  final used = (mem.total - avail).clamp(0, mem.total);
  final freeShare = avail >= mem.free ? mem.free.clamp(0, avail) : avail;
  final cache = (avail - freeShare).clamp(0, avail);
  return (used: used, cache: cache, freeShare: freeShare, total: mem.total);
}

/// Multi-segment proportional bar track shared by [DetailBreakdownSection] and
/// [DetailFocusBreakdownBar].
class _ProportionalBar extends StatelessWidget {
  const _ProportionalBar({
    required this.segments,
    required this.height,
  });

  final List<_BreakdownSegment> segments;
  final double height;

  static int _remainingFlex(List<_BreakdownSegment> segs) {
    var used = 0;
    for (final s in segs) {
      if (s.ratio > 0.002 && s.color != Colors.transparent) {
        used += (s.ratio * 1000).round().clamp(1, 1000);
      }
    }
    return (1000 - used).clamp(0, 1000);
  }

  @override
  Widget build(BuildContext context) {
    final track = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.09);
    final remaining = _remainingFlex(segments);
    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: SizedBox(
        height: height,
        child: ColoredBox(
          color: track,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final s in segments)
                if (s.ratio > 0.002 && s.color != Colors.transparent)
                  Expanded(
                    flex: (s.ratio * 1000).round().clamp(1, 1000),
                    child: ColoredBox(color: s.color),
                  ),
              if (remaining > 0) Spacer(flex: remaining),
            ],
          ),
        ),
      ),
    );
  }
}

/// Swatch + tabular label wrap shared by [DetailBreakdownSection] and
/// [DetailFocusBreakdownBar].
class _BreakdownLegend extends StatelessWidget {
  const _BreakdownLegend({
    required this.segments,
    this.spacing = 10,
    this.runSpacing = 2,
    this.dotGap = 4,
    this.emphasizeActive = false,
  });

  final List<_BreakdownSegment> segments;
  final double spacing;
  final double runSpacing;
  final double dotGap;
  final bool emphasizeActive;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Wrap(
      spacing: spacing,
      runSpacing: runSpacing,
      children: [
        for (final s in segments)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (s.color != Colors.transparent) ...[
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: s.color,
                    borderRadius: BorderRadius.circular(1.5),
                  ),
                ),
                SizedBox(width: dotGap),
              ],
              Text(
                s.label,
                style: emphasizeActive
                    ? UIs.text11Grey.copyWith(
                        color: s.color == Colors.transparent
                            ? UIs.textGrey.color
                            : scheme.onSurface.withValues(alpha: 0.85),
                        fontWeight: s.color == Colors.transparent
                            ? FontWeight.w400
                            : FontWeight.w500,
                        fontFeatures: kTabularFigures,
                      )
                    : UIs.text11Grey.copyWith(fontFeatures: kTabularFigures),
              ),
            ],
          ),
      ],
    );
  }
}

/// Multi-segment proportional breakdown bars for CPU, Memory, and Swap. Can
/// render standalone or inline inside a focus card.
class DetailBreakdownSection extends StatelessWidget {
  const DetailBreakdownSection({
    super.key,
    required this.status,
    this.embedded = false,
    this.onlyMetric,
  });

  final ServerStatus status;

  /// When true, omits the outer [CardX] wrapper so this section can live
  /// cleanly inside a focus or right-hand cores card.
  final bool embedded;

  /// Optional filter to show only CPU, Memory, or Swap breakdown.
  final ServerMetricKind? onlyMetric;

  static bool hasData(ServerStatus ss) =>
      (ss.cpu.user != null && ss.cpu.user!.isFinite) ||
      (ss.cpu.usedPercent() != null && ss.cpu.usedPercent()!.isFinite) ||
      ss.mem.total > 0 ||
      ss.swap.total > 0;

  @override
  Widget build(BuildContext context) {
    if (!hasData(status)) return UIs.placeholder;

    final scheme = Theme.of(context).colorScheme;
    final swap = status.swap;

    final wantCpu = onlyMetric == null || onlyMetric == ServerMetricKind.cpu;
    final wantMem = onlyMetric == null || onlyMetric == ServerMetricKind.mem;
    final wantSwap = onlyMetric == null || onlyMetric == ServerMetricKind.swap;

    final cpuSegs = <_BreakdownSegment>[];
    if (wantCpu) {
      final linuxCpu = _linuxCpuBreakdown(status);
      final cpuTotalUsed = _finitePct(status.cpu.usedPercent());
      if (linuxCpu != null) {
        cpuSegs.addAll([
          (
            label: 'U ${ReadingFmt.pct(linuxCpu.user)}',
            ratio: linuxCpu.user / 100,
            color: ChartPalette.accent,
          ),
          (
            label: 'S ${ReadingFmt.pct(linuxCpu.sys)}',
            ratio: linuxCpu.sys / 100,
            color: StatePalette.warn,
          ),
          (
            label: 'IO ${ReadingFmt.pct(linuxCpu.io)}',
            ratio: linuxCpu.io / 100,
            color: ChartPalette.lines[1],
          ),
          if (linuxCpu.other >= 0.5)
            (
              label: '+ ${ReadingFmt.pct(linuxCpu.other)}',
              ratio: linuxCpu.other / 100,
              color: ChartPalette.lines[2],
            ),
          (
            label: 'I ${ReadingFmt.pct(linuxCpu.idle)}',
            ratio: linuxCpu.idle / 100,
            color: Colors.transparent,
          ),
        ]);
      } else if (cpuTotalUsed != null) {
        final idle = (100.0 - cpuTotalUsed).clamp(0.0, 100.0);
        cpuSegs.addAll([
          (
            label: '${l10n.used} ${ReadingFmt.pct(cpuTotalUsed)}',
            ratio: cpuTotalUsed / 100,
            color: ChartPalette.accent,
          ),
          (
            label: 'I ${ReadingFmt.pct(idle)}',
            ratio: idle / 100,
            color: Colors.transparent,
          ),
        ]);
      }
    }

    final memSegs = <_BreakdownSegment>[];
    if (wantMem) {
      if (_memoryShares(status) case final m?) {
        memSegs.addAll([
          (
            label: '${l10n.used} ${(m.used * 1024).bytes2Str}',
            ratio: m.used / m.total,
            color: ChartPalette.accent,
          ),
          if (m.cache > 0)
            (
              label: '${l10n.virtHwCache} ${(m.cache * 1024).bytes2Str}',
              ratio: m.cache / m.total,
              color: ChartPalette.lines[1],
            ),
          (
            label:
                '${(m.freeShare * 1024).bytes2Str} / ${(m.total * 1024).bytes2Str}',
            ratio: m.freeShare / m.total,
            color: Colors.transparent,
          ),
        ]);
      }
    }

    final swapSegs = <_BreakdownSegment>[];
    if (wantSwap && swap.total > 0) {
      final used = (swap.total - swap.free).clamp(0, swap.total);
      final cached = swap.cached.clamp(0, used);
      final activeUsed = (used - cached).clamp(0, swap.total);
      swapSegs.addAll([
        (
          label: '${l10n.used} ${(activeUsed * 1024).bytes2Str}',
          ratio: activeUsed / swap.total,
          color: ChartPalette.accent,
        ),
        if (cached > 0)
          (
            label: '${l10n.virtHwCache} ${(cached * 1024).bytes2Str}',
            ratio: cached / swap.total,
            color: ChartPalette.lines[1],
          ),
        (
          label: (swap.total * 1024).bytes2Str,
          ratio: (swap.total - used).clamp(0, swap.total) / swap.total,
          color: Colors.transparent,
        ),
      ]);
    }

    Widget barBlock(String title, List<_BreakdownSegment> segs) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 3,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              _BreakdownLegend(segments: segs),
            ],
          ),
          const SizedBox(height: 6),
          _ProportionalBar(segments: segs, height: 5.5),
        ],
      );
    }

    final blocks = <Widget>[
      if (cpuSegs.isNotEmpty) barBlock('CPU', cpuSegs),
      if (memSegs.isNotEmpty) barBlock(libL10n.memory, memSegs),
      if (swapSegs.isNotEmpty) barBlock('Swap', swapSegs),
    ];
    if (blocks.isEmpty) return UIs.placeholder;

    final body = LayoutBuilder(
      builder: (_, cons) {
        final twoCols = cons.maxWidth >= 520 && blocks.length >= 2;
        if (!twoCols) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, b) in blocks.indexed) ...[
                if (i > 0) const SizedBox(height: 11),
                b,
              ],
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: blocks[0]),
                const SizedBox(width: 17),
                Expanded(child: blocks[1]),
              ],
            ),
            if (blocks.length > 2) ...[
              const SizedBox(height: 11),
              blocks[2],
            ],
          ],
        );
      },
    );

    if (embedded) return body;

    return CardX(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(17, 11, 17, 12),
        child: body,
      ),
    );
  }
}

/// Inline multi-segment proportional bar + single-row legend rendered directly
/// under the Focus chart.
class DetailFocusBreakdownBar extends StatelessWidget {
  const DetailFocusBreakdownBar({
    super.key,
    required this.status,
    required this.focus,
    required this.stats,
  });

  final ServerStatus status;
  final DetailMetric focus;
  final List<MetricStat> stats;

  @override
  Widget build(BuildContext context) {
    if (focus.error != null) return UIs.placeholder;
    final segs = <_BreakdownSegment>[];

    if (focus.kind == ServerMetricKind.cpu) {
      final linuxCpu = _linuxCpuBreakdown(status);
      final used = _finitePct(status.cpu.usedPercent());
      if (linuxCpu != null) {
        segs.addAll([
          (
            label: '${l10n.user} ${ReadingFmt.pct(linuxCpu.user)}',
            ratio: linuxCpu.user / 100,
            color: ChartPalette.accent,
          ),
          (
            label: '${l10n.sys} ${ReadingFmt.pct(linuxCpu.sys)}',
            ratio: linuxCpu.sys / 100,
            color: ChartPalette.lines[1],
          ),
          (
            label: 'I/O ${ReadingFmt.pct(linuxCpu.io)}',
            ratio: linuxCpu.io / 100,
            color: ChartPalette.lines[2],
          ),
          if (linuxCpu.other >= 0.5)
            (
              label: '+ ${ReadingFmt.pct(linuxCpu.other)}',
              ratio: linuxCpu.other / 100,
              color: ChartPalette.lines[3],
            ),
          (
            label: '${l10n.idle} ${ReadingFmt.pct(linuxCpu.idle)}',
            ratio: linuxCpu.idle / 100,
            color: Colors.transparent,
          ),
        ]);
      } else if (used != null) {
        final idle = (100.0 - used).clamp(0.0, 100.0);
        segs.addAll([
          (
            label: '${l10n.used} ${ReadingFmt.pct(used)}',
            ratio: used / 100,
            color: ChartPalette.accent,
          ),
          (
            label: '${l10n.idle} ${ReadingFmt.pct(idle)}',
            ratio: idle / 100,
            color: Colors.transparent,
          ),
        ]);
      }
    } else if (focus.kind == ServerMetricKind.mem) {
      if (_memoryShares(status) case final m?) {
        segs.addAll([
          (
            label: '${l10n.used} ${(m.used * 1024).bytes2Str}',
            ratio: m.used / m.total,
            color: ChartPalette.accent,
          ),
          if (m.cache > 0)
            (
              label: '${l10n.virtHwCache} ${(m.cache * 1024).bytes2Str}',
              ratio: m.cache / m.total,
              color: ChartPalette.lines[1],
            ),
          (
            label: '${l10n.free} ${(m.freeShare * 1024).bytes2Str}',
            ratio: m.freeShare / m.total,
            color: Colors.transparent,
          ),
        ]);
      }
    } else if (focus.kind == ServerMetricKind.swap && status.swap.total > 0) {
      final swap = status.swap;
      final used = (swap.total - swap.free).clamp(0, swap.total);
      segs.addAll([
        (
          label: '${l10n.used} ${(used * 1024).bytes2Str}',
          ratio: used / swap.total,
          color: ChartPalette.accent,
        ),
        (
          label: '${l10n.free} ${(swap.free * 1024).bytes2Str}',
          ratio: swap.free / swap.total,
          color: Colors.transparent,
        ),
      ]);
    }

    final load = focus.kind == ServerMetricKind.cpu ? status.loadAvg : null;
    final loadText =
        load != null &&
            load.length >= 3 &&
            load[0].isFinite &&
            load[1].isFinite &&
            load[2].isFinite
        ? l10n.loadFmt(
            '${load[0].toStringAsFixed(2)} / ${load[1].toStringAsFixed(2)} / ${load[2].toStringAsFixed(2)}',
          )
        : null;
    // When the color-coded proportional bar already renders the breakdown
    // legend (CPU user/sys/io/idle, Memory used/cache/avail, Swap), drop the
    // duplicate breakdown stats (user/sys/io/used/free) while preserving Load
    // averages and historical window stats (Peak/Avg/Window/Stored/Samples).
    const dupKeys = {'user', 'sys', 'io', 'i/o', 'idle'};
    final extraStats = [
      for (final s in stats)
        if (!segs.isNotEmpty || !dupKeys.contains(s.k.toLowerCase()))
          '${s.k} ${s.v}',
    ];
    final trailingText = segs.isNotEmpty
        ? [?loadText, ...extraStats].join(' · ')
        : [
            if (focus.bigNote.isNotEmpty) focus.bigNote,
            ...extraStats,
          ].join(' · ');

    if (segs.isEmpty && trailingText.isEmpty) return UIs.placeholder;

    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (segs.isNotEmpty) ...[
            _ProportionalBar(segments: segs, height: 5.0),
            const SizedBox(height: 8),
          ],
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 4,
            children: [
              if (segs.isNotEmpty)
                _BreakdownLegend(
                  segments: segs,
                  spacing: 12,
                  runSpacing: 4,
                  dotGap: 5,
                  emphasizeActive: true,
                ),
              if (trailingText.isNotEmpty)
                Text(
                  trailingText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: UIs.text11Grey.copyWith(fontFeatures: kTabularFigures),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Compact multi-column sensor grid (3 columns on desktop, 2 on narrow phones)
/// showcasing thermal probes.
class DetailSensorsGrid extends StatelessWidget {
  const DetailSensorsGrid({
    super.key,
    required this.temps,
  });

  final Map<String, double> temps;

  @override
  Widget build(BuildContext context) {
    final items = <({String name, String value, double temp})>[
      for (final e in temps.entries)
        (
          name: e.key,
          value: ReadingFmt.temp(e.value),
          temp: e.value,
        ),
    ];
    if (items.isEmpty) return UIs.placeholder;

    final scheme = Theme.of(context).colorScheme;

    Color valueColor(double t) {
      if (t >= 82) return const Color(0xFFF87171);
      if (t >= 68) return const Color(0xFFFBBF24);
      if (t <= 38) return StatePalette.running;
      return scheme.onSurface;
    }

    Widget cell(({String name, String value, double temp}) item) {
      final body = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: UIs.text11Grey.copyWith(height: 1.25),
              strutStyle: const StrutStyle(
                fontSize: 11,
                height: 1.25,
                forceStrutHeight: true,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              item.value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                height: 1.2,
                fontWeight: FontWeight.w700,
                color: valueColor(item.temp),
                fontFeatures: kTabularFigures,
              ),
              strutStyle: const StrutStyle(
                fontSize: 16,
                height: 1.2,
                forceStrutHeight: true,
              ),
            ),
          ],
        ),
      );

      return Material(
        color: scheme.onSurface.withValues(alpha: 0.04),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.2),
            width: 0.8,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: body,
      );
    }

    return LayoutBuilder(
      builder: (_, cons) {
        final cols = cons.maxWidth >= 420 ? 3 : 2;
        const gap = 7.0;
        final rows = <Widget>[];
        for (var start = 0; start < items.length; start += cols) {
          if (start > 0) rows.add(const SizedBox(height: gap));
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = start; i < start + cols; i++) ...[
                  if (i > start) const SizedBox(width: gap),
                  Expanded(
                    child: i < items.length
                        ? cell(items[i])
                        : const SizedBox.shrink(),
                  ),
                ],
              ],
            ),
          );
        }

        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
          child: Column(children: rows),
        );
      },
    );
  }
}
