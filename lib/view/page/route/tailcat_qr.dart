import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib_scan/fl_lib_scan.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/core/tailscale/tailcat_addr.dart';

@visibleForTesting
Future<String?> Function(BuildContext context)? tailcatQrScannerOverride;

/// Whether QR scanning for Tailcat addresses is available on this platform
/// (or overridden in tests).
bool get canScanTailcatQr => isMobile || tailcatQrScannerOverride != null;

/// Scans and validates a Tailcat QR code (or bare `tc...` payload).
Future<String?> scanTailcatQr(BuildContext context) async {
  final raw = tailcatQrScannerOverride != null
      ? await tailcatQrScannerOverride!(context)
      : (await BarcodeScannerPage.route.go(
          context,
          args: const BarcodeScannerPageArgs(
            formats: [BarcodeFormat.qrCode],
          ),
        ))?.text;
  if (raw == null || raw.trim().isEmpty) return null;
  final parsed = TailcatAddress.extractFromQr(raw);
  if (parsed == null ||
      !TailscaleManager.shared.verifyTailcatAddressIfAvailable(parsed)) {
    Toast.show(l10n.tailcatAddressInvalid);
    return null;
  }
  return parsed;
}
