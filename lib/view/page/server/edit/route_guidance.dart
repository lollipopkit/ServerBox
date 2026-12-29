import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/core/tailscale/tailcat_addr.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/legacy_spi.dart'
    show isTailnetHost;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_ids.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/ssh_proxy.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/tailscale_account.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/route/node_kind_ui.dart';
import 'package:server_box/view/page/route/nodes_page.dart'
    show SharedNodeEditArgs, SharedNodeEditPage;
import 'package:server_box/view/page/server/edit/edit_args.dart'
    show RouteQuickAction;
import 'package:server_box/view/page/server/edit/host_route_hint.dart';
import 'package:server_box/view/page/server/edit/route_canvas_layout.dart';
import 'package:server_box/view/page/server/edit/route_draft.dart';
import 'package:server_box/view/page/server/edit/route_item_sheets.dart'
    show pickThroughServerHopSheet;
import 'package:server_box/view/page/server/edit/tailcat_qr.dart' as tailcat_qr;
import 'package:server_box/view/page/tailscale/edit.dart';
import 'package:server_box/view/widget/cloudflare_node_fields.dart';

export 'package:server_box/view/page/server/edit/edit_args.dart'
    show RouteQuickAction;

/// Tabs in the on-demand routing topology guide sheet.
enum RouteGuideTab { jump, proxy, tailscale, multiRoute }

/// Whether [raw] is a private RFC 1918 IPv4 (`10/8`, `172.16/12`,
/// `192.168/16`) or non-Tailscale IPv6 ULA (`fc00::/7`) literal.
///
/// Tailscale CGNAT (`100.64.0.0/10`) and Tailscale ULA (`fd7a:115c:a1e0::/48`)
/// return `false` so Tailscale addresses stay classified by [isTailnetHost].
bool isPrivateLanHost(String raw) {
  final stripped = SshProxy.stripBrackets(raw.trim()).split('%').first;
  if (stripped.isEmpty) return false;
  if (isTailnetHost(stripped)) return false;
  final addr = InternetAddress.tryParse(stripped);
  if (addr == null) return false;
  final b = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && b.length == 4) {
    if (b[0] == 10) return true;
    if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
    if (b[0] == 192 && b[1] == 168) return true;
    return false;
  }
  if (addr.type == InternetAddressType.IPv6 && b.length == 16) {
    return (b[0] & 0xfe) == 0xfc;
  }
  return false;
}

/// Whether a Monitor URL candidate points at a private LAN IP.
bool isPrivateLanMonitorUrl(String raw) {
  final uri = parseMonitorCandidateUri(raw);
  if (uri == null) return false;
  return isPrivateLanHost(uri.host);
}

/// Suggests a contextual route setup action for a failed network connection
/// when all enabled routes on [spi] are still direct (no hops configured).
///
/// Matches strictly on typed network-layer errors (`SSHErrType.connect` and
/// `MonitorHttpErrType.net`) rather than error strings.
RouteQuickAction? suggestRouteActionForFailedConnection({
  required Err? err,
  required Spi spi,
  required Map<String, Node> nodesById,
}) {
  final isNetworkFailure = switch (err) {
    SSHErr(type: SSHErrType.connect) => true,
    MonitorHttpErr(type: MonitorHttpErrType.net) => true,
    _ => false,
  };
  if (!isNetworkFailure) return null;

  final enabledNodes = <Node>[];
  for (final r in spi.routes) {
    if (!r.enabled) continue;
    final n = nodesById[r.nodeId];
    if (n != null) enabledNodes.add(n);
  }
  if (enabledNodes.isEmpty) return null;
  if (enabledNodes.any((n) => n is LocalNode || n.via != null)) {
    return null;
  }

  var hasPrivateLan = false;
  for (final node in enabledNodes) {
    final host = switch (node) {
      SshNode(:final host) => host,
      MonitorNode(:final url) => url.host,
      _ => '',
    };
    if (host.isEmpty) continue;
    if (isTailnetHost(host)) return RouteQuickAction.tailscale;
    if (isPrivateLanHost(host)) hasPrivateLan = true;
  }
  if (hasPrivateLan) return RouteQuickAction.multiRoute;
  return RouteQuickAction.via;
}

/// Outcome of [pickRouteHopForNode].
sealed class RouteHopPickResult {
  const RouteHopPickResult();
}

/// User cleared the hop back to a direct connection.
final class RouteHopPickDirect extends RouteHopPickResult {
  const RouteHopPickDirect();
}

/// User chose to switch to Advanced mode and add another route (e.g. LAN+WAN).
final class RouteHopPickMultiRoute extends RouteHopPickResult {
  const RouteHopPickMultiRoute();
}

/// User selected or created a hop node and updated the draft accordingly.
final class RouteHopPickUpdated extends RouteHopPickResult {
  const RouteHopPickUpdated({
    required this.draft,
    required this.viaNodeId,
    this.overrideSshHost,
  });

  final RouteDraftState draft;
  final String viaNodeId;

  /// Non-null when selecting a Tailcat hop requires replacing the SSH host
  /// placeholder with [TailcatNode.displayHost].
  final String? overrideSshHost;
}

enum _QuickHopChoice {
  direct,
  throughServer,
  proxy,
  tailscale,
  cloudflare,
  tailcat,
  command,
  sharedNode,
  multiRoute,
  existingNode,
  existingTailscale,
}

final class _HopSheetSelection {
  const _HopSheetSelection(this.kind, {this.nodeId, this.tailscaleAccount});

  final _QuickHopChoice kind;
  final String? nodeId;
  final TailscaleAccount? tailscaleAccount;
}

sealed class _PickOrAdd<T> {
  const _PickOrAdd();
}

final class _PickedValue<T> extends _PickOrAdd<T> {
  const _PickedValue(this.value);
  final T value;
}

final class _AddNewValue<T> extends _PickOrAdd<T> {
  const _AddNewValue();
}

