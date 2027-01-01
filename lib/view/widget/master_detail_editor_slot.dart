import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/inset.dart';
import 'package:server_box/view/widget/edit_guard.dart';
import 'package:server_box/view/widget/search_pill.dart';

/// Tracks the active master-detail editor target, its [GlobalKey], and
/// [EditGuard.mayReplace] gating across wide switches and narrow opens.
final class MasterDetailEditorController {
  /// Sentinel target representing an inline-create editor.
  static const Object creating = #masterDetailCreating;

  Object? _selected;
  bool _dirty = false;
  Object? _editorTarget;
  GlobalKey _editorKey = GlobalKey();

  /// Explicitly chosen target (an item id, [creating], or null).
  Object? get selected => _selected;

  /// Selected item id when an existing record is chosen, or null.
  String? get selectedId => switch (_selected) {
    final String id => id,
    _ => null,
  };

  /// Whether the inline-create editor is active.
  bool get isCreating => identical(_selected, creating);

  /// Whether the mounted inline editor currently reports unsaved edits.
  bool get isDirty => _dirty;

  /// Whether a narrow transition should keep the editor alive offstage.
  bool get hasDraft => _dirty || isCreating;

  /// Returns the stable [GlobalKey] for [target], rotating it whenever the
  /// target changes so the previous editor state is cleanly discarded.
  GlobalKey keyFor(Object target) {
    if (_editorTarget != target) {
      _editorTarget = target;
      _editorKey = GlobalKey();
    }
    return _editorKey;
  }

  /// Records that no editor is currently mounted (e.g. empty list or search).
  void detachEditor() {
    if (_editorTarget != null) {
      _editorTarget = null;
      _editorKey = GlobalKey();
    }
  }

  /// Updates the explicit selection and clears the cached dirty flag.
  void select(Object? target) {
    _dirty = false;
    _selected = target;
    if (target == null) {
      _editorTarget = null;
      _editorKey = GlobalKey();
    }
  }

  /// Records dirty state reported by the active embedded editor.
  ///
  /// When [pinTarget] is supplied and the editor becomes dirty while nothing
  /// was explicitly selected (an auto-previewed first row), pins [pinTarget]
  /// so list updates or search changes cannot swap it out. Returns true when
  /// [hasDraft] or [selected] changed so the caller can rebuild.
  bool markDirty(bool dirty, {Object? pinTarget}) {
    final prevDraft = hasDraft;
    final prevSelected = _selected;
    _dirty = dirty;
    if (dirty && _selected == null && pinTarget != null) {
      _selected = pinTarget;
    }
    return hasDraft != prevDraft || _selected != prevSelected;
  }

  /// Clears selection when it still matches [expected] (e.g. after deletion).
  /// Returns true when [selected] changed.
  bool clearIfSelected(Object expected) {
    if (_selected != expected) return false;
    select(null);
    return true;
  }

  /// Switches the inline editor to [target], asking [EditGuard.mayReplace]
  /// first when the current editor holds unsaved edits.
  ///
  /// When [stillValid] is supplied and returns false after the guard prompt
  /// (e.g. a concurrent sync deleted [target] while the prompt was open),
  /// clears the selection instead of selecting the stale target.
  ///
  /// If [target] is already mounted in the editor slot (such as an
  /// auto-previewed first row), pins it without asking or recreating state.
  /// Returns true when the caller should rebuild.
  Future<bool> open(
    Object target, {
    required bool Function() isMounted,
    bool Function(Object target)? stillValid,
  }) async {
    if (target == _editorTarget) {
      if (stillValid != null && !stillValid(target)) {
        select(null);
        return true;
      }
      if (_selected != target) {
        _selected = target;
        return true;
      }
      return false;
    }
    if (!await EditGuard.mayReplace(_editorKey.currentContext)) return false;
    if (!isMounted()) return false;
    if (stillValid != null && !stillValid(target)) {
      select(null);
      return true;
    }
    select(target);
    return true;
  }

  /// Clears a matching offstage editor for [target] before pushing a narrow
  /// standalone editor, asking [EditGuard.mayReplace] if it has unsaved edits.
  ///
  /// Returns true when narrow navigation may proceed.
  Future<bool> prepareNarrow(
    Object target, {
    required bool Function() isMounted,
    VoidCallback? onCleared,
  }) async {
    if (target != _editorTarget) return true;
    final ctx = _editorKey.currentContext;
    if (ctx == null) {
      select(null);
      return true;
    }
    if (!await EditGuard.mayReplace(ctx)) return false;
    if (!isMounted()) return false;
    select(null);
    onCleared?.call();
    return true;
  }
}

