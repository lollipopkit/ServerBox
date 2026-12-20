import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/view/page/server/card/style.dart';
import 'package:server_box/view/widget/status/density.dart';
import 'package:server_box/view/widget/status/metric_row.dart';
import 'package:server_box/view/widget/status/sizes.dart';

/// Shared border radius for compact Status-tab banners and wells.
const kStatusCompactRadius = BorderRadius.all(Radius.circular(9));

/// Selection checkbox shown on Status-tab cards and rows in bulk-selection mode.
class ServerCardCheck extends StatelessWidget {
  const ServerCardCheck({super.key, required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(right: 9),
      child: Icon(
        selected ? Icons.check_box : Icons.check_box_outline_blank,
        size: 19,
        color: selected ? scheme.primary : Colors.grey,
      ),
    );
  }
}

/// Density-aware card wrapper shared by Status-tab items (`BmcCard`,
/// `UptimerCard`) matching [ServerCard].
final class StatusDensityCard extends StatelessWidget {
  final ServerListDensity density;
  final RowCardPosition rowPosition;
  final bool highlighted;
  final Color? leftAccentColor;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Widget child;

  const StatusDensityCard({
    super.key,
    required this.density,
    this.rowPosition = RowCardPosition.single,
    this.highlighted = false,
    this.leftAccentColor,
    required this.onTap,
    this.onLongPress,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = highlighted ? scheme.secondaryContainer : null;

    final (radius, margin) = switch (density) {
      ServerListDensity.rows => (
        rowPosition.rowRadius,
        EdgeInsets.fromLTRB(
          4,
          rowPosition.isFirst ? 4 : 0,
          4,
          rowPosition.isLast ? 4 : 0,
        ),
      ),
      ServerListDensity.grid => (
        const BorderRadius.all(Radius.circular(11)),
        EdgeInsets.zero,
      ),
      ServerListDensity.cards ||
      ServerListDensity.auto => (null, const EdgeInsets.all(4)),
    };

    Widget body = InkWell(onTap: onTap, onLongPress: onLongPress, child: child);
    if (leftAccentColor != null && density == ServerListDensity.cards) {
      body = DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(color: leftAccentColor!, width: 3),
          ),
        ),
        child: body,
      );
    }

    return FadingCard(
      outline: 1,
      color: color,
      radius: radius,
      margin: margin,
      child: body,
    );
  }
}

/// 30x30 badge box whose surface tint and icon tone reflect status
/// without overlapping a corner indicator dot.
final class StatusMark extends StatelessWidget {
  final Widget icon;
  final Color dotColor;
  final bool highlighted;

  const StatusMark({
    super.key,
    required this.icon,
    required this.dotColor,
    this.highlighted = false,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isFailed = dotColor == StatePalette.failed;
    final isWarn = dotColor == StatePalette.warn;
    final isIdle = dotColor == StatePalette.idle || dotColor == Colors.grey;

    final bg = isFailed
        ? StatePalette.failed.withValues(alpha: 0.12)
        : isWarn
        ? StatePalette.warn.withValues(alpha: 0.13)
        : highlighted
        ? scheme.onSecondaryContainer.withValues(alpha: 0.1)
        : scheme.surfaceContainer;
    final iconColor = isFailed
        ? StatePalette.failed
        : isWarn
        ? StatePalette.warn
        : scheme.onSurfaceVariant;

    Widget child = IconTheme(
      data: IconThemeData(size: 16, color: iconColor),
      child: icon,
    );
    if (isIdle) {
      child = Opacity(opacity: 0.55, child: child);
    }

    return Container(
      width: 30,
      height: 30,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(9),
      ),
      alignment: Alignment.center,
      child: child,
    );
  }
}

/// Fixed-width trailing action slot for Status-tab cards and rows.
final class StatusCardActionSlot extends StatelessWidget {
  final Widget child;
  final VoidCallback? onPressed;
  final String? semanticLabel;
  final bool? selected;

  const StatusCardActionSlot({
    super.key,
    required this.child,
    this.onPressed,
    this.semanticLabel,
    this.selected,
  });

  @override
  Widget build(BuildContext context) {
    final slot = SizedBox(
      height: 23,
      width: ServerCardSizes.action,
      child: Center(child: child),
    );
    if (onPressed == null || selected != null) return slot;
    Widget button = InkWell(
      borderRadius: BorderRadius.circular(7),
      onTap: onPressed,
      child: ExcludeSemantics(child: slot),
    );
    if (semanticLabel case final tip? when tip.isNotEmpty) {
      button = Tooltip(
        message: tip,
        excludeFromSemantics: true,
        child: button,
      );
    }
    return Semantics(
      container: true,
      button: true,
      label: semanticLabel,
      child: button,
    );
  }
}

