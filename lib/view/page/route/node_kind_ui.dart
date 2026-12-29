import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/route/node.dart';

String nodeKindLabel(NodeKind kind) => switch (kind) {
  NodeKind.ssh => 'SSH',
  NodeKind.monitor => l10n.monitorAgent,
  NodeKind.proxy => l10n.sshProxy,
  NodeKind.tailscale => l10n.tailscaleAccounts,
  NodeKind.tailcat => l10n.sshRouteTailcat,
  NodeKind.command => l10n.sshRouteCommand,
  NodeKind.cloudflare => l10n.sshRouteCloudflare,
  NodeKind.local => l10n.thisDevice,
};

IconData nodeKindIcon(NodeKind kind) => switch (kind) {
  NodeKind.ssh => Icons.terminal,
  NodeKind.monitor => Icons.monitor_heart_outlined,
  NodeKind.proxy => Icons.alt_route,
  NodeKind.tailscale => Icons.hub_outlined,
  NodeKind.tailcat => Icons.qr_code_2,
  NodeKind.command => Icons.code,
  NodeKind.cloudflare => Icons.cloud_outlined,
  NodeKind.local => Icons.computer,
};
