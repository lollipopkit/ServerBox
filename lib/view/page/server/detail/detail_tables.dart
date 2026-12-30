import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/virt/virt.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/page/server/detail/metric_model.dart';

/// Compact 4-column top CPU processes table (`PID | COMMAND | CPU | MEM`)
/// shown whenever live process telemetry is present.
class DetailTopProcsTable extends StatelessWidget {
  const DetailTopProcsTable({
    super.key,
    required this.procs,
    this.onOpen,
    this.standalone = false,
    this.meta,
  });

  final List<TopProcessEntry> procs;
  final VoidCallback? onOpen;

  /// When true, renders a card-level title row even if [onOpen] is null.
  final bool standalone;

  /// Optional right-aligned summary metadata (e.g. task count and load).
  final String? meta;

  @override
  Widget build(BuildContext context) {
    final rows = procs.take(5).toList();
    if (rows.isEmpty) return UIs.placeholder;

    final scheme = Theme.of(context).colorScheme;
    final hairline = scheme.outlineVariant.withValues(alpha: 0.22);
    final textScaler = MediaQuery.textScalerOf(context);
    final scale = textScaler.scale(12) / 12;
    final headStyle = TextStyle(
      fontSize: 10,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
      color: scheme.outline,
    );
    final effectiveHeadStyle = DefaultTextStyle.of(
      context,
    ).style.merge(headStyle);
    final textDirection = Directionality.of(context);
    final locale = Localizations.maybeLocaleOf(context);
    double headerWidth(String text) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: effectiveHeadStyle),
        textDirection: textDirection,
        textScaler: textScaler,
        locale: locale,
        maxLines: 1,
      )..layout();
      final width = painter.width;
      painter.dispose();
      return width;
    }

    // The header is localized, so size each numeric column to hold its own
    // label as well as the values below it. `MEM` used to be a fixed-width
    // abbreviation; `Memory` / `Speicher` / `Geheugen` are wider.
    final baseMemWidth = (42.0 * scale).clamp(38.0, 72.0);
    final desiredPidWidth = math
        .max(56.0 * scale, headerWidth('PID') + 6)
        .clamp(52.0, 92.0);
    final desiredCpuWidth = math
        .max(46.0 * scale, headerWidth('CPU') + 6)
        .clamp(42.0, 78.0);
    final desiredMemWidth = math
        .max(baseMemWidth, headerWidth(libL10n.memory) + 6)
        .clamp(38.0, 120.0);

    final titleStyle = standalone
        ? const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)
        : TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: scheme.onSurfaceVariant,
          );

    Widget buildHeaderRow() {
      final content = Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            Expanded(
              child: Text(
                libL10n.process,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: titleStyle,
              ),
            ),
            if (meta case final metaText? when metaText.isNotEmpty) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  metaText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: UIs.text11Grey.copyWith(
                    fontFeatures: kTabularFigures,
                  ),
                ),
              ),
            ],
            if (onOpen != null) ...[
              const SizedBox(width: 4),
              Icon(Icons.chevron_right, size: 16, color: scheme.outline),
            ],
          ],
        ),
      );
      if (onOpen case final tap?) {
        return Semantics(
          button: true,
          label: libL10n.process,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              hoverColor: scheme.onSurface.withValues(alpha: 0.06),
              onTap: tap,
              child: content,
            ),
          ),
        );
      }
      return content;
    }

    return LayoutBuilder(
      builder: (_, cons) {
        var pidWidth = desiredPidWidth;
        var cpuWidth = desiredCpuWidth;
        var memWidth = desiredMemWidth;
        if (cons.maxWidth.isFinite) {
          const totalGap = 18.0;
          final minCmd = math.min(
            math.max(72.0, cons.maxWidth * 0.30),
            math.max(0.0, cons.maxWidth - totalGap),
          );
          final budget = math.max(0.0, cons.maxWidth - totalGap - minCmd);
          if (pidWidth + cpuWidth + memWidth > budget) {
            final spareForMem = budget - pidWidth - cpuWidth;
            if (spareForMem >= baseMemWidth) {
              memWidth = spareForMem;
            } else {
              memWidth = math.min(memWidth, baseMemWidth);
              final reducedSum = pidWidth + cpuWidth + memWidth;
              if (reducedSum > budget && reducedSum > 0) {
                final ratio = budget / reducedSum;
                pidWidth *= ratio;
                cpuWidth *= ratio;
                memWidth *= ratio;
              }
            }
          }
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (standalone || onOpen != null)
              Padding(
                padding: EdgeInsets.only(bottom: standalone ? 8 : 4),
                child: buildHeaderRow(),
              ),
            Container(
              padding: const EdgeInsets.only(bottom: 5),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: hairline, width: 0.7)),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: pidWidth,
                    child: Text(
                      'PID',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: headStyle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      libL10n.cmd,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: headStyle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: cpuWidth,
                    child: Text(
                      'CPU',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: headStyle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: memWidth,
                    child: Text(
                      libL10n.memory,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: headStyle,
                    ),
                  ),
                ],
              ),
            ),
            for (final p in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  children: [
                    SizedBox(
                      width: pidWidth,
                      child: Text(
                        '${p.pid}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: UIs.text11Grey.copyWith(
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        p.command,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: scheme.onSurface.withValues(alpha: 0.88),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: cpuWidth,
                      child: Text(
                        p.cpuPercent.isFinite
                            ? '${p.cpuPercent >= 100 ? p.cpuPercent.toStringAsFixed(0) : p.cpuPercent.toStringAsFixed(1)}%'
                            : '--',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: memWidth,
                      child: Text(
                        p.memPercent.isFinite
                            ? '${p.memPercent.toStringAsFixed(1)}%'
                            : '--',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: UIs.text11Grey.copyWith(
                          fontFeatures: kTabularFigures,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Compact 3-column live resource summary table rendered under the CPU Cores
/// heatmap inside the right-hand hero card when no top-process telemetry
/// is available. Tapping any row switches the focused chart on the left.
class DetailHeroResourceTable extends StatelessWidget {
  const DetailHeroResourceTable({
    super.key,
    required this.metrics,
    required this.selected,
    required this.onSelect,
  });

  final List<DetailMetric> metrics;
  final ServerMetricKind selected;
  final ValueChanged<ServerMetricKind> onSelect;

  @override
  Widget build(BuildContext context) {
    final rows = [
      for (final m in metrics)
        if (m.kind != ServerMetricKind.cpu && m.error == null) m,
    ].take(4).toList();
    if (rows.isEmpty) return UIs.placeholder;

    final scheme = Theme.of(context).colorScheme;
    final hairline = scheme.outlineVariant.withValues(alpha: 0.22);
    final headStyle = TextStyle(
      fontSize: 10,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
      color: scheme.outline,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.only(bottom: 5),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: hairline, width: 0.7)),
          ),
          child: Row(
            children: [
              Expanded(
                flex: 3,
                child: Text(
                  l10n.metric,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: headStyle,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 5,
                child: Text(
                  l10n.detail,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: headStyle,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 3,
                child: Text(
                  libL10n.value,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: headStyle,
                ),
              ),
            ],
          ),
        ),
        for (final m in rows)
          InkWell(
            borderRadius: BorderRadius.circular(5),
            onTap: () => onSelect(m.kind),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 5.5),
              child: Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: Text(
                      m.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: m.kind == selected
                            ? FontWeight.w700
                            : FontWeight.w500,
                        color: m.kind == selected
                            ? scheme.primary
                            : scheme.outline,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 5,
                    child: Text(
                      m.note.isNotEmpty ? m.note : m.bigNote,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: UIs.text11Grey.copyWith(
                        color: scheme.onSurface.withValues(alpha: 0.8),
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 3,
                    child: Text(
                      m.value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700,
                        color: m.kind == selected
                            ? scheme.primary
                            : scheme.onSurface,
                        fontFeatures: kTabularFigures,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Compact 6-column Proxmox / Virt guests table (`ID | GUEST | TYPE | CPU |
/// MEMORY | STATE`) rendered inside the PVE detail card.
class DetailPveGuestsTable extends StatelessWidget {
  const DetailPveGuestsTable({
    super.key,
    required this.guests,
    required this.statsOf,
    this.onTapGuest,
  });

  final List<VirtGuest> guests;
  final VirtStats? Function(String id) statsOf;
  final ValueChanged<VirtGuest>? onTapGuest;

  @override
  Widget build(BuildContext context) {
    final visible = guests.take(8).toList();
    if (visible.isEmpty) return UIs.placeholder;
    final scheme = Theme.of(context).colorScheme;
    final hairline = scheme.outlineVariant.withValues(alpha: 0.22);
    final headStyle = TextStyle(
      fontSize: 10,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
      color: scheme.outline,
    );
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;

    Color stateColor(VirtGuestState st) => switch (st) {
      VirtGuestState.running => StatePalette.running,
      VirtGuestState.paused => StatePalette.warn,
      _ => scheme.outline,
    };

    String memText(VirtGuest g, VirtStats? st) {
      final used = st?.memUsedBytes;
      final total = st?.memTotalBytes ?? g.memBytes;
      if (used != null && total != null && total > 0) {
        return '${used.bytes2Str} / ${total.bytes2Str}';
      }
      if (total != null && total > 0) return total.bytes2Str;
      return '--';
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
      child: LayoutBuilder(
        builder: (_, cons) {
          final showMem = cons.maxWidth >= 380 * scale.clamp(1.0, 1.5);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.only(bottom: 6),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(color: hairline, width: 0.7),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      flex: 2,
                      child: Text(
                        'ID',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: headStyle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 4,
                      child: Text(
                        l10n.guest,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: headStyle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 2,
                      child: Text(
                        libL10n.type,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: headStyle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 2,
                      child: Text(
                        'CPU',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: headStyle,
                      ),
                    ),
                    if (showMem) ...[
                      const SizedBox(width: 6),
                      Expanded(
                        flex: 5,
                        child: Text(
                          libL10n.memory,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: headStyle,
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 3,
                      child: Text(
                        l10n.status,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: headStyle,
                      ),
                    ),
                  ],
                ),
              ),
              for (final (i, g) in visible.indexed) ...[
                if (i > 0) Divider(height: 1, thickness: 0.5, color: hairline),
                () {
                  final st = statsOf(g.id);
                  final cpu = st?.cpu;
                  final color = stateColor(g.state);
                  final kindLabel =
                      g.kind == VirtGuestKind.lxc ? 'LXC' : 'VM';
                  final row = Padding(
                    padding: const EdgeInsets.symmetric(vertical: 7),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 2,
                          child: Text(
                            g.vmid?.toString() ?? '--',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: UIs.text11Grey.copyWith(
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          flex: 4,
                          child: Text(
                            g.name,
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
                          flex: 2,
                          child: Text(
                            kindLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: UIs.text11Grey.copyWith(
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          flex: 2,
                          child: Text(
                            cpu != null && cpu.isFinite
                                ? '${cpu.toStringAsFixed(0)}%'
                                : '--',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.end,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                        if (showMem) ...[
                          const SizedBox(width: 6),
                          Expanded(
                            flex: 5,
                            child: Text(
                              memText(g, st),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.end,
                              style: UIs.text11Grey.copyWith(
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 6),
                        Expanded(
                          flex: 3,
                          child: Align(
                            alignment: AlignmentDirectional.centerEnd,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: color.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                g.state.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: color,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                  return onTapGuest == null
                      ? row
                      : InkWell(onTap: () => onTapGuest!(g), child: row);
                }(),
              ],
            ],
          );
        },
      ),
    );
  }
}
