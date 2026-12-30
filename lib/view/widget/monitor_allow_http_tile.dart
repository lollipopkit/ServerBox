import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/data/model/route/node.dart';

/// The per-server plaintext switch, shown while [url] may need it.
///
/// A cold start has no peer snapshot yet; [plaintextOptIn] answers `unknown`
/// for a tailnet-looking address and `needed` for everything else. Listening to
/// the manager's revision keeps the switch in step when the snapshot arrives,
/// without rebuilding the whole form.
final class MonitorAllowHttpTile extends StatelessWidget {
  const MonitorAllowHttpTile({
    super.key,
    required this.url,
    required this.firstHop,
    required this.allowInsecure,
    required this.onChanged,
  });

  final Uri url;
  final Node? firstHop;
  final bool allowInsecure;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final manager = TailscaleManager.shared;
    return ListenableBuilder(
      listenable: manager.peerHostsRevision,
      builder: (context, _) {
        final optIn = plaintextOptIn(
          url,
          allowInsecure: allowInsecure,
          firstHop: firstHop,
          tailscalePeerHostsByAccountId: manager.cachedPeerHostsByAccount,
        );
        // `unknown` keeps the switch: the route may still need the opt-in, and
        // the dialer refuses plaintext it cannot prove.
        if (optIn == PlaintextOptIn.notNeeded && !allowInsecure) {
          return const SizedBox.shrink();
        }
        return ListTile(
          leading: const Icon(Icons.warning_amber_rounded),
          title: Text(l10n.monitorAllowInsecureHttp),
          trailing: SwitchX(value: allowInsecure, onChanged: onChanged),
          onTap: () => onChanged(!allowInsecure),
        ).cardx;
      },
    );
  }
}
