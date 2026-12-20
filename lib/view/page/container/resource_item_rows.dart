import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/app/menu/container.dart';
import 'package:server_box/data/model/container/ps.dart';
import 'package:server_box/view/page/container/resource_common.dart';
import 'package:server_box/view/page/container/resource_metrics.dart';

/// The column widths the header and every row share.
///
/// Sharing them is the whole point: this is a table rather than a list of
/// cards so that a column of percentages can be read straight down without
/// reading any of the names beside them.
const _kColCpu = 84.0;
const _kColMem = 84.0;
const _kColNet = 104.0;
const _kColDisk = 104.0;
const _kColUptime = 88.0;

/// Below this the fixed columns leave the name nothing to live in, and the
/// table gives way to one stacked row per container.
const kContainerTableWideWidth = 780.0;

Widget containerTableLine({
  required Widget name,
  required Widget cpu,
  required Widget mem,
  required Widget net,
  required Widget disk,
  required Widget uptime,
  required Widget menu,
}) {
  return Row(
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      Expanded(child: name),
      const SizedBox(width: containerColGap),
      SizedBox(width: _kColCpu, child: cpu),
      const SizedBox(width: containerColGap),
      SizedBox(width: _kColMem, child: mem),
      const SizedBox(width: containerColGap),
      SizedBox(width: _kColNet, child: net),
      const SizedBox(width: containerColGap),
      SizedBox(width: _kColDisk, child: disk),
      const SizedBox(width: containerColGap),
      SizedBox(width: _kColUptime, child: uptime),
      const SizedBox(width: containerColGap),
      SizedBox(width: containerColMenu, child: menu),
    ],
  );
}

/// One container as a table line, its numbers under the header's columns.
class ContainerTableRow extends StatelessWidget {
  final ContainerPs item;
  final Widget trailing;

