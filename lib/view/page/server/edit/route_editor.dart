import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/server.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/tailscale_account.dart';
import 'package:server_box/view/page/route/node_kind_ui.dart';
import 'package:server_box/view/page/server/edit/route_batch_apply.dart';
import 'package:server_box/view/page/server/edit/route_canvas.dart';
import 'package:server_box/view/page/server/edit/route_draft.dart';
import 'package:server_box/view/page/server/edit/route_guidance.dart';
import 'package:server_box/view/page/server/edit/route_item_sheets.dart';

export 'package:server_box/view/page/server/edit/route_item_sheets.dart';

/// Advanced route list editor shown inside `ServerEditPage` when in Advanced
/// mode (#2107 Phase 5).
class RouteEditorSection extends ConsumerWidget {
  const RouteEditorSection({
    super.key,
    required this.serverId,
    required this.draft,
    required this.otherIsLocal,
    required this.tailcatAvailable,
    required this.persistedCredIdsWithPwd,
    required this.onChanged,
    required this.onPromoted,
  });

  final String serverId;
  final RouteDraftState draft;
  final bool otherIsLocal;
  final bool tailcatAvailable;
  final Set<String> persistedCredIdsWithPwd;
  final ValueChanged<RouteDraftState> onChanged;
  final void Function(Set<String> promotedNodeIds, Set<String> promotedCredIds)
  onPromoted;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final storeNodes = {
      for (final n in ref.watch(routeNodesProvider)) n.id: n,
    };
    final storeCreds = {
      for (final c in ref.watch(routeCredentialsProvider)) c.id: c,
    };
    final tsAccounts = {
      for (final a in ref.watch(tailscaleAccountProvider).accounts) a.id: a,
    };
    final serversById = ref.watch(serversProvider).servers;
    final merged = draft.mergedMaps(
      serverId: serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RouteTopologyCanvas(
          serverId: serverId,
          draft: draft,
          otherIsLocal: otherIsLocal,
          tailcatAvailable: tailcatAvailable,
          persistedCredIdsWithPwd: persistedCredIdsWithPwd,
          onChanged: onChanged,
          onPromoted: onPromoted,
          onExpand: () => _openFullCanvas(context, ref),
        ),
        UIs.height7,
        if (draft.routes.isEmpty)
          CardX(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 13),
              child: Center(
                child: Text(libL10n.empty, style: UIs.textGrey),
              ),
            ),
          )
        else
          ReorderableListView(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            buildDefaultDragHandles: false,
            onReorderItem: (oldIndex, newIndex) {
              final next = List<ServerRoute>.from(draft.routes);
              final moved = next.removeAt(oldIndex);
              next.insert(newIndex, moved);
              onChanged(draft.copyWith(routes: next));
            },
            children: [
              for (var i = 0; i < draft.routes.length; i++)
                _buildRouteRow(
                  context,
                  ref,
                  index: i,
                  route: draft.routes[i],
                  allNodes: merged.nodesById,
                  allCreds: merged.credsById,
                  tsAccounts: tsAccounts,
                  serversById: serversById,
                  storeNodes: storeNodes,
                  storeCreds: storeCreds,
                ),
            ],
          ),
        UIs.height7,
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilledButton.tonalIcon(
              onPressed: () => _openAddRoute(context, ref),
              icon: const Icon(Icons.add, size: 18),
              label: Text(l10n.routeAddRoute),
            ),
            if (draft.routes.isNotEmpty)
              Btn.row(
                mainAxisSize: MainAxisSize.min,
                icon: const Icon(Icons.playlist_add_check_outlined, size: 18),
                text: l10n.routeBatchApply,
                onTap: () => showRouteBatchApplySheet(
                  context,
                  ref: ref,
                  sourceServerId: serverId,
                  sourceDraft: draft,
                ),
              ),
          ],
        ),
        UIs.height7,
        _buildDialModeRow(context),
      ],
    );
  }

  Widget _buildDialModeRow(BuildContext context) {
    final mode = draft.dialMode;
    final label = switch (mode) {
      null => l10n.routeDialModeGlobal,
      DialMode.sequential => l10n.routeDialModeSequential,
      DialMode.race => l10n.routeDialModeRace,
    };
    return ListTile(
      leading: const Icon(Icons.alt_route),
      title: Text(l10n.routeDialMode),
      trailing: ContextMenuButton(
        actions: () => [
          ContextMenuAction(
            text: l10n.routeDialModeGlobal,
            checked: mode == null,
            onTap: () => onChanged(draft.copyWith(dialMode: () => null)),
          ),
          ContextMenuAction(
            text: l10n.routeDialModeSequential,
            checked: mode == DialMode.sequential,
            onTap: () => onChanged(
              draft.copyWith(dialMode: () => DialMode.sequential),
            ),
          ),
          ContextMenuAction(
            text: l10n.routeDialModeRace,
            checked: mode == DialMode.race,
            onTap: () => onChanged(
              draft.copyWith(dialMode: () => DialMode.race),
            ),
          ),
        ],
        child: ContextMenuButton.value(Text(label)),
      ),
    ).cardx;
  }

  Widget _buildRouteRow(
    BuildContext context,
    WidgetRef ref, {
    required int index,
    required ServerRoute route,
    required Map<String, Node> allNodes,
    required Map<String, rc.Credential> allCreds,
    required Map<String, TailscaleAccount> tsAccounts,
    required Map<String, Spi> serversById,
    required Map<String, Node> storeNodes,
    required Map<String, rc.Credential> storeCreds,
  }) {
    final node = allNodes[route.nodeId];
    final title = node == null
        ? route.nodeId
        : RouteDraftState.describeNode(
            node,
            allCreds: allCreds,
            tsAccounts: tsAccounts,
            serversById: serversById,
          );
    final hopChain = node == null
        ? null
        : RouteDraftState.hopChainSummary(
            node,
            allNodes: allNodes,
            allCreds: allCreds,
            tsAccounts: tsAccounts,
            serversById: serversById,
          );
    final isPersistedOwned =
        node != null &&
        node.isOwned &&
        node is! LocalNode &&
        _isOwnedClosureSyncedWithStore(
          node.id,
          allNodes: allNodes,
          allCreds: allCreds,
          storeNodes: storeNodes,
          storeCreds: storeCreds,
        );
    final badge = node == null
        ? null
        : (node.isShared ? l10n.routeSharedBadge : l10n.routePrivateBadge);

    return CardX(
      key: ValueKey('route-$index-${route.nodeId}'),
      child: ListTile(
        leading: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ReorderableDragStartListener(
              index: index,
              child: const Padding(
                padding: EdgeInsets.only(right: 6),
                child: Icon(Icons.drag_indicator, size: 18),
              ),
            ),
            Icon(node == null ? Icons.help_outline : nodeKindIcon(node.kind)),
          ],
        ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: route.enabled ? null : UIs.textGrey,
              ),
            ),
            if (badge != null) ...[
              UIs.width7,
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(badge, style: UIs.text11Grey),
              ),
            ],
          ],
        ),
        subtitle: _buildRouteRowSubtitle(
          context,
          ref,
          node: node,
          hopChain: hopChain,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SwitchX(
              value: route.enabled,
              onChanged: (v) {
                final next = List<ServerRoute>.from(draft.routes);
                next[index] = ServerRoute(nodeId: route.nodeId, enabled: v);
                onChanged(draft.copyWith(routes: next));
              },
            ),
            ContextMenuButton(
              actions: () => [
                ContextMenuAction(
                  icon: Icons.edit_outlined,
                  text: libL10n.edit,
                  onTap: () => _openEditRoute(context, ref, index),
                ),
                if (isPersistedOwned)
                  ContextMenuAction(
                    icon: Icons.ios_share,
                    text: l10n.routePromoteToShared,
                    onTap: () => _promoteNode(context, ref, node.id),
                  ),
                ContextMenuAction(
                  icon: Icons.delete_outline,
                  text: libL10n.delete,
                  destructive: true,
                  onTap: () {
                    final next = List<ServerRoute>.from(draft.routes)
                      ..removeAt(index);
                    onChanged(draft.copyWith(routes: next).pruned(storeNodes));
                  },
                ),
              ],
            ),
          ],
        ),
        onTap: () => _openEditRoute(context, ref, index),
      ),
    );
  }

  Widget? _buildRouteRowSubtitle(
    BuildContext context,
    WidgetRef ref, {
    required Node? node,
    required String? hopChain,
  }) {
    final canQuickHop =
        node != null &&
        node.isOwned &&
        node.ownerServerId == serverId &&
        (node is SshNode || node is MonitorNode);
    if (!canQuickHop) {
      if (hopChain == null) return null;
      return Text(
        '→ $hopChain',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: UIs.text12Grey,
      );
    }

    final scheme = Theme.of(context).colorScheme;
    final hasHop = hopChain != null;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Material(
          key: ValueKey('route_row_hop_chip_${node.id}'),
          color: hasHop
              ? scheme.surfaceContainerHighest
              : scheme.primaryContainer.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(999),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _quickPickHopForRow(context, ref, node),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    hasHop ? Icons.alt_route : Icons.add,
                    size: 13,
                    color: hasHop
                        ? scheme.onSurfaceVariant
                        : scheme.onPrimaryContainer,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      hasHop ? '→ $hopChain' : l10n.routeQuickAddHop,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: hasHop
                            ? scheme.onSurfaceVariant
                            : scheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _quickPickHopForRow(
    BuildContext context,
    WidgetRef ref,
    Node node,
  ) async {
    final picked = await pickRouteHopForNode(
      context,
      ref: ref,
      serverId: serverId,
      draft: draft,
      destKind: node.kind,
      targetNodeId: node.id,
      targetHost: switch (node) {
        SshNode(:final host) => host,
        MonitorNode(:final url) => url.host,
        _ => null,
      },
      currentViaId: node.via,
      tailcatAvailable: tailcatAvailable,
    );
    if (picked == null || !context.mounted) return;
    final updated = await applyRouteHopPickToNode(
      context,
      serverId: serverId,
      targetNode: node,
      currentDraft: draft,
      picked: picked,
    );
    if (updated != null && context.mounted) {
      onChanged(updated);
    }
  }

  bool _isOwnedClosureSyncedWithStore(
    String startNodeId, {
    required Map<String, Node> allNodes,
    required Map<String, rc.Credential> allCreds,
    required Map<String, Node> storeNodes,
    required Map<String, rc.Credential> storeCreds,
  }) => isOwnedRouteClosureSyncedWithStore(
    startNodeId,
    allNodes: allNodes,
    allCreds: allCreds,
    storeNodes: storeNodes,
    storeCreds: storeCreds,
  );

  Future<void> _promoteNode(
    BuildContext context,
    WidgetRef ref,
    String nodeId,
  ) => promoteRouteNodeWithSheet(context, ref, nodeId, onPromoted: onPromoted);

  Future<void> _openFullCanvas(BuildContext context, WidgetRef ref) async {
    await Navigator.of(context).push<void>(
      AppPageRoute<void>(
        builder: (_) => RouteCanvasPage(
          serverId: serverId,
          initialDraft: draft,
          otherIsLocal: otherIsLocal,
          tailcatAvailable: tailcatAvailable,
          persistedCredIdsWithPwd: persistedCredIdsWithPwd,
          onPromoted: onPromoted,
          onDraftChanged: onChanged,
        ),
      ),
    );
  }

  Future<void> _openAddRoute(BuildContext context, WidgetRef ref) async {
    final updated = await showRouteItemEditorSheet(
      context,
      ref: ref,
      serverId: serverId,
      draft: draft,
      routeIndex: null,
      allowLocal: LocalServer.isSupported && !otherIsLocal,
      tailcatAvailable: tailcatAvailable,
      persistedCredIdsWithPwd: persistedCredIdsWithPwd,
    );
    if (updated != null) onChanged(updated);
  }

  Future<void> _openEditRoute(
    BuildContext context,
    WidgetRef ref,
    int index,
  ) async {
    final updated = await showRouteItemEditorSheet(
      context,
      ref: ref,
      serverId: serverId,
      draft: draft,
      routeIndex: index,
      allowLocal: LocalServer.isSupported && !otherIsLocal,
      tailcatAvailable: tailcatAvailable,
      persistedCredIdsWithPwd: persistedCredIdsWithPwd,
    );
    if (updated != null) onChanged(updated);
  }
}
