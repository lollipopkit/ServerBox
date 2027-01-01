import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/server.dart';
import 'package:server_box/core/route/route_draft.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/tailscale_account.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/route/node_kind_ui.dart';
import 'package:server_box/view/page/route/nodes_page.dart'
    show SharedNodeEditArgs, SharedNodeEditPage;
import 'package:server_box/view/page/server/edit/route_batch_apply.dart';
import 'package:server_box/view/page/server/edit/route_canvas_layout.dart';
import 'package:server_box/view/page/server/edit/route_guidance.dart';
import 'package:server_box/view/page/server/edit/route_item_sheets.dart'
    show
        isOwnedRouteClosureSyncedWithStore,
        promoteRouteNodeWithSheet,
        showRouteItemEditorSheet;

part 'route_canvas_page.dart';

typedef _CanvasSnapshot = ({
  RouteDraftState workingDraft,
  Map<String, Node> allNodes,
  Map<String, rc.Credential> allCreds,
  Map<String, TailscaleAccount> tsAccounts,
  Map<String, Spi> serversById,
  Map<String, Node> storeNodes,
  Map<String, rc.Credential> storeCreds,
  RouteCanvasLayout layout,
});

/// Interactive left-to-right route topology canvas (`This device` -> hops ->
/// destinations) used inline in `RouteEditorSection` and expanded in
/// [RouteCanvasPage] (#2107).
class RouteTopologyCanvas extends ConsumerStatefulWidget {
  const RouteTopologyCanvas({
    super.key,
    required this.serverId,
    required this.draft,
    required this.otherIsLocal,
    required this.tailcatAvailable,
    required this.persistedCredIdsWithPwd,
    required this.onChanged,
    required this.onPromoted,
    this.expanded = false,
    this.selectedVertexId,
    this.onSelectedVertexChanged,
    this.selectedRouteIndex,
    this.onSelectedRouteChanged,
    this.onExpand,
  });

  final String serverId;
  final RouteDraftState draft;
  final bool otherIsLocal;
  final bool tailcatAvailable;
  final Set<String> persistedCredIdsWithPwd;
  final ValueChanged<RouteDraftState> onChanged;
  final void Function(Set<String> promotedNodeIds, Set<String> promotedCredIds)
  onPromoted;
  final bool expanded;
  final String? selectedVertexId;
  final ValueChanged<String?>? onSelectedVertexChanged;
  final int? selectedRouteIndex;
  final ValueChanged<int?>? onSelectedRouteChanged;
  final VoidCallback? onExpand;

  @override
  ConsumerState<RouteTopologyCanvas> createState() =>
      _RouteTopologyCanvasState();
}

class _RouteTopologyCanvasState extends ConsumerState<RouteTopologyCanvas> {
  final _transformCtrl = TransformationController();
  final _zoomPercent = ValueNotifier<int>(100);
  String? _localSelectedVertexId;
  int? _localSelectedRouteIndex;
  Size? _lastViewportSize;
  Size? _lastLayoutSize;
  bool _hasFittedOnce = false;

  String? get _selectedVertexId =>
      widget.onSelectedVertexChanged != null
          ? widget.selectedVertexId
          : _localSelectedVertexId;

  int? get _selectedRouteIndex =>
      widget.onSelectedRouteChanged != null
          ? widget.selectedRouteIndex
          : _localSelectedRouteIndex;

  void _setSelectedVertex(String? id, {int? routeIndex}) {
    if (widget.onSelectedVertexChanged != null) {
      widget.onSelectedVertexChanged!(id);
    } else if (_localSelectedVertexId != id) {
      setState(() => _localSelectedVertexId = id);
    }
    if (widget.onSelectedRouteChanged != null) {
      widget.onSelectedRouteChanged!(routeIndex);
    } else if (_localSelectedRouteIndex != routeIndex) {
      setState(() => _localSelectedRouteIndex = routeIndex);
    }
  }

  @override
  void initState() {
    super.initState();
    _transformCtrl.addListener(_onTransformChanged);
  }

  void _onTransformChanged() {
    final scale = _transformCtrl.value.getMaxScaleOnAxis();
    final pct = (scale * 100).round().clamp(1, 400);
    if (_zoomPercent.value != pct) _zoomPercent.value = pct;
  }

  @override
  void dispose() {
    _transformCtrl.removeListener(_onTransformChanged);
    _transformCtrl.dispose();
    _zoomPercent.dispose();
    super.dispose();
  }

  double _computeFitScale(Size viewport, Size content) {
    if (viewport.width <= 0 ||
        viewport.height <= 0 ||
        content.width <= 0 ||
        content.height <= 0) {
      return 1.0;
    }
    final scaleX = viewport.width / content.width;
    final scaleY = viewport.height / content.height;
    return math.min(1.0, math.min(scaleX, scaleY));
  }

  void _fitToViewport(Size viewport, Size content) {
    if (viewport.width <= 0 ||
        viewport.height <= 0 ||
        content.width <= 0 ||
        content.height <= 0) {
      return;
    }
    final scale = _computeFitScale(viewport, content);
    final dx = (viewport.width - content.width * scale) / 2;
    final dy = (viewport.height - content.height * scale) / 2;
    final matrix = Matrix4.identity()
      ..translateByDouble(dx, dy, 0, 1)
      ..scaleByDouble(scale, scale, scale, 1);
    _transformCtrl.value = matrix;
  }

