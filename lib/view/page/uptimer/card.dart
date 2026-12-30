import 'dart:async';
import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart'
    show
        BoxHitTestResult,
        ContainerBoxParentData,
        ContainerRenderObjectMixin,
        RenderObjectVisitor;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/uptimer/uptimer.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/provider/uptimer/uptimer.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/page/uptimer/common.dart';
import 'package:server_box/view/widget/status/density.dart';
import 'package:server_box/view/widget/status/element_flight.dart';
import 'package:server_box/view/widget/status/sizes.dart';
import 'package:server_box/view/widget/status/status_shell.dart';

/// Status-tab card for an Uptimer monitor, matching [ServerCard] and [BmcCard]
/// across all three density modes (`cards`, `rows`, `grid`).
final class UptimerCard extends ConsumerWidget {
  final UptimerMonitorCard monitor;
  final ServerListDensity density;
  final RowCardPosition rowPosition;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool? selected;
  final bool highlighted;
  final FlightAnchorBinding? stripAnchor;
  final bool hideStrip;
  final bool opensInPlace;

  const UptimerCard({
    super.key,
    required this.monitor,
    required this.density,
    this.rowPosition = RowCardPosition.single,
    required this.onTap,
    this.onLongPress,
    this.selected,
    this.highlighted = false,
    this.stripAnchor,
    this.hideStrip = false,
    this.opensInPlace = false,
  });

  static ({int count, double height, double gap, double radius}) stripSpecFor(
    ServerListDensity density,
  ) => switch (density) {
    ServerListDensity.rows => (count: 24, height: 9, gap: 2, radius: 1.5),
    ServerListDensity.grid => (count: 14, height: 6, gap: 1.5, radius: 1.5),
    ServerListDensity.cards || ServerListDensity.auto => (
      count: 28,
      height: 16,
      gap: 2,
      radius: 2,
    ),
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final busy = ref.watch(
      uptimerProvider.select(
        (s) => s.busyIds.contains(monitor.id) || s.isLoading,
      ),
    );
    final incidents = ref.watch(
      uptimerProvider.select((s) => s.incidentsFor(monitor.id)),
    );
    final maintenance = ref.watch(
      uptimerProvider.select((s) => s.activeMaintenanceFor(monitor.id)),
    );

    final body = switch (density) {
      ServerListDensity.rows => _buildRow(context, ref, busy: busy),
      ServerListDensity.grid => _buildGridTile(context, ref, busy: busy),
      ServerListDensity.cards || ServerListDensity.auto => _buildCard(
        context,
        ref,
        busy: busy,
        incidents: incidents,
        maintenance: maintenance,
      ),
    };
    final accent = switch (monitor.status) {
      UptimerMonitorStatus.down => StatePalette.failed,
      UptimerMonitorStatus.maintenance => StatePalette.warn,
      _ when incidents.isNotEmpty => StatePalette.failed,
      _ => null,
    };
    return StatusDensityCard(
      density: density,
      rowPosition: rowPosition,
      highlighted: highlighted,
      leftAccentColor: accent,
      onTap: onTap,
      onLongPress: onLongPress,
      child: body,
    );
  }

  Color get _dotColor => uptimerStatusColor(monitor.status);

  Color _headerRightColor(ColorScheme scheme) => switch (monitor.status) {
    UptimerMonitorStatus.down => StatePalette.failed,
    UptimerMonitorStatus.maintenance => StatePalette.warn,
    UptimerMonitorStatus.paused || UptimerMonitorStatus.unknown => Colors.grey,
    UptimerMonitorStatus.up => scheme.onSurfaceVariant,
  };

  Widget _buildMark() => StatusMark(
    icon: Icon(uptimerTypeIcon(monitor.type), size: 16),
    dotColor: _dotColor,
    highlighted: highlighted,
  );