  const ContainerTableRow({
    required this.item,
    required this.trailing,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.theme.colorScheme;
    final id = item.id ?? item.name ?? 'unknown';
    final running = item.status.isRunning;
    final data = ContainerResourceData.from(item);
    final badge = containerStateBadge(item);

    return Padding(
      key: ValueKey('container-table-row-$id'),
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
      child: containerTableLine(
        name: LayoutBuilder(
          builder: (_, constraints) {
            final maxBadgeWidth = constraints.maxWidth.isFinite
                ? math.max(0.0, constraints.maxWidth * 0.42)
                : double.infinity;
            return Row(
              children: [
                StatusDot(running: running),
                const SizedBox(width: 9),
                Flexible(
                  flex: 2,
                  child: Text(
                    item.name ?? libL10n.unknown,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight: FontWeight.w500,
                      color: running ? null : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 9),
                if (item.portList.isEmpty)
                  Flexible(
                    flex: 3,
                    child: _ContainerIdentity(
                      key: ValueKey('container-identity-state-$id'),
                      item: item,
                      compact: false,
                    ),
                  )
                else
                  Expanded(
                    flex: 3,
                    child: _ContainerIdentity(
                      key: ValueKey('container-identity-state-$id'),
                      item: item,
                      compact: false,
                    ),
                  ),
                if (badge != null) ...[
                  const SizedBox(width: 9),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxBadgeWidth),
                    child: StateBadge(
                      key: ValueKey('container-state-badge-$id'),
                      label: badge,
                    ),
                  ),
                ],
              ],
            );
          },
        ),
        cpu: PercentCell(
          key: ValueKey('container-metric-$id-cpu'),
          percent: data.cpuPercent,
        ),
        mem: PercentCell(
          key: ValueKey('container-metric-$id-memory'),
          percent: data.memoryPercent,
        ),
        net: PairCell(
          key: ValueKey('container-metric-$id-network'),
          values: data.network,
        ),
        disk: PairCell(
          key: ValueKey('container-metric-$id-disk'),
          values: data.disk,
        ),
        uptime: Text(
          containerUptimeLabel(item),
          key: ValueKey('container-status-$id'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.end,
          style: TextStyle(
            fontSize: 12,
            color: scheme.onSurfaceVariant,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        menu: trailing,
      ),
    );
  }
}

/// The same container stacked, for a column too narrow for the table: the
/// four metrics become one line, and the actions a stopped one needs take the
/// place of the numbers it has none of.
class ContainerCompactRow extends StatelessWidget {
  final ContainerPs item;
  final Widget trailing;
  final ContainerQuickActionHandler? onQuickAction;

  const ContainerCompactRow({
    required this.item,
    required this.trailing,
    required this.onQuickAction,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = context.theme.colorScheme;
    final id = item.id ?? item.name ?? 'unknown';
    final running = item.status.isRunning;
    final metrics = running
        ? ContainerResourceData.from(item).compactLine()
        : null;

    // The menu button is 38pt tall against a 20pt name, so leaving it inside
    // the first line made the line 38 and pushed the name 9pt down — the row
    // then had 18 above its text and 9 below it. Keeping it in the outer row,
    // top-aligned, lets its own tap padding overlap the row's instead of
    // adding to it, and the column's padding is what spaces the text.
    return Row(
      key: ValueKey('container-row-$id'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(13, 9, 0, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    StatusDot(running: running),
                    UIs.width7,
                    Expanded(
                      child: Text(
                        item.name ?? libL10n.unknown,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w500,
                          color: running ? null : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                _ContainerIdentity(
                  key: ValueKey('container-identity-state-$id'),
                  item: item,
                  compact: true,
                ),
                if (metrics != null) ...[
                  const SizedBox(height: 3),
                  Text(
                    metrics,
                    key: ValueKey('container-metrics-line-$id'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ] else if (!running) ...[
                  const SizedBox(height: 5),
                  _ContainerQuickActions(
                    item: item,
                    onQuickAction: onQuickAction,
                    includeRemove: false,
                  ),
                ],
              ],
            ),
          ),
        ),
        UIs.width7,
        Padding(
          padding: const EdgeInsets.only(right: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                containerUptimeLabel(item),
                key: ValueKey('container-status-$id'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: UIs.text11Grey.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              trailing,
            ],
          ),
        ),
      ],
    );
  }
}

/// Image text that yields width so published ports stay visible on the right.
class _ContainerIdentity extends StatefulWidget {
  const _ContainerIdentity({
    super.key,
    required this.item,
    required this.compact,
  });

  final ContainerPs item;
  final bool compact;

  @override
  State<_ContainerIdentity> createState() => _ContainerIdentityState();
}

class _ContainerIdentityState extends State<_ContainerIdentity> {
  bool _expanded = false;

  @override
  void didUpdateWidget(covariant _ContainerIdentity oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_expanded && widget.item.portList.length <= 1) {
      _expanded = false;
    }
  }

  double _measureTextWidth(
    BuildContext context,
    String text,
    TextStyle style,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  double _measurePillWidth(BuildContext context, String label) {
    // Matches horizontal padding (6 * 2) + rounding slack (4).
    return _measureTextWidth(context, label, _portPillTextStyle) + 16.0;
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final id = item.id ?? item.name ?? 'unknown';
    final image = item.image ?? libL10n.unknown;
    final ports = item.portList;
    final expanded = _expanded && ports.length > 1;
    final imageStyle = containerMonoGrey(11);

    final imageText = Text(
      image,
      key: ValueKey('container-identity-$id'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: imageStyle,
    );

    if (ports.isEmpty) return imageText;

    return LayoutBuilder(
      builder: (context, constraints) {
        final hasToggle = ports.length > 1;
        final toggleLabel = '+${ports.length - 1}';
        final toggleWidth = hasToggle
            ? _measurePillWidth(context, toggleLabel) + 4.0
            : 0.0;
        final firstPortWidth = _measurePillWidth(context, ports.first);
        final desiredPortsWidth = firstPortWidth + toggleWidth;
        const minImageInline = 48.0;
        const inlineGap = 6.0;
        const minFirstPortInline = 36.0;

        var stackCollapsed = false;
        var maxPortsWidth = double.infinity;
        if (constraints.maxWidth.isFinite) {
          final imageWidth = _measureTextWidth(context, image, imageStyle);
          final minImageShare = math.max(
            minImageInline,
            constraints.maxWidth * (widget.compact ? 0.36 : 0.42),
          );
          final imageReserve = math.min(imageWidth, minImageShare);
          final availableForPorts = math.max(
            0.0,
            constraints.maxWidth - imageReserve - inlineGap,
          );
          final minNeededForPorts =
              math.min(firstPortWidth, minFirstPortInline) + toggleWidth;
          if (!expanded && availableForPorts < minNeededForPorts) {
            stackCollapsed = true;
          } else {
            maxPortsWidth = math.min(desiredPortsWidth, availableForPorts);
          }
        }

        Widget collapsedPills() => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: _ContainerPortPill(
                key: ValueKey('container-port-$id-0'),
                label: ports.first,
                onTap: () => _copyPort(ports.first),
              ),
            ),
            if (hasToggle) ...[
              const SizedBox(width: 4),
              _ContainerPortPill(
                key: ValueKey('container-ports-toggle-$id'),
                label: toggleLabel,
                accent: true,
                onTap: () => setState(() => _expanded = true),
              ),
            ],
          ],
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (stackCollapsed) ...[
              imageText,
              const SizedBox(height: 4),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _ContainerPortPill(
                    key: ValueKey('container-port-$id-0'),
                    label: ports.first,
                    onTap: () => _copyPort(ports.first),
                  ),
                  if (hasToggle)
                    _ContainerPortPill(
                      key: ValueKey('container-ports-toggle-$id'),
                      label: toggleLabel,
                      accent: true,
                      onTap: () => setState(() => _expanded = true),
                    ),
                ],
              ),
            ] else
              Row(
                children: [
                  Expanded(child: imageText),
                  if (!expanded) ...[
                    const SizedBox(width: inlineGap),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxPortsWidth),
                      child: collapsedPills(),
                    ),
                  ],
                ],
              ),
            if (expanded) ...[
              const SizedBox(height: 4),
              Wrap(
                spacing: 5,
                runSpacing: 4,
                children: [
                  for (var i = 0; i < ports.length; i++)
                    _ContainerPortPill(
                      key: ValueKey('container-port-$id-$i'),
                      label: ports[i],
                      onTap: () => _copyPort(ports[i]),
                    ),
                  _ContainerPortPill(
                    key: ValueKey('container-ports-toggle-$id'),
                    label: '−',
                    accent: true,
                    onTap: () => setState(() => _expanded = false),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }

  void _copyPort(String port) {
    Pfs.copy(port);
    Toast.success(libL10n.success);
  }
}

const _portPillTextStyle = TextStyle(
  fontFamily: 'monospace',
  fontSize: 10.5,
  fontWeight: FontWeight.w500,
  fontFeatures: [FontFeature.tabularFigures()],
);

class _ContainerPortPill extends StatelessWidget {
  const _ContainerPortPill({
    super.key,
    required this.label,
    required this.onTap,
    this.accent = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final scheme = context.theme.colorScheme;
    final radius = BorderRadius.circular(6);
    final bg = accent
        ? scheme.primary.withValues(alpha: context.isDark ? 0.16 : 0.10)
        : scheme.surfaceContainer;
    final border = accent
        ? BorderSide.none
        : BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.6));
    final fg = accent ? scheme.primary : scheme.onSurface;

    return Material(
      color: bg,
      shape: RoundedRectangleBorder(borderRadius: radius, side: border),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 24),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            child: Align(
              widthFactor: 1,
              alignment: Alignment.center,
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _portPillTextStyle.copyWith(color: fg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Start / Logs, offered where a stopped container's metrics would be.
///
/// Remove is left off: it is the one action here that cannot be undone, and
/// it would sit a chip's width from Start.
class _ContainerQuickActions extends StatelessWidget {
  final ContainerPs item;
  final ContainerQuickActionHandler? onQuickAction;
  final bool includeRemove;

  const _ContainerQuickActions({
    required this.item,
    required this.onQuickAction,
    required this.includeRemove,
  });

  @override
  Widget build(BuildContext context) {
    final handler = onQuickAction;
    if (handler == null) return UIs.placeholder;

    final scheme = context.theme.colorScheme;
    final offered = ContainerMenu.items(item.status);
    final actions = [
      if (offered.contains(ContainerMenu.start)) ContainerMenu.start,
      if (offered.contains(ContainerMenu.logs)) ContainerMenu.logs,
      if (includeRemove && offered.contains(ContainerMenu.rm)) ContainerMenu.rm,
    ];
    if (actions.isEmpty) return UIs.placeholder;

    return Wrap(
      spacing: 7,
      runSpacing: 7,
      children: [
        for (final action in actions)
          ActionChip(
            key: ValueKey(
              'container-quick-${action.name}-${item.id ?? item.name}',
            ),
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            avatar: Icon(
              action.icon,
              size: 15,
              color: action == ContainerMenu.rm ? scheme.error : null,
            ),
            label: Text(action.toStr),
            labelStyle: TextStyle(
              fontSize: 12,
              color: action == ContainerMenu.rm ? scheme.error : null,
            ),
            backgroundColor: action == ContainerMenu.start
                ? scheme.primaryContainer
                : null,
            side: action == ContainerMenu.start ? BorderSide.none : null,
            onPressed: () => handler(action, item),
          ),
      ],
    );
  }
}
