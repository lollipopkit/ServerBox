import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/view/page/route/node_kind_ui.dart' show nodeKindIcon;
import 'package:server_box/view/page/server/edit/route_draft.dart';

/// Returns a [CardThemeData] derived from [context] with a colored outline.
CardThemeData cardThemeWithBorder(
  BuildContext context, {
  required Color color,
  double width = 1.2,
}) {
  final baseCardTheme = CardTheme.of(context);
  final baseShape = baseCardTheme.shape;
  final side = BorderSide(color: color, width: width);
  return baseCardTheme.copyWith(
    shape: baseShape is OutlinedBorder
        ? baseShape.copyWith(side: side)
        : RoundedRectangleBorder(borderRadius: CardX.borderRadius, side: side),
  );
}

/// User-facing label for one [RouteFlattenChange].
String routeFlattenChangeLabel(RouteFlattenChange change) {
  return switch (change.kind) {
    RouteFlattenChangeKind.removedVia => l10n.routeFlattenRemoveVia(
      change.detail ?? '',
    ),
    RouteFlattenChangeKind.replacedTailcatHost => l10n.routeFlattenTailcatBadge,
    RouteFlattenChangeKind.clonedSharedNode ||
    RouteFlattenChangeKind.clonedSharedCredential =>
      l10n.routeFlattenCloneShared,
    RouteFlattenChangeKind.clearedDialMode => l10n.routeFlattenClearDialMode(
      switch (change.detail) {
        'race' => l10n.routeDialModeRace,
        'sequential' => l10n.routeDialModeSequential,
        _ => l10n.routeDialModeGlobal,
      },
    ),
    RouteFlattenChangeKind.clearedLegacyAlgorithms =>
      l10n.routeFlattenRemoveLegacy,
    RouteFlattenChangeKind.clearedControlPath =>
      l10n.routeFlattenRemoveControlPath,
    RouteFlattenChangeKind.clearedCertPin => l10n.routeFlattenClearedCertPin,
    RouteFlattenChangeKind.trimmedIdentityFiles =>
      l10n.routeFlattenTrimIdentityFiles,
    RouteFlattenChangeKind.clearedForwardAgent =>
      l10n.routeFlattenClearForwardAgent,
    RouteFlattenChangeKind.enabledRoute => l10n.routeFlattenEnableRoute,
    RouteFlattenChangeKind.resetMissingCredential =>
      l10n.routeFlattenResetCredential,
    RouteFlattenChangeKind.unsupportedRoute => l10n.routeFlattenUnavailable,
  };
}

/// Deduplicated badge labels for one flattened route preview.
List<String> _previewLabels(RouteFlattenResult result) {
  final out = <String>[];
  final seen = <String>{};
  for (final change in result.changes) {
    final label = routeFlattenChangeLabel(change);
    if (seen.add(label)) out.add(label);
  }
  return out;
}

/// Prompts the user to keep one route when switching a multi-route Advanced
/// draft back to Simple mode.
Future<ServerRoute?> showKeepOneRouteSheet(
  BuildContext context, {
  required String serverId,
  required RouteDraftState draft,
  required Map<String, Node> allNodes,
  required Map<String, rc.Credential> allCreds,
  required Map<String, TailscaleAccount> tsAccounts,
  required Map<String, Spi> serversById,
}) {
  final routes = draft.routes;
  if (routes.isEmpty) return Future.value(null);

  final previews = [
    for (final r in routes)
      RouteDraftState.flattenRouteForSimple(
        serverId: serverId,
        sourceDraft: draft,
        route: r,
        allNodes: allNodes,
        allCreds: allCreds,
        tsAccounts: tsAccounts,
        serversById: serversById,
      ),
  ];

  var selectedIndex = routes.indexWhere((r) => r.enabled);
  if (selectedIndex < 0) selectedIndex = 0;

  return context.showSheet<ServerRoute>(
    title: l10n.routeSwitchSimpleTitle,
    child: StatefulBuilder(
      builder: (context, setState) {
        final scheme = Theme.of(context).colorScheme;
        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.warning_amber_rounded,
                    size: 16,
                    color: scheme.tertiary,
                  ),
                  UIs.width7,
                  Expanded(
                    child: Text(
                      l10n.routeSwitchSimpleDropOthers(routes.length - 1),
                      style: UIs.text12Grey,
                    ),
                  ),
                ],
              ),
              UIs.height7,
              for (var i = 0; i < routes.length; i++) ...[
                if (i > 0) UIs.height7,
                _RoutePickCard(
                  route: routes[i],
                  node: allNodes[routes[i].nodeId],
                  previewLabels: _previewLabels(previews[i]),
                  allCreds: allCreds,
                  tsAccounts: tsAccounts,
                  serversById: serversById,
                  selected: i == selectedIndex,
                  onTap: () => setState(() => selectedIndex = i),
                ),
              ],
            ],
          ),
        );
      },
    ),
    actionsBuilder: (ctx) => [
      Btn.cancel(onTap: () => ctx.popSheet()),
      Btn.text(
        text: l10n.routeSwitchSimpleConfirm,
        onTap: () => ctx.popSheet(routes[selectedIndex]),
      ),
    ],
  );
}

