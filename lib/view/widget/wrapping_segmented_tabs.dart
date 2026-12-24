import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';

/// A [SegmentedTabs] that wraps onto further lines instead of scrolling
/// sideways when its segments do not fit the width it is given.
///
/// The segments keep the fonts, colours, padding, and shape [SegmentedTabs]
/// draws. This is for a filter inside a narrow column: every option stays
/// visible and selectable, including the last one.
final class WrappingSegmentedTabs<T> extends StatelessWidget {
  const WrappingSegmentedTabs({
    super.key,
    required this.segments,
    required this.selected,
    required this.onSelected,
    this.trackColor,
  });

  final List<SegmentedTab<T>> segments;
  final T selected;
  final ValueChanged<T> onSelected;
  final Color? trackColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = ComponentStyles.of(context).segmented;
    final radius = style.radius == null
        ? SegmentedTabs.radius
        : BorderRadius.circular(style.radius!);
    return Material(
      color: trackColor ?? style.trackColor ?? scheme.surfaceContainer,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: style.borderColor == null && style.borderWidth == null
            ? BorderSide.none
            : themeBorderSide(
                style.borderColor ?? scheme.outlineVariant,
                style.borderWidth ?? 1,
              ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.center,
            spacing: 3,
            runSpacing: 3,
            children: [
              for (final segment in segments)
                _WrappingSegment(
                  label: segment.label,
                  icon: segment.icon,
                  selected: segment.value == selected,
                  onTap: segment.value == selected
                      ? null
                      : () => onSelected(segment.value),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

final class _WrappingSegment extends StatelessWidget {
  const _WrappingSegment({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData? icon;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = ComponentStyles.of(context).segmented;
    final font = Theme.of(context).textTheme.bodyMedium;
    final radius = style.radius == null
        ? SegmentedTabs.radius
        : BorderRadius.circular(style.radius!);
    final foreground = selected
        ? style.selectedTextColor ?? scheme.onPrimaryContainer
        : style.textColor ?? scheme.onSurfaceVariant;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : SegmentedTabs.duration;

    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected
            ? style.selectedColor ?? scheme.primaryContainer
            : Colors.transparent,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 15, color: foreground),
                  const SizedBox(width: 5),
                ],
                Flexible(
                  child: AnimatedDefaultTextStyle(
                    duration: duration,
                    curve: SegmentedTabs.curve,
                    style: TextStyle(
                      fontFamily: font?.fontFamily,
                      fontFamilyFallback: font?.fontFamilyFallback,
                      fontSize: 12,
                      color: foreground,
                      fontWeight: selected
                          ? FontWeight.w500
                          : FontWeight.normal,
                    ),
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
