import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/inset.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/ssh/keygen.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/provider/private_key.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/private_key/edit.dart';
import 'package:server_box/view/page/private_key/generate.dart';
import 'package:server_box/view/widget/master_detail_editor_slot.dart';
import 'package:server_box/view/widget/search_pill.dart';
import 'package:server_box/view/widget/status/server_side_tile.dart';

class PrivateKeysListPage extends ConsumerStatefulWidget {
  const PrivateKeysListPage({super.key});

  @override
  ConsumerState<PrivateKeysListPage> createState() => _PrivateKeyListState();
}

class _PrivateKeyListState extends ConsumerState<PrivateKeysListPage>
    with AfterLayoutMixin {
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

  Future<void> _openNarrow(PrivateKeyInfo? pki) async {
    final target = pki?.id ?? MasterDetailEditorController.creating;
    final ok = await _slot.prepareNarrow(
      target,
      isMounted: () => mounted,
      onCleared: () => setState(() {}),
    );
    if (!ok || !mounted) return;
    await PrivateKeyEditPage.route.go(
      context,
      args: pki == null ? null : PrivateKeyEditPageArgs(pki: pki),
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
    final pkis = ref.watch(privateKeyProvider).keys;
    ref.watch(serversProvider);
    ref.watch(routeCredentialsProvider);
    ref.watch(routeNodesProvider);
    final usageCount = <String, int>{
      for (final item in pkis)
        item.id: Stores.key.dependantsOf(item.id).affectedServerIds.length,
    };

    final needle = _query.trim().toLowerCase();
    final filtered = [
      for (final item in pkis)
        if (_matches(item, needle)) item,
    ];

    PrivateKeyInfo? activeKey;
    if (_slot.selectedId case final String id) {
      activeKey = pkis.firstWhereOrNull((k) => k.id == id);
      if (activeKey == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _slot.clearIfSelected(id)) setState(() {});
        });
      }
    }

    final isCreating = _slot.isCreating;
    final detailKey = isCreating
        ? null
        : (activeKey ??
              (needle.isEmpty ? pkis.firstOrNull : filtered.firstOrNull));
    final editor = _buildEditor(
      isCreating: isCreating,
      selectedKey: detailKey,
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
                  selectedKey: detailKey,
                  isCreating: isCreating,
                )
              : _buildNarrow(context, _query, filtered, usageCount),
        ),
      ),
    );
  }

  Widget? _buildEditor({
    required bool isCreating,
    required PrivateKeyInfo? selectedKey,
  }) {
    if (isCreating) {
      return PrivateKeyEditPage(
        key: _slot.keyFor(MasterDetailEditorController.creating),
        args: PrivateKeyEditPageArgs(
          embedded: true,
          onDirtyChanged: (dirty) => _slot.markDirty(dirty),
          onSaved: (saved) => _selectTarget(saved.id),
        ),
      );
    }
    if (selectedKey != null) {
      return PrivateKeyEditPage(
        key: _slot.keyFor(selectedKey.id),
        args: PrivateKeyEditPageArgs(
          pki: selectedKey,
          embedded: true,
          onDirtyChanged: (dirty) {
            if (_slot.markDirty(dirty, pinTarget: selectedKey.id)) {
              setState(() {});
            }
          },
          onSaved: (saved) => _selectTarget(saved.id),
          onDeleted: () => _selectTarget(null),
        ),
      );
    }
    _slot.detachEditor();
    return null;
  }

  bool _matches(PrivateKeyInfo item, String needle) {
    if (needle.isEmpty) return true;
    if (item.name.toLowerCase().contains(needle)) return true;
    final digest = describeSshKey(item.key);
    if (digest.fingerprint?.toLowerCase().contains(needle) ?? false) {
      return true;
    }
    if (digest.shortAlgorithm?.toLowerCase().contains(needle) ?? false) {
      return true;
    }
    if ((item.comment ?? digest.comment)?.toLowerCase().contains(needle) ??
        false) {
      return true;
    }
    return false;
  }

  Widget _buildWideList(
    BuildContext context, {
    required String query,
    required List<PrivateKeyInfo> filtered,
    required Map<String, int> usageCount,
    required PrivateKeyInfo? selectedKey,
    required bool isCreating,
  }) {
    final trimmedQuery = query.trim();
    return Column(
      children: [
        _buildSearchHeader(context, wide: true),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: EmptyMark(
                    icon: trimmedQuery.isEmpty
                        ? Icons.vpn_key_outlined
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
                    final item = filtered[index];
                    final selected = !isCreating && selectedKey?.id == item.id;
                    return _buildRailRow(
                      context,
                      item: item,
                      count: usageCount[item.id] ?? 0,
                      selected: selected,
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
    List<PrivateKeyInfo> filtered,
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
                    final item = filtered[index];
                    return _buildNarrowCard(
                      context,
                      item: item,
                      count: usageCount[item.id] ?? 0,
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildSearchHeader(BuildContext context, {required bool wide}) {
    final scheme = Theme.of(context).colorScheme;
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
                ContextMenuButton(
                  tooltip: libL10n.add,
                  actions: () => [
                    ContextMenuAction(
                      icon: Icons.vpn_key_outlined,
                      text: l10n.sshKeyGenerate,
                      onTap: () => unawaited(_openGenerate()),
                    ),
                    ContextMenuAction(
                      icon: Icons.file_open_outlined,
                      text: libL10n.import,
                      onTap: () => _openImport(wide: wide),
                    ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Icon(
                      Icons.add,
                      size: 19,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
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

  Widget _buildRailRow(
    BuildContext context, {
    required PrivateKeyInfo item,
    required int count,
    required bool selected,
  }) {
    final digest = describeSshKey(item.key);
    final scheme = Theme.of(context).colorScheme;
    final alg = digest.shortAlgorithm ?? item.type;
    final sub =
        digest.fingerprint ??
        item.comment ??
        digest.comment ??
        item.type ??
        libL10n.unknown;

    return StatusSideTile(
      selected: selected,
      useSidebarTheme: true,
      outerPadding: const EdgeInsets.symmetric(vertical: 1.5),
      onTap: () => _openEditor(item.id),
      title: item.name,
      inlineBadge: (alg != null && alg.isNotEmpty) || digest.isEncrypted
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (alg != null && alg.isNotEmpty)
                  SidePillBadge(
                    label: alg,
                    mono: true,
                    onSelectedRow: selected,
                  ),
                if (digest.isEncrypted) ...[
                  if (alg != null && alg.isNotEmpty) const SizedBox(width: 4),
                  Icon(Icons.lock_outline, size: 12, color: scheme.primary),
                ],
              ],
            )
          : null,
      subtitle: sub,
      monoSubtitle: digest.fingerprint != null,
      trailingBadge: count > 0
          ? SidePillBadge(label: '$count', primary: true)
          : null,
    );
  }

  Widget _buildNarrowCard(
    BuildContext context, {
    required PrivateKeyInfo item,
    required int count,
  }) {
    final digest = describeSshKey(item.key);
    final scheme = Theme.of(context).colorScheme;
    final alg = digest.shortAlgorithm ?? item.type;
    final lines = [
      ?digest.fingerprint,
      ?(item.comment ?? digest.comment),
      if (digest.isEmpty) item.type ?? libL10n.unknown,
    ];
    return CardX(
      child: ListTile(
        title: Row(
          children: [
            Flexible(
              child: Text(
                item.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (alg != null && alg.isNotEmpty) ...[
              const SizedBox(width: 6),
              SidePillBadge(label: alg, mono: true),
            ],
            if (digest.isEncrypted) ...[
              const SizedBox(width: 4),
              Icon(Icons.lock_outline, size: 13, color: scheme.primary),
            ],
          ],
        ),
        subtitle: Text(
          lines.join('\n'),
          style: UIs.textGrey,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        isThreeLine: lines.length > 1,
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
        onTap: () => unawaited(_openNarrow(item)),
      ),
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
                    Icons.vpn_key_outlined,
                    size: 36,
                    color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                  ),
                  const SizedBox(height: 10),
                  Text(libL10n.empty, style: UIs.textGrey),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: () => unawaited(_openGenerate()),
                        icon: const Icon(Icons.vpn_key_outlined, size: 17),
                        label: Text(l10n.sshKeyGenerate),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: () => _openImport(wide: wide),
                        icon: const Icon(Icons.file_open_outlined, size: 17),
                        label: Text(libL10n.import),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _openGenerate() async {
    final beforeIds = {for (final k in ref.read(privateKeyProvider).keys) k.id};
    await PrivateKeyGeneratePage.route.go(context);
    if (!mounted) return;
    final added = ref
        .read(privateKeyProvider)
        .keys
        .firstWhereOrNull((k) => !beforeIds.contains(k.id));
    if (added != null) {
      await _openEditor(added.id);
    }
  }

  void _openImport({required bool wide}) {
    if (wide) {
      unawaited(_openEditor(MasterDetailEditorController.creating));
    } else {
      unawaited(_openNarrow(null));
    }
  }

  @override
  FutureOr<void> afterFirstLayout(BuildContext context) {
    _autoAddSystemPrivateKey();
  }

  Future<void> _autoAddSystemPrivateKey() async {
    // Only trigger on desktop platform and no private key saved
    if (isDesktop && Stores.key.keys().isEmpty) {
      final home = Pfs.homeDir;
      if (home == null) return;
      final idRsaFile = File(home.joinPath('.ssh/id_rsa'));
      if (!idRsaFile.existsSync()) return;
      final sysPk = PrivateKeyInfo(
        id: ShortId.generate(),
        name: 'system',
        key: await idRsaFile.readAsString(),
      );
      if (!mounted) return;
      await context.showSheet(
        title: libL10n.attention,
        child: Text(l10n.addSystemPrivateKeyTip),
        actions: Btn.ok(
          onTap: () {
            context.popSheet();
            PrivateKeyEditPage.route.go(
              context,
              args: PrivateKeyEditPageArgs(pki: sysPk),
            );
          },
        ).toList,
      );
    }
  }
}
