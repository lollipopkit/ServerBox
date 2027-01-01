import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_draft.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/core/tailscale/tailcat_addr.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/tailscale_account.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/route/node_kind_ui.dart';
import 'package:server_box/view/page/route/tailcat_qr.dart' as tailcat_qr;
import 'package:server_box/view/widget/cloudflare_node_fields.dart';

/// Opens a sheet to pick a server's SSH / Monitor destination node as a hop
/// ("Through a server"), returning the chosen `nodeId` or `null`.
Future<String?> pickThroughServerHopSheet(
  BuildContext context,
  WidgetRef ref, {
  required String excludeServerId,
  String? currentViaId,
}) async {
  final servers = ref.read(serversProvider).servers;
  final allNodes = {for (final n in ref.read(routeNodesProvider)) n.id: n};
  final allCreds = {
    for (final c in ref.read(routeCredentialsProvider)) c.id: c,
  };
  final tsAccounts = {
    for (final a in ref.read(tailscaleAccountProvider).accounts) a.id: a,
  };

  final options = <(String nodeId, String title, String subtitle, IconData icon)>[];
  final seenNodeIds = <String>{};
  final sortedServers = servers.values.where((s) => s.id != excludeServerId).toList()
    ..sort((a, b) => a.name.compareTo(b.name));

  bool wouldCycleWithExcludedServer(String startNodeId) {
    final seen = <String>{};
    String? cur = startNodeId;
    while (cur != null && seen.add(cur)) {
      final node = allNodes[cur];
      if (node == null) break;
      if (node.ownerServerId == excludeServerId) return true;
      cur = node.via;
    }
    return false;
  }

  for (final srv in sortedServers) {
    for (final r in srv.routes) {
      if (!r.enabled) continue;
      final n = allNodes[r.nodeId];
      if (n == null || (n is! SshNode && n is! MonitorNode)) continue;
      if (wouldCycleWithExcludedServer(n.id)) continue;
      if (!seenNodeIds.add(n.id)) continue;
      final desc = RouteDraftState.describeNode(
        n,
        allCreds: allCreds,
        tsAccounts: tsAccounts,
        serversById: servers,
      );
      options.add((
        n.id,
        srv.name,
        desc,
        nodeKindIcon(n.kind),
      ));
    }
  }

  if (options.isEmpty) {
    Toast.show(l10n.noJumpServerAvailable);
    return null;
  }

  return showRowsSheet<String>(
    context,
    title: l10n.routePickServerNode,
    rows: (sheetCtx) => [
      for (final opt in options)
        SheetChoiceTile(
          icon: opt.$4,
          title: opt.$2,
          subtitle: opt.$3,
          selected: opt.$1 == currentViaId,
          onTap: () => sheetCtx.popSheet(opt.$1),
        ),
    ],
  );
}

/// Prompts for a Tailcat peer address (with optional QR scanner button) and
/// optional custom DERP map URL.
Future<({String address, String? derpMapUrl})?> showTailcatHopSheet(
  BuildContext context, {
  TailcatNode? existing,
}) {
  final addrCtrl = TextEditingController(text: existing?.address ?? '');
  final derpCtrl = TextEditingController(text: existing?.derpMapUrl ?? '');
  final canScan = tailcat_qr.canScanTailcatQr;
  final addrInput = Input(
    controller: addrCtrl,
    label: l10n.tailcatAddress,
    icon: Icons.qr_code_2,
    hint: 'tc...',
    noWrap: canScan,
  );
  return context.showSheet<({String address, String? derpMapUrl})>(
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
                        key: const ValueKey('tailcat_scan_qr'),
                        text: l10n.tailcatScanQr,
                        icon: const Icon(Icons.qr_code_scanner),
                        onTap: () async {
                          final parsed = await tailcat_qr.scanTailcatQr(
                            sheetCtx,
                          );
                          if (!sheetCtx.mounted || parsed == null) return;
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
          if (!TailscaleManager.shared.verifyTailcatAddressIfAvailable(addr)) {
            Toast.show(l10n.tailcatAddressInvalid);
            return;
          }
          final derp = derpCtrl.text.trim();
          if (derp.isNotEmpty && !TailcatAddress.isValidDerpMapUrl(derp)) {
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
}

/// Prompts for a local `ProxyCommand` string.
Future<String?> showCommandHopSheet(
  BuildContext context, {
  String initialCommand = '',
}) {
  final cmdCtrl = TextEditingController(text: initialCommand);
  return context.showSheet<String>(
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
}

/// Prompts for a Cloudflare Access hop's hostname and optional service token,
/// tracking whether an unresolved pending credential on [existing] was kept or
/// explicitly dropped in favor of browser sign-in.
Future<
  ({
    String? hostname,
    String? credentialId,
    bool keepPending,
    bool droppedPending,
  })?
>
showCloudflareHopSheet(
  BuildContext context, {
  CloudflareNode? existing,
  required String fallbackHost,
}) {
  final hostCtrl = TextEditingController(text: existing?.hostname ?? '');
  var credentialId = existing?.credentialId;
  // A service token synced in without its row: kept unless replaced here.
  // Read whatever the draft holds, so a token picked earlier and dropped
  // again still drops the stored pending one.
  final pendingCred = existing == null
      ? null
      : Stores.node.pendingCredOf(existing.id);
  var keepPending = pendingCred != null && credentialId == null;

  return context.showSheet<
    ({
      String? hostname,
      String? credentialId,
      bool keepPending,
      bool droppedPending,
    })
  >(
    title: l10n.cloudflareSignInTitle,
    childBuilder: (sheetCtx) => DisposeWith(
      notifiers: [hostCtrl],
      child: StatefulBuilder(
        builder: (ctx, setSheetState) => CloudflareNodeFields(
          hostCtrl: hostCtrl,
          credentialId: credentialId,
          pendingCredentialId: keepPending ? pendingCred : null,
          fallbackHost: fallbackHost,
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
          // Switching to a browser sign-in drops the pending token with the
          // node that holds it: saving keeps a pending token on the same id.
          final droppedPending =
              pendingCred != null && !keepPending && credentialId == null;
          context.popSheet((
            hostname: cfHost.isEmpty ? null : cfHost,
            credentialId: credentialId,
            keepPending: keepPending,
            droppedPending: droppedPending,
          ));
        },
      ),
    ],
  );
}
