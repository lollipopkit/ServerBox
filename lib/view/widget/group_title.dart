import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

/// The heading over a group of rows: a name, a rule to where the group ends,
/// and optionally what the group currently says.
///
/// Shared by the server editor and the settings, which is the point: a group
/// of form rows reads the same wherever it is, and two copies of this drifted
/// apart the first time one of them was tuned.
class GroupTitle extends StatelessWidget {
  const GroupTitle(
    this.title, {
    super.key,
    this.mark,
    this.right,
    this.rightColor,
    this.tip,
    this.onTap,
    this.padding = const EdgeInsets.fromLTRB(3, 17, 3, 7),
  });

  final String title;

  /// Optional badge drawn beside [title] (e.g. `BetaTag`).
  final Widget? mark;

  /// A summary of the group, at the far end of the rule.
  final String? right;

  /// [right]'s colour where it is a warning rather than a summary.
  final Color? rightColor;

  /// Markdown behind a help glyph after the name — see [TipButton].
  final String? tip;

  /// Optional tap handler on the heading (e.g. jumping to a section from search).
  final VoidCallback? onTap;

  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final titleText = title.toUpperCase();
    final titleStyle = TextStyle(
      fontSize: 11,
      fontWeight: FontWeight.bold,
      letterSpacing: 0.9,
      color: UIs.textGrey.color,
    );
    final resolvedTitleStyle = onTap == null
        ? titleStyle
        : titleStyle.copyWith(color: Theme.of(context).colorScheme.primary);

    final row = _GroupTitleLayout(
      textDirection: Directionality.of(context),
      children: [
        _GroupTitleSlotWidget(
          slot: _GroupTitleSlot.label,
          child: Text(
            titleText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: resolvedTitleStyle,
          ),
        ),
        if (mark case final mark?)
          _GroupTitleSlotWidget(
            slot: _GroupTitleSlot.mark,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: AlignmentDirectional.centerStart,
              child: mark,
            ),
          ),
        if (onTap != null)
          _GroupTitleSlotWidget(
            slot: _GroupTitleSlot.tap,
            child: Icon(
              Icons.north_east,
              size: _tapIconSize,
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
        if (tip case final tip?)
          _GroupTitleSlotWidget(
            slot: _GroupTitleSlot.tip,
            child: TipButton(tip, isMarkdown: true),
          ),
        const _GroupTitleSlotWidget(
          slot: _GroupTitleSlot.rule,
          child: Divider(height: 1),
        ),
        if (right case final right?)
          _GroupTitleSlotWidget(
            slot: _GroupTitleSlot.right,
            child: Text(
              right,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: rightColor == null
                  ? UIs.text11Grey
                  : UIs.text11Grey.copyWith(color: rightColor),
            ),
          ),
      ],
    );

    return Padding(
      padding: padding,
      child: onTap == null
          ? row
          : InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: row,
              ),
            ),
    );
  }

  /// The shortest rule worth drawing between the name and the value.
  static const _ruleMin = 17.0;
  static const _gap = 9.0;
  static const _markGap = 7.0;
  static const _tipGap = 5.0;
  static const _tapGap = 4.0;
  static const _tapIconSize = 13.0;
}

enum _GroupTitleSlot { label, mark, tap, tip, rule, right }

class _GroupTitleSlotWidget extends ParentDataWidget<_GroupTitleParentData> {
  const _GroupTitleSlotWidget({required this.slot, required super.child});

  final _GroupTitleSlot slot;