/// Standard padded card layout shared by BMC and Uptimer cards.
final class StatusCardShell extends StatelessWidget {
  final String name;
  final String? subtitle;
  final Color? subtitleColor;
  final Widget mark;
  final Color dotColor;
  final Widget action;
  final bool? selected;
  final String? rightText;
  final TextStyle? rightStyle;
  final double rightMaxWidthFraction;
  final Widget? body;

  const StatusCardShell({
    super.key,
    required this.name,
    this.subtitle,
    this.subtitleColor,
    required this.mark,
    required this.dotColor,
    required this.action,
    this.selected,
    this.rightText,
    this.rightStyle,
    this.rightMaxWidthFraction = 0.45,
    this.body,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.all(ServerCardSizes.pad),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          LayoutBuilder(
            builder: (_, cons) {
              final right = switch (rightText) {
                final right? => [
                  const SizedBox(width: 7),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: cons.maxWidth.isFinite
                          ? cons.maxWidth * rightMaxWidthFraction
                          : double.infinity,
                    ),
                    child: Text(
                      right,
                      style: rightStyle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                null => const <Widget>[],
              };
              const nameStyle = TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                height: 1.2,
              );
              return Row(
                children: [
                  if (selected case final sel?) ServerCardCheck(selected: sel),
                  mark,
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          style: nameStyle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (subtitle case final sub? when sub.isNotEmpty) ...[
                          const SizedBox(height: 1.5),
                          Text(
                            sub,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1.2,
                              color: subtitleColor ?? scheme.outline,
                              fontFeatures: kTabularFigures,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ],
                    ),
                  ),
                  ...right,
                  const SizedBox(width: 7),
                  action,
                ],
              );
            },
          ),
          if (body case final content?) ...[
            const SizedBox(height: 10),
            content,
          ],
        ],
      ),
    );
  }
}

/// Compact horizontal row layout shared by BMC and Uptimer items in `rows`
/// density, aligned with [ServerCardLine].
final class StatusRowShell extends StatelessWidget {
  final String name;
  final String? subtitle;
  final Widget? leadingIcon;
  final Color dotColor;
  final RowCardPosition rowPosition;
  final bool? selected;
  final Widget Function(double maxWidth) middleBuilder;
  final List<Widget> Function(double maxWidth)? extraWideColumnsBuilder;
  final Widget? narrowBottom;
  final String rightWord;
  final Color rightColor;
  final Widget action;

