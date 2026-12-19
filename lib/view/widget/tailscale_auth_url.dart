import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:url_launcher/url_launcher.dart';

/// Validates and opens a Tailscale/Headscale login URL in the system browser,
/// falling back to copying it to the clipboard if launching fails.
Future<void> openOrCopyTailscaleAuthUrl(
  String url, {
  String? controlUrl,
  bool Function()? isMounted,
}) async {
  bool alive() => isMounted?.call() ?? true;
  final trimmed = url.trim();
  if (!TailscaleAccount.isSafeAuthUrl(trimmed, controlUrl: controlUrl)) {
    if (alive()) {
      Toast.error(libL10n.fail, body: '${libL10n.invalid}: $trimmed');
    }
    return;
  }
  final uri = Uri.tryParse(trimmed);
  var launched = false;
  if (uri != null) {
    try {
      launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {
      launched = false;
    }
  }
  if (!launched && alive()) {
    Pfs.copy(trimmed);
    Toast.show('$trimmed (${libL10n.copy})');
  }
}
