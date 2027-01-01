part of 'route_canvas.dart';

/// Full-screen interactive topology canvas editor pushed from
/// `RouteEditorSection` (#2107).
class RouteCanvasPage extends ConsumerStatefulWidget {
  const RouteCanvasPage({
    super.key,
    required this.serverId,
    required this.initialDraft,
    required this.otherIsLocal,
    required this.tailcatAvailable,
    required this.persistedCredIdsWithPwd,
    required this.onPromoted,
    this.onDraftChanged,
  });

  final String serverId;
  final RouteDraftState initialDraft;
  final bool otherIsLocal;
  final bool tailcatAvailable;
  final Set<String> persistedCredIdsWithPwd;
  final void Function(Set<String> promotedNodeIds, Set<String> promotedCredIds)
  onPromoted;
  final ValueChanged<RouteDraftState>? onDraftChanged;

  @override
  ConsumerState<RouteCanvasPage> createState() => _RouteCanvasPageState();
}

class _RouteCanvasPageState extends ConsumerState<RouteCanvasPage> {
  late RouteDraftState _draft;
  String? _selectedVertexId;
  int? _selectedRouteIndex;

  @override
  void initState() {
    super.initState();
    _draft = widget.initialDraft;
  }

  void _updateDraft(RouteDraftState next) {
    setState(() => _draft = next);
    widget.onDraftChanged?.call(next);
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
    final merged = _draft.mergedMaps(
      serverId: widget.serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );

    return Scaffold(
      appBar: CustomAppBar(
        title: Text(l10n.routeCanvasTitle),
        actions: [
          Btn.icon(
            icon: const Icon(Icons.playlist_add_check_outlined),
            text: l10n.routeBatchApply,
            onTap: _draft.routes.isEmpty
                ? null
                : () => showRouteBatchApplySheet(
                    context,
                    ref: ref,
                    sourceServerId: widget.serverId,
                    sourceDraft: _draft,
                  ),
          ),
          Btn.icon(
            icon: const Icon(Icons.add),
            text: l10n.routeAddRoute,
            onTap: () async {
              final updated = await showRouteItemEditorSheet(
                context,
                ref: ref,
                serverId: widget.serverId,
                draft: _draft,
                routeIndex: null,
                allowLocal: LocalServer.isSupported && !widget.otherIsLocal,
                tailcatAvailable: widget.tailcatAvailable,
                persistedCredIdsWithPwd: widget.persistedCredIdsWithPwd,
              );
              if (updated != null && mounted) {
                _updateDraft(updated);
              }
            },
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: RouteTopologyCanvas(
              serverId: widget.serverId,
              draft: _draft,
              otherIsLocal: widget.otherIsLocal,
              tailcatAvailable: widget.tailcatAvailable,
              persistedCredIdsWithPwd: widget.persistedCredIdsWithPwd,
              expanded: true,
              selectedVertexId: _selectedVertexId,
              onSelectedVertexChanged: (id) =>
                  setState(() => _selectedVertexId = id),
              selectedRouteIndex: _selectedRouteIndex,
              onSelectedRouteChanged: (idx) =>
                  setState(() => _selectedRouteIndex = idx),
              onChanged: _updateDraft,
              onPromoted: (promotedNodes, promotedCreds) {
                widget.onPromoted(promotedNodes, promotedCreds);
                final stripped = _draft.copyWith(
                  ownedNodes: {
                    for (final e in _draft.ownedNodes.entries)
                      if (!promotedNodes.contains(e.key)) e.key: e.value,
                  },
                  ownedCredentials: {
                    for (final e in _draft.ownedCredentials.entries)
                      if (!promotedCreds.contains(e.key)) e.key: e.value,
                  },
                );
                _updateDraft(stripped);
              },
            ),
          ),
          if (_draft.routes.isNotEmpty)
            SafeArea(
              top: false,
              child: Container(
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(
                      color: Hairline.color(context),
                      width: Hairline.thickness,
                    ),
                  ),
                ),
                height: 54,
                child: EdgeFadeScroll(
                  builder: (_, controller) => ReorderableListView.builder(
                    scrollController: controller,
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    buildDefaultDragHandles: false,
                    itemCount: _draft.routes.length,
                    onReorderItem: (oldIndex, newIndex) {
                      final next = List<ServerRoute>.from(_draft.routes);
                      final moved = next.removeAt(oldIndex);
                      next.insert(newIndex, moved);
                      if (_selectedRouteIndex case final sel?) {
                        if (sel == oldIndex) {
                          _selectedRouteIndex = newIndex;
                        } else if (oldIndex < sel && newIndex >= sel) {
                          _selectedRouteIndex = sel - 1;
                        } else if (oldIndex > sel && newIndex <= sel) {
                          _selectedRouteIndex = sel + 1;
                        }
                      }
                      _updateDraft(_draft.copyWith(routes: next));
                    },
                    itemBuilder: (ctx, i) {
                      final r = _draft.routes[i];
                      final n = merged.nodesById[r.nodeId];
                      final baseLabel = n == null
                          ? r.nodeId
                          : RouteDraftState.describeNode(
                              n,
                              allCreds: merged.credsById,
                              tsAccounts: tsAccounts,
                              serversById: serversById,
                            );
                      final hopSummary = n == null
                          ? null
                          : RouteDraftState.hopChainSummary(
                              n,
                              allNodes: merged.nodesById,
                              allCreds: merged.credsById,
                              tsAccounts: tsAccounts,
                              serversById: serversById,
                            );
                      final label = hopSummary == null
                          ? baseLabel
                          : '$baseLabel · $hopSummary';
                      final isSelected = _selectedRouteIndex == i;
                      return Padding(
                        key: ValueKey('canvas-strip-$i-${r.nodeId}'),
                        padding: const EdgeInsets.only(right: 8),
                        child: ReorderableDragStartListener(
                          index: i,
                          child: InputChip(
                            avatar: Text('#${i + 1}', style: UIs.text11Bold),
                            label: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: r.enabled ? null : UIs.textGrey,
                            ),
                            selected: isSelected,
                            onPressed: () {
                              if (isSelected) {
                                final next = List<ServerRoute>.from(
                                  _draft.routes,
                                );
                                next[i] = ServerRoute(
                                  nodeId: r.nodeId,
                                  enabled: !r.enabled,
                                );
                                _updateDraft(_draft.copyWith(routes: next));
                              } else {
                                setState(() {
                                  _selectedVertexId = r.nodeId;
                                  _selectedRouteIndex = i;
                                });
                              }
                            },
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CanvasDotGridPainter extends CustomPainter {
  const _CanvasDotGridPainter({required this.dotColor});

  final Color dotColor;

  @override
  void paint(Canvas canvas, Size size) {
    const spacing = 18.0;
    final paint = Paint()
      ..color = dotColor
      ..style = PaintingStyle.fill;
    for (var y = spacing / 2; y < size.height; y += spacing) {
      for (var x = spacing / 2; x < size.width; x += spacing) {
        canvas.drawCircle(Offset(x, y), 1.0, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CanvasDotGridPainter oldDelegate) =>
      oldDelegate.dotColor != dotColor;
}

class _RouteTopologyEdgePainter extends CustomPainter {
  const _RouteTopologyEdgePainter({
    required this.layout,
    required this.highlightedRoutes,
    required this.primaryColor,
    required this.outlineColor,
    required this.errorColor,
  });

  final RouteCanvasLayout layout;
  final Set<int> highlightedRoutes;
  final Color primaryColor;
  final Color outlineColor;
  final Color errorColor;

  @override
  void paint(Canvas canvas, Size size) {
    final byId = {for (final v in layout.vertices) v.id: v};

    for (final edge in layout.edges) {
      final from = byId[edge.fromId];
      final to = byId[edge.toId];
      if (from == null || to == null) continue;

      final isHighlighted =
          highlightedRoutes.isNotEmpty &&
          edge.routeIndices.any(highlightedRoutes.contains);
      final isError = edge.isPending || edge.isCycle;

      final color = isError
          ? errorColor
          : isHighlighted
          ? primaryColor
          : edge.enabled
          ? primaryColor.withValues(alpha: 0.58)
          : outlineColor.withValues(alpha: 0.42);
      final strokeWidth = isHighlighted ? 2.4 : 1.6;
      final dashed = isError || !edge.enabled;

      final path = RouteCanvasLayout.buildEdgePath(edge);
      final paint = Paint()
        ..color = color
        ..strokeWidth = strokeWidth
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round;

      if (dashed) {
        _drawDashedPath(canvas, path, paint);
      } else {
        canvas.drawPath(path, paint);
      }

      final end = edge.end;
      final arrowPaint = Paint()
        ..color = color
        ..style = PaintingStyle.fill;
      const arrowLen = 7.0;
      const arrowHalf = 3.5;
      final arrow = Path()
        ..moveTo(end.dx, end.dy)
        ..lineTo(end.dx - arrowLen, end.dy - arrowHalf)
        ..lineTo(end.dx - arrowLen, end.dy + arrowHalf)
        ..close();
      canvas.drawPath(arrow, arrowPaint);
    }
  }

  void _drawDashedPath(Canvas canvas, Path path, Paint paint) {
    const dashLen = 6.0;
    const gapLen = 4.0;
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        final next = math.min(dist + dashLen, metric.length);
        canvas.drawPath(metric.extractPath(dist, next), paint);
        dist = next + gapLen;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _RouteTopologyEdgePainter oldDelegate) =>
      oldDelegate.layout != layout ||
      oldDelegate.highlightedRoutes != highlightedRoutes ||
      oldDelegate.primaryColor != primaryColor ||
      oldDelegate.outlineColor != outlineColor ||
      oldDelegate.errorColor != errorColor;
}