/// Stages or resolves a shared/pending [TailscaleNode] for [account] without
/// colliding with existing nodes in [draft] or [storeNodes].
({RouteDraftState draft, String nodeId}) stageTailscaleHopInDraft({
  required RouteDraftState draft,
  required TailscaleAccount account,
  required Map<String, Node> mergedNodes,
  required Map<String, Node> storeNodes,
}) {
  final derivedId = RouteIds.tailscaleNode(account.id);
  final existingById = storeNodes[derivedId];
  if (existingById is TailscaleNode &&
      existingById.isShared &&
      existingById.accountId == account.id) {
    return (draft: draft, nodeId: existingById.id);
  }
  for (final n in storeNodes.values) {
    if (n.isShared && n is TailscaleNode && n.accountId == account.id) {
      return (draft: draft, nodeId: n.id);
    }
  }
  final existingPending = draft.pendingTailscaleNodes.values.firstWhereOrNull(
    (n) => n.accountId == account.id,
  );
  if (existingPending != null &&
      (!mergedNodes.containsKey(existingPending.id) ||
          mergedNodes[existingPending.id] == existingPending)) {
    return (draft: draft, nodeId: existingPending.id);
  }
  final stagedId = RouteDraftState.uniquePendingTailscaleAlias(
    account.id,
    {...mergedNodes, ...draft.pendingTailscaleNodes},
  );
  final pending = TailscaleNode(
    id: stagedId,
    name: account.name,
    accountId: account.id,
  );
  return (
    draft: draft.copyWith(
      pendingTailscaleNodes: {
        ...draft.pendingTailscaleNodes,
        stagedId: pending,
      },
    ),
    nodeId: stagedId,
  );
}

bool _wouldCreateViaCycle({
  required String? targetNodeId,
  required String candidateViaId,
  required Map<String, Node> nodesById,
  required Set<String> clearedPendingViaNodeIds,
}) {
  if (targetNodeId == null) return false;
  final seen = <String>{targetNodeId};
  String? cur = candidateViaId;
  while (cur != null && seen.add(cur)) {
    final node = nodesById[cur];
    cur =
        node?.via ??
        (clearedPendingViaNodeIds.contains(cur)
            ? null
            : PendingRefs.nodeViaOf(Stores.node.db, cur));
  }
  return cur != null;
}

bool _isHopReferencedByOtherRoute({
  required RouteDraftState draft,
  required String hopId,
  required String? excludeNodeId,
  required Map<String, Node> nodesById,
}) {
  for (final route in draft.routes) {
    if (route.nodeId == excludeNodeId) continue;
    final seen = <String>{};
    String? cur = route.nodeId;
    while (cur != null && seen.add(cur)) {
      if (cur == hopId) return true;
      cur =
          nodesById[cur]?.via ??
          (draft.clearedPendingViaNodeIds.contains(cur)
              ? null
              : PendingRefs.nodeViaOf(Stores.node.db, cur));
    }
  }
  return false;
}

