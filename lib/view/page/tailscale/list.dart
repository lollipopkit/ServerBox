import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/inset.dart';
import 'package:server_box/core/tailscale/engine.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/tailscale_account.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/edit_args.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/page/tailscale/edit.dart';
import 'package:server_box/view/widget/master_detail_editor_slot.dart';
import 'package:server_box/view/widget/search_pill.dart';
import 'package:server_box/view/widget/status/server_side_tile.dart';

/// Lists reusable userspace Tailscale / Headscale accounts.
class TailscaleAccountsListPage extends ConsumerStatefulWidget {
  const TailscaleAccountsListPage({super.key});

  @override
  ConsumerState<TailscaleAccountsListPage> createState() =>
      _TailscaleAccountsListPageState();
}

class _TailscaleAccountsListPageState
    extends ConsumerState<TailscaleAccountsListPage> {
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

  Future<void> _openNarrow(TailscaleAccount? account) async {
    final target = account?.id ?? MasterDetailEditorController.creating;
    final ok = await _slot.prepareNarrow(
      target,
      isMounted: () => mounted,
      onCleared: () => setState(() {}),
    );
    if (!ok || !mounted) return;
    await TailscaleAccountEditPage.route.go(
      context,
      args: TailscaleAccountEditPageArgs(
        account: account,
        onOpenServer: _openServer,
      ),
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
    final accounts = ref.watch(tailscaleAccountProvider).accounts;
    ref.watch(serversProvider);
    ref.watch(routeNodesProvider);

    final usageCount = <String, int>{
      for (final acc in accounts)
        acc.id: Stores.tailscaleAccount.serversUsing(acc.id),
    };

    TailscaleAccount? activeAccount;
    if (_slot.selectedId case final String id) {
      activeAccount = accounts.firstWhereOrNull((a) => a.id == id);
      if (activeAccount == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _slot.clearIfSelected(id)) setState(() {});
        });
      }
    }

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: StreamBuilder<(String, TailscaleNodeState)>(
          stream: TailscaleManager.shared.stateChanges,
          builder: (context, _) {
            final needle = _query.trim().toLowerCase();
            final filtered = [
              for (final account in accounts)
                if (_matches(
                  account,
                  TailscaleManager.shared.stateOf(account.id),
                  needle,
                ))
                  account,
            ];

            final isCreating = _slot.isCreating;
            final detailAccount = isCreating
                ? null
                : (activeAccount ??
                      (needle.isEmpty
                          ? accounts.firstOrNull
                          : filtered.firstOrNull));
            final editor = _buildEditor(
              isCreating: isCreating,
              selectedAccount: detailAccount,
            );

            return MasterDetailEditorSlot(
              preserveOffstage: _slot.hasDraft,
              editor: editor,
              emptyDetail: _buildEmptyDetail(context, wide: true),
              listBuilder: (context, wide) => wide
                  ? _buildWideList(
                      context,
                      query: _query,
                      filtered: filtered,
                      usageCount: usageCount,
                      selectedAccount: detailAccount,
                      isCreating: isCreating,
                    )
                  : _buildNarrow(context, _query, filtered, usageCount),
            );
          },
        ),
      ),
    );
  }

  static void _openServer(BuildContext context, Spi spi) {
    unawaited(AppRoutes.openServerEdit(context, ServerEditArgs(spi)));
  }

  Widget? _buildEditor({
    required bool isCreating,
    required TailscaleAccount? selectedAccount,
  }) {
    if (isCreating) {
      return TailscaleAccountEditPage(
        key: _slot.keyFor(MasterDetailEditorController.creating),
        args: TailscaleAccountEditPageArgs(
          embedded: true,
          onDirtyChanged: (dirty) => _slot.markDirty(dirty),
          onSaved: (saved) => _selectTarget(saved.id),
          onOpenServer: _openServer,
        ),
      );
    }
    if (selectedAccount != null) {
      return TailscaleAccountEditPage(
        key: _slot.keyFor(selectedAccount.id),
        args: TailscaleAccountEditPageArgs(
          account: selectedAccount,
          embedded: true,
          onDirtyChanged: (dirty) {
            if (_slot.markDirty(dirty, pinTarget: selectedAccount.id)) {
              setState(() {});
            }
          },
          onSaved: (saved) => _selectTarget(saved.id),
          onDeleted: () => _selectTarget(null),
          onOpenServer: _openServer,
        ),
      );
    }
    _slot.detachEditor();
    return null;
  }

  bool _matches(
    TailscaleAccount account,
    TailscaleNodeState runtime,
    String needle,
  ) {
    if (needle.isEmpty) return true;
    return account.name.toLowerCase().contains(needle) ||
        account.label.toLowerCase().contains(needle) ||
        (runtime.primaryIp?.toLowerCase().contains(needle) ?? false) ||
        (runtime.tailnet?.toLowerCase().contains(needle) ?? false);
  }

  Widget _buildWideList(
    BuildContext context, {
    required String query,
    required List<TailscaleAccount> filtered,
    required Map<String, int> usageCount,
    required TailscaleAccount? selectedAccount,
    required bool isCreating,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final trimmedQuery = query.trim();
    return Column(
      children: [
        _buildSearchHeader(context, wide: true),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: EmptyMark(
                    icon: trimmedQuery.isEmpty
                        ? Icons.hub_outlined
                        : Icons.search_off,
                    label: trimmedQuery.isEmpty ? libL10n.empty : trimmedQuery,
                  ),
                )
              : ListView.builder(
                  padding: context.padBottom(
                    const EdgeInsets.fromLTRB(8, 8, 8, 16),
                  ),
                  itemCount: filtered.length,
                  itemBuilder: (_, index) {
                    final account = filtered[index];
                    final selected =
                        !isCreating && selectedAccount?.id == account.id;
                    final count = usageCount[account.id] ?? 0;
                    final runtime = TailscaleManager.shared.stateOf(account.id);
                    final subtitle = runtime.primaryIp != null
                        ? '${runtime.primaryIp} · ${account.controlHostLabel}'
                        : account.label;
                    return StatusSideTile(
                      selected: selected,
                      useSidebarTheme: true,
                      outerPadding: const EdgeInsets.symmetric(vertical: 1.5),
                      onTap: () => _openEditor(account.id),
                      title: account.name,
                      inlineBadge: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _buildStatusBadge(
                            context,
                            runtime,
                            onSelectedRow: selected,
                          ),
                          if (account.authMode == TailscaleAuthMode.authKey) ...[
                            const SizedBox(width: 4),
                            Icon(
                              Icons.vpn_key_outlined,
                              size: 12,
                              color: scheme.primary,
                            ),
                          ],
                        ],
                      ),
                      subtitle: subtitle,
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
    List<TailscaleAccount> filtered,
    Map<String, int> usageCount,
  ) {
    final scheme = Theme.of(context).colorScheme;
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
                    final account = filtered[index];
                    final count = usageCount[account.id] ?? 0;
                    final runtime = TailscaleManager.shared.stateOf(account.id);
                    final subtitle = runtime.primaryIp != null
                        ? '${runtime.primaryIp} · ${account.controlHostLabel}'
                        : account.label;
                    return CardX(
                      child: ListTile(
                        title: Row(
                          children: [
                            Flexible(
                              child: Text(
                                account.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 6),
                            _buildStatusBadge(context, runtime),
                            if (account.authMode ==
                                TailscaleAuthMode.authKey) ...[
                              const SizedBox(width: 4),
                              Icon(
                                Icons.vpn_key_outlined,
                                size: 13,
                                color: scheme.primary,
                              ),
                            ],
                          ],
                        ),
                        subtitle: Text(
                          subtitle,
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
                        onTap: () => unawaited(_openNarrow(account)),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  static Widget _buildStatusBadge(
    BuildContext context,
    TailscaleNodeState runtime, {
    bool onSelectedRow = false,
  }) {
    final (label, bg, fg) = tailscaleStatusBadgeStyle(context, runtime);
    return SidePillBadge(
      label: label,
      backgroundColor: bg,
      foregroundColor: fg,
      onSelectedRow: onSelectedRow,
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
                    Icons.hub_outlined,
                    size: 36,
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                  ),
                  const SizedBox(height: 10),
                  Text(libL10n.empty, style: UIs.textGrey),
                  const SizedBox(height: 16),
                  Btn.row(
                    onTap: () => _onAdd(wide: wide),
                    icon: Icon(Icons.add, size: 18, color: scheme.primary),
                    gap: 6,
                    mainAxisSize: MainAxisSize.min,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    text: libL10n.add,
                    textStyle: TextStyle(
                      color: scheme.primary,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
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
