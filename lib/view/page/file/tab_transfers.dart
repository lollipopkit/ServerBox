part of 'tab.dart';

/// Compact live transfer status bar at the foot of the wide workspace.
///
/// Animated via [Reveal] so opening and clearing slide smoothly without jumping
/// the pane layout, and unmounts completely once closed.
final class _TransferFooterBar extends ConsumerStatefulWidget {
  const _TransferFooterBar();

  @override
  ConsumerState<_TransferFooterBar> createState() => _TransferFooterBarState();
}

final class _TransferFooterBarState extends ConsumerState<_TransferFooterBar> {
  ({
    bool hasActive,
    bool hasError,
    double avgProgress,
    String fileName,
    String routeLabel,
    String countLabel,
  })? _last;

  static String _endpointName(FileRef ref) => switch (ref) {
    LocalFileRef() => libL10n.device,
    SshFileRef(:final spi) => spi.name,
    MonitorFileRef(:final spi) => spi.name,
  };

  @override
  Widget build(BuildContext context) {
    final transfers = ref.watch(fileTransferProvider).transfers;
    final open = transfers.isNotEmpty;
    if (open) {
      final active = [
        for (final t in transfers)
          if (t.status != FileTransferStage.finished && t.error == null) t,
      ];
      final hasActive = active.isNotEmpty;
      final hasError = transfers.any((t) => t.error != null);
      final avgProgress = hasActive
          ? (active.fold<double>(
                      0,
                      (sum, t) => sum + ((t.progress ?? 0) / 100.0),
                    ) /
                    active.length)
                .clamp(0.0, 1.0)
          : 1.0;
      final featured = hasActive ? active.last : transfers.last;
      _last = (
        hasActive: hasActive,
        hasError: hasError,
        avgProgress: avgProgress,
        fileName: featured.fileName,
        routeLabel:
            '${_endpointName(featured.job.from)} → ${_endpointName(featured.job.to)}',
        countLabel: hasActive
            ? '${active.length}/${transfers.length}'
            : '${transfers.length}',
      );
    }

    final snap = _last;
    final scheme = Theme.of(context).colorScheme;
    final hasActive = snap?.hasActive ?? false;
    final hasError = snap?.hasError ?? false;
    final avgProgress = snap?.avgProgress ?? 1.0;
    final dotColor = hasActive
        ? scheme.primary
        : hasError
        ? scheme.error
        : Colors.green;

    return Reveal(
      open: open,
      duration: Durations.short4,
      children: snap == null
          ? const []
          : [
        Divider(
          height: Hairline.thickness,
          thickness: Hairline.thickness,
          color: Hairline.color(context),
        ),
        Material(
          color: scheme.surface,
          child: InkWell(
            onTap: open ? () => showTransfers(context) : null,
            child: SizedBox(
              height: 36,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 8, 0),
                child: Row(
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      libL10n.mission,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: hasError && !hasActive
                            ? scheme.error
                            : scheme.onSurface,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 1.5,
                      ),
                      decoration: ShapeDecoration(
                        shape: const StadiumBorder(),
                        color: hasActive
                            ? scheme.primaryContainer
                            : hasError
                            ? scheme.errorContainer
                            : scheme.surfaceContainer,
                      ),
                      child: Text(
                        snap.countLabel,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: hasActive
                              ? scheme.onPrimaryContainer
                              : hasError
                              ? scheme.onErrorContainer
                              : scheme.onSurfaceVariant,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              snap.fileName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              snap.routeLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: scheme.onSurfaceVariant.withValues(
                                  alpha: 0.72,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (hasActive) ...[
                      const SizedBox(width: 10),
                      SizedBox(
                        width: 84,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(99),
                          child: LinearProgressIndicator(
                            value: avgProgress,
                            minHeight: 4,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '${(avgProgress * 100).round()}%',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: scheme.primary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(width: 6),
                    ] else ...[
                      Btn.icon(
                        text: libL10n.clear,
                        padding: const EdgeInsets.all(5),
                        icon: Icon(
                          Icons.close,
                          size: 15,
                          color: scheme.onSurfaceVariant,
                        ),
                        onTap: open
                            ? () => ref
                                  .read(fileTransferProvider.notifier)
                                  .clearFinished()
                            : null,
                      ),
                    ],
                    Icon(
                      Icons.chevron_right,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

final class _GlobalTransfersButton extends StatelessWidget {
  const _GlobalTransfersButton({
    required this.activeCount,
    required this.hasError,
    required this.selected,
    required this.onTap,
    this.showCount = true,
  });

  final int activeCount;
  final bool hasError;
  final bool selected;
  final VoidCallback onTap;

  /// When false (very narrow side rail), collapses the inline count into a
  /// compact corner indicator dot so the toolbar stays single-row without
  /// overflowing the adjacent search pill.
  final bool showCount;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = selected
        ? scheme.onPrimaryContainer
        : hasError && activeCount == 0
        ? scheme.error
        : activeCount > 0
        ? scheme.primary
        : scheme.onSurfaceVariant;

    final countLabel = activeCount > 99 ? '99+' : '$activeCount';
    final showInlineCount = showCount && activeCount > 0;
    final showCompactDot = !showCount && activeCount > 0;
    final tooltip = showCompactDot
        ? '${libL10n.mission} ($countLabel)'
        : libL10n.mission;

    return Semantics(
      button: true,
      selected: selected,
      child: Tooltip(
        message: tooltip,
        child: Hover(
          builder: (hovered) => Material(
            color: selected
                ? scheme.primaryContainer
                : hovered
                ? scheme.surfaceContainerHigh
                : Colors.transparent,
            borderRadius: BorderRadius.circular(showInlineCount ? 8 : 30),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Padding(
                    padding: showInlineCount
                        ? const EdgeInsets.symmetric(horizontal: 6, vertical: 7)
                        : const EdgeInsets.all(7),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.downloading, size: 18, color: fg),
                        if (showInlineCount) ...[
                          const SizedBox(width: 3),
                          MediaQuery.withClampedTextScaling(
                            maxScaleFactor: 1.3,
                            child: Text(
                              countLabel,
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: fg,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (showCompactDot)
                    PositionedDirectional(
                      top: 5,
                      end: 5,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: fg,
                          shape: BoxShape.circle,
                        ),
                        child: const SizedBox.square(dimension: 6),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