/// Shared structured hop picker used by Simple mode's "Route via" entry,
/// Advanced mode's route rows, and the topology canvas's inline `+` / rewire
/// controls.
///
/// Pass [directAction] (`jump`, `proxy`, or `tailscale`) to jump straight into
/// that sub-picker without showing the top-level category sheet first.
Future<RouteHopPickResult?> pickRouteHopForNode(
  BuildContext context, {
  required WidgetRef ref,
  required String serverId,
  required RouteDraftState draft,
  required NodeKind destKind,
  String? targetNodeId,
  String? targetHost,
  String? currentViaId,
  required bool tailcatAvailable,
  bool showMultiRouteOption = false,
  RouteQuickAction? directAction,
  List<Node> extraCanvasHops = const [],
}) async {
  Map<String, Node> readFreshStoreNodes() => {
    for (final n in Stores.node.fetch()) n.id: n,
  };

  final initialStoreNodes = readFreshStoreNodes();
  final storeCreds = {
    for (final c in ref.read(routeCredentialsProvider)) c.id: c,
  };
  final tsAccounts = ref.read(tailscaleAccountProvider).accounts;
  final tsById = {for (final a in tsAccounts) a.id: a};
  final serversById = ref.read(serversProvider).servers;

  final rekeyed = draft.rekeyCollidingPendingTailscale(initialStoreNodes);
  final workingDraft = rekeyed.draft;
  final merged = workingDraft.mergedMaps(
    serverId: serverId,
    storeNodes: initialStoreNodes,
    storeCreds: storeCreds,
  );
  final resolvedCurrentVia =
      currentViaId ??
      (targetNodeId != null &&
              !workingDraft.clearedPendingViaNodeIds.contains(targetNodeId)
          ? PendingRefs.nodeViaOf(Stores.node.db, targetNodeId)
          : null);
  final effectiveCurrentVia = resolvedCurrentVia == null
      ? null
      : (rekeyed.keyRemap[resolvedCurrentVia] ?? resolvedCurrentVia);

  bool wouldCycleWith(String candidateId, [Map<String, Node>? freshNodes]) {
    final nodes = freshNodes == null
        ? merged.nodesById
        : workingDraft
              .mergedMaps(
                serverId: serverId,
                storeNodes: freshNodes,
                storeCreds: storeCreds,
              )
              .nodesById;
    return _wouldCreateViaCycle(
      targetNodeId: targetNodeId,
      candidateViaId: candidateId,
      nodesById: nodes,
      clearedPendingViaNodeIds: workingDraft.clearedPendingViaNodeIds,
    );
  }

  bool canCarry(NodeKind hopKind) => switch (destKind) {
    NodeKind.proxy =>
      hopKind != NodeKind.local &&
          hopKind != NodeKind.tailcat &&
          hopKind != NodeKind.command &&
          hopKind != NodeKind.cloudflare,
    _ => RouteCanvasLayout.canHopCarry(hopKind, destKind),
  };

  final isSsh = destKind == NodeKind.ssh;
  final currentViaNode = effectiveCurrentVia == null
      ? null
      : merged.nodesById[effectiveCurrentVia];
  final currentTsAccountId = currentViaNode is TailscaleNode
      ? currentViaNode.accountId
      : null;

  Future<RouteHopPickResult?> runSelection(_HopSheetSelection sel) async {
    switch (sel.kind) {
      case _QuickHopChoice.direct:
        return const RouteHopPickDirect();
      case _QuickHopChoice.multiRoute:
        return const RouteHopPickMultiRoute();
      case _QuickHopChoice.existingNode:
        final id = sel.nodeId;
        if (id == null) return null;
        final freshNodes = readFreshStoreNodes();
        if (wouldCycleWith(id, freshNodes)) {
          Toast.error(l10n.routeErrViaCycle);
          return null;
        }
        final hopNode = merged.nodesById[id] ?? freshNodes[id];
        return RouteHopPickUpdated(
          draft: workingDraft,
          viaNodeId: id,
          overrideSshHost: hopNode is TailcatNode
              ? TailcatNode.displayHost
              : null,
        );
      case _QuickHopChoice.existingTailscale:
        final acc = sel.tailscaleAccount;
        if (acc == null) return null;
        final freshNodes = readFreshStoreNodes();
        final freshMerged = workingDraft.mergedMaps(
          serverId: serverId,
          storeNodes: freshNodes,
          storeCreds: storeCreds,
        );
        final staged = stageTailscaleHopInDraft(
          draft: workingDraft,
          account: acc,
          mergedNodes: freshMerged.nodesById,
          storeNodes: freshNodes,
        );
        return RouteHopPickUpdated(
          draft: staged.draft,
          viaNodeId: staged.nodeId,
        );
      case _QuickHopChoice.throughServer:
        final picked = await pickThroughServerHopSheet(
          context,
          ref,
          excludeServerId: serverId,
          currentViaId: effectiveCurrentVia,
        );
        if (picked == null || !context.mounted) return null;
        if (wouldCycleWith(picked, readFreshStoreNodes())) {
          Toast.error(l10n.routeErrViaCycle);
          return null;
        }
        return RouteHopPickUpdated(draft: workingDraft, viaNodeId: picked);
      case _QuickHopChoice.proxy:
        final sharedProxies = [
          for (final n in initialStoreNodes.values)
            if (n.isShared && n is ProxyNode && !wouldCycleWith(n.id)) n,
        ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? ''));
        if (sharedProxies.isEmpty) {
          final created = await SharedNodeEditPage.route.go(
            context,
            args: const SharedNodeEditArgs(
              initialKind: NodeKind.proxy,
              lockKind: true,
            ),
          );
          if (created is ProxyNode && context.mounted) {
            if (wouldCycleWith(created.id, readFreshStoreNodes())) {
              Toast.error(l10n.routeErrViaCycle);
              return null;
            }
            return RouteHopPickUpdated(
              draft: workingDraft,
              viaNodeId: created.id,
            );
          }
          return null;
        }
        final picked = await showRowsSheet<_PickOrAdd<Node>>(
          context,
          title: l10n.sshProxy,
          rows: (sheetCtx) => [
            for (final p in sharedProxies)
              SheetChoiceTile(
                icon: Icons.alt_route,
                title: p.name ?? p.derivedLabel(),
                subtitle: p.derivedLabel(),
                selected: p.id == effectiveCurrentVia,
                onTap: () => sheetCtx.popSheet(_PickedValue<Node>(p)),
              ),
          ],
          actions: (sheetCtx) => [
            Btn.text(
              text: libL10n.add,
              onTap: () => sheetCtx.popSheet(const _AddNewValue<Node>()),
            ),
          ],
        );
        if (picked == null || !context.mounted) return null;
        final Node? chosen = switch (picked) {
          _PickedValue<Node>(:final value) => value,
          _AddNewValue<Node>() => await () async {
            final created = await SharedNodeEditPage.route.go(
              context,
              args: const SharedNodeEditArgs(
                initialKind: NodeKind.proxy,
                lockKind: true,
              ),
            );
            return created is ProxyNode ? created : null;
          }(),
        };
        if (chosen == null || !context.mounted) return null;
        if (wouldCycleWith(chosen.id, readFreshStoreNodes())) {
          Toast.error(l10n.routeErrViaCycle);
          return null;
        }
        return RouteHopPickUpdated(draft: workingDraft, viaNodeId: chosen.id);
      case _QuickHopChoice.tailscale:
        TailscaleAccount? chosen;
        if (tsAccounts.isEmpty) {
          chosen = await TailscaleAccountEditPage.route.go(context);
        } else {
          final picked = await showRowsSheet<_PickOrAdd<TailscaleAccount>>(
            context,
            title: l10n.routeHopThisDeviceTailscale,
            rows: (sheetCtx) => [
              for (final acc in tsAccounts)
                SheetChoiceTile(
                  icon: Icons.hub_outlined,
                  title: acc.name,
                  subtitle: acc.controlHostLabel,
                  selected: acc.id == currentTsAccountId,
                  onTap: () =>
                      sheetCtx.popSheet(_PickedValue<TailscaleAccount>(acc)),
                ),
            ],
            actions: (sheetCtx) => [
              Btn.text(
                text: libL10n.add,
                onTap: () =>
                    sheetCtx.popSheet(const _AddNewValue<TailscaleAccount>()),
              ),
            ],
          );
          if (picked == null || !context.mounted) return null;
          chosen = switch (picked) {
            _PickedValue<TailscaleAccount>(:final value) => value,
            _AddNewValue<TailscaleAccount>() =>
              await TailscaleAccountEditPage.route.go(context),
          };
        }
        if (chosen == null || !context.mounted) return null;
        final freshNodes = readFreshStoreNodes();
        final freshMerged = workingDraft.mergedMaps(
          serverId: serverId,
          storeNodes: freshNodes,
          storeCreds: storeCreds,
        );
        final staged = stageTailscaleHopInDraft(
          draft: workingDraft,
          account: chosen,
          mergedNodes: freshMerged.nodesById,
          storeNodes: freshNodes,
        );
        return RouteHopPickUpdated(
          draft: staged.draft,
          viaNodeId: staged.nodeId,
        );
      case _QuickHopChoice.cloudflare:
        final existing = effectiveCurrentVia == null
            ? null
            : merged.nodesById[effectiveCurrentVia];
        final hostCtrl = TextEditingController(
          text: existing is CloudflareNode ? (existing.hostname ?? '') : '',
        );
        var credentialId = existing is CloudflareNode
            ? existing.credentialId
            : null;
        final pendingCred = existing is CloudflareNode
            ? PendingRefs.nodeCredOf(Stores.node.db, existing.id)
            : null;
        var keepPending = pendingCred != null && credentialId == null;
        final result = await context
            .showSheet<({String? hostname, String? credentialId})>(
              title: l10n.cloudflareSignInTitle,
              childBuilder: (sheetCtx) => DisposeWith(
                notifiers: [hostCtrl],
                child: StatefulBuilder(
                  builder: (ctx, setSheetState) => CloudflareNodeFields(
                    hostCtrl: hostCtrl,
                    credentialId: credentialId,
                    pendingCredentialId: keepPending ? pendingCred : null,
                    fallbackHost: targetHost ?? '',
                    onCredentialChanged: (id) => setSheetState(() {
                      credentialId = id;
                      keepPending = false;
                    }),
                  ),
                ),
              ),
              actions: [
                Btn.cancel(),
                Btn.ok(
                  onTap: () {
                    final cfHost = hostCtrl.text.trim();
                    context.popSheet((
                      hostname: cfHost.isEmpty ? null : cfHost,
                      credentialId: credentialId,
                    ));
                  },
                ),
              ],
            );
        if (result == null || !context.mounted) return null;
        final droppedPending =
            pendingCred != null && !keepPending && result.credentialId == null;
        final editInPlace =
            existing is CloudflareNode &&
            existing.isOwned &&
            existing.ownerServerId == serverId &&
            !_isHopReferencedByOtherRoute(
              draft: workingDraft,
              hopId: existing.id,
              excludeNodeId: targetNodeId,
              nodesById: merged.nodesById,
            );
        if (keepPending && !editInPlace) {
          Toast.show(l10n.routeErrPendingRef);
          return null;
        }
        final nodeId = editInPlace && !droppedPending
            ? existing.id
            : RouteDraftState.newId();
        final cfNode = CloudflareNode(
          id: nodeId,
          ownerServerId: serverId,
          hostname: result.hostname,
          credentialId: result.credentialId,
        );
        return RouteHopPickUpdated(
          draft: workingDraft.copyWith(
            ownedNodes: {...workingDraft.ownedNodes, nodeId: cfNode},
          ),
          viaNodeId: nodeId,
        );
      case _QuickHopChoice.tailcat:
        final existing = effectiveCurrentVia == null
            ? null
            : merged.nodesById[effectiveCurrentVia];
        final addrCtrl = TextEditingController(
          text: existing is TailcatNode ? existing.address : '',
        );
        final derpCtrl = TextEditingController(
          text: existing is TailcatNode ? (existing.derpMapUrl ?? '') : '',
        );
        final canScan = tailcat_qr.canScanTailcatQr;
        final addrInput = Input(
          controller: addrCtrl,
          label: l10n.tailcatAddress,
          icon: Icons.qr_code_2,
          hint: 'tc...',
          noWrap: canScan,
        );
        final result = await context
            .showSheet<({String address, String? derpMapUrl})>(
              title: l10n.sshRouteTailcat,
              child: DisposeWith(
                notifiers: [addrCtrl, derpCtrl],
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (canScan)
                      CardX(
                        clipBehavior: Clip.antiAlias,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 13,
                            vertical: 3,
                          ),
                          child: Row(
                            children: [
                              Expanded(child: addrInput),
                              Builder(
                                builder: (sheetCtx) => Btn.icon(
                                  text: l10n.tailcatScanQr,
                                  icon: const Icon(Icons.qr_code_scanner),
                                  onTap: () async {
                                    final parsed =
                                        await tailcat_qr.scanTailcatQr(
                                          sheetCtx,
                                        );
                                    if (!sheetCtx.mounted || parsed == null) {
                                      return;
                                    }
                                    addrCtrl.text = parsed;
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    else
                      addrInput,
                    Input(
                      controller: derpCtrl,
                      label: l10n.tailcatDerpMapUrl,
                      icon: Icons.map_outlined,
                      hint: 'https://...',
                    ),
                  ],
                ),
              ),
              actions: [
                Btn.cancel(),
                Btn.ok(
                  onTap: () {
                    final addr = addrCtrl.text.trim();
                    if (!TailscaleManager.shared.verifyTailcatAddressIfAvailable(
                      addr,
                    )) {
                      Toast.show(l10n.tailcatAddressInvalid);
                      return;
                    }
                    final derp = derpCtrl.text.trim();
                    if (derp.isNotEmpty &&
                        !TailcatAddress.isValidDerpMapUrl(derp)) {
                      Toast.show(l10n.tailcatDerpMapUrlInvalid);
                      return;
                    }
                    context.popSheet((
                      address: addr,
                      derpMapUrl: derp.isEmpty ? null : derp,
                    ));
                  },
                ),
              ],
            );
        if (result == null || !context.mounted) return null;
        final editInPlace =
            existing is TailcatNode &&
            existing.isOwned &&
            existing.ownerServerId == serverId &&
            !_isHopReferencedByOtherRoute(
              draft: workingDraft,
              hopId: existing.id,
              excludeNodeId: targetNodeId,
              nodesById: merged.nodesById,
            );
        final nodeId = editInPlace ? existing.id : RouteDraftState.newId();
        final tcNode = TailcatNode(
          id: nodeId,
          ownerServerId: serverId,
          address: result.address,
          derpMapUrl: result.derpMapUrl,
        );
        return RouteHopPickUpdated(
          draft: workingDraft.copyWith(
            ownedNodes: {...workingDraft.ownedNodes, nodeId: tcNode},
          ),
          viaNodeId: nodeId,
          overrideSshHost: TailcatNode.displayHost,
        );
      case _QuickHopChoice.command:
        final existing = effectiveCurrentVia == null
            ? null
            : merged.nodesById[effectiveCurrentVia];
        final cmdCtrl = TextEditingController(
          text: existing is CommandNode ? existing.command : '',
        );
        final command = await context.showSheet<String>(
          title: l10n.sshRouteCommand,
          child: DisposeWith(
            notifiers: [cmdCtrl],
            child: Input(
              controller: cmdCtrl,
              label: 'ProxyCommand',
              icon: Icons.code,
              hint: 'nc -X connect -x proxy:8080 %h %p',
              maxLines: 3,
            ),
          ),
          actions: [
            Btn.cancel(),
            Btn.ok(
              onTap: () {
                final cmd = cmdCtrl.text.trim();
                if (cmd.isEmpty) {
                  Toast.show('${libL10n.empty}: ProxyCommand');
                  return;
                }
                context.popSheet(cmd);
              },
            ),
          ],
        );
        if (command == null || !context.mounted) return null;
        final editInPlace =
            existing is CommandNode &&
            existing.isOwned &&
            existing.ownerServerId == serverId &&
            !_isHopReferencedByOtherRoute(
              draft: workingDraft,
              hopId: existing.id,
              excludeNodeId: targetNodeId,
              nodesById: merged.nodesById,
            );
        final nodeId = editInPlace ? existing.id : RouteDraftState.newId();
        final cmdNode = CommandNode(
          id: nodeId,
          ownerServerId: serverId,
          command: command,
        );
        // Preserve ProxyCommand trust policy: only auto-approve when the user
        // actually authored/modified the command or it was already approved.
        final commandChanged =
            existing is! CommandNode || existing.command.trim() != command;
        final wasApproved =
            existing is CommandNode &&
            ProxyCommandTrust.isApproved(existing.id, existing.command);
        final wasAuthoredThisSession =
            existing is CommandNode &&
            workingDraft.authoredProxyCommands[existing.id]?.trim() ==
                existing.command.trim();
        final authored = {...workingDraft.authoredProxyCommands}
          ..remove(nodeId);
        if (commandChanged || wasApproved || wasAuthoredThisSession) {
          authored[nodeId] = command;
        }
        return RouteHopPickUpdated(
          draft: workingDraft.copyWith(
            ownedNodes: {...workingDraft.ownedNodes, nodeId: cmdNode},
            authoredProxyCommands: authored,
          ),
          viaNodeId: nodeId,
        );
      case _QuickHopChoice.sharedNode:
        final candidates = [
          for (final n in initialStoreNodes.values)
            if (n.isShared &&
                n is! LocalNode &&
                n is! TailscaleNode &&
                canCarry(n.kind) &&
                !wouldCycleWith(n.id))
              n,
        ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? ''));
        if (candidates.isEmpty) {
          final created = await SharedNodeEditPage.route.go(context);
          if (created != null &&
              created.isShared &&
              created is! LocalNode &&
              created is! TailscaleNode &&
              canCarry(created.kind) &&
              context.mounted) {
            if (wouldCycleWith(created.id, readFreshStoreNodes())) {
              Toast.error(l10n.routeErrViaCycle);
              return null;
            }
            return RouteHopPickUpdated(
              draft: workingDraft,
              viaNodeId: created.id,
              overrideSshHost: created is TailcatNode
                  ? TailcatNode.displayHost
                  : null,
            );
          }
          return null;
        }
        final picked = await context.showPickSingleSheet<Node>(
          title: l10n.sharedNodes,
          items: candidates,
          display: (n) =>
              '${n.name ?? n.derivedLabel()} (${nodeKindLabel(n.kind)})',
          initial: candidates.firstWhereOrNull(
            (n) => n.id == effectiveCurrentVia,
          ),
        );
        if (picked == null || !context.mounted) return null;
        if (wouldCycleWith(picked.id, readFreshStoreNodes())) {
          Toast.error(l10n.routeErrViaCycle);
          return null;
        }
        return RouteHopPickUpdated(
          draft: workingDraft,
          viaNodeId: picked.id,
          overrideSshHost: picked is TailcatNode
              ? TailcatNode.displayHost
              : null,
        );
    }
  }

  if (directAction != null) {
    final mapped = switch (directAction) {
      RouteQuickAction.jump => const _HopSheetSelection(
        _QuickHopChoice.throughServer,
      ),
      RouteQuickAction.proxy => const _HopSheetSelection(_QuickHopChoice.proxy),
      RouteQuickAction.tailscale => const _HopSheetSelection(
        _QuickHopChoice.tailscale,
      ),
      RouteQuickAction.multiRoute => const _HopSheetSelection(
        _QuickHopChoice.multiRoute,
      ),
      RouteQuickAction.via => null,
    };
    if (mapped != null) return runSelection(mapped);
  }

  // Show up to 3 shared proxies and 2 Tailscale accounts at the top for 1-tap
  // reuse, deduplicated against any canvas hops already shown.
  final topSharedProxies = ([
    for (final n in initialStoreNodes.values)
      if (n.isShared && n is ProxyNode && !wouldCycleWith(n.id)) n,
  ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? ''))).take(3).toList();
  final shownProxyIds = {for (final p in topSharedProxies) p.id};

  final visibleCanvasHops = [
    for (final h in extraCanvasHops)
      if (!wouldCycleWith(h.id) &&
          canCarry(h.kind) &&
          !shownProxyIds.contains(h.id))
        h,
  ];
  final canvasTsAccountIds = {
    for (final h in visibleCanvasHops)
      if (h is TailscaleNode) h.accountId,
  };
  final topTsAccounts = [
    for (final acc in tsAccounts)
      if (!canvasTsAccountIds.contains(acc.id)) acc,
  ].take(2).toList();

  final selection = await showRowsSheet<_HopSheetSelection>(
    context,
    title: l10n.routeVia,
    rows: (sheetCtx) => [
      SheetChoiceTile(
        icon: Icons.near_me_outlined,
        title: l10n.sshRouteDirect,
        selected: effectiveCurrentVia == null,
        onTap: () => sheetCtx.popSheet(
          const _HopSheetSelection(_QuickHopChoice.direct),
        ),
      ),
      for (final hop in visibleCanvasHops)
        SheetChoiceTile(
          icon: nodeKindIcon(hop.kind),
          title: RouteDraftState.describeNode(
            hop,
            allCreds: merged.credsById,
            tsAccounts: tsById,
            serversById: serversById,
          ),
          subtitle: () {
            final base = hop.isShared
                ? l10n.routeSharedBadge
                : nodeKindLabel(hop.kind);
            final chain = RouteDraftState.hopChainSummary(
              hop,
              allNodes: merged.nodesById,
              allCreds: merged.credsById,
              tsAccounts: tsById,
              serversById: serversById,
            );
            return chain == null ? base : '$base · → $chain';
          }(),
          selected: effectiveCurrentVia == hop.id,
          onTap: () => sheetCtx.popSheet(
            _HopSheetSelection(_QuickHopChoice.existingNode, nodeId: hop.id),
          ),
        ),
      for (final p in topSharedProxies)
        SheetChoiceTile(
          icon: nodeKindIcon(NodeKind.proxy),
          title: p.name ?? p.derivedLabel(),
          subtitle: '${p.derivedLabel()} · ${l10n.routeSharedBadge}',
          selected: effectiveCurrentVia == p.id,
          onTap: () => sheetCtx.popSheet(
            _HopSheetSelection(_QuickHopChoice.existingNode, nodeId: p.id),
          ),
        ),
      for (final acc in topTsAccounts)
        SheetChoiceTile(
          icon: nodeKindIcon(NodeKind.tailscale),
          title: acc.name,
          subtitle: '${l10n.tailscaleAccounts} · ${acc.controlHostLabel}',
          selected: acc.id == currentTsAccountId,
          onTap: () => sheetCtx.popSheet(
            _HopSheetSelection(
              _QuickHopChoice.existingTailscale,
              tailscaleAccount: acc,
            ),
          ),
        ),
      SheetChoiceTile(
        icon: Icons.dns_outlined,
        title: l10n.routeHopThroughServer,
        selected: false,
        onTap: () => sheetCtx.popSheet(
          const _HopSheetSelection(_QuickHopChoice.throughServer),
        ),
      ),
      SheetChoiceTile(
        icon: Icons.alt_route,
        title: l10n.sshProxy,
        selected: false,
        onTap: () => sheetCtx.popSheet(
          const _HopSheetSelection(_QuickHopChoice.proxy),
        ),
      ),
      SheetChoiceTile(
        icon: Icons.hub_outlined,
        title: l10n.routeHopThisDeviceTailscale,
        selected: false,
        onTap: () => sheetCtx.popSheet(
          const _HopSheetSelection(_QuickHopChoice.tailscale),
        ),
      ),
      if (isSsh && tailcatAvailable)
        SheetChoiceTile(
          icon: Icons.qr_code_2,
          title: l10n.sshRouteTailcat,
          selected: false,
          onTap: () => sheetCtx.popSheet(
            const _HopSheetSelection(_QuickHopChoice.tailcat),
          ),
        ),
      if (isSsh)
        SheetChoiceTile(
          icon: Icons.cloud_outlined,
          title: l10n.sshRouteCloudflare,
          selected: false,
          onTap: () => sheetCtx.popSheet(
            const _HopSheetSelection(_QuickHopChoice.cloudflare),
          ),
        ),
      if (isSsh)
        SheetChoiceTile(
          icon: Icons.code,
          title: l10n.sshRouteCommand,
          selected: false,
          onTap: () => sheetCtx.popSheet(
            const _HopSheetSelection(_QuickHopChoice.command),
          ),
        ),
      SheetChoiceTile(
        icon: Icons.share_outlined,
        title: l10n.sharedNodes,
        selected: false,
        onTap: () => sheetCtx.popSheet(
          const _HopSheetSelection(_QuickHopChoice.sharedNode),
        ),
      ),
      if (showMultiRouteOption)
        SheetChoiceTile(
          icon: Icons.call_split,
          title: l10n.routeMultiTitle,
          subtitle: l10n.routeMultiDesc,
          selected: false,
          onTap: () => sheetCtx.popSheet(
            const _HopSheetSelection(_QuickHopChoice.multiRoute),
          ),
        ),
    ],
  );
  if (selection == null || !context.mounted) return null;
  return runSelection(selection);
}

