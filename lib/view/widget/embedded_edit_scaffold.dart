import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

/// Shared chrome for record editors that render either inline inside a
/// master-detail pane (header bar + hairline [Divider]) or as a standalone
/// route ([Scaffold] with [CustomAppBar]), with standard Delete and Save
/// actions.
class EmbeddedEditScaffold extends StatelessWidget {
  const EmbeddedEditScaffold({
    super.key,
    required this.embedded,
    required this.title,
    this.embeddedTitle,
    required this.onSave,
    this.onDelete,
    this.saving,
    required this.body,
  });

  final bool embedded;

  /// Title used in the standalone [CustomAppBar], and in the embedded header
  /// when [embeddedTitle] is omitted.
  final Widget title;

  /// Optional title widget for the embedded header (for example with an icon
  /// or status badge).
  final Widget? embeddedTitle;

  /// Callback for the Save action.
  final VoidCallback? onSave;

  /// When non-null, renders the Delete icon action before Save.
  final VoidCallback? onDelete;

  /// Optional saving-state listenable to disable Save and show a spinner.
  final ValueListenable<bool>? saving;

  final Widget body;

  List<Widget> _buildActions(BuildContext context) {
    final saveListenable = saving;
    Widget buildSaveButton(bool isSaving) => Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(4, 0, 8, 0),
      child: FilledButton(
        onPressed: isSaving ? null : onSave,
        style: FilledButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          visualDensity: VisualDensity.compact,
        ),
        child: isSaving
            ? const SizedLoading(
                15,
                padding: 0,
                builder: SizedLoading.circularBuilder,
              )
            : Text(libL10n.save),
      ),
    );

    return [
      if (onDelete != null)
        Btn.icon(
          text: libL10n.delete,
          onTap: onDelete,
          icon: Icon(
            Icons.delete_outline,
            size: 18,
            color: Theme.of(context).colorScheme.error,
          ),
        ),
      if (saveListenable != null)
        ValBuilder(listenable: saveListenable, builder: buildSaveButton)
      else
        buildSaveButton(false),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final actions = _buildActions(context);
    if (embedded) {
      return Column(
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: CustomAppBar.appBarHeight,
            ),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 6, 4),
              child: Row(
                children: [
                  Expanded(child: embeddedTitle ?? title),
                  ...actions,
                ],
              ),
            ),
          ),
          Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: Hairline.color(context),
          ),
          Expanded(child: body),
        ],
      );
    }

    return Scaffold(
      appBar: CustomAppBar(title: title, actions: actions),
      body: body,
    );
  }
}
