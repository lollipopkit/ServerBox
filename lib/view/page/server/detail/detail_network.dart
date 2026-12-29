import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/server/status/conn.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/widget/built_from.dart';

/// Shared column geometry for [DetailNetTableHeader] and [DetailIfaceRow] so
/// header labels and data cells stay aligned across all breakpoints.
abstract final class _NetTableCols {
  static const double linkBreakpoint = 360.0;
  static const double gap = 6.0;
  static const int ifaceFlex = 8;
  static const int linkFlex = 6;
  static const int speedFlex = 6;
  static const int totalFlex = 6;
}

/// Tabular column header for the Network Interfaces card.
class DetailNetTableHeader extends StatelessWidget {
  const DetailNetTableHeader({
    super.key,
    this.showLink = true,
  });

  final bool showLink;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final headerStyle = TextStyle(
      fontSize: 10,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
      color: scheme.outline,
    );
    return LayoutBuilder(
      builder: (_, cons) {
        final linkVisible =
            showLink &&
            cons.maxWidth >= _NetTableCols.linkBreakpoint * scale.clamp(1.0, 1.5);
        return Container(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          padding: const EdgeInsets.only(bottom: 6),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.22),
                width: 0.7,
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                flex: _NetTableCols.ifaceFlex,
                child: Text(
                  l10n.interface,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: headerStyle,
                ),
              ),
              if (linkVisible) ...[
                const SizedBox(width: _NetTableCols.gap),
                Expanded(
                  flex: _NetTableCols.linkFlex,
                  child: Text(
                    l10n.link,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: headerStyle,
                  ),
                ),
              ],
              const SizedBox(width: _NetTableCols.gap),
              Expanded(
                flex: _NetTableCols.speedFlex,
                child: Text(
                  'RX / TX',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: headerStyle,
                ),
              ),
              const SizedBox(width: _NetTableCols.gap),
              Expanded(
                flex: _NetTableCols.totalFlex,
                child: Text(
                  libL10n.total,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: headerStyle,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// High-density network interface row showing live Rx/Tx speeds and totals.
class DetailIfaceRow extends StatelessWidget {
  const DetailIfaceRow({
    super.key,
    required this.name,
    required this.speedIn,
    required this.speedOut,
    required this.sizeIn,
    required this.sizeOut,
    this.subtitle,
    this.linkType,
    this.showLink = true,
    this.showDivider = false,
  });

  final String name;
  final String speedIn;
  final String speedOut;
  final String sizeIn;
  final String sizeOut;
  final String? subtitle;
  final String? linkType;
  final bool showLink;
  final bool showDivider;

  @override
  Widget build(BuildContext context) {
    return BuiltFrom(
      [
        name,
        speedIn,
        speedOut,
        sizeIn,
        sizeOut,
        subtitle,
        linkType,
        showLink,
        showDivider,
      ],
      builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final hairline = scheme.outlineVariant.withValues(alpha: 0.2);
        return LayoutBuilder(
          builder: (_, cons) {
            final linkVisible =
                showLink &&
                cons.maxWidth >=
                    _NetTableCols.linkBreakpoint * scale.clamp(1.0, 1.5);
            return Container(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              padding: const EdgeInsets.symmetric(vertical: 5.5),
              decoration: showDivider
                  ? BoxDecoration(
                      border: Border(
                        top: BorderSide(color: hairline, width: 0.6),
                      ),
                    )
                  : null,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    flex: _NetTableCols.ifaceFlex,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            height: 1.2,
                            fontWeight: FontWeight.w600,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                        if (subtitle case final sub? when sub.isNotEmpty)
                          Text(
                            sub,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: UIs.text11Grey.copyWith(
                              height: 1.2,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (linkVisible) ...[
                    const SizedBox(width: _NetTableCols.gap),
                    Expanded(
                      flex: _NetTableCols.linkFlex,
                      child: linkType != null
                          ? Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: scheme.onSurface.withValues(
                                    alpha: 0.055,
                                  ),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  linkType!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    height: 1.2,
                                    fontWeight: FontWeight.w600,
                                    color: scheme.onSurfaceVariant,
                                    fontFeatures: kTabularFigures,
                                  ),
                                ),
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ],
                  const SizedBox(width: _NetTableCols.gap),
                  Expanded(
                    flex: _NetTableCols.speedFlex,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '↓ $speedIn',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: UIs.text11Grey.copyWith(
                            fontSize: 11.5,
                            height: 1.25,
                            fontWeight: FontWeight.w600,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                        Text(
                          '↑ $speedOut',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: UIs.text11Grey.copyWith(
                            fontSize: 11.5,
                            height: 1.25,
                            fontWeight: FontWeight.w600,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: _NetTableCols.gap),
                  Expanded(
                    flex: _NetTableCols.totalFlex,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '↓ $sizeIn',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: UIs.text11Grey.copyWith(
                            height: 1.25,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                        Text(
                          '↑ $sizeOut',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: UIs.text11Grey.copyWith(
                            height: 1.25,
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// Compact TCP status pill bar at the bottom of the Network card.
class DetailTcpPillBar extends StatelessWidget {
  const DetailTcpPillBar({
    super.key,
    required this.tcp,
    this.tcpStates = const [],
  });

  final Conn tcp;
  final List<({String state, int count})> tcpStates;

  static const _canonicalOrder = [
    'ESTAB',
    'LISTEN',
    'TIME_WAIT',
    'CLOSE_WAIT',
    'SYN_SENT',
    'SYN_RECV',
    'FIN_WAIT1',
    'FIN_WAIT2',
    'LAST_ACK',
    'CLOSING',
  ];

  /// Whether there is anything to draw: socket states, a connection count, or
  /// failed attempts, any one of which can be reported without the others.
  static bool hasData(Conn tcp, List<({String state, int count})> tcpStates) =>
      tcpStates.any((e) => e.count > 0) || tcp.maxConn > 0 || tcp.fail > 0;

  @override
  Widget build(BuildContext context) {
    if (!hasData(tcp, tcpStates)) return UIs.placeholder;
    final byState = {for (final e in tcpStates) e.state: e.count};
    final activeStates = <({String state, int count})>[
      for (final key in _canonicalOrder)
        if ((byState[key] ?? 0) > 0) (state: key, count: byState[key]!),
      for (final entry in tcpStates)
        if (entry.count > 0 && !_canonicalOrder.contains(entry.state)) entry,
    ];
    final scheme = Theme.of(context).colorScheme;

    Color colorOf(String state) => switch (state) {
      'ESTAB' => StatePalette.running,
      'CLOSE_WAIT' || 'SYN_RECV' || 'LAST_ACK' || 'CLOSING' => StatePalette.warn,
      _ => scheme.onSurfaceVariant,
    };

    Widget pill(String text, Color color, {bool neutral = false}) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: neutral
            ? scheme.onSurface.withValues(alpha: 0.06)
            : color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: color,
          fontFeatures: kTabularFigures,
        ),
      ),
    );

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 6, 16, 4),
      padding: const EdgeInsets.only(top: 8),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.22),
            width: 0.7,
          ),
        ),
      ),
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          if (activeStates.isNotEmpty) ...[
            for (final entry in activeStates)
              pill(
                '${entry.state} ${entry.count}',
                colorOf(entry.state),
                neutral: entry.state == 'LISTEN' || entry.state == 'TIME_WAIT',
              ),
          ] else ...[
            if (tcp.maxConn > 0)
              pill('TCP ${tcp.maxConn}', StatePalette.running),
          ],
          if (tcp.fail > 0)
            pill('${libL10n.fail.toUpperCase()} ${tcp.fail}', StatePalette.warn),
        ],
      ),
    );
  }
}
