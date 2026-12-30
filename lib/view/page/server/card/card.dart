import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/src/rust/api/bmc.dart';
import 'package:server_box/view/page/server/card/arrival.dart';
import 'package:server_box/view/page/server/card/compact.dart';
import 'package:server_box/view/page/server/card/focus.dart';
import 'package:server_box/view/page/server/card/fold.dart';
import 'package:server_box/view/page/server/card/notices.dart';
import 'package:server_box/view/page/server/card/shape_cross.dart';
import 'package:server_box/view/page/server/card/style.dart';
import 'package:server_box/view/page/server/card/title.dart';
import 'package:server_box/view/page/server/state_ui.dart';
import 'package:server_box/view/widget/chart/mini_charts.dart';
import 'package:server_box/view/widget/status/density.dart';
import 'package:server_box/view/widget/status/element_flight.dart';
import 'package:server_box/view/widget/status/metric_row.dart';
import 'package:server_box/view/widget/status/sizes.dart';

/// Over how much of the same movement a line or tile becomes the detail layout.
const _kShapeCross = Interval(0, 0.3, curve: Curves.easeOutCubic);

/// One server, as the Status home page draws it across Cards, Rows, and Grid
/// densities.
class ServerCard extends StatelessWidget {
  const ServerCard({
    super.key,
    required this.srv,
    required this.promoted,
    required this.onPromote,
    required this.onToggleExpanded,
    required this.onTap,
    this.onLongPress,
    this.expanded = false,
    this.openness = 0,
    this.density = ServerListDensity.cards,
    this.rowPosition = RowCardPosition.single,
    this.gridFocus,
    this.selected,
    this.highlighted = false,
    this.pageWidth = 0,
    this.opensInPlace = false,
    this.bmcPower,
    this.bmcPowering = false,
    this.onBmcPowerOn,
    this.chartAnchor,
    this.hideChart = false,
  });

  final ServerState srv;
  final PowerState? bmcPower;
  final bool bmcPowering;
  final VoidCallback? onBmcPowerOn;
  final FlightAnchorBinding? chartAnchor;
  final bool hideChart;
  final ServerMetricKind? promoted;
  final ValueChanged<ServerMetricKind> onPromote;
  final bool expanded;
  final VoidCallback onToggleExpanded;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final double openness;
  final bool? selected;
  final bool highlighted;
  final double pageWidth;
  final bool opensInPlace;
  final ServerListDensity density;
  final RowCardPosition rowPosition;
  final ServerGridFocusKind? gridFocus;

  bool get _isBmcOff =>
      srv.conn == ServerConn.failed && bmcPower == PowerState.off;

  bool get _hasBody => serverCardHasBody(srv);

  bool get _usesShapeCross => density != ServerListDensity.cards;