final class _RoutePickCard extends StatelessWidget {
  const _RoutePickCard({
    required this.route,
    required this.node,
    required this.previewLabels,
    required this.allCreds,
    required this.tsAccounts,
    required this.serversById,
    required this.selected,
    required this.onTap,
  });

  final ServerRoute route;
  final Node? node;
  final List<String> previewLabels;
  final Map<String, rc.Credential> allCreds;
  final Map<String, TailscaleAccount> tsAccounts;
  final Map<String, Spi> serversById;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final n = node;
    final title = n == null
        ? route.nodeId
        : RouteDraftState.describeNode(
            n,
            allCreds: allCreds,
            tsAccounts: tsAccounts,
            serversById: serversById,
          );
    final endpoint = switch (n) {
      SshNode(:final host, :final port) => '$host:$port',
      MonitorNode(:final url) => url.toString(),
      LocalNode() => l10n.thisDevice,
      null => '',
      _ => n.derivedLabel(),
    };
    final ownership = n == null
        ? null
        : (n.isShared ? l10n.routeSharedBadge : l10n.routePrivateBadge);

    final card = CardX(
      color: selected ? scheme.primaryContainer.withValues(alpha: 0.35) : null,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_off,
                  size: 19,
                  color: selected ? scheme.primary : scheme.outline,
                ),
              ),
              UIs.width7,
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  n == null ? Icons.help_outline : nodeKindIcon(n.kind),
                  size: 18,
                  color: selected ? scheme.primary : UIs.textGrey.color,
                ),
              ),
              UIs.width7,
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: (route.enabled ? UIs.text13Bold : UIs.text13)
                                .copyWith(
                                  color: route.enabled
                                      ? null
                                      : UIs.textGrey.color,
                                ),
                          ),
                        ),
                        if (ownership != null) ...[
                          UIs.width7,
                          _Pill(
                            label: ownership,
                            bg: scheme.surfaceContainerHighest,
                            fg: scheme.onSurfaceVariant,
                          ),
                        ],
                        if (!route.enabled) ...[
                          const SizedBox(width: 4),
                          _Pill(
                            label: l10n.disable,
                            bg: scheme.surfaceContainerHighest,
                            fg: UIs.textGrey.color,
                          ),
                        ],
                      ],
                    ),
                    if (endpoint.isNotEmpty && endpoint != title) ...[
                      const SizedBox(height: 2),
                      Text(
                        endpoint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: UIs.text12Grey,
                      ),
                    ],
                    if (previewLabels.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 4,
                        runSpacing: 4,
                        children: [
                          for (final label in previewLabels)
                            _Pill(
                              label: label,
                              bg: scheme.tertiaryContainer.withValues(
                                alpha: 0.7,
                              ),
                              fg: scheme.onTertiaryContainer,
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final semanticCard = Semantics(
      checked: selected,
      inMutuallyExclusiveGroup: true,
      child: card,
    );
    if (!selected) return semanticCard;
    return Theme(
      data: Theme.of(context).copyWith(
        cardTheme: cardThemeWithBorder(
          context,
          color: scheme.primary,
          width: 1.4,
        ),
      ),
      child: semanticCard,
    );
  }
}

final class _Pill extends StatelessWidget {
  const _Pill({required this.label, required this.bg, required this.fg});

  final String label;
  final Color bg;
  final Color? fg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label, style: UIs.text11Grey.copyWith(color: fg)),
    );
  }
}