  const StatusRowShell({
    super.key,
    required this.name,
    this.subtitle,
    this.leadingIcon,
    required this.dotColor,
    this.rowPosition = RowCardPosition.single,
    this.selected,
    required this.middleBuilder,
    this.extraWideColumnsBuilder,
    this.narrowBottom,
    required this.rightWord,
    required this.rightColor,
    required this.action,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final border = rowPosition.isFirst
        ? null
        : Border(top: BorderSide(color: Hairline.color(context)));

    return DecoratedBox(
      decoration: BoxDecoration(border: border),
      child: LayoutBuilder(
        builder: (_, cons) {
          final wide = cons.maxWidth;
          final narrow = wide < ServerCardSizes.rowNarrowBreakpoint;
          if (narrow) {
            return ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: ServerCardSizes.rowNarrow,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 7,
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        if (selected case final sel?)
                          ServerCardCheck(selected: sel),
                        Container(
                          width: ServerCardSizes.dot,
                          height: ServerCardSizes.dot,
                          decoration: BoxDecoration(
                            color: dotColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            name,
                            style: const TextStyle(
                              fontSize: 13,
                              height: 1.2,
                              fontWeight: FontWeight.w600,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (rightWord.isNotEmpty) ...[
                          const SizedBox(width: 7),
                          Flexible(
                            flex: 0,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: wide * 0.34,
                              ),
                              child: Text(
                                rightWord,
                                textAlign: TextAlign.end,
                                style: TextStyle(
                                  fontSize: 11,
                                  height: 1,
                                  color: rightColor,
                                  fontFeatures: kTabularFigures,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 3),
                        action,
                      ],
                    ),
                    const SizedBox(height: 6),
                    Padding(
                      padding: const EdgeInsets.only(left: 15),
                      child: narrowBottom ?? middleBuilder(wide),
                    ),
                  ],
                ),
              ),
            );
          }

          final cols = ServerCardSizes.rowLayout(wide);

          return ConstrainedBox(
            constraints: const BoxConstraints(minHeight: ServerCardSizes.row),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 5),
              child: Row(
                children: [
                  if (selected case final sel?) ServerCardCheck(selected: sel),
                  SizedBox(
                    width: cols.nameWidth,
                    child: Row(
                      children: [
                        Container(
                          width: ServerCardSizes.dot,
                          height: ServerCardSizes.dot,
                          decoration: BoxDecoration(
                            color: dotColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 9),
                        if (leadingIcon != null) ...[
                          leadingIcon!,
                          const SizedBox(width: 7),
                        ],
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                name,
                                style: const TextStyle(
                                  fontSize: 13,
                                  height: 1.2,
                                  fontWeight: FontWeight.w600,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (subtitle != null && subtitle!.isNotEmpty)
                                Text(
                                  subtitle!,
                                  style: TextStyle(
                                    fontSize: 10,
                                    height: 1.15,
                                    color: scheme.outline,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 11),
                  Expanded(child: middleBuilder(wide)),
                  if (extraWideColumnsBuilder case final extra?) ...extra(wide),
                  const SizedBox(width: 11),
                  SizedBox(
                    width: cols.statusWidth,
                    child: Text(
                      rightWord,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1,
                        color: rightColor,
                        fontFeatures: kTabularFigures,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 5),
                  action,
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Readable status tile layout shared by Server, BMC, and Uptimer items in
/// `grid` density.
final class StatusGridTileShell extends StatelessWidget {
  final Color dotColor;
  final Color? borderColor;
  final Widget title;
  final String tagText;
  final String valueText;
  final Color? valueColor;
  final bool valueCompact;
  final bool compact;
  final Widget? action;
  final Widget? sparkline;
  final String? rightNote;
  final bool? selected;
  final Widget bottom;

  const StatusGridTileShell({
    super.key,
    required this.dotColor,
    this.borderColor,
    required this.title,
    this.tagText = '',
    required this.valueText,
    this.valueColor,
    this.valueCompact = false,
    this.compact = false,
    this.action,
    this.sparkline,
    this.rightNote,
    this.selected,
    required this.bottom,
  });

  static Widget defaultTitle(String name) => Text(
    name,
    style: const TextStyle(
      fontSize: 12.5,
      height: 1.2,
      fontWeight: FontWeight.w600,
    ),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
  );

  Widget _applyBorder(Widget child) {
    if (borderColor == null) return child;
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: Border.all(color: borderColor!, width: 1),
        borderRadius: const BorderRadius.all(Radius.circular(11)),
      ),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (compact) {
      final act = selected == null ? action : null;
      final minHeight = ServerCardSizes.tileCompactHeightFor(
        MediaQuery.textScalerOf(context),
        hasValue: valueText.isNotEmpty,
      );
      return _applyBorder(
        ConstrainedBox(
          constraints: BoxConstraints(minHeight: minHeight),
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              11,
              9,
              act != null ? 7 : 11,
              9,
            ),
            child: Row(
              children: [
                if (selected case final sel?) ServerCardCheck(selected: sel),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: dotColor,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(child: title),
                        ],
                      ),
                      if (valueText.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Padding(
                          padding: const EdgeInsets.only(left: 12),
                          child: Text(
                            valueText,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1.15,
                              fontWeight: FontWeight.w500,
                              color: valueColor ?? scheme.outline,
                              fontFeatures: kTabularFigures,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (act != null) ...[
                  const SizedBox(width: 4),
                  act,
                ],
              ],
            ),
          ),
        ),
      );
    }

    final tileHeight = ServerCardSizes.tileHeightFor(
      MediaQuery.textScalerOf(context),
      mobile: isMobile,
    );
    return _applyBorder(
      ConstrainedBox(
        constraints: BoxConstraints(minHeight: tileHeight),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          child: LayoutBuilder(
            builder: (_, cons) {
              final sideMaxWidth = cons.maxWidth.isFinite
                  ? cons.maxWidth * 0.4
                  : double.infinity;
              return Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6,
                children: [
                  Row(
                    children: [
                      if (selected case final sel?)
                        ServerCardCheck(selected: sel),
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(child: title),
                      if (tagText.isNotEmpty) ...[
                        const SizedBox(width: 4),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: sideMaxWidth),
                          child: Text(
                            tagText,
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
                      ],
                    ],
                  ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Text(
                          valueText,
                          style: TextStyle(
                            fontSize: valueCompact ? 13 : 19,
                            height: 1.05,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.4,
                            color: valueColor,
                            fontFeatures: kTabularFigures,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (sparkline != null) ...[
                        const SizedBox(width: 6),
                        SizedBox(width: 52, height: 22, child: sparkline),
                      ] else if (rightNote != null &&
                          rightNote!.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: sideMaxWidth),
                          child: Text(
                            rightNote!,
                            style: TextStyle(
                              fontSize: 10,
                              height: 1.1,
                              color: scheme.outline,
                              fontFeatures: kTabularFigures,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ],
                  ),
                  bottom,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Tinted rounded surface container for inline alerts, notices, and errors.
final class StatusNoticeBanner extends StatelessWidget {
  final EdgeInsetsGeometry padding;
  final Color? color;
  final VoidCallback? onTap;
  final Widget child;

  const StatusNoticeBanner({
    super.key,
    this.padding = const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
    this.color,
    this.onTap,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final content = Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: color ?? scheme.surfaceContainer,
        borderRadius: kStatusCompactRadius,
      ),
      child: child,
    );
    if (onTap == null) return content;
    return InkWell(
      borderRadius: kStatusCompactRadius,
      onTap: onTap,
      child: content,
    );
  }
}