/// Applies a [RouteHopPickResult] to an owned [targetNode] inside [draft],
/// handling:
/// - fresh store lookup & cycle guard after async sheets,
/// - prompting for a concrete SSH host when leaving a `TailcatNode` hop,
/// - clearing `certSha256` on the target and any downstream owned `MonitorNode`
///   only when the effective `via` actually changed,
/// - marking `clearedPendingViaNodeIds` and pruning orphaned owned nodes.
///
/// Returns `null` if cancelled or rejected (e.g. cycle or invalid host).
Future<RouteDraftState?> applyRouteHopPickToNode(
  BuildContext context, {
  required String serverId,
  required Node targetNode,
  required RouteDraftState currentDraft,
  required RouteHopPickResult picked,
}) async {
  if (picked is RouteHopPickMultiRoute) return null;

  final freshStoreNodes = {for (final n in Stores.node.fetch()) n.id: n};
  final pendingVia =
      (targetNode.via == null &&
          !currentDraft.clearedPendingViaNodeIds.contains(targetNode.id))
      ? PendingRefs.nodeViaOf(Stores.node.db, targetNode.id)
      : null;
  final effectiveCurrentVia = targetNode.via ?? pendingVia;

  final RouteDraftState baseDraft;
  final String? nextVia;
  final String? overrideHost;
  switch (picked) {
    case RouteHopPickMultiRoute():
      return null;
    case RouteHopPickDirect():
      baseDraft = currentDraft;
      nextVia = null;
      overrideHost = null;
    case RouteHopPickUpdated(
      :final draft,
      :final viaNodeId,
      :final overrideSshHost,
    ):
      final merged = draft.mergedMaps(
        serverId: serverId,
        storeNodes: freshStoreNodes,
        storeCreds: const {},
      );
      if (_wouldCreateViaCycle(
        targetNodeId: targetNode.id,
        candidateViaId: viaNodeId,
        nodesById: merged.nodesById,
        clearedPendingViaNodeIds: draft.clearedPendingViaNodeIds,
      )) {
        Toast.error(l10n.routeErrViaCycle);
        return null;
      }
      baseDraft = draft;
      nextVia = viaNodeId;
      overrideHost = overrideSshHost;
  }

  final mergedAllNodes = baseDraft
      .mergedMaps(
        serverId: serverId,
        storeNodes: freshStoreNodes,
        storeCreds: const {},
      )
      .nodesById;

  final nextViaNode = nextVia == null ? null : mergedAllNodes[nextVia];
  final isNextTailcat = nextViaNode is TailcatNode;
  String? nextSshHost;
  if (targetNode is SshNode) {
    final prevViaNode = effectiveCurrentVia == null
        ? null
        : (currentDraft.ownedNodes[effectiveCurrentVia] ??
              mergedAllNodes[effectiveCurrentVia]);
    final wasTailcat =
        prevViaNode is TailcatNode ||
        targetNode.host == TailcatNode.displayHost;
    if (isNextTailcat) {
      nextSshHost = overrideHost ?? TailcatNode.displayHost;
    } else if (wasTailcat) {
      final hostCtrl = TextEditingController();
      final enteredHost = await context.showSheet<String>(
        title: libL10n.host,
        child: DisposeWith(
          notifiers: [hostCtrl],
          child: Input(
            controller: hostCtrl,
            label: libL10n.host,
            icon: Icons.dns_outlined,
          ),
        ),
        actions: [
          Btn.cancel(),
          Btn.ok(
            onTap: () {
              final h = hostCtrl.text.trim();
              if (h.isEmpty ||
                  !SshProxy.isValidHost(SshProxy.stripBrackets(h))) {
                Toast.show(l10n.invalidHostFormat);
                return;
              }
              context.popSheet(h);
            },
          ),
        ],
      );
      if (enteredHost == null || !context.mounted) return null;
      nextSshHost = enteredHost;
    } else {
      nextSshHost = overrideHost ?? targetNode.host;
    }
  }

  final viaChanged = nextVia != effectiveCurrentVia;
  final updatedNode = switch (targetNode) {
    SshNode n => n.copyWith(
      host: nextSshHost ?? n.host,
      via: () => nextVia,
      controlPath: () => nextVia == null ? n.controlPath : null,
    ),
    MonitorNode n => MonitorNode(
      id: n.id,
      name: n.name,
      ownerServerId: n.ownerServerId,
      url: n.url,
      credentialId: n.credentialId,
      certSha256: viaChanged ? null : n.certSha256,
      allowInsecure: n.allowInsecure,
      via: nextVia,
    ),
    ProxyNode n => ProxyNode(
      id: n.id,
      name: n.name,
      ownerServerId: n.ownerServerId,
      type: n.type,
      host: n.host,
      port: n.port,
      credentialId: n.credentialId,
      via: nextVia,
    ),
    _ => targetNode,
  };

  final nextOwned = Map<String, Node>.from(baseDraft.ownedNodes)
    ..[targetNode.id] = updatedNode;

  // If an owned hop's upstream path changed, clear stale TLS pins on any
  // downstream owned MonitorNode traversing this hop.
  if (viaChanged) {
    bool traversesTarget(String startId) {
      final seen = <String>{};
      String? cur = startId;
      while (cur != null && seen.add(cur)) {
        if (cur == targetNode.id) return true;
        cur = (nextOwned[cur] ?? mergedAllNodes[cur])?.via;
      }
      return false;
    }

    for (final entry in nextOwned.entries.toList()) {
      final candidate = entry.value;
      if (candidate is MonitorNode &&
          candidate.id != targetNode.id &&
          candidate.certSha256 != null &&
          candidate.via != null &&
          traversesTarget(candidate.via!)) {
        nextOwned[entry.key] = MonitorNode(
          id: candidate.id,
          name: candidate.name,
          ownerServerId: candidate.ownerServerId,
          url: candidate.url,
          credentialId: candidate.credentialId,
          certSha256: null,
          allowInsecure: candidate.allowInsecure,
          via: candidate.via,
        );
      }
    }
  }

  final nextCleared = Set<String>.from(baseDraft.clearedPendingViaNodeIds)
    ..add(targetNode.id);
  final latestStoreNodes = {for (final n in Stores.node.fetch()) n.id: n};
  return baseDraft
      .copyWith(
        ownedNodes: nextOwned,
        clearedPendingViaNodeIds: nextCleared,
      )
      .pruned(latestStoreNodes);
}