  @override
  Widget build(BuildContext context) {
    final shaped = _usesShapeCross;
    final compact = shaped && openness <= 0;
    final cross = shaped ? _kShapeCross.transform(openness) : 1.0;
    final card = cardColorOf(context);
    final scheme = Theme.of(context).colorScheme;

    final restRadius = switch (density) {
      ServerListDensity.rows => rowPosition.rowRadius,
      ServerListDensity.grid => const BorderRadius.all(Radius.circular(11)),
      _ => CardX.borderRadius,
    };

    final restMargin = switch (density) {
      ServerListDensity.rows => EdgeInsets.fromLTRB(
        4,
        rowPosition.isFirst ? 4 : 0,
        4,
        rowPosition.isLast ? 4 : 0,
      ),
      ServerListDensity.grid => EdgeInsets.zero,
      _ => const EdgeInsets.all(4),
    };

    final restColor = highlighted ? scheme.secondaryContainer : null;

    final color = openness > 0
        ? Color.lerp(
            Colors.transparent,
            card,
            cardSurfaceAt(openness),
          )
        : restColor;

    final outline = openness > 0 ? cardSurfaceAt(openness) : 1.0;

    final readings = _hasBody ? serverCardReadings(srv) : null;
    final hasAlert = readings?.all.any((m) => m.over) ?? false;
    final isFail =
        srv.conn == ServerConn.failed &&
        !_isBmcOff &&
        !srv.needsInteractiveAuth;
    final accentStripe =
        density == ServerListDensity.cards &&
            openness < 1 &&
            (hasAlert || isFail)
        ? (isFail ? StatePalette.failed : StatePalette.warn)
        : null;

    Widget content = ServerCardClocks(
      hasBody: _hasBody,
      expanded: expanded,
      duration: context.motion(kServerCardArrive),
      builder: (context, arrival, fold) => AnimatedSizeX(
        duration: openness > 0 || fold.isAnimating
            ? const Duration(milliseconds: 1)
            : context.motion(kServerCardArrive),
        curve: Curves.fastEaseInToSlowEaseOut,
        alignment: Alignment.topCenter,
        child: switch (shaped) {
          _ when compact => _restingAlternative(readings),
          true => ShapeCross(
            t: cross,
            fromHeight: _restingAltHeight(context, readings),
            from: cross < 1 ? _restingAlternative(readings) : null,
            to: _full(context, arrival, fold, readings),
            minToWidth: UIs.columnWidth,
          ),
          false => _full(context, arrival, fold, readings),
        },
      ),
    );

    if (accentStripe != null) {
      content = DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              color: accentStripe.withValues(alpha: (1 - openness).clamp(0, 1)),
              width: 3,
            ),
          ),
        ),
        child: content,
      );
    }

    return FadingCard(
      outline: outline,
      color: color,
      radius: shaped
          ? BorderRadius.lerp(restRadius, CardX.borderRadius, cross)
          : null,
      margin: EdgeInsets.lerp(restMargin, EdgeInsets.zero, openness),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        hoverColor: openness > 0 ? Colors.transparent : null,
        splashFactory: opensInPlace ? NoSplash.splashFactory : null,
        splashColor: openness > 0 ? Colors.transparent : null,
        highlightColor: openness > 0 ? Colors.transparent : null,
        focusColor: openness > 0 ? Colors.transparent : null,
        child: content,
      ),
    );
  }

  double _restingAltHeight(
    BuildContext context,
    ServerCardReadings? readings,
  ) {
    if (density == ServerListDensity.grid) {
      final scaler = MediaQuery.textScalerOf(context);
      if (readings == null || readings.all.isEmpty) {
        return ServerCardSizes.tileCompactHeightFor(scaler);
      }
      return ServerCardSizes.tileHeightFor(scaler, mobile: isMobile);
    }
    final innerWidth = pageWidth > 0 ? pageWidth - 8.0 : 0.0;
    final narrow =
        innerWidth > 0 && innerWidth < ServerCardSizes.rowNarrowBreakpoint;
    if (narrow) {
      return _hasBody ? ServerCardSizes.rowNarrow : ServerCardSizes.row;
    }
    return ServerCardSizes.row;
  }

  Widget _restingAlternative(ServerCardReadings? readings) {
    final focus = readings == null
        ? null
        : readings.all.firstWhereOrNull((m) => m.kind == promoted) ??
              readings.all.firstOrNull;
    final stale = readings == null ? null : serverStaleSince(srv);

    if (density == ServerListDensity.grid) {
      return ServerCardTile(
        srv: srv,
        readings: readings,
        focus: focus,
        gridFocus: gridFocus ?? ServerGridFocusPref.current,
        stale: stale != null,
        selected: selected,
        heroName: !opensInPlace,
        bmcPower: bmcPower,
        bmcPowering: bmcPowering,
        onBmcPowerOn: onBmcPowerOn,
      );
    }
    return ServerCardLine(
      srv: srv,
      readings: readings,
      focus: focus,
      rowPosition: rowPosition,
      stale: stale,
      selected: selected,
      heroName: !opensInPlace,
      bmcPower: bmcPower,
      bmcPowering: bmcPowering,
      onBmcPowerOn: onBmcPowerOn,
    );
  }

  /// The server card, and the readings block of the detail page it morphs into.
  Widget _full(
    BuildContext context,
    Animation<double> arrival,
    Animation<double> fold,
    ServerCardReadings? readings,
  ) {
    final t = openness;
    final notice = ServerNotice.onCard(srv, bmcPower: bmcPower);
    final hasContent = serverDetailHasContent(srv);
    final stale = serverCardStaleSince(srv);

    final focus = readings == null
        ? null
        : readings.all.firstWhereOrNull((m) => m.kind == promoted) ??
              readings.all.firstOrNull;

    final twoColumns = pageWidth >= ServerCardSizes.columnsWidth;
    final asideAtEnd = twoColumns && hasContent
        ? ServerCardSizes.aside + ServerCardSizes.asideGap
        : 0.0;

    final logoRoom =
        t > 0 && hasContent && !twoColumns && srv.getLogoUrl(context) != null
        ? (math.min(
                    (pageWidth - 2 * ServerCardSizes.pageSide) *
                        ServerCardSizes.logoHeightRatio,
                    ServerCardSizes.logoMaxHeight,
                  ) +
                  2 * ServerCardSizes.logoPad) *
              t
        : 0.0;

    final column = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(height: logoRoom),
        if (stale != null) ServerCardStale(at: stale, spi: srv.spi, openness: t),
        ServerCardTitle(
          srv: srv,
          openness: t,
          readings: readings,
          stale: stale,
          selected: selected,
          highlighted: highlighted,
          heroName: !opensInPlace,
          bmcPower: bmcPower,
          bmcPowering: bmcPowering,
          onBmcPowerOn: onBmcPowerOn,
        ),
        if (notice != null)
          ServerCardNotice(
            notice: notice,
            openness: t,
            form: hasContent ? ServerNoticeForm.card : ServerNoticeForm.page,
          ),
        if (readings != null)
          _body(
            context,
            readings,
            focus: focus,
            stale: stale != null,
            staleAt: stale,
            twoColumns: twoColumns,
            arrival: arrival,
            fold: fold,
          ),
      ],
    );

    final reserved = asideAtEnd * t;
    final gutter = hasContent
        ? ServerCardSizes.contentGutter(pageWidth) * t
        : 0.0;

    return Padding(
      padding:
          EdgeInsets.lerp(
            const EdgeInsets.all(ServerCardSizes.pad),
            ServerCardSizes.openInset,
            t,
          )! +
          EdgeInsets.only(left: gutter, right: reserved + gutter),
      child: column,
    );
  }

  Widget _body(
    BuildContext context,
    ServerCardReadings readings, {
    required ServerMetric? focus,
    required bool stale,
    DateTime? staleAt,
    required bool twoColumns,
    required Animation<double> arrival,
    required Animation<double> fold,
  }) {
    final t = openness;
    final duration = context.motion(kServerCardArrive);
    final others = [
      for (final m in readings.all)
        if (m.kind != focus?.kind) m,
    ];
    final triMetrics = _triMetrics(readings, focus?.kind);
    final unfolded = expanded || fold.value > 0;
    final rows = _rows(context, readings, focus: focus, unfolded: unfolded);
    final over = readings.all.firstWhereOrNull((m) => m.over);
    final foot = over == null ? null : ServerCardFoot(over: over);
    final foldable = focus != null && others.isNotEmpty;
    final atUnfolded = expanded ? fold.value >= 1 : fold.value > 0;
    final unseenFolded = others.length;
    final unseenUnfolded =
        others.length -
        readings.shown.where((m) => m.kind != focus?.kind).length;
    final sweep = (focus == null ? 0 : 1) + rows.length + (foot == null ? 0 : 1);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (focus != null)
          ServerCardArriving(
            clock: arrival,
            duration: duration,
            of: sweep,
            children: [
              Padding(
                padding: EdgeInsets.only(
                  top: lerpDouble(ServerCardSizes.gap, 0, t)!,
                ),
                child: ServerCardFocus(
                  metric: focus,
                  others: others,
                  name: srv.spi.name,
                  openness: t,
                  stale: stale,
                  staleAt: staleAt,
                  twoColumns: twoColumns,
                  selected: selected,
                  onTap: onTap,
                  onPromote: onPromote,
                  heroId: opensInPlace ? null : srv.spi.id,
                  chartAnchor: chartAnchor,
                  hideChart: hideChart,
                ),
              ),
            ],
          ),
        SizeTransition(
          alignment: Alignment.topCenter,
          sizeFactor: unfolded
              ? fold.drive(Tween(begin: t, end: 1))
              : kAlwaysCompleteAnimation,
          child: ServerCardArriving(
            clock: arrival,
            duration: duration,
            from: focus == null ? 0 : 1,
            of: sweep,
            children: rows,
          ),
        ),
        if ((triMetrics.isNotEmpty || foldable) && t < 1)
          ServerCardReveal(
            shown: 1 - t,
            child: Padding(
              padding: EdgeInsets.only(top: triMetrics.isNotEmpty ? 7 : 5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: triMetrics.isNotEmpty
                        ? AnimatedBuilder(
                            animation: fold,
                            builder: (_, child) {
                              if (fold.value >= 1) {
                                return const SizedBox.shrink();
                              }
                              final shown = (1 - fold.value).clamp(0.0, 1.0);
                              return ClipRect(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  heightFactor: shown,
                                  child: Opacity(opacity: shown, child: child),
                                ),
                              );
                            },
                            child: _TriStrip(
                              metrics: triMetrics,
                              stale: stale,
                              highlighted: highlighted,
                              onTapMetric: (kind) => selected == null
                                  ? onPromote(kind)
                                  : onTap(),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                  if (foldable)
                    ServerCardFold(
                      unseenFolded: unseenFolded,
                      unseenUnfolded: unseenUnfolded,
                      atUnfolded: atUnfolded,
                      fold: fold,
                      expanded: expanded,
                      openness: t,
                      onTap: selected == null ? onToggleExpanded : onTap,
                    ),
                ],
              ),
            ),
          ),
        if (foot != null && t < 1)
          ServerCardReveal(
            shown: 1 - t,
            child: Padding(
              padding: const EdgeInsets.only(top: 5),
              child: _compactAlertTag(over!),
            ),
          ),
      ],
    );
  }

  Widget _compactAlertTag(ServerMetric over) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: const BoxDecoration(
            color: StatePalette.warn,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            '${over.label} ${over.value}',
            style: const TextStyle(
              fontSize: 11,
              height: 1.2,
              fontWeight: FontWeight.w500,
              color: StatePalette.warn,
              fontFeatures: kTabularFigures,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  List<ServerMetric> _triMetrics(
    ServerCardReadings readings,
    ServerMetricKind? focusKind,
  ) {
    final priority = [
      ServerMetricKind.cpu,
      ServerMetricKind.mem,
      ServerMetricKind.disk,
      ServerMetricKind.netSpeed,
      ServerMetricKind.temp,
    ];
    final out = <ServerMetric>[];
    for (final k in priority) {
      if (k == focusKind) continue;
      final m = readings.all.firstWhereOrNull((e) => e.kind == k);
      if (m != null) out.add(m);
      if (out.length == 3) return out;
    }
    for (final m in readings.shown) {
      if (m.kind == focusKind || out.any((e) => e.kind == m.kind)) continue;
      out.add(m);
      if (out.length == 3) break;
    }
    return out;
  }

  List<Widget> _rows(
    BuildContext context,
    ServerCardReadings readings, {
    required ServerMetric? focus,
    required bool unfolded,
  }) {
    final t = openness;
    final resting = unfolded
        ? [
            for (final m in readings.shown)
              if (m.kind != focus?.kind) m,
          ]
        : const <ServerMetric>[];
    final onCard = {for (final m in resting) m.kind};
    final rows = t > 0 ? readings.all : resting;
    if (rows.isEmpty) return const [];

    return [
      SizedBox(
        height: lerpDouble(unfolded ? ServerCardSizes.gap : 0, 7, t),
      ),
      if (unfolded && t < 1)
        ServerCardReveal(
          shown: 1 - t,
          child: Padding(
            padding: const EdgeInsets.only(bottom: ServerCardSizes.gap),
            child: Divider(
              height: Hairline.thickness,
              thickness: Hairline.thickness,
              color: Hairline.color(context),
            ),
          ),
        ),
      ..._spaced(rows, onCard, focus: focus),
    ];
  }

  List<Widget> _spaced(
    List<ServerMetric> rows,
    Set<ServerMetricKind> onCard, {
    required ServerMetric? focus,
  }) {
    final t = openness;
    final gap = SizedBox(height: lerpDouble(ServerCardSizes.rowGap, 0, t));
    final out = <Widget>[];
    var cardRowAbove = false;
    for (final m in rows) {
      if (onCard.contains(m.kind)) {
        if (cardRowAbove) out.add(gap);
        out.add(_row(m));
        cardRowAbove = true;
        continue;
      }
      final row = _row(m, promoted: m.kind == focus?.kind);
      out.add(
        ServerCardReveal(
          shown: t,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: cardRowAbove ? [gap, row] : [row, gap],
          ),
        ),
      );
    }
    return out;
  }

  Widget _row(ServerMetric m, {bool promoted = false}) {
    return MetricRow(
      icon: m.icon,
      label: m.label,
      color: ChartPalette.accent,
      value: m.value,
      note: m.note,
      percent: m.percent,
      over: m.over,
      selected: promoted,
      openness: openness,
      barMax: pageWidth,
      onTap: selected == null ? () => onPromote(m.kind) : onTap,
    );
  }
}

