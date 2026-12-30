import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/inset.dart';
import 'package:server_box/data/model/bmc/bmc_credential.dart';
import 'package:server_box/data/model/bmc/bmc_target.dart';
import 'package:server_box/data/provider/bmc/bmc_credential.dart';
import 'package:server_box/data/provider/bmc/targets.dart';
import 'package:server_box/view/page/bmc/common.dart';
import 'package:server_box/view/page/bmc/credential/edit.dart';
import 'package:server_box/view/page/bmc/edit.dart';
import 'package:server_box/view/widget/master_detail_editor_slot.dart';
import 'package:server_box/view/widget/search_pill.dart';
import 'package:server_box/view/widget/status/server_side_tile.dart';

/// The BMC accounts, and how many targets each one opens.
///
/// Its own page because the account outlives the target it was first typed
/// into: a rack shares one, so rotating a password is one edit here rather
/// than twenty in the target editor.
class BmcCredentialsListPage extends ConsumerStatefulWidget {
  const BmcCredentialsListPage({super.key});

  @override
  ConsumerState<BmcCredentialsListPage> createState() =>
      _BmcCredentialsListPageState();
}

class _BmcCredentialsListPageState
    extends ConsumerState<BmcCredentialsListPage> {
  final _searchCtrl = TextEditingController();
  final _slot = MasterDetailEditorController();
  String _query = '';

  /// Opens [target] in the editor's place, asked first when that has unsaved
  /// edits.
  Future<void> _openEditor(Object target) async {
    if (await _slot.open(target, isMounted: () => mounted)) {
      setState(() {});
    }
  }

  Future<void> _openNarrow(BmcCredential? cred) async {
    final target = cred?.id ?? MasterDetailEditorController.creating;
    final ok = await _slot.prepareNarrow(
      target,
      isMounted: () => mounted,
      onCleared: () => setState(() {}),
    );
    if (!ok || !mounted) return;
    await BmcCredentialEditPage.route.go(
      context,
      args: cred == null
          ? null
          : BmcCredentialEditPageArgs(cred: cred, onOpenTarget: _openTarget),
    );
  }

  void _selectTarget(Object? target) {
    setState(() => _slot.select(target));
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final creds = ref.watch(bmcCredentialProvider).creds;
    final targets = ref.watch(bmcTargetsProvider).targets.values;
    ref.listen(bmcCredentialProvider, (_, next) {
      final selectedId = _slot.selectedId;
      if (selectedId != null && !next.creds.any((c) => c.id == selectedId)) {
        setState(() => _slot.select(null));
      }
    });

    final needle = _query.trim().toLowerCase();
    final filtered = [
      for (final cred in creds)
        if (_matches(cred, needle)) cred,
    ];
    final usageCount = <String, int>{};
    for (final target in targets) {
      final credId = target.credId;
      if (credId != null && credId.isNotEmpty) {
        usageCount[credId] = (usageCount[credId] ?? 0) + 1;
      }
    }

    final BmcCredential? activeCred = switch (_slot.selectedId) {
      final String id => creds.firstWhereOrNull((c) => c.id == id),
      null => null,
    };
    final isCreating = _slot.isCreating;
    final detailCred = isCreating
        ? null
        : (activeCred ??
              (needle.isEmpty ? creds.firstOrNull : filtered.firstOrNull));
    final editor = _buildEditor(
      isCreating: isCreating,
      selectedCred: detailCred,
    );

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: MasterDetailEditorSlot(
          preserveOffstage: _slot.hasDraft,
          editor: editor,
          emptyDetail: _buildEmptyDetail(context, wide: true),
          listBuilder: (context, wide) => wide
              ? _buildWideList(
                  context,
                  query: _query,
                  filtered: filtered,
                  usageCount: usageCount,
                  selectedCred: detailCred,
                  isCreating: isCreating,
                )
              : _buildNarrow(context, _query, filtered, usageCount),
        ),
      ),
    );
  }

  static void _openTarget(BuildContext context, BmcTarget target) {
    unawaited(
      BmcTargetEditPage.route.go(
        context,
        args: BmcTargetEditArgs(target: target),
      ),
    );
  }

  Widget? _buildEditor({
    required bool isCreating,
    required BmcCredential? selectedCred,
  }) {
    if (isCreating) {
      return BmcCredentialEditPage(
        key: _slot.keyFor(MasterDetailEditorController.creating),
        args: BmcCredentialEditPageArgs(
          embedded: true,
          onDirtyChanged: (dirty) => _slot.markDirty(dirty),
          onSaved: (saved) => _selectTarget(saved.id),
          onOpenTarget: _openTarget,
        ),
      );
    }
    if (selectedCred != null) {
      return BmcCredentialEditPage(
        key: _slot.keyFor(selectedCred.id),
        args: BmcCredentialEditPageArgs(
          cred: selectedCred,
          embedded: true,
          onDirtyChanged: (dirty) {
            if (_slot.markDirty(dirty, pinTarget: selectedCred.id)) {
              setState(() {});
            }
          },
          onSaved: (saved) => _selectTarget(saved.id),
          onDeleted: () => _selectTarget(null),
          onOpenTarget: _openTarget,
        ),
      );
    }
    _slot.detachEditor();
    return null;
  }

  bool _matches(BmcCredential cred, String needle) {
    if (needle.isEmpty) return true;
    return cred.name.toLowerCase().contains(needle) ||
        cred.user.toLowerCase().contains(needle);
  }

  Widget _buildWideList(
    BuildContext context, {
    required String query,
    required List<BmcCredential> filtered,
    required Map<String, int> usageCount,
    required BmcCredential? selectedCred,
    required bool isCreating,
  }) {
    return Column(
      children: [
        _buildSearchHeader(context, wide: true),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: EmptyMark(
                    icon: query.trim().isEmpty
                        ? Icons.developer_board
                        : Icons.search_off,
                    label: query.trim().isEmpty ? libL10n.empty : query.trim(),
                  ),
                )
              : ListView.builder(
                  padding: context.padBottom(
                    const EdgeInsets.fromLTRB(8, 8, 8, 16),
                  ),
                  itemCount: filtered.length,
                  itemBuilder: (_, index) {
                    final cred = filtered[index];
                    final selected = !isCreating && selectedCred?.id == cred.id;
                    final count = usageCount[cred.id] ?? 0;
                    return StatusSideTile(
                      selected: selected,
                      useSidebarTheme: true,
                      outerPadding: const EdgeInsets.symmetric(vertical: 1.5),
                      onTap: () => _openEditor(cred.id),
                      title: cred.name,
                      subtitle: cred.user,
                      monoSubtitle: true,
                      trailingBadge: count > 0
                          ? SidePillBadge(label: '$count', primary: true)
                          : null,
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildNarrow(
    BuildContext context,
    String rawQuery,
    List<BmcCredential> filtered,
    Map<String, int> usageCount,
  ) {
    final query = rawQuery.trim();
    return Column(
      children: [
        _buildSearchHeader(context, wide: false),
        Expanded(
          child: filtered.isEmpty
              ? (query.isNotEmpty
                    ? _buildSearchEmpty(context, query)
                    : _buildEmptyDetail(context, wide: false))
              : ListView.builder(
                  padding: context.padBottom(
                    const EdgeInsets.fromLTRB(12, 8, 12, 24),
                  ),
                  itemCount: filtered.length,
                  itemBuilder: (_, index) {
                    final cred = filtered[index];
                    final count = usageCount[cred.id] ?? 0;
                    return CardX(
                      child: ListTile(
                        title: Text(
                          cred.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          cred.user,
                          style: UIs.textGrey.copyWith(fontFamily: 'monospace'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (count > 0) ...[
                              SidePillBadge(label: '$count', primary: true),
                              const SizedBox(width: 6),
                            ],
                            const Icon(Icons.chevron_right, size: 18),
                          ],
                        ),
                        onTap: () => unawaited(_openNarrow(cred)),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildSearchHeader(BuildContext context, {required bool wide}) {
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
                    controller: _searchCtrl,
                    hint: libL10n.search,
                    compact: true,
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                const SizedBox(width: 4),
                Btn.icon(
                  text: libL10n.add,
                  icon: const Icon(Icons.add, size: 19),
                  onTap: () => _onAdd(wide: wide),
                ),
              ],
            ),
          ),
        ),
        Divider(
          height: Hairline.thickness,
          thickness: Hairline.thickness,
          color: Hairline.color(context),
        ),
      ],
    );
  }

  Widget _buildSearchEmpty(BuildContext context, String query) {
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

  Widget _buildEmptyDetail(BuildContext context, {required bool wide}) {
    final scheme = Theme.of(context).colorScheme;
    return CustomScrollView(
      slivers: [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Padding(
              padding: context.padBottom(const EdgeInsets.all(24)),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.developer_board,
                    size: 36,
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                  ),
                  const SizedBox(height: 10),
                  Text(libL10n.empty, style: UIs.textGrey),
                  const SizedBox(height: 16),
                  FilledButton.tonalIcon(
                    onPressed: () => _onAdd(wide: wide),
                    icon: const Icon(Icons.add, size: 17),
                    label: Text(libL10n.add),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  void _onAdd({required bool wide}) {
    if (wide) {
      unawaited(_openEditor(MasterDetailEditorController.creating));
    } else {
      unawaited(_openNarrow(null));
    }
  }
}