  @override
  void applyParentData(RenderObject renderObject) {
    final data = renderObject.parentData! as _GroupTitleParentData;
    if (data.slot != slot) {
      data.slot = slot;
      renderObject.parent?.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => _GroupTitleLayout;
}

class _GroupTitleParentData extends ContainerBoxParentData<RenderBox> {
  _GroupTitleSlot slot = _GroupTitleSlot.label;
}

/// Lays out `[label, mark?, tap?, tip?, rule, right?]` using actual measured
/// child sizes: reserves room for `label` against wide `mark` widgets, caps
/// `right` to preserve the minimum rule width, and stretches `rule` across all
/// remaining width.
class _GroupTitleLayout extends MultiChildRenderObjectWidget {
  const _GroupTitleLayout({
    required this.textDirection,
    required super.children,
  });

  final TextDirection textDirection;

  @override
  _RenderGroupTitleLayout createRenderObject(BuildContext context) =>
      _RenderGroupTitleLayout(textDirection);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderGroupTitleLayout renderObject,
  ) {
    renderObject.textDirection = textDirection;
  }
}

typedef _SlotBoxes = ({
  RenderBox label,
  RenderBox? mark,
  RenderBox? tap,
  RenderBox? tip,
  RenderBox rule,
  RenderBox? right,
});

class _RenderGroupTitleLayout extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _GroupTitleParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _GroupTitleParentData> {
  _RenderGroupTitleLayout(this._textDirection);

  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (_textDirection == value) return;
    _textDirection = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _GroupTitleParentData) {
      child.parentData = _GroupTitleParentData();
    }
  }

  _SlotBoxes _resolveSlots() {
    RenderBox? label;
    RenderBox? mark;
    RenderBox? tap;
    RenderBox? tip;
    RenderBox? rule;
    RenderBox? right;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      switch ((child.parentData! as _GroupTitleParentData).slot) {
        case _GroupTitleSlot.label:
          label = child;
        case _GroupTitleSlot.mark:
          mark = child;
        case _GroupTitleSlot.tap:
          tap = child;
        case _GroupTitleSlot.tip:
          tip = child;
        case _GroupTitleSlot.rule:
          rule = child;
        case _GroupTitleSlot.right:
          right = child;
      }
    }
    return (
      label: label!,
      mark: mark,
      tap: tap,
      tip: tip,
      rule: rule!,
      right: right,
    );
  }

  Size _layoutOrDry(
    BoxConstraints constraints, {
    required bool dry,
  }) {
    final slots = _resolveSlots();
    final bounded = constraints.hasBoundedWidth;
    final maxWidth = constraints.maxWidth;
    final maxHeight = constraints.maxHeight;
    const gap = GroupTitle._gap;
    const ruleMin = GroupTitle._ruleMin;

    Size measure(RenderBox child, BoxConstraints c) {
      if (dry) return child.getDryLayout(c);
      child.layout(c, parentUsesSize: true);
      return child.size;
    }

    final hasRight = slots.right != null;
    final leadingMax = !bounded
        ? double.infinity
        : hasRight
        ? math.max(0.0, math.min(maxWidth * 0.6, maxWidth - 2 * gap - ruleMin))
        : math.max(0.0, maxWidth - gap - ruleMin);

    var leadingBudget = leadingMax;

    Size? tapSize;
    if (slots.tap case final tap?) {
      final avail = leadingBudget.isFinite
          ? math.max(0.0, leadingBudget - GroupTitle._tapGap)
          : double.infinity;
      tapSize = measure(tap, BoxConstraints(maxWidth: avail, maxHeight: maxHeight));
      if (leadingBudget.isFinite) {
        leadingBudget = math.max(
          0.0,
          leadingBudget - tapSize.width - GroupTitle._tapGap,
        );
      }
    }

    Size? tipSize;
    if (slots.tip case final tip?) {
      final avail = leadingBudget.isFinite
          ? math.max(0.0, leadingBudget - GroupTitle._tipGap)
          : double.infinity;
      tipSize = measure(tip, BoxConstraints(maxWidth: avail, maxHeight: maxHeight));
      if (leadingBudget.isFinite) {
        leadingBudget = math.max(
          0.0,
          leadingBudget - tipSize.width - GroupTitle._tipGap,
        );
      }
    }

    // Reserve at least 55% of remaining leading budget for the title label so
    // an overly wide badge cannot squeeze the heading down to zero width.
    Size? markSize;
    if (slots.mark case final mark?) {
      final markMax = leadingBudget.isFinite
          ? math.max(0.0, (leadingBudget - GroupTitle._markGap) * 0.45)
          : double.infinity;
      markSize = measure(
        mark,
        BoxConstraints(maxWidth: markMax, maxHeight: maxHeight),
      );
      if (leadingBudget.isFinite) {
        leadingBudget = math.max(
          0.0,
          leadingBudget - markSize.width - GroupTitle._markGap,
        );
      }
    }

    final labelSize = measure(
      slots.label,
      BoxConstraints(maxWidth: leadingBudget, maxHeight: maxHeight),
    );

    final leadingWidth =
        labelSize.width +
        (markSize == null ? 0.0 : GroupTitle._markGap + markSize.width) +
        (tapSize == null ? 0.0 : GroupTitle._tapGap + tapSize.width) +
        (tipSize == null ? 0.0 : GroupTitle._tipGap + tipSize.width);

    Size? rightSize;
    if (slots.right case final right?) {
      final rightMax = bounded
          ? math.max(0.0, maxWidth - leadingWidth - 2 * gap - ruleMin)
          : double.infinity;
      rightSize = measure(
        right,
        BoxConstraints(maxWidth: rightMax, maxHeight: maxHeight),
      );
    }

    final nonRuleWidth =
        leadingWidth +
        gap +
        (rightSize == null ? 0.0 : rightSize.width + gap);
    final ruleWidth = bounded
        ? math.max(0.0, maxWidth - nonRuleWidth)
        : math.max(ruleMin, constraints.minWidth - nonRuleWidth);
    final ruleSize = measure(
      slots.rule,
      BoxConstraints(
        minWidth: ruleWidth,
        maxWidth: ruleWidth,
        maxHeight: maxHeight,
      ),
    );

    final totalWidth = bounded ? maxWidth : nonRuleWidth + ruleSize.width;
    var totalHeight = math.max(labelSize.height, ruleSize.height);
    if (markSize != null) totalHeight = math.max(totalHeight, markSize.height);
    if (tapSize != null) totalHeight = math.max(totalHeight, tapSize.height);
    if (tipSize != null) totalHeight = math.max(totalHeight, tipSize.height);
    if (rightSize != null) totalHeight = math.max(totalHeight, rightSize.height);

    final resolvedSize = constraints.constrain(Size(totalWidth, totalHeight));
    if (dry) return resolvedSize;

    final isRtl = _textDirection == TextDirection.rtl;

    void place(RenderBox child, double x) {
      final maxX = math.max(0.0, resolvedSize.width - child.size.width);
      final clampedX = x < 0.0 ? 0.0 : (x > maxX ? maxX : x);
      (child.parentData! as _GroupTitleParentData).offset = Offset(
        clampedX,
        (resolvedSize.height - child.size.height) / 2,
      );
    }

    var cursor = isRtl ? resolvedSize.width : 0.0;
    void placeLeading(RenderBox child, double gapBefore) {
      if (isRtl) {
        cursor -= gapBefore + child.size.width;
        place(child, cursor);
      } else {
        cursor += gapBefore;
        place(child, cursor);
        cursor += child.size.width;
      }
    }

    placeLeading(slots.label, 0.0);
    if (slots.mark case final mark?) placeLeading(mark, GroupTitle._markGap);
    if (slots.tap case final tap?) placeLeading(tap, GroupTitle._tapGap);
    if (slots.tip case final tip?) placeLeading(tip, GroupTitle._tipGap);

    final ruleX = isRtl
        ? cursor - gap - slots.rule.size.width
        : cursor + gap;
    place(slots.rule, ruleX);

    if (slots.right case final right?) {
      place(right, isRtl ? 0.0 : resolvedSize.width - right.size.width);
    }

    return resolvedSize;
  }

  @override
  void performLayout() {
    size = _layoutOrDry(constraints, dry: false);
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _layoutOrDry(constraints, dry: true);

  @override
  double computeMinIntrinsicWidth(double height) {
    final slots = _resolveSlots();
    var width = GroupTitle._gap + GroupTitle._ruleMin;
    if (slots.tap case final tap?) {
      width += GroupTitle._tapGap + tap.getMinIntrinsicWidth(height);
    }
    if (slots.tip case final tip?) {
      width += GroupTitle._tipGap + tip.getMinIntrinsicWidth(height);
    }
    if (slots.right != null) width += GroupTitle._gap;
    return width;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final slots = _resolveSlots();
    var width =
        slots.label.getMaxIntrinsicWidth(height) +
        GroupTitle._gap +
        GroupTitle._ruleMin;
    if (slots.mark case final mark?) {
      width += GroupTitle._markGap + mark.getMaxIntrinsicWidth(height);
    }
    if (slots.tap case final tap?) {
      width += GroupTitle._tapGap + tap.getMaxIntrinsicWidth(height);
    }
    if (slots.tip case final tip?) {
      width += GroupTitle._tipGap + tip.getMaxIntrinsicWidth(height);
    }
    if (slots.right case final right?) {
      width += GroupTitle._gap + right.getMaxIntrinsicWidth(height);
    }
    return width;
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    var height = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      height = math.max(height, child.getMinIntrinsicHeight(width));
    }
    return height;
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    var height = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      height = math.max(height, child.getMaxIntrinsicHeight(width));
    }
    return height;
  }

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