  Widget _buildAction(
    BuildContext context,
    WidgetRef ref, {
    required bool busy,
  }) {
    final Widget child = busy
        ? const SizedBox.square(dimension: 19, child: SizedLoading(19, padding: 2))
        : const Icon(Icons.refresh, size: 19, color: Colors.grey);
    return StatusCardActionSlot(
      onPressed: busy
          ? null
          : () => unawaited(
              ref.read(uptimerProvider.notifier).refresh(force: true),
            ),
      semanticLabel: libL10n.refresh,
      selected: selected,
      child: child,
    );
  }

  Widget _buildStrip(ServerListDensity density) {
    final spec = stripSpecFor(density);
    final strip = UptimerHeartbeatStrip(
      heartbeats: monitor.heartbeats,
      count: spec.count,
      height: spec.height,
      gap: spec.gap,
      radius: spec.radius,
    );
    return IgnorePointer(
      ignoring: hideStrip,
      child: Opacity(
        opacity: hideStrip ? 0 : 1,
        child: FlightAnchor(
          binding: stripAnchor,
          child: UptimerStripHero(
            monitorId: monitor.id,
            enabled: !opensInPlace,
            child: strip,
          ),
        ),
      ),
    );
  }

  Widget _buildCard(
    BuildContext context,
    WidgetRef ref, {
    required bool busy,
    required List<UptimerIncident> incidents,
    required List<UptimerMaintenanceWindow> maintenance,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final metaLeft = _metaLeftText();
    final metaRight = _metaRightText();
    final alertBanner = _buildAlertBanner(incidents, maintenance);
    final isDown = monitor.status == UptimerMonitorStatus.down;
    final pctText = monitor.uptime30d.uptimePct != null
        ? formatUptimePct(monitor.uptime30d.uptimePct)
        : uptimerStatusText(monitor.status);
    final wellBg = highlighted
        ? scheme.onSecondaryContainer.withValues(alpha: 0.09)
        : scheme.surfaceContainer;

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(11, 9, 11, 9),
          decoration: BoxDecoration(
            color: wellBg,
            borderRadius: kStatusCompactRadius,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              _UptimerHeadlineRow(
                gap: 7,
                metaMaxFraction: 0.42,
                pct: Text(
                  pctText,
                  style: TextStyle(
                    fontSize: 20,
                    height: 1,
                    fontWeight: FontWeight.w600,
                    color: isDown ? StatePalette.failed : null,
                    fontFeatures: kTabularFigures,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                status: monitor.uptime30d.uptimePct != null
                    ? Text(
                        uptimerStatusText(monitor.status),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: _dotColor,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      )
                    : null,
                meta: metaRight != null
                    ? Text(
                        metaRight,
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.outline,
                          fontFeatures: kTabularFigures,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      )
                    : null,
              ),
              const SizedBox(height: 8),
              _buildStrip(ServerListDensity.cards),
            ],
          ),
        ),
        if (alertBanner != null) ...[
          const SizedBox(height: 7),
          alertBanner,
        ],
      ],
    );