/// Adaptive master-detail layout helper scoped strictly to:
/// - splitting at [AdaptivePanes.kSplitWidth],
/// - laying out [listBuilder] beside [editor] (or [emptyDetail]) when wide, and
/// - keeping [editor] mounted offstage in narrow mode when [preserveOffstage]
///   is true so unsaved drafts survive transient width changes.
class MasterDetailEditorSlot extends StatelessWidget {
  const MasterDetailEditorSlot({
    super.key,
    required this.listBuilder,
    required this.editor,
    required this.emptyDetail,
    this.listWidth = 276,
    this.preserveOffstage = true,
    this.wide,
  });

  /// Canonical split width shared with [AdaptivePanes].
  static const double splitWidth = AdaptivePanes.kSplitWidth;

  /// Whether [width] qualifies for the two-pane master-detail layout.
  static bool isWide(double width) => width >= splitWidth;

  /// Builds the list pane for either wide (sidebar) or narrow (full-width).
  final Widget Function(BuildContext context, bool wide) listBuilder;

  /// Active inline editor widget, or null when nothing is open.
  final Widget? editor;

  /// Placeholder rendered in the detail pane in wide mode when [editor] is null.
  final Widget emptyDetail;

  /// Width of the master list column in wide mode.
  final double listWidth;

  /// Whether a non-null [editor] stays mounted offstage in narrow mode.
  final bool preserveOffstage;

  /// Optional precomputed split flag when the caller already evaluated
  /// [LayoutBuilder] above this slot.
  final bool? wide;

  @override
  Widget build(BuildContext context) {
    final overrideWide = wide;
    if (overrideWide != null) {
      return _buildForWidth(context, wide: overrideWide);
    }
    return LayoutBuilder(
      builder: (context, constraints) =>
          _buildForWidth(context, wide: isWide(constraints.maxWidth)),
    );
  }

  Widget _buildForWidth(BuildContext context, {required bool wide}) {
    final listPane = listBuilder(context, wide);
    if (!wide) {
      final activeEditor = editor;
      if (activeEditor == null || !preserveOffstage) return listPane;
      return Stack(
        children: [
          listPane,
          Positioned.fill(
            child: ExcludeFocus(
              excluding: true,
              child: Offstage(
                offstage: true,
                child: TickerMode(enabled: false, child: activeEditor),
              ),
            ),
          ),
        ],
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(width: listWidth, child: listPane),
        VerticalDivider(
          width: Hairline.thickness,
          thickness: Hairline.thickness,
          color: Hairline.color(context),
        ),
        Expanded(child: editor ?? emptyDetail),
      ],
    );
  }
}

/// Shared search + add header (with optional trailing action and filter bar)
/// for master-detail CRUD list pages.
class MasterDetailSearchHeader extends StatelessWidget {
  const MasterDetailSearchHeader({
    super.key,
    required this.controller,
    required this.onChanged,
    this.onAdd,
    this.trailing,
    this.filterBar,
    this.hint,
  });

  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final VoidCallback? onAdd;
  final Widget? trailing;
  final Widget? filterBar;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: CustomAppBar.appBarHeight,
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(10, 4, 6, 4),
            child: Row(
              children: [
                Expanded(
                  child: SearchPill(
                    controller: controller,
                    hint: hint ?? libL10n.search,
                    compact: true,
                    onChanged: onChanged,
                  ),
                ),
                const SizedBox(width: 4),
                trailing ??
                    Btn.icon(
                      text: libL10n.add,
                      icon: const Icon(Icons.add, size: 19),
                      onTap: onAdd,
                    ),
              ],
            ),
          ),
        ),
        if (filterBar case final bar?)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: bar,
          ),
        Divider(
          height: Hairline.thickness,
          thickness: Hairline.thickness,
          color: Hairline.color(context),
        ),
      ],
    );
  }
}

/// Shared empty search-result placeholder for master-detail CRUD list pages.
class MasterDetailSearchEmpty extends StatelessWidget {
  const MasterDetailSearchEmpty({super.key, required this.query});

  final String query;

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      slivers: [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Padding(
            padding: context.padBottom(const EdgeInsets.all(24)),
            child: Center(
              child: EmptyMark(icon: Icons.search_off, label: query),
            ),
          ),
        ),
      ],
    );
  }
}