/// Opens the on-demand interactive routing guide sheet (Jump / Proxy /
/// Tailscale / Multi-route) and returns the chosen [RouteQuickAction] when
/// the user taps its primary CTA.
Future<RouteQuickAction?> showRouteGuideSheet(
  BuildContext context, {
  RouteGuideTab initialTab = RouteGuideTab.jump,
}) {
  return showResizableSheet<RouteQuickAction>(
    context,
    restLimit: 0.78,
    builder: (sheetCtx) => _RouteGuideSheetBody(initialTab: initialTab),
  );
}

class _RouteGuideSheetBody extends StatefulWidget {
  const _RouteGuideSheetBody({required this.initialTab});

  final RouteGuideTab initialTab;

  @override
  State<_RouteGuideSheetBody> createState() => _RouteGuideSheetBodyState();
}

class _RouteGuideSheetBodyState extends State<_RouteGuideSheetBody> {
  late RouteGuideTab _tab = widget.initialTab;

  @override
  Widget build(BuildContext context) {
    final (facts, ctaLabel, ctaAction) = switch (_tab) {
      RouteGuideTab.jump => (
        [
          l10n.routeGuideJumpWhen,
          l10n.routeGuideJumpChain,
          l10n.routeGuideJumpBatch,
        ],
        l10n.routeGuideConfigureJump,
        RouteQuickAction.jump,
      ),
      RouteGuideTab.proxy => (
        [
          l10n.routeGuideProxyWhen,
          l10n.routeGuideProxyReuse,
        ],
        l10n.routeGuideConfigureProxy,
        RouteQuickAction.proxy,
      ),
      RouteGuideTab.tailscale => (
        [
          l10n.routeGuideTsWhen,
          l10n.routeGuideTsSubnet,
        ],
        l10n.routeGuideConfigureTs,
        RouteQuickAction.tailscale,
      ),
      RouteGuideTab.multiRoute => (
        [
          l10n.routeGuideMultiWhen,
          l10n.routeGuideMultiDial,
        ],
        l10n.routeGuideEnableMulti,
        RouteQuickAction.multiRoute,
      ),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(17, 4, 17, 17),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.routeGuideTitle,
                  style: UIs.text18,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Btn.icon(
                text: libL10n.close,
                icon: const Icon(Icons.close, size: 20),
                onTap: () => context.popSheet(),
              ),
            ],
          ),
          UIs.height13,
          SegmentedTabs<RouteGuideTab>(
            expand: true,
            selected: _tab,
            onSelected: (v) => setState(() => _tab = v),
            segments: [
              SegmentedTab(
                value: RouteGuideTab.jump,
                icon: Icons.dns_outlined,
                label: l10n.routeGuideJumpShort,
              ),
              SegmentedTab(
                value: RouteGuideTab.proxy,
                icon: Icons.alt_route,
                label: l10n.sshProxy,
              ),
              SegmentedTab(
                value: RouteGuideTab.tailscale,
                icon: Icons.hub_outlined,
                label: l10n.tailscaleAccounts,
              ),
              SegmentedTab(
                value: RouteGuideTab.multiRoute,
                icon: Icons.call_split,
                label: l10n.routeMultiShort,
              ),
            ],
          ),
          UIs.height13,
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _RouteGuideDiagram(tab: _tab),
                  UIs.height13,
                  for (final fact in facts)
                    CardX(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 13,
                          vertical: 10,
                        ),
                        child: Text(
                          fact,
                          style: UIs.text13.copyWith(height: 1.45),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          UIs.height13,
          FilledButton(
            onPressed: () => context.popSheet(ctaAction),
            child: Text(ctaLabel),
          ),
        ],
      ),
    );
  }
}

