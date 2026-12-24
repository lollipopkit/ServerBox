import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/terminal/virtual_key.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';

/// One thing the walkthrough has to say, and which keys it is about.
///
/// [group] null means the step is about the terminal rather than the row, and
/// nothing in the row is singled out.
///
/// A [GuideStep] plus that group. The scrim and the card are [GuideView]'s,
/// and the group is not something it could know: the keys are the `Scaffold`'s
/// bottom bar, outside what the guide covers, and dimming the ones this step
/// is not about is the page's own job.
///
/// Three kinds of key and not seventeen keys. A step each would be a tour
/// nobody finishes, and what is worth knowing is which of them type, which
/// move the cursor, and which leave the terminal altogether.
final class VirtKeyIntroStep {
  const VirtKeyIntroStep({
    required this.title,
    required this.body,
    this.group,
  });

  final String title;
  final String body;
  final VirtualKeyGroup? group;

  /// No `spot`: what this points at is outside the area the guide covers, so
  /// there is nothing to cut a hole for.
  GuideStep get guide => GuideStep(title: title, body: body);

  /// Read where they are shown, not once at startup: the app's locale can
  /// change while a terminal is open, and a list built at launch would still
  /// be in the language it launched in.
  static List<VirtKeyIntroStep> of(BuildContext context) {
    final l10n = context.l10n;
    return [
      VirtKeyIntroStep(
        title: context.libL10n.terminal,
        body: l10n.virtKeyIntroSelect,
      ),
      if (_tapIsForOneKey) _modifiers(l10n),
      VirtKeyIntroStep(
        title: l10n.virtKeyIntroNav,
        body: l10n.virtKeyIntroNavTip,
        group: VirtualKeyGroup.navigation,
      ),
      VirtKeyIntroStep(
        title: l10n.virtKeyIntroActions,
        body: l10n.virtKeyIntroActionsTip,
        group: VirtualKeyGroup.shortcuts,
      ),
      VirtKeyIntroStep(
        title: l10n.editVirtKeys,
        body: l10n.virtKeyIntroCustomizeTip,
      ),
    ];
  }

  static VirtKeyIntroStep _modifiers(AppLocalizations l10n) => VirtKeyIntroStep(
    title: l10n.virtKeyIntroModifiers,
    body: l10n.virtKeyIntroModifiersTip,
    group: VirtualKeyGroup.modifiers,
  );

  /// Off, a tap already stays on and a second is what ends it: none of what
  /// [_modifiers] says, and nothing that a tap does not show.
  static bool get _tapIsForOneKey =>
      Stores.setting.sshVirtualKeyAutoOff.fetch();

  /// Whether [take] has anything for a bar showing [keys].
  static bool isDue(Iterable<VirtualKey> keys) {
    final setting = Stores.setting;
    if (keys.isEmpty) return false;
    return !setting.virtualKeyIntroShown.fetch() ||
        _tapIsForOneKey &&
            !setting.modifierLockGuided.fetch() &&
            keys.any((e) => e.toggleable);
  }

  /// What is still to be told over a bar showing [keys], once ever: all of it,
  /// or what was added since to whoever has been through it.
  ///
  /// Written now rather than at the end: a walkthrough that reappears because
  /// the app was killed halfway through is worse than one seen once.
  static List<VirtKeyIntroStep> take(
    BuildContext context,
    Iterable<VirtualKey> keys,
  ) {
    if (!isDue(keys)) return const [];
    final setting = Stores.setting;
    final first = !setting.virtualKeyIntroShown.fetch();
    setting.virtualKeyIntroShown.put(true);
    if (_tapIsForOneKey) setting.modifierLockGuided.put(true);
    return first ? of(context) : [_modifiers(context.l10n)];
  }
}

/// Keeps a hardware keyboard with the walkthrough while [node] has the focus,
/// which is the page's to give: Tab goes round its buttons and not the keys it
/// describes, Enter and Space press the one focused, Escape closes it.
class VirtKeyIntroFocus extends StatefulWidget {
  const VirtKeyIntroFocus({
    super.key,
    required this.node,
    required this.onClose,
    required this.child,
  });

  final FocusScopeNode node;
  final VoidCallback onClose;
  final Widget child;

  @override
  State<VirtKeyIntroFocus> createState() => _VirtKeyIntroFocusState();
}

class _VirtKeyIntroFocusState extends State<VirtKeyIntroFocus> {
  static final _keys = {
    LogicalKeyboardKey.escape,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.space,
  };

  /// The one of [_keys] that went down here, and what was focused then.
  (LogicalKeyboardKey, FocusNode?)? _down;

  /// Acts as the key comes up. Closing focuses the terminal, which would be
  /// typed the rest of a press still held, and a held Enter would run through
  /// every step.
  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final key = event.logicalKey;
    if (!_keys.contains(key)) return KeyEventResult.ignored;
    switch (event) {
      case KeyDownEvent():
        _down = (key, primaryFocus);
      case KeyUpEvent() when _down == (key, primaryFocus):
        _down = null;
        // Made up for a release nobody saw: not an answer.
        if (event.synthesized) break;
        if (key == LogicalKeyboardKey.escape) {
          widget.onClose();
        } else if (primaryFocus?.context case final focused?) {
          Actions.maybeInvoke(focused, const ActivateIntent());
        }
      default:
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) =>
      FocusScope(node: widget.node, onKeyEvent: _onKey, child: widget.child);
}
