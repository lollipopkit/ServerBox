import 'package:material_ui/material_ui.dart';

/// Optional AppBar / `SettingsContentHeader` override published by an embedded
/// settings leaf so page-specific actions and contextual selection headers live
/// in the host bar rather than duplicating a second toolbar inside the body.
final class SettingsHeaderOverride {
  /// Settings node ID that owns this override; ignored whenever another node is
  /// active or search is open.
  final String nodeId;

  /// Contextual title replacing the default page title (e.g. `3 selected`).
  final String? title;

  /// Optional leading widget replacing Back (e.g. Close to exit selection).
  final Widget? leading;

  /// Trailing actions rendered in the host bar while this page is active.
  final List<Widget> actions;

  /// Optional back-press interceptor (e.g. exits multi-select before popping).
  final VoidCallback? onBack;

  /// Whether the host bar should use the contextual selection highlight.
  final bool highlighted;

  const SettingsHeaderOverride({
    required this.nodeId,
    this.title,
    this.leading,
    this.actions = const [],
    this.onBack,
    this.highlighted = false,
  });
}

/// Exposes the host `SettingsPage`'s header override notifier to embedded
/// settings leaf pages.
final class SettingsHeaderScope extends InheritedWidget {
  final ValueNotifier<SettingsHeaderOverride?> controller;

  const SettingsHeaderScope({
    super.key,
    required this.controller,
    required super.child,
  });

  static ValueNotifier<SettingsHeaderOverride?>? maybeOf(BuildContext context) {
    return context
        .getInheritedWidgetOfExactType<SettingsHeaderScope>()
        ?.controller;
  }

  @override
  bool updateShouldNotify(SettingsHeaderScope oldWidget) =>
      !identical(controller, oldWidget.controller);
}
