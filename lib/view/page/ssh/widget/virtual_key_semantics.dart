import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/terminal/modifier_latch.dart';
import 'package:server_box/data/model/terminal/virtual_key.dart';

/// What tells a locked modifier from one that is on for a single key.
extension ModifierLatchView on ModifierLatch {
  TextDecoration? get decoration =>
      this == ModifierLatch.locked ? TextDecoration.underline : null;

  String? get semanticValue =>
      this == ModifierLatch.locked ? l10n.modifierLocked : null;
}

/// A virtual key as a screen reader sees it: a button named after the key,
/// whether a modifier is on or locked, and what a shortcut opens.
///
/// [child] is the key's tap target. What it draws goes inside an
/// [ExcludeSemantics]: the label already says it, and merged in it would be
/// read twice.
final class VirtualKeySemantics extends StatelessWidget {
  const VirtualKeySemantics({
    super.key,
    required this.item,
    required this.latch,
    required this.child,
    this.enabled = true,
  });

  final VirtualKey item;
  final ModifierLatch latch;
  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: enabled,
        label: item.semanticLabel,
        // The keyboard and sudo keys are named by what they do, and a hint
        // saying it again was read straight after the name.
        hint: item.help == item.semanticLabel ? null : item.help,
        toggled: item.toggleable ? latch.isOn : null,
        value: latch.semanticValue,
        child: child,
      ),
    );
  }
}