  void _scheduleAutoFit(Size viewport, Size content) {
    if (_hasFittedOnce &&
        _lastViewportSize == viewport &&
        _lastLayoutSize == content) {
      return;
    }
    _lastViewportSize = viewport;
    _lastLayoutSize = content;
    _hasFittedOnce = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _fitToViewport(viewport, content);
    });
  }

  @override
  Widget build(BuildContext context) {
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

    final rekeyed = widget.draft.rekeyCollidingPendingTailscale(storeNodes);
    final workingDraft = rekeyed.draft;
    final merged = workingDraft.mergedMaps(
      serverId: widget.serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );

    final pendingVias = Map<String, String>.from(
      Stores.node.allPendingVias(),
    );
    for (final entry in workingDraft.ownedNodes.entries) {
      if (entry.value.via != null ||
          workingDraft.clearedPendingViaNodeIds.contains(entry.key)) {
        pendingVias.remove(entry.key);
      }
    }
    final pendingCreds = Stores.node.allPendingCreds();

    final layout = RouteCanvasLayout.compute(
      serverId: widget.serverId,
      routes: workingDraft.routes,
      nodesById: merged.nodesById,
      credsById: merged.credsById,
      pendingNodeVias: pendingVias,
      pendingNodeCreds: pendingCreds,
    );
    final snapshot = (
      workingDraft: workingDraft,
      allNodes: merged.nodesById,
      allCreds: merged.credsById,
      tsAccounts: tsAccounts,
      serversById: serversById,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
      layout: layout,
    );

    final selectedId = _selectedVertexId;
    final selectedVertex =
        selectedId == null ? null : layout.vertexOf(selectedId);
    final rawSelectedRoute = _selectedRouteIndex;
    final activeRouteIndex =
        rawSelectedRoute != null &&
            rawSelectedRoute >= 0 &&
            rawSelectedRoute < workingDraft.routes.length
        ? rawSelectedRoute
        : null;
    final highlightedRoutes = activeRouteIndex != null
        ? <int>{activeRouteIndex}
        : selectedVertex == null
        ? const <int>{}
        : selectedVertex.traversedRouteIndices.toSet();
    final useDockedInspector =
        widget.expanded && MediaQuery.sizeOf(context).width >= 840;

    final canvasBody = LayoutBuilder(
      builder: (ctx, constraints) {
        final viewport = Size(
          constraints.maxWidth.isFinite ? constraints.maxWidth : 400,
          constraints.maxHeight.isFinite ? constraints.maxHeight : 240,
        );
        final fitScale = _computeFitScale(viewport, layout.size);
        final minScale = math.min(0.4, fitScale);
        // Ensure boundaryMargin covers the viewport on both axes at `minScale`
        // so InteractiveViewer does not clamp zoom-out above `fitScale`.
        final hMargin = math.max(
          80.0,
          (viewport.width / minScale - layout.size.width) / 2 + 80.0,
        );
        final vMargin = math.max(
          80.0,
          (viewport.height / minScale - layout.size.height) / 2 + 80.0,
        );
        _scheduleAutoFit(viewport, layout.size);
        final colorScheme = Theme.of(ctx).colorScheme;

        return DecoratedBox(
          decoration: BoxDecoration(color: colorScheme.surfaceContainerLowest),
          child: CustomPaint(
            painter: _CanvasDotGridPainter(
              dotColor: colorScheme.outline.withValues(alpha: 0.22),
            ),
            child: ClipRect(
              child: InteractiveViewer(
                key: const ValueKey('route_topology_canvas_viewer'),
                transformationController: _transformCtrl,
                constrained: false,
                minScale: minScale,
                maxScale: 2.0,
                boundaryMargin: EdgeInsets.symmetric(
                  horizontal: hMargin,
                  vertical: vMargin,
                ),
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () {
                    if (selectedId != null) _setSelectedVertex(null);
                  },
                  child: SizedBox(
                    width: layout.size.width,
                    height: layout.size.height,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fill(
                          child: CustomPaint(
                            painter: _RouteTopologyEdgePainter(
                              layout: layout,
                              highlightedRoutes: highlightedRoutes,
                              primaryColor: colorScheme.primary,
                              outlineColor: colorScheme.outline,
                              errorColor: colorScheme.error,
                            ),
                          ),
                        ),
                        for (final vertex in layout.vertices)
                          Positioned.fromRect(
                            rect: vertex.rect,
                            child: _buildVertexCard(
                              ctx,
                              vertex: vertex,
                              snapshot: snapshot,
                              useDockedInspector: useDockedInspector,
                              highlighted:
                                  vertex.id == selectedVertex?.id ||
                                  (highlightedRoutes.isNotEmpty &&
                                      vertex.traversedRouteIndices.any(
                                        highlightedRoutes.contains,
                                      )),
                            ),
                          ),
                        for (final edge in layout.edges) ...[
                          ..._buildConvergedEdgeBadge(
                            ctx,
                            edge: edge,
                            snapshot: snapshot,
                            highlightedRoutes: highlightedRoutes,
                            useDockedInspector: useDockedInspector,
                          ),
                          ..._buildEdgeInsertHopButton(
                            ctx,
                            edge: edge,
                            snapshot: snapshot,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );

    if (widget.expanded) {
      if (!useDockedInspector) return canvasBody;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: canvasBody),
          _buildDockedInspector(
            context,
            vertex: selectedVertex,
            snapshot: snapshot,
          ),
        ],
      );
    }

    final inlineHeight = layout.size.height.clamp(190.0, 300.0);
    return CardX(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: Hairline.color(context),
                  width: Hairline.thickness,
                ),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(13, 4, 6, 4),
            child: Row(
              children: [
                Icon(
                  Icons.hub_outlined,
                  size: 16,
                  color: Theme.of(context).colorScheme.primary,
                ),
                UIs.width7,
                Expanded(
                  child: Text(
                    l10n.routeCanvasTitle,
                    style: UIs.text13Bold,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                _zoomPercent.listenVal(
                  (pct) => Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text('$pct%', style: UIs.text11Grey),
                  ),
                ),
                Btn.icon(
                  icon: const Icon(Icons.center_focus_strong_outlined, size: 18),
                  text: l10n.routeCanvasFitView,
                  onTap: () {
                    if (_lastViewportSize != null) {
                      _fitToViewport(_lastViewportSize!, layout.size);
                    }
                  },
                ),
                Btn.icon(
                  icon: const Icon(Icons.playlist_add_check_outlined, size: 18),
                  text: l10n.routeBatchApply,
                  onTap: workingDraft.routes.isEmpty
                      ? null
                      : () => showRouteBatchApplySheet(
                          context,
                          ref: ref,
                          sourceServerId: widget.serverId,
                          sourceDraft: workingDraft,
                        ),
                ),
                if (widget.onExpand != null)
                  Btn.icon(
                    icon: const Icon(Icons.open_in_full, size: 17),
                    text: l10n.routeCanvasTitle,
                    onTap: widget.onExpand,
                  ),
              ],
            ),
          ),
          SizedBox(height: inlineHeight, child: canvasBody),
        ],
      ),
    );
  }

  Widget _buildDockedInspector(
    BuildContext context, {
    required RouteCanvasVertex? vertex,
    required _CanvasSnapshot snapshot,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('route_canvas_inspector'),
      width: 286,
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(
            color: Hairline.color(context),
            width: Hairline.thickness,
          ),
        ),
      ),
      child: vertex == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  l10n.routeCanvasTitle,
                  style: UIs.text12Grey,
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ListView(
              padding: const EdgeInsets.all(12),
              children: [
                _buildInspectorHeader(
                  context,
                  vertex: vertex,
                  snapshot: snapshot,
                  scheme: scheme,
                ),
                UIs.height13,
                ..._buildVertexActionTiles(
                  context,
                  vertex: vertex,
                  snapshot: snapshot,
                  onAction: (act) => _runVertexAction(
                    act,
                    vertex: vertex,
                    snapshot: snapshot,
                  ),
                ),
              ],
            ),
    );
  }

  Widget _buildInspectorHeader(
    BuildContext context, {
    required RouteCanvasVertex vertex,
    required _CanvasSnapshot snapshot,
    required ColorScheme scheme,
  }) {
    final node = vertex.node;
    final title = vertex.isDeviceAnchor
        ? l10n.thisDevice
        : node == null
        ? '?${vertex.id}'
        : RouteDraftState.describeNode(
            node,
            allCreds: snapshot.allCreds,
            tsAccounts: snapshot.tsAccounts,
            serversById: snapshot.serversById,
          );
    final chips = <Widget>[];
    if (vertex.isDeviceAnchor) {
      chips.add(_metaChip(l10n.thisDevice, scheme: scheme, accent: true));
    } else if (node != null) {
      chips.add(_metaChip(nodeKindLabel(node.kind), scheme: scheme));
      chips.add(
        _metaChip(
          vertex.isShared ? l10n.routeSharedBadge : l10n.routePrivateBadge,
          scheme: scheme,
          accent: vertex.isShared,
        ),
      );
      if (vertex.isDeviceOnly) {
        chips.add(_metaChip(l10n.routeCanvasDeviceAnchored, scheme: scheme));
      }
      if (node.isShared) {
        final count = Stores.node.deleteImpact(node.id).affectedServerIds.length;
        if (count > 0) {
          chips.add(_metaChip(l10n.routeAffectedServers(count), scheme: scheme));
        }
      }
    } else {
      chips.add(
        _metaChip(
          vertex.isPending ? l10n.routeErrPendingRef : l10n.routeErrMissingNode,
          scheme: scheme,
          error: true,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              vertex.isDeviceAnchor
                  ? Icons.computer
                  : node == null
                  ? Icons.help_outline
                  : nodeKindIcon(node.kind),
              size: 18,
            ),
            UIs.width7,
            Expanded(
              child: Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: UIs.text15Bold,
              ),
            ),
          ],
        ),
        UIs.height7,
        Wrap(spacing: 6, runSpacing: 6, children: chips),
      ],
    );
  }

  Widget _metaChip(
    String text, {
    required ColorScheme scheme,
    bool accent = false,
    bool error = false,
  }) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: error
          ? scheme.errorContainer
          : accent
          ? scheme.primary.withValues(alpha: 0.14)
          : scheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(6),
    ),
    child: Text(
      text,
      style: UIs.text11.copyWith(
        color: error
            ? scheme.onErrorContainer
            : accent
            ? scheme.primary
            : scheme.onSurfaceVariant,
      ),
    ),
  );

  Widget _buildVertexCard(
    BuildContext context, {
    required RouteCanvasVertex vertex,
    required _CanvasSnapshot snapshot,
    required bool useDockedInspector,
    required bool highlighted,
  }) {
    final scheme = Theme.of(context).colorScheme;
    if (vertex.isDeviceAnchor) {
      return Material(
        key: const ValueKey('canvas_node_this_device'),
        color: scheme.primaryContainer,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: highlighted
                ? scheme.primary
                : scheme.primary.withValues(alpha: 0.35),
            width: highlighted ? 1.8 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _openAddRoute(snapshot.workingDraft, viaNodeId: null),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                Icon(
                  Icons.computer,
                  size: 18,
                  color: scheme.onPrimaryContainer,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    l10n.thisDevice,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: UIs.text12Bold.copyWith(
                      color: scheme.onPrimaryContainer,
                    ),
                  ),
                ),
                Icon(
                  Icons.add_circle_outline,
                  size: 16,
                  color: scheme.onPrimaryContainer,
                ),
              ],
            ),
          ),
        ),
      );
    }

    final node = vertex.node;
    final hasError = vertex.isMissing || vertex.isPending || vertex.hasCycle;
    final title = node == null
        ? '?${vertex.id}'
        : RouteDraftState.describeNode(
            node,
            allCreds: snapshot.allCreds,
            tsAccounts: snapshot.tsAccounts,
            serversById: snapshot.serversById,
          );
    final subtitle = _vertexSubtitle(vertex, serversById: snapshot.serversById);
    final borderColor = hasError
        ? scheme.error
        : highlighted
        ? scheme.primary
        : vertex.isShared
        ? scheme.primary.withValues(alpha: 0.45)
        : scheme.outlineVariant;
    final bgColor = hasError
        ? scheme.errorContainer.withValues(alpha: 0.35)
        : vertex.isShared
        ? scheme.secondaryContainer.withValues(alpha: 0.42)
        : scheme.surfaceContainerHigh;

    final routeBadge = RouteCanvasLayout.formatRouteBadge(
      vertex.routeIndicesAtDestination,
    );

    return Opacity(
      opacity: vertex.enabled || hasError ? 1.0 : 0.55,
      child: Material(
        key: ValueKey('canvas_node_${vertex.id}'),
        color: bgColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: borderColor, width: highlighted ? 1.8 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () {
            final singleRouteIdx = vertex.routeIndicesAtDestination.length == 1
                ? vertex.routeIndicesAtDestination.single
                : null;
            _setSelectedVertex(vertex.id, routeIndex: singleRouteIdx);
            if (!useDockedInspector) {
              _showVertexActions(
                context,
                vertex: vertex,
                snapshot: snapshot,
              );
            }
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  children: [
                    Icon(
                      node == null
                          ? Icons.help_outline
                          : nodeKindIcon(node.kind),
                      size: 16,
                      color: hasError ? scheme.error : scheme.onSurface,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: UIs.text12Bold,
                      ),
                    ),
                    if (routeBadge != null) ...[
                      const SizedBox(width: 4),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          routeBadge,
                          style: UIs.text11.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    if (vertex.isDeviceOnly) ...[
                      Tooltip(
                        message: l10n.routeCanvasDeviceAnchored,
                        child: Icon(
                          Icons.lock_outline,
                          size: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 4),
                    ],
                    if (vertex.isShared) ...[
                      Icon(
                        Icons.share_outlined,
                        size: 12,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 4),
                    ],
                    Expanded(
                      child: Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: UIs.text11Grey.copyWith(
                          color: hasError ? scheme.error : null,
                        ),
                      ),
                    ),
                    if (vertex.canSpawnDownstreamRoute)
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _openAddRoute(
                          snapshot.workingDraft,
                          viaNodeId: vertex.id,
                        ),
                        child: Tooltip(
                          message: l10n.routeCanvasAddRouteVia,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 2,
                            ),
                            child: Icon(
                              Icons.add_circle_outline,
                              size: 16,
                              color: scheme.primary,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildConvergedEdgeBadge(
    BuildContext context, {
    required RouteCanvasEdge edge,
    required _CanvasSnapshot snapshot,
    required Set<int> highlightedRoutes,
    required bool useDockedInspector,
  }) {
    if (edge.isCycle || edge.routeIndices.isEmpty) return const [];
    final to = snapshot.layout.vertexOf(edge.toId);
    if (to == null || !to.isConverged) return const [];
    final badgeText = RouteCanvasLayout.formatRouteBadge(edge.routeIndices);
    if (badgeText == null) return const [];

    final scheme = Theme.of(context).colorScheme;
    final isHighlighted =
        highlightedRoutes.isNotEmpty &&
        edge.routeIndices.any(highlightedRoutes.contains);
    final isError = edge.isPending || edge.isCycle;
    final color = isError
        ? scheme.error
        : isHighlighted
        ? scheme.primary
        : edge.enabled
        ? scheme.primary
        : scheme.outline;

    final anchor = RouteCanvasLayout.edgeBadgeAnchor(edge);
    final gapWidth = math.max(24.0, anchor.maxX - anchor.minX);
    const badgeBoxHeight = 22.0;

    return [
      Positioned(
        left: anchor.minX,
        top: anchor.center.dy - badgeBoxHeight / 2,
        width: gapWidth,
        height: badgeBoxHeight,
        child: Center(
          child: Material(
            key: ValueKey('canvas_edge_badge_${edge.fromId}_${edge.toId}'),
            color: Color.alphaBlend(
              color.withValues(alpha: isHighlighted ? 0.2 : 0.12),
              scheme.surfaceContainerLowest,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
              side: BorderSide(
                color: color.withValues(alpha: isHighlighted ? 0.85 : 0.45),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () {
                final singleIdx = edge.routeIndices.length == 1
                    ? edge.routeIndices.single
                    : null;
                _setSelectedVertex(to.id, routeIndex: singleIdx);
                if (!useDockedInspector) {
                  _showVertexActions(
                    context,
                    vertex: to,
                    snapshot: snapshot,
                    routeIndicesFilter: edge.routeIndices,
                  );
                }
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                child: Text(
                  badgeText,
                  maxLines: 1,
                  overflow: TextOverflow.clip,
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.1,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ];
  }

  List<Widget> _buildEdgeInsertHopButton(
    BuildContext context, {
    required RouteCanvasEdge edge,
    required _CanvasSnapshot snapshot,
  }) {
    if (edge.fromId != RouteCanvasLayout.deviceNodeId ||
        edge.isCycle ||
        edge.isPending) {
      return const [];
    }
    final to = snapshot.layout.vertexOf(edge.toId);
    final targetNode = to?.node;
    if (to == null ||
        to.isConverged ||
        !to.canRewireVia ||
        targetNode == null) {
      return const [];
    }

    final scheme = Theme.of(context).colorScheme;
    final anchor = RouteCanvasLayout.edgeBadgeAnchor(edge);
    const hitSize = 32.0;
    const visualSize = 22.0;

    return [
      Positioned(
        left: anchor.center.dx - hitSize / 2,
        top: anchor.center.dy - hitSize / 2,
        width: hitSize,
        height: hitSize,
        child: Tooltip(
          message: l10n.routeQuickAddHop,
          child: GestureDetector(
            key: ValueKey('canvas_edge_insert_hop_${targetNode.id}'),
            behavior: HitTestBehavior.opaque,
            onTap: () => _rewireNodeVia(targetNode, snapshot: snapshot),
            child: Center(
              child: Container(
                width: visualSize,
                height: visualSize,
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLowest,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: scheme.primary.withValues(alpha: 0.72),
                    width: 1.3,
                  ),
                ),
                child: Icon(
                  Icons.add,
                  size: 14,
                  color: scheme.primary,
                ),
              ),
            ),
          ),
        ),
      ),
    ];
  }

  String _vertexSubtitle(
    RouteCanvasVertex vertex, {
    required Map<String, Spi> serversById,
  }) {
    if (vertex.hasCycle) return l10n.routeErrViaCycle;
    if (vertex.isPending) return l10n.routeErrPendingRef;
    if (vertex.isMissing) return l10n.routeErrMissingNode;
    final node = vertex.node;
    if (node == null) return '';
    if (node.isShared) {
      return '${nodeKindLabel(node.kind)} · ${l10n.routeSharedBadge}';
    }
    if (node.ownerServerId != null && node.ownerServerId != widget.serverId) {
      final ownerName = serversById[node.ownerServerId]?.name;
      if (ownerName != null && ownerName.isNotEmpty) {
        return '${nodeKindLabel(node.kind)} · $ownerName';
      }
    }
    return nodeKindLabel(node.kind);
  }

  List<Widget> _buildVertexActionTiles(
    BuildContext context, {
    required RouteCanvasVertex vertex,
    required _CanvasSnapshot snapshot,
    required ValueChanged<_CanvasVertexAction> onAction,
    List<int>? routeIndicesFilter,
  }) {
    final workingDraft = snapshot.workingDraft;
    final node = vertex.node;
    if (vertex.isDeviceAnchor) {
      return [
        SheetChoiceTile(
          icon: Icons.add,
          title: l10n.routeAddRoute,
          selected: false,
          onTap: () => onAction(
            const _CanvasVertexAction(_CanvasVertexActionKind.addRouteVia),
          ),
        ),
      ];
    }

    final scheme = Theme.of(context).colorScheme;
    final errorColor = scheme.error;
    final isEditableShared =
        node != null &&
        node.isShared &&
        !workingDraft.pendingTailscaleNodes.containsKey(node.id) &&
        node is! TailscaleNode;

    final visibleRouteIndices = routeIndicesFilter ?? vertex.routeIndicesAtDestination;

    // Converged (or multiply-referenced) destination card: expose per-route
    // controls for every route arriving at this card (#2156).
    if (vertex.routeIndicesAtDestination.length > 1) {
      final activeRoute = _selectedRouteIndex;
      return [
        for (final routeIdx in visibleRouteIndices)
          if (routeIdx >= 0 && routeIdx < workingDraft.routes.length)
            _buildConvergedRouteTile(
              context,
              routeIdx: routeIdx,
              route: workingDraft.routes[routeIdx],
              isPendingVertex: vertex.isPending,
              snapshot: snapshot,
              selected: activeRoute == routeIdx,
              scheme: scheme,
              onAction: onAction,
            ),
        if (!vertex.isConverged && isEditableShared)
          SheetChoiceTile(
            icon: Icons.edit_outlined,
            title: libL10n.edit,
            selected: false,
            onTap: () => onAction(
              const _CanvasVertexAction(_CanvasVertexActionKind.editSharedNode),
            ),
          ),
        if (!vertex.isConverged && vertex.canSpawnDownstreamRoute)
          SheetChoiceTile(
            icon: Icons.add_link,
            title: l10n.routeCanvasAddRouteVia,
            selected: false,
            onTap: () => onAction(
              const _CanvasVertexAction(_CanvasVertexActionKind.addRouteVia),
            ),
          ),
      ];
    }

    final primaryIdx = vertex.routeIndicesAtDestination.isEmpty
        ? null
        : vertex.routeIndicesAtDestination.first;
    final primaryRoute = primaryIdx == null
        ? null
        : workingDraft.routes[primaryIdx];

    final canPromote =
        node != null &&
        node.isOwned &&
        node is! LocalNode &&
        node.ownerServerId == widget.serverId &&
        isOwnedRouteClosureSyncedWithStore(
          node.id,
          allNodes: snapshot.allNodes,
          allCreds: snapshot.allCreds,
          storeNodes: snapshot.storeNodes,
          storeCreds: snapshot.storeCreds,
        );

    return [
      if (primaryIdx != null)
        SheetChoiceTile(
          icon: Icons.edit_outlined,
          title: libL10n.edit,
          selected: false,
          onTap: () => onAction(
            _CanvasVertexAction(
              _CanvasVertexActionKind.editRoute,
              routeIndex: primaryIdx,
            ),
          ),
        ),
      if (isEditableShared && primaryIdx == null)
        SheetChoiceTile(
          icon: Icons.edit_outlined,
          title: libL10n.edit,
          selected: false,
          onTap: () => onAction(
            const _CanvasVertexAction(_CanvasVertexActionKind.editSharedNode),
          ),
        ),
      if (vertex.canRewireVia)
        SheetChoiceTile(
          icon: Icons.alt_route,
          title: l10n.routeCanvasChangeHop,
          selected: false,
          onTap: () => onAction(
            _CanvasVertexAction(
              _CanvasVertexActionKind.rewireVia,
              routeIndex: primaryIdx,
            ),
          ),
        ),
      if (vertex.canSpawnDownstreamRoute)
        SheetChoiceTile(
          icon: Icons.add_link,
          title: l10n.routeCanvasAddRouteVia,
          selected: false,
          onTap: () => onAction(
            const _CanvasVertexAction(_CanvasVertexActionKind.addRouteVia),
          ),
        ),
      if (primaryRoute != null)
        SheetChoiceTile(
          icon: primaryRoute.enabled
              ? Icons.toggle_off_outlined
              : Icons.toggle_on_outlined,
          title: primaryRoute.enabled ? l10n.disable : l10n.enable,
          selected: false,
          onTap: () => onAction(
            _CanvasVertexAction(
              _CanvasVertexActionKind.toggleEnabled,
              routeIndex: primaryIdx,
            ),
          ),
        ),
      if (primaryIdx != null && primaryIdx > 0)
        SheetChoiceTile(
          icon: Icons.arrow_upward,
          title: libL10n.moveUp,
          selected: false,
          onTap: () => onAction(
            _CanvasVertexAction(
              _CanvasVertexActionKind.moveUp,
              routeIndex: primaryIdx,
            ),
          ),
        ),
      if (primaryIdx != null && primaryIdx < workingDraft.routes.length - 1)
        SheetChoiceTile(
          icon: Icons.arrow_downward,
          title: libL10n.moveDown,
          selected: false,
          onTap: () => onAction(
            _CanvasVertexAction(
              _CanvasVertexActionKind.moveDown,
              routeIndex: primaryIdx,
            ),
          ),
        ),
      if (canPromote)
        SheetChoiceTile(
          icon: Icons.ios_share,
          title: l10n.routePromoteToShared,
          selected: false,
          onTap: () => onAction(
            const _CanvasVertexAction(_CanvasVertexActionKind.promote),
          ),
        ),
      if (primaryIdx != null)
        ListTile(
          leading: Icon(Icons.delete_outline, color: errorColor),
          title: Text(libL10n.delete, style: TextStyle(color: errorColor)),
          onTap: () => onAction(
            _CanvasVertexAction(
              _CanvasVertexActionKind.deleteRoute,
              routeIndex: primaryIdx,
            ),
          ),
        ).cardx,
    ];
  }

  Widget _buildConvergedRouteTile(
    BuildContext context, {
    required int routeIdx,
    required ServerRoute route,
    required bool isPendingVertex,
    required _CanvasSnapshot snapshot,
    required bool selected,
    required ColorScheme scheme,
    required ValueChanged<_CanvasVertexAction> onAction,
  }) {
    final totalRoutes = snapshot.workingDraft.routes.length;
    final routeNode = snapshot.allNodes[route.nodeId];
    final hopChain = routeNode == null
        ? null
        : RouteDraftState.hopChainSummary(
            routeNode,
            allNodes: snapshot.allNodes,
            allCreds: snapshot.allCreds,
            tsAccounts: snapshot.tsAccounts,
            serversById: snapshot.serversById,
          );
    final pathLabel = routeNode == null
        ? l10n.routeErrMissingNode
        : hopChain == null
        ? l10n.sshRouteDirect
        : '→ $hopChain';
    final canRewire =
        !isPendingVertex &&
        routeNode != null &&
        !routeNode.isShared &&
        routeNode.ownerServerId == widget.serverId &&
        (routeNode is SshNode ||
            routeNode is MonitorNode ||
            routeNode is ProxyNode);
    final canPromote =
        routeNode != null &&
        routeNode.isOwned &&
        routeNode is! LocalNode &&
        routeNode.ownerServerId == widget.serverId &&
        isOwnedRouteClosureSyncedWithStore(
          routeNode.id,
          allNodes: snapshot.allNodes,
          allCreds: snapshot.allCreds,
          storeNodes: snapshot.storeNodes,
          storeCreds: snapshot.storeCreds,
        );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: CardX(
        child: Container(
          decoration: selected
              ? BoxDecoration(
                  border: Border.all(
                    color: scheme.primary.withValues(alpha: 0.7),
                  ),
                  borderRadius: BorderRadius.circular(13),
                )
              : null,
          padding: const EdgeInsets.fromLTRB(10, 8, 6, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: (route.enabled ? scheme.primary : scheme.outline)
                          .withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '#${routeIdx + 1}',
                      style: UIs.text11.copyWith(
                        color: route.enabled ? scheme.primary : scheme.outline,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      pathLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: route.enabled ? UIs.text12Bold : UIs.text12Grey,
                    ),
                  ),
                  SwitchX(
                    value: route.enabled,
                    onChanged: (_) => onAction(
                      _CanvasVertexAction(
                        _CanvasVertexActionKind.toggleEnabled,
                        routeIndex: routeIdx,
                      ),
                    ),
                  ),
                ],
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Btn.icon(
                    icon: const Icon(Icons.edit_outlined, size: 17),
                    text: libL10n.edit,
                    onTap: () => onAction(
                      _CanvasVertexAction(
                        _CanvasVertexActionKind.editRoute,
                        routeIndex: routeIdx,
                      ),
                    ),
                  ),
                  if (canRewire)
                    Btn.icon(
                      icon: const Icon(Icons.alt_route, size: 17),
                      text: l10n.routeCanvasChangeHop,
                      onTap: () => onAction(
                        _CanvasVertexAction(
                          _CanvasVertexActionKind.rewireVia,
                          routeIndex: routeIdx,
                        ),
                      ),
                    ),
                  if (routeIdx > 0)
                    Btn.icon(
                      icon: const Icon(Icons.arrow_upward, size: 17),
                      text: libL10n.moveUp,
                      onTap: () => onAction(
                        _CanvasVertexAction(
                          _CanvasVertexActionKind.moveUp,
                          routeIndex: routeIdx,
                        ),
                      ),
                    ),
                  if (routeIdx < totalRoutes - 1)
                    Btn.icon(
                      icon: const Icon(Icons.arrow_downward, size: 17),
                      text: libL10n.moveDown,
                      onTap: () => onAction(
                        _CanvasVertexAction(
                          _CanvasVertexActionKind.moveDown,
                          routeIndex: routeIdx,
                        ),
                      ),
                    ),
                  if (canPromote)
                    Btn.icon(
                      icon: const Icon(Icons.ios_share, size: 17),
                      text: l10n.routePromoteToShared,
                      onTap: () => onAction(
                        _CanvasVertexAction(
                          _CanvasVertexActionKind.promote,
                          routeIndex: routeIdx,
                        ),
                      ),
                    ),
                  Btn.icon(
                    icon: Icon(
                      Icons.delete_outline,
                      size: 17,
                      color: scheme.error,
                    ),
                    text: libL10n.delete,
                    onTap: () => onAction(
                      _CanvasVertexAction(
                        _CanvasVertexActionKind.deleteRoute,
                        routeIndex: routeIdx,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showVertexActions(
    BuildContext context, {
    required RouteCanvasVertex vertex,
    required _CanvasSnapshot snapshot,
    List<int>? routeIndicesFilter,
  }) async {
    final node = vertex.node;
    final title = node == null
        ? '?${vertex.id}'
        : RouteDraftState.describeNode(
            node,
            allCreds: snapshot.allCreds,
            tsAccounts: snapshot.tsAccounts,
            serversById: snapshot.serversById,
          );
    final action = await showRowsSheet<_CanvasVertexAction>(
      context,
      title: title,
      rows: (sheetCtx) => _buildVertexActionTiles(
        sheetCtx,
        vertex: vertex,
        snapshot: snapshot,
        onAction: sheetCtx.popSheet,
        routeIndicesFilter: routeIndicesFilter,
      ),
    );
    if (action == null || !mounted) return;
    await _runVertexAction(action, vertex: vertex, snapshot: snapshot);
  }

  Future<void> _runVertexAction(
    _CanvasVertexAction action, {
    required RouteCanvasVertex vertex,
    required _CanvasSnapshot snapshot,
  }) async {
    final workingDraft = snapshot.workingDraft;
    final node = vertex.node;
    final targetIdx = action.routeIndex ??
        (vertex.routeIndicesAtDestination.isEmpty
            ? null
            : vertex.routeIndicesAtDestination.first);
    final targetRoute =
        targetIdx != null &&
            targetIdx >= 0 &&
            targetIdx < workingDraft.routes.length
        ? workingDraft.routes[targetIdx]
        : null;
    final targetNode = targetRoute != null
        ? (snapshot.allNodes[targetRoute.nodeId] ?? node)
        : node;

    switch (action.kind) {
      case _CanvasVertexActionKind.editRoute:
        if (targetIdx != null) await _openEditRoute(workingDraft, targetIdx);
      case _CanvasVertexActionKind.editSharedNode:
        if (node != null && node.isShared) {
          await SharedNodeEditPage.route.go(
            context,
            args: SharedNodeEditArgs(node: node),
          );
        }
      case _CanvasVertexActionKind.rewireVia:
        if (targetNode != null) {
          await _rewireNodeVia(targetNode, snapshot: snapshot);
        }
      case _CanvasVertexActionKind.addRouteVia:
        await _openAddRoute(
          workingDraft,
          viaNodeId: vertex.isDeviceAnchor ? null : vertex.id,
        );
      case _CanvasVertexActionKind.toggleEnabled:
        if (targetIdx != null && targetRoute != null) {
          final next = List<ServerRoute>.from(workingDraft.routes);
          next[targetIdx] = ServerRoute(
            nodeId: targetRoute.nodeId,
            enabled: !targetRoute.enabled,
          );
          widget.onChanged(workingDraft.copyWith(routes: next));
        }
      case _CanvasVertexActionKind.moveUp:
        if (targetIdx != null && targetIdx > 0) {
          final next = List<ServerRoute>.from(workingDraft.routes);
          final moved = next.removeAt(targetIdx);
          next.insert(targetIdx - 1, moved);
          widget.onChanged(workingDraft.copyWith(routes: next));
          final sel = _selectedRouteIndex;
          if (sel == targetIdx) {
            _setSelectedVertex(vertex.id, routeIndex: targetIdx - 1);
          } else if (sel == targetIdx - 1) {
            _setSelectedVertex(vertex.id, routeIndex: targetIdx);
          }
        }
      case _CanvasVertexActionKind.moveDown:
        if (targetIdx != null && targetIdx < workingDraft.routes.length - 1) {
          final next = List<ServerRoute>.from(workingDraft.routes);
          final moved = next.removeAt(targetIdx);
          next.insert(targetIdx + 1, moved);
          widget.onChanged(workingDraft.copyWith(routes: next));
          final sel = _selectedRouteIndex;
          if (sel == targetIdx) {
            _setSelectedVertex(vertex.id, routeIndex: targetIdx + 1);
          } else if (sel == targetIdx + 1) {
            _setSelectedVertex(vertex.id, routeIndex: targetIdx);
          }
        }
      case _CanvasVertexActionKind.promote:
        if (targetNode != null) {
          await promoteRouteNodeWithSheet(
            context,
            ref,
            targetNode.id,
            onPromoted: widget.onPromoted,
          );
        }
      case _CanvasVertexActionKind.deleteRoute:
        if (targetIdx != null) {
          final next = List<ServerRoute>.from(workingDraft.routes)
            ..removeAt(targetIdx);
          widget.onChanged(
            workingDraft.copyWith(routes: next).pruned(snapshot.storeNodes),
          );
          _setSelectedVertex(null);
        }
    }
  }

  /// Rewires an owned `SshNode`, `MonitorNode`, or `ProxyNode` directly on the
  /// canvas to either `This device` (direct) or another valid non-cyclic hop.
  ///
  /// Device-local nodes (`TailscaleNode`, `TailcatNode`, `CommandNode`) never
  /// enter this path (`vertex.canRewireVia == false`), so they remain anchored
  /// directly to `This device` (#2107 UI).
  Future<void> _rewireNodeVia(
    Node node, {
    required _CanvasSnapshot snapshot,
  }) async {
    final workingDraft = snapshot.workingDraft;
    final allNodes = snapshot.allNodes;
    bool wouldCycle(String candidateHopId) {
      final seen = <String>{node.id};
      String? cur = candidateHopId;
      while (cur != null && seen.add(cur)) {
        cur = allNodes[cur]?.via;
      }
      return cur != null;
    }

    final pendingVia =
        (node.via == null &&
            !workingDraft.clearedPendingViaNodeIds.contains(node.id))
        ? Stores.node.pendingViaOf(node.id)
        : null;
    final effectiveCurrentVia = node.via ?? pendingVia;

    final canvasHops = <Node>[];
    final seenHopIds = <String>{};
    void tryAddHop(Node n) {
      if (n.id == node.id || !seenHopIds.add(n.id)) return;
      if (n is LocalNode) return;
      if (node is ProxyNode &&
          (n is TailcatNode || n is CommandNode || n is CloudflareNode)) {
        return;
      }
      if ((node is SshNode || node is MonitorNode) &&
          !RouteCanvasLayout.canHopCarry(n.kind, node.kind)) {
        return;
      }
      if (wouldCycle(n.id)) return;
      canvasHops.add(n);
    }

    for (final v in snapshot.layout.vertices) {
      if (v.isDeviceAnchor ||
          v.isMissing ||
          v.isPending ||
          v.hasCycle ||
          v.inCyclicChain) {
        continue;
      }
      if (v.isConverged) {
        // Keep the aggregate card unavailable as a hop while exposing each
        // eligible underlying member individually (#2156).
        for (final memberId in v.memberNodeIds) {
          final member = allNodes[memberId];
          if (member != null) tryAddHop(member);
        }
        continue;
      }
      final n = v.node;
      if (n == null || !v.canSpawnDownstreamRoute) continue;
      tryAddHop(n);
    }

    final picked = await pickRouteHopForNode(
      context,
      ref: ref,
      serverId: widget.serverId,
      draft: workingDraft,
      destKind: node.kind,
      targetNodeId: node.id,
      targetHost: switch (node) {
        SshNode(:final host) => host,
        MonitorNode(:final url) => url.host,
        _ => null,
      },
      currentViaId: effectiveCurrentVia,
      tailcatAvailable: widget.tailcatAvailable,
      extraCanvasHops: canvasHops,
    );
    if (picked == null || !mounted) return;
    final updated = await applyRouteHopPickToNode(
      context,
      serverId: widget.serverId,
      targetNode: node,
      currentDraft: workingDraft,
      picked: picked,
    );
    if (updated != null && mounted) {
      widget.onChanged(updated);
    }
  }

  Future<void> _openAddRoute(
    RouteDraftState baseDraft, {
    required String? viaNodeId,
  }) async {
    final updated = await showRouteItemEditorSheet(
      context,
      ref: ref,
      serverId: widget.serverId,
      draft: baseDraft,
      routeIndex: null,
      initialViaNodeId: viaNodeId,
      allowLocal:
          viaNodeId == null && LocalServer.isSupported && !widget.otherIsLocal,
      tailcatAvailable: widget.tailcatAvailable,
      persistedCredIdsWithPwd: widget.persistedCredIdsWithPwd,
    );
    if (updated != null && mounted) widget.onChanged(updated);
  }

  Future<void> _openEditRoute(RouteDraftState baseDraft, int index) async {
    final updated = await showRouteItemEditorSheet(
      context,
      ref: ref,
      serverId: widget.serverId,
      draft: baseDraft,
      routeIndex: index,
      allowLocal: LocalServer.isSupported && !widget.otherIsLocal,
      tailcatAvailable: widget.tailcatAvailable,
      persistedCredIdsWithPwd: widget.persistedCredIdsWithPwd,
    );
    if (updated != null && mounted) {
      final previousNodeId = index < baseDraft.routes.length
          ? baseDraft.routes[index].nodeId
          : null;
      final newNodeId = index < updated.routes.length
          ? updated.routes[index].nodeId
          : null;
      final wasSelected =
          _selectedRouteIndex == index ||
          (previousNodeId != null && _selectedVertexId == previousNodeId);
      widget.onChanged(updated);
      if (wasSelected && newNodeId != null) {
        _setSelectedVertex(newNodeId, routeIndex: index);
      }
    }
  }
}

final class _CanvasVertexAction {
  const _CanvasVertexAction(this.kind, {this.routeIndex});

  final _CanvasVertexActionKind kind;
  final int? routeIndex;
}

enum _CanvasVertexActionKind {
  editRoute,
  editSharedNode,
  rewireVia,
  addRouteVia,
  toggleEnabled,
  moveUp,
  moveDown,
  promote,
  deleteRoute,
}
