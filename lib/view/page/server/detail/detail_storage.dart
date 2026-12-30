import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/server/block_device.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/status/disk.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/widget/built_from.dart';
import 'package:server_box/view/widget/chart/mini_charts.dart';

/// High-density filesystem mount row with usage bar and live R/W throughput.
class DetailMountRow extends StatelessWidget {
  const DetailMountRow({
    super.key,
    required this.disk,
    required this.status,
    this.depth = 0,
  });

  final Disk disk;
  final ServerStatus status;
  final int depth;

  @override
  Widget build(BuildContext context) {
    final (read, write) = status.diskIO.getSpeed(disk.path);
    return BuiltFrom(
      [
        disk.mount,
        disk.path,
        disk.used,
        disk.size,
        disk.avail,
        disk.fsTyp,
        disk.usedPercent,
        read,
        write,
        depth,
      ],
      builder: (context) {
        final scheme = Theme.of(context).colorScheme;
        final pct = (disk.usedPercent / 100).clamp(0.0, 1.0);
        final critical = disk.usedPercent >= 88;
        final warn = disk.usedPercent >= 75;
        final barColor = critical
            ? StatePalette.failed
            : warn
            ? StatePalette.warn
            : ChartPalette.accent;
        final title = disk.mount.isEmpty ? disk.path : disk.mount;
        final metaParts = <String>[
          if (disk.fsTyp case final fs? when fs.isNotEmpty) fs,
          if (disk.mount.isNotEmpty && disk.path.isNotEmpty) disk.path,
        ];
        final metaStr = metaParts.isEmpty ? null : '(${metaParts.join(' · ')})';
        final cap = '(${disk.used.kb2Str}/${disk.size.kb2Str})';
        final io = read != null && write != null
            ? '${l10n.read} $read · ${l10n.write} $write'
            : null;
        final freeStr = disk.avail > BigInt.zero
            ? '${l10n.free} ${disk.avail.kb2Str}'
            : null;
        final indent = depth * 12.0;

        final inner = LayoutBuilder(
          builder: (_, cons) {
            final maxRight = cons.maxWidth.isFinite
                ? cons.maxWidth * 0.48
                : double.infinity;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: metaStr == null
                          ? Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            )
                          : Row(
                              children: [
                                ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: cons.maxWidth.isFinite
                                        ? cons.maxWidth * 0.40
                                        : double.infinity,
                                  ),
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Expanded(
                                  child: Text(
                                    metaStr,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: UIs.text11Grey.copyWith(
                                      fontFeatures: kTabularFigures,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                    ),
                    const SizedBox(width: 8),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxRight),
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: '${disk.usedPercent}%',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: critical
                                    ? StatePalette.failed
                                    : warn
                                    ? StatePalette.warn
                                    : scheme.onSurface,
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                            TextSpan(
                              text: ' $cap',
                              style: UIs.text11Grey.copyWith(
                                fontFeatures: kTabularFigures,
                              ),
                            ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                MiniProgressBar(
                  value: pct,
                  height: 3.5,
                  color: barColor,
                ),
                if (io != null || freeStr != null) ...[
                  const SizedBox(height: 5),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          io ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: UIs.text11Grey.copyWith(
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ),
                      if (freeStr != null) ...[
                        const SizedBox(width: 8),
                        Text(
                          freeStr,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: UIs.text11Grey.copyWith(
                            fontFeatures: kTabularFigures,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ],
            );
          },
        );

        return Container(
          margin: EdgeInsets.fromLTRB(16 + indent, 0, 16, 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: scheme.onSurface.withValues(alpha: 0.035),
            borderRadius: BorderRadius.circular(10),
          ),
          child: inner,
        );
      },
    );
  }
}

/// Compact 4-column block devices table (`DRIVE | MODEL | SIZE | TYPE`)
/// rendered inside the Storage card.
class DetailBlockDevicesTable extends StatelessWidget {
  const DetailBlockDevicesTable({
    super.key,
    required this.devices,
    required this.onTap,
  });

  final List<BlockDevice> devices;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    if (devices.isEmpty) return UIs.placeholder;
    final scheme = Theme.of(context).colorScheme;
    final hairline = scheme.outlineVariant.withValues(alpha: 0.22);
    final headStyle = TextStyle(
      fontSize: 10,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.2,
      color: scheme.outline,
    );
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
      child: LayoutBuilder(
        builder: (_, cons) {
          final showModel = cons.maxWidth >= 360.0 * scale.clamp(1.0, 1.5);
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
                      flex: 3,
                      child: Text(
                        l10n.drive,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: headStyle,
                      ),
                    ),
                    if (showModel) ...[
                      const SizedBox(width: 6),
                      Expanded(
                        flex: 5,
                        child: Text(
                          l10n.virtHwModel,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: headStyle,
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 3,
                      child: Text(
                        libL10n.size,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: headStyle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      flex: 3,
                      child: Text(
                        l10n.virtHwBus,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: headStyle,
                      ),
                    ),
                  ],
                ),
              ),
              for (final (i, d) in devices.indexed) ...[
                if (i > 0) Divider(height: 1, thickness: 0.5, color: hairline),
                InkWell(
                  onTap: onTap,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 7),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: Text(
                            d.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                        if (showModel) ...[
                          const SizedBox(width: 6),
                          Expanded(
                            flex: 5,
                            child: Text(
                              d.model?.trim().isNotEmpty == true
                                  ? d.model!.trim()
                                  : '--',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: UIs.text11Grey.copyWith(
                                color: scheme.onSurface.withValues(alpha: 0.8),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 6),
                        Expanded(
                          flex: 3,
                          child: Text(
                            d.size > 0 ? d.size.bytes2Str : '--',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.end,
                            style: UIs.text11Grey.copyWith(
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          flex: 3,
                          child: Align(
                            alignment: AlignmentDirectional.centerEnd,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.onSurface.withValues(alpha: 0.06),
                                borderRadius: BorderRadius.circular(5),
                              ),
                              child: Text(
                                (d.tran?.trim().isNotEmpty == true
                                        ? d.tran!.trim()
                                        : d.kind)
                                    .toUpperCase(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onSurfaceVariant,
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );
  }
}

/// A disk and what it is at, with the disks under it a step further in.
class ServerDetailDiskItem extends StatelessWidget {
  const ServerDetailDiskItem({
    super.key,
    required this.disk,
    required this.status,
    this.depth = 0,
  });

  final Disk disk;

  /// What each disk's read and write rates are looked up in.
  final ServerStatus status;

  /// How many disks this one is under.
  final int depth;

  @override
  Widget build(BuildContext context) {
    final items = <Widget>[];

    items.add(_row());

    // Flatten the subtree while preserving its depth for indentation.
    if (disk.children.isNotEmpty) {
      for (final childDisk in disk.children) {
        items.add(
          ServerDetailDiskItem(
            disk: childDisk,
            status: status,
            depth: depth + 1,
          ),
        );
      }
    }

    return Column(children: items);
  }

  Widget _row() {
    final (read, write) = status.diskIO.getSpeed(disk.path);
    final text = () {
      final use = '${l10n.used} ${disk.used.kb2Str} / ${disk.size.kb2Str}';
      if (read == null || write == null) return use;
      return '$use\n${l10n.read} $read | ${l10n.write} $write';
    }();

    return Padding(
      padding: EdgeInsets.only(
        left: 17.0 + (depth * 15.0), // Indent based on depth
        right: 17.0,
        top: 5.0,
        bottom: 5.0,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  disk.mount.isEmpty
                      ? disk.path
                      : '${disk.path} (${disk.mount})',
                  style: UIs.text12,
                ),
                Text(text, style: UIs.text12Grey),
              ],
            ),
          ),
          if (disk.size > BigInt.zero)
            SizedBox(
              height: 41,
              width: 41,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  CircularProgressIndicator(
                    value: disk.usedPercent / 100,
                    strokeWidth: 5,
                    backgroundColor: UIs.halfAlpha,
                    color: UIs.primaryColor,
                  ),
                  Text('${disk.usedPercent}%', style: UIs.text12Grey),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// A block device and, indented under it, what it is split into.
///
/// What a disk is and whether it is in use: the model and transport of a whole
/// disk, the filesystem and mount point of a part, and what nothing uses
/// (#1829). Whether a device is in use is the parser's answer, which also
/// counts what is built on it and LVM, RAID and LUKS members.
class ServerDetailBlockDeviceItem extends StatelessWidget {
  const ServerDetailBlockDeviceItem({
    super.key,
    required this.device,
    this.depth = 0,
  });

  final BlockDevice device;
  final int depth;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _row(),
        for (final child in device.children)
          ServerDetailBlockDeviceItem(device: child, depth: depth + 1),
      ],
    );
  }

  Widget _row() {
    final d = device;
    final facts = [d.size.bytes2Str, d.kind, ?d.tran, ?d.fsType].join(' · ');
    final mount = d.mount ?? (d.inUse ? null : l10n.notMounted);
    return Padding(
      padding: EdgeInsets.only(
        left: 17.0 + (depth * 15.0),
        right: 17.0,
        top: 5.0,
        bottom: 5.0,
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              d.model == null ? d.name : '${d.name} (${d.model})',
              style: UIs.text12,
            ),
            Text(
              mount == null ? facts : '$facts\n$mount',
              style: UIs.text12Grey,
            ),
          ],
        ),
      ),
    );
  }
}