    return StatusCardShell(
      name: monitor.name,
      subtitle: metaLeft,
      subtitleColor: isDown ? StatePalette.failed : null,
      mark: _buildMark(),
      dotColor: _dotColor,
      selected: selected,
      rightMaxWidthFraction: 0.42,
      rightStyle: TextStyle(
        fontSize: 11,
        height: 1.2,
        fontWeight: isDown ? FontWeight.w600 : FontWeight.w400,
        color: _headerRightColor(scheme),
        fontFeatures: kTabularFigures,
      ),
      action: _buildAction(context, ref, busy: busy),
      body: body,
    );
  }

  String _metaLeftText() {
    if (monitor.type == UptimerMonitorType.heartbeat) {
      final ping = formatRelativeUnix(monitor.lastPingAt);
      return '${monitor.type.shortLabel} · $ping';
    }
    final addr = monitor.displayAddr;
    if (addr == monitor.type.shortLabel) {
      return '${monitor.type.shortLabel} · ${formatRelativeUnix(monitor.lastCheckedAt)}';
    }
    return '${monitor.type.shortLabel} · $addr';
  }

  String? _metaRightText() {
    if (monitor.lastLatencyMs case final ms?) return formatLatencyMs(ms);
    if (monitor.uptime30d.uptimePct case final pct?
        when monitor.status != UptimerMonitorStatus.up) {
      return formatUptimePct(pct);
    }
    return null;
  }

  Widget? _buildAlertBanner(
    List<UptimerIncident> incidents,
    List<UptimerMaintenanceWindow> maintenance,
  ) {
    final (IconData icon, Color tone, String title)? alert =
        incidents.isNotEmpty
        ? (Icons.error_outline, StatePalette.failed, incidents.first.title)
        : maintenance.isNotEmpty
        ? (Icons.build_outlined, StatePalette.warn, maintenance.first.title)
        : null;
    if (alert == null) return null;

    return StatusNoticeBanner(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      color: alert.$2.withValues(alpha: 0.11),
      child: Row(
        children: [
          Icon(alert.$1, size: 14, color: alert.$2),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              alert.$3,
              style: TextStyle(
                fontSize: 11,
                height: 1.25,
                fontWeight: FontWeight.w500,
                color: alert.$2,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRow(
    BuildContext context,
    WidgetRef ref, {
    required bool busy,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final uptimeStr = monitor.uptime30d.uptimePct != null
        ? formatUptimePct(monitor.uptime30d.uptimePct)
        : '—';
    final detailStr = monitor.lastLatencyMs != null
        ? formatLatencyMs(monitor.lastLatencyMs)
        : monitor.type.shortLabel;

    return StatusRowShell(
      name: monitor.name,
      subtitle: monitor.type.shortLabel,
      leadingIcon: Icon(
        uptimerTypeIcon(monitor.type),
        size: 15,
        color: scheme.onSurfaceVariant,
      ),
      dotColor: _dotColor,
      rowPosition: rowPosition,
      selected: selected,
      rightWord: uptimerStatusText(monitor.status),
      rightColor: _headerRightColor(scheme),
      narrowBottom: _buildStrip(ServerListDensity.rows),
      middleBuilder: (wide) => Row(
        children: [
          Expanded(child: _buildStrip(ServerListDensity.rows)),
          const SizedBox(width: 11),
          SizedBox(
            width: 56,
            child: Text(
              uptimeStr,
              textAlign: TextAlign.end,
              style: const TextStyle(
                fontSize: 11.5,
                height: 1,
                fontWeight: FontWeight.w600,
                fontFeatures: kTabularFigures,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      extraWideColumnsBuilder: (wide) {
        final cols = ServerCardSizes.rowLayout(wide);
        return [
          if (cols.showNet) ...[
            const SizedBox(width: 11),
            SizedBox(
              width: cols.netWidth,
              child: Text(
                detailStr,
                textAlign: TextAlign.end,
                style: TextStyle(
                  fontSize: 11,
                  height: 1,
                  color: scheme.onSurfaceVariant,
                  fontFeatures: kTabularFigures,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ];
      },
      action: _buildAction(context, ref, busy: busy),
    );
  }

  Widget _buildGridTile(
    BuildContext context,
    WidgetRef ref, {
    required bool busy,
  }) {
    final isDown = monitor.status == UptimerMonitorStatus.down;
    final isMaint = monitor.status == UptimerMonitorStatus.maintenance;
    final hasTelemetry =
        monitor.uptime30d.uptimePct != null ||
        monitor.lastLatencyMs != null ||
        monitor.heartbeats.isNotEmpty;
    final collapsed = !hasTelemetry;
    final isUp = monitor.status == UptimerMonitorStatus.up;
    final pct = monitor.uptime30d.uptimePct;
    // The state now leads whenever it is not up: a paused monitor's 99% is
    // history, not what it is doing.
    final mainVal = isUp && pct != null
        ? formatUptimePct(pct)
        : uptimerStatusText(monitor.status);
    final latency = monitor.lastLatencyMs != null
        ? formatLatencyMs(monitor.lastLatencyMs)
        : null;
    final history = isUp || pct == null ? null : formatUptimePct(pct);

    return StatusGridTileShell(
      selected: selected,
      compact: collapsed,
      action: collapsed ? _buildAction(context, ref, busy: busy) : null,
      dotColor: _dotColor,
      borderColor: isDown
          ? StatePalette.failed.withValues(alpha: 0.45)
          : isMaint
          ? StatePalette.warn.withValues(alpha: 0.45)
          : null,
      title: StatusGridTileShell.defaultTitle(monitor.name),
      tagText: monitor.type.shortLabel,
      valueText: mainVal,
      valueColor: isDown
          ? StatePalette.failed
          : isMaint
          ? StatePalette.warn
          : null,
      valueCompact: !isUp || pct == null,
      rightNote: latency ?? history,
      bottom: _buildStrip(ServerListDensity.grid),
    );
  }
}

/// Lays out `[pct]`, optional `[status]`, and optional right-aligned `[meta]`
/// on a shared alphabetic baseline so `[pct]` keeps priority, `[meta]` is
/// capped at [metaMaxFraction] when `constraints.maxWidth` is finite, and
/// `[status]` fills the remaining width and truncates cleanly without
/// overflowing.
class _UptimerHeadlineRow extends MultiChildRenderObjectWidget {
  _UptimerHeadlineRow({
    required this.gap,
    required this.metaMaxFraction,
    required Widget pct,
    Widget? status,
    Widget? meta,
  }) : assert(gap >= 0),
       assert(metaMaxFraction >= 0 && metaMaxFraction <= 1),
       hasStatus = status != null,
       hasMeta = meta != null,
       super(
         children: [
           KeyedSubtree(key: const ValueKey('pct'), child: pct),
           if (status != null)
             KeyedSubtree(key: const ValueKey('status'), child: status),
           if (meta != null)
             KeyedSubtree(key: const ValueKey('meta'), child: meta),
         ],
       );

  final double gap;
  final double metaMaxFraction;
  final bool hasStatus;
  final bool hasMeta;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderUptimerHeadlineRow(
        gap,
        metaMaxFraction,
        hasStatus,
        hasMeta,
        Directionality.of(context),
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderUptimerHeadlineRow renderObject,
  ) {
    renderObject
      ..gap = gap
      ..metaMaxFraction = metaMaxFraction
      ..hasStatus = hasStatus
      ..hasMeta = hasMeta
      ..textDirection = Directionality.of(context);
  }
}

class _UptimerHeadlineParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderUptimerHeadlineRow extends RenderBox
    with ContainerRenderObjectMixin<RenderBox, _UptimerHeadlineParentData> {
  _RenderUptimerHeadlineRow(
    this._gap,
    this._metaMaxFraction,
    this._hasStatus,
    this._hasMeta,
    this._textDirection,
  );

  double _gap;
  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  double _metaMaxFraction;
  set metaMaxFraction(double value) {
    if (_metaMaxFraction == value) return;
    _metaMaxFraction = value;
    markNeedsLayout();
  }

  bool _hasStatus;
  set hasStatus(bool value) {
    if (_hasStatus == value) return;
    _hasStatus = value;
    markNeedsLayout();
  }

  bool _hasMeta;
  set hasMeta(bool value) {
    if (_hasMeta == value) return;
    _hasMeta = value;
    markNeedsLayout();
  }

  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (_textDirection == value) return;
    _textDirection = value;
    markNeedsLayout();
  }

  bool _statusVisible = false;
  bool _hasBaseline = false;
  double _ascent = 0;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _UptimerHeadlineParentData) {
      child.parentData = _UptimerHeadlineParentData();
    }
  }

  (RenderBox?, RenderBox?, RenderBox?) _slots() {
    final pct = firstChild;
    final second = pct != null ? childAfter(pct) : null;
    final status = _hasStatus ? second : null;
    final meta = _hasMeta
        ? (_hasStatus && second != null ? childAfter(second) : second)
        : null;
    return (pct, status, meta);
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final (pct, status, meta) = _slots();
    final parts = [
      if (pct != null) pct.getMinIntrinsicWidth(height),
      if (status != null) status.getMinIntrinsicWidth(height),
      if (meta != null) meta.getMinIntrinsicWidth(height),
    ];
    if (parts.isEmpty) return 0;
    return parts.reduce((a, b) => a + b) + _gap * (parts.length - 1);
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final (pct, status, meta) = _slots();
    final parts = [
      if (pct != null) pct.getMaxIntrinsicWidth(height),
      if (status != null) status.getMaxIntrinsicWidth(height),
      if (meta != null) meta.getMaxIntrinsicWidth(height),
    ];
    if (parts.isEmpty) return 0;
    return parts.reduce((a, b) => a + b) + _gap * (parts.length - 1);
  }

  @override
  double computeMinIntrinsicHeight(double width) =>
      _intrinsicHeight(width, (child, w) => child.getMinIntrinsicHeight(w));

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _intrinsicHeight(width, (child, w) => child.getMaxIntrinsicHeight(w));

  double _intrinsicHeight(
    double width,
    double Function(RenderBox child, double w) heightOf,
  ) {
    final (pct, status, meta) = _slots();
    if (pct == null) return 0;
    final finite = width.isFinite;
    final metaMax = meta?.getMaxIntrinsicWidth(double.infinity) ?? 0.0;
    final metaW = meta == null
        ? 0.0
        : (finite ? math.min(width * _metaMaxFraction, metaMax) : metaMax);
    final metaReserve = meta == null
        ? 0.0
        : (finite ? math.min(width, metaW + _gap) : metaW + _gap);
    final leftAvail = finite ? math.max(0.0, width - metaReserve) : double.infinity;
    final pctMax = pct.getMaxIntrinsicWidth(double.infinity);
    final pctW = finite ? math.min(leftAvail, pctMax) : pctMax;
    final statusAvail = status == null
        ? 0.0
        : (finite ? math.max(0.0, leftAvail - pctW - _gap) : double.infinity);

    var h = heightOf(pct, leftAvail);
    if (status != null && (!finite || statusAvail > 0)) {
      h = math.max(h, heightOf(status, statusAvail));
    }
    if (meta != null) {
      h = math.max(h, heightOf(meta, finite ? width * _metaMaxFraction : double.infinity));
    }
    return h;
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) {
    if (!_hasBaseline) return null;
    if (baseline == TextBaseline.alphabetic) return _ascent;
    final pct = firstChild;
    if (pct == null) return null;
    final childBase = pct.getDistanceToBaseline(baseline);
    if (childBase == null) return null;
    return (pct.parentData! as _UptimerHeadlineParentData).offset.dy + childBase;
  }

  ({
    Size size,
    double ascent,
    bool statusVisible,
    double pctBase,
    double statusBase,
    double metaBase,
    Size pctSize,
    Size statusSize,
    Size metaSize,
  })
  _computeMetrics(
    BoxConstraints constraints, {
    required bool dry,
  }) {
    final (pct, status, meta) = _slots();
    if (pct == null) {
      return (
        size: constraints.smallest,
        ascent: 0,
        statusVisible: false,
        pctBase: 0,
        statusBase: 0,
        metaBase: 0,
        pctSize: Size.zero,
        statusSize: Size.zero,
        metaSize: Size.zero,
      );
    }

    Size measure(RenderBox child, BoxConstraints c) {
      if (dry) return child.getDryLayout(c);
      child.layout(c, parentUsesSize: true);
      return child.size;
    }

    double baseOf(RenderBox child, BoxConstraints c, Size s) {
      final b = dry
          ? child.getDryBaseline(c, TextBaseline.alphabetic)
          : child.getDistanceToBaseline(TextBaseline.alphabetic);
      return b ?? s.height;
    }

    final maxW = constraints.maxWidth;
    final finite = maxW.isFinite;
    final childMaxH = constraints.maxHeight;

    var metaSize = Size.zero;
    var metaBase = 0.0;
    var metaReserve = 0.0;
    if (meta != null) {
      final metaCons = BoxConstraints(
        maxWidth: finite ? maxW * _metaMaxFraction : double.infinity,
        maxHeight: childMaxH,
      );
      metaSize = measure(meta, metaCons);
      metaBase = baseOf(meta, metaCons, metaSize);
      metaReserve = finite
          ? math.min(maxW, metaSize.width + _gap)
          : metaSize.width + _gap;
    }

    final leftAvail = finite
        ? math.max(0.0, maxW - metaReserve)
        : double.infinity;
    final pctCons = BoxConstraints(maxWidth: leftAvail, maxHeight: childMaxH);
    final pctSize = measure(pct, pctCons);
    final pctBase = baseOf(pct, pctCons, pctSize);

    final statusAvail = status == null
        ? 0.0
        : (finite
              ? math.max(0.0, leftAvail - pctSize.width - _gap)
              : double.infinity);
    final statusVisible = status != null && statusAvail > 0;
    var statusSize = Size.zero;
    var statusBase = 0.0;
    if (status != null) {
      final statusCons = BoxConstraints(
        maxWidth: statusAvail,
        maxHeight: childMaxH,
      );
      statusSize = measure(status, statusCons);
      if (statusVisible) statusBase = baseOf(status, statusCons, statusSize);
    }

    final ascent = math.max(pctBase, math.max(statusBase, metaBase));
    final descent = math.max(
      pctSize.height - pctBase,
      math.max(
        statusVisible ? statusSize.height - statusBase : 0.0,
        meta != null ? metaSize.height - metaBase : 0.0,
      ),
    );
    final naturalW =
        pctSize.width +
        (statusVisible ? _gap + statusSize.width : 0) +
        (meta != null ? _gap + metaSize.width : 0);
    return (
      size: constraints.constrain(
        Size(finite ? maxW : naturalW, ascent + descent),
      ),
      ascent: ascent,
      statusVisible: statusVisible,
      pctBase: pctBase,
      statusBase: statusBase,
      metaBase: metaBase,
      pctSize: pctSize,
      statusSize: statusSize,
      metaSize: metaSize,
    );
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _computeMetrics(constraints, dry: true).size;

  @override
  void performLayout() {
    final (pct, status, meta) = _slots();
    final prevStatusVisible = _statusVisible;
    final m = _computeMetrics(constraints, dry: false);
    _statusVisible = m.statusVisible;
    _hasBaseline = pct != null;
    _ascent = m.ascent;
    size = m.size;
    if (prevStatusVisible != _statusVisible) markNeedsSemanticsUpdate();
    if (pct == null) return;

    final isRtl = _textDirection == TextDirection.rtl;
    (pct.parentData! as _UptimerHeadlineParentData).offset = Offset(
      isRtl ? size.width - m.pctSize.width : 0,
      _ascent - m.pctBase,
    );
    if (status != null) {
      (status.parentData! as _UptimerHeadlineParentData).offset = _statusVisible
          ? Offset(
              isRtl
                  ? size.width - m.pctSize.width - _gap - m.statusSize.width
                  : m.pctSize.width + _gap,
              _ascent - m.statusBase,
            )
          : Offset.zero;
    }
    if (meta != null) {
      (meta.parentData! as _UptimerHeadlineParentData).offset = Offset(
        isRtl ? 0 : size.width - m.metaSize.width,
        _ascent - m.metaBase,
      );
    }
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    final (pct, status, meta) = _slots();
    if (pct != null) visitor(pct);
    if (_statusVisible && status != null) visitor(status);
    if (meta != null) visitor(meta);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final (pct, status, meta) = _slots();
    if (pct != null) {
      context.paintChild(
        pct,
        (pct.parentData! as _UptimerHeadlineParentData).offset + offset,
      );
    }
    if (_statusVisible && status != null) {
      context.paintChild(
        status,
        (status.parentData! as _UptimerHeadlineParentData).offset + offset,
      );
    }
    if (meta != null) {
      context.paintChild(
        meta,
        (meta.parentData! as _UptimerHeadlineParentData).offset + offset,
      );
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final (pct, status, meta) = _slots();
    for (final child in [?meta, if (_statusVisible) ?status, ?pct]) {
      final parentData = child.parentData! as _UptimerHeadlineParentData;
      final hit = result.addWithPaintOffset(
        offset: parentData.offset,
        position: position,
        hitTest: (res, transformed) => child.hitTest(res, position: transformed),
      );
      if (hit) return true;
    }
    return false;
  }
}
