import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';
import 'package:server_box/data/provider/bmc/targets.dart';
import 'package:server_box/data/provider/file_transfer.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/provider/workspace.dart';

void _bindServerLifecycleToFeatures(Ref ref, ServerLifecycle lifecycle) {
  final disposers = <void Function()>[
    lifecycle.onBmcChanged(() {
      if (!ref.mounted) return;
      ref.read(bmcTargetsProvider.notifier).reload();
    }),
    lifecycle.onServerRenamed((oldId, newId) {
      if (!ref.mounted) return;
      ref.read(workspacesProvider.notifier).renameServer(oldId, newId);
    }),
    lifecycle.onServerDeleted((id) {
      if (!ref.mounted) return;
      ref.read(workspacesProvider.notifier).removeServer(id);
    }),
    lifecycle.onClearServerData(
      (id) => AgentChats.clearScope(AgentScope.terminal(id)),
    ),
    lifecycle.onTailscaleAccountDeleted((account) {
      if (!ref.mounted || !ref.read(fileTransferProvider.exists)) {
        return Future<void>.value();
      }
      return ref
          .read(fileTransferProvider.notifier)
          .cancelUsingTailscaleAccount(account.id, account: account);
    }),
  ];
  ref.onDispose(() {
    for (final dispose in disposers) {
      dispose();
    }
  });
}

/// Registers downstream feature-provider binders (BMC targets, workspaces,
/// terminal Agent chat scopes, and Tailscale file transfer cancellation) onto
/// [ServerLifecycle] so `lib/data/provider/server/` stays free of downstream
/// feature-provider imports.
void installServerLifecycleBinders() {
  ServerLifecycle.registerBinder(_bindServerLifecycleToFeatures);
}
