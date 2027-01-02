import 'package:material_ui/material_ui.dart';

/// Sizing and spacing for the terminal virtual-key strip, scaled from the
/// active terminal font size so the keys, icons, pager dots, and outer padding
/// grow and shrink in lockstep with the terminal text.
final class VirtKeyMetrics {
  const VirtKeyMetrics({
    required this.fontSize,
    required this.iconSize,
    required this.rowHeight,
    required this.outerPadding,
    required this.dotsHeight,
    required this.dotActiveWidth,
    required this.dotIdleWidth,
    required this.dotHeight,
    required this.floatKeyWidth,
  });

  factory VirtKeyMetrics.fromFontSize(double termFontSize) {
    final fontSize = termFontSize.clamp(8.5, 22.0).toDouble();
    final iconSize = (fontSize * 1.15).clamp(11.0, 24.0).toDouble();
    final verticalPad = fontSize * 0.55;
    final rowHeight = fontSize * 1.25 + verticalPad * 2;
    final outerPadding = EdgeInsets.symmetric(
      horizontal: (fontSize * 0.30).clamp(2.0, 8.0).toDouble(),
      vertical: (fontSize * 0.25).clamp(2.0, 7.0).toDouble(),
    );
    final dotsHeight = (fontSize * 0.65).clamp(6.0, 14.0).toDouble();
    final dotHeight = (fontSize * 0.23).clamp(2.0, 4.5).toDouble();
    final dotIdleWidth = (fontSize * 0.38).clamp(3.5, 8.0).toDouble();
    final dotActiveWidth = (fontSize * 1.0).clamp(9.0, 20.0).toDouble();
    final floatKeyWidth = (fontSize * 3.1).clamp(32.0, 64.0).toDouble();
    return VirtKeyMetrics(
      fontSize: fontSize,
      iconSize: iconSize,
      rowHeight: rowHeight,
      outerPadding: outerPadding,
      dotsHeight: dotsHeight,
      dotActiveWidth: dotActiveWidth,
      dotIdleWidth: dotIdleWidth,
      dotHeight: dotHeight,
      floatKeyWidth: floatKeyWidth,
    );
  }

  final double fontSize;
  final double iconSize;
  final double rowHeight;
  final EdgeInsets outerPadding;
  final double dotsHeight;
  final double dotActiveWidth;
  final double dotIdleWidth;
  final double dotHeight;
  final double floatKeyWidth;

  double totalHeight({required int visibleRows, required int pageCount}) {
    if (visibleRows <= 0) return 0;
    return rowHeight * visibleRows +
        (pageCount > 1 ? dotsHeight : 0) +
        outerPadding.vertical;
  }
}