class _TriStrip extends StatelessWidget {
  const _TriStrip({
    required this.metrics,
    required this.stale,
    required this.highlighted,
    required this.onTapMetric,
  });

  final List<ServerMetric> metrics;
  final bool stale;
  final bool highlighted;
  final ValueChanged<ServerMetricKind> onTapMetric;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final cellBg = highlighted
        ? scheme.onSecondaryContainer.withValues(alpha: 0.09)
        : scheme.surfaceContainer;

    return Row(
      children: [
        for (final (i, m) in metrics.indexed) ...[
          if (i > 0) const SizedBox(width: 4),
          Expanded(
            flex: m.percent == null ? 13 : 10,
            child: InkWell(
              borderRadius: BorderRadius.circular(7),
              onTap: () => onTapMetric(m.kind),
              child: Container(
                padding: const EdgeInsets.fromLTRB(7, 5, 7, 5),
                decoration: BoxDecoration(
                  color: cellBg,
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            shortMetricName(m.label),
                            style: TextStyle(
                              fontSize: 9.5,
                              height: 1,
                              fontWeight: FontWeight.w600,
                              color: scheme.outline,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 3),
                        Flexible(
                          flex: 2,
                          fit: FlexFit.tight,
                          child: Text(
                            m.value,
                            textAlign: TextAlign.end,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1,
                              fontWeight: FontWeight.w600,
                              color: m.over ? StatePalette.warn : null,
                              fontFeatures: kTabularFigures,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    if (m.percent case final pct?)
                      MiniProgressBar(
                        value: pct,
                        height: 3,
                        over: m.over,
                        stale: stale,
                      )
                    else
                      Container(
                        height: 3,
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