class _RouteGuideDiagram extends StatelessWidget {
  const _RouteGuideDiagram({required this.tab});

  final RouteGuideTab tab;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.6),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: switch (tab) {
          RouteGuideTab.jump => _singleChain(
            context,
            midIcon: Icons.dns_outlined,
            midTitle: l10n.routeGuideJumpShort,
            midSub: '45.33.12.8',
            targetSub: '192.168.1.50',
          ),
          RouteGuideTab.proxy => _singleChain(
            context,
            midIcon: Icons.alt_route,
            midTitle: 'SOCKS5 / HTTP',
            midSub: '127.0.0.1:7890',
            targetSub: '45.33.12.8',
          ),
          RouteGuideTab.tailscale => _singleChain(
            context,
            midIcon: Icons.hub_outlined,
            midTitle: 'Tailscale',
            midSub: 'userspace',
            targetSub: '100.88.24.5',
          ),
          RouteGuideTab.multiRoute => _multiBranch(context),
        },
      ),
    );
  }

  Widget _singleChain(
    BuildContext context, {
    required IconData midIcon,
    required String midTitle,
    required String midSub,
    required String targetSub,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _nodeBox(
          context,
          icon: Icons.computer,
          title: l10n.thisDevice,
          sub: 'ServerBox',
        ),
        _arrow(context),
        _nodeBox(
          context,
          icon: midIcon,
          title: midTitle,
          sub: midSub,
          accent: scheme.primary,
        ),
        _arrow(context),
        _nodeBox(
          context,
          icon: Icons.terminal,
          title: 'SSH',
          sub: targetSub,
        ),
      ],
    );
  }

  Widget _multiBranch(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _nodeBox(
          context,
          icon: Icons.computer,
          title: l10n.thisDevice,
          sub: '${l10n.routeDialModeSequential} / ${l10n.routeDialModeRace}',
        ),
        const SizedBox(width: 8),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _arrow(context, label: '#1'),
                _nodeBox(
                  context,
                  icon: Icons.near_me_outlined,
                  title: l10n.sshRouteDirect,
                  sub: '192.168.1.50',
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _arrow(context, label: '#2'),
                _nodeBox(
                  context,
                  icon: Icons.hub_outlined,
                  title: 'Tailscale',
                  sub: '100.88.24.5',
                  accent: scheme.primary,
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  Widget _nodeBox(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String sub,
    Color? accent,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      constraints: const BoxConstraints(minWidth: 88),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: accent ?? scheme.outlineVariant.withValues(alpha: 0.7),
          width: accent != null ? 1.4 : 1,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 13, color: accent ?? scheme.onSurfaceVariant),
              const SizedBox(width: 4),
              Text(
                title,
                style: UIs.text12Bold.copyWith(color: accent),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            sub,
            style: UIs.text11Grey.copyWith(fontFamily: 'monospace'),
          ),
        ],
      ),
    );
  }

  Widget _arrow(BuildContext context, {String? label}) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (label != null)
            Text(
              label,
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: scheme.primary,
              ),
            ),
          Icon(Icons.arrow_forward, size: 16, color: scheme.primary),
        ],
      ),
    );
  }
}
