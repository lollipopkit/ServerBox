import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/utils/apns_token.dart';

/// Reads this device's token, reporting a denied permission separately from a
/// token that could not be read, and returns null after toasting the failure.
///
/// [request] is the test seam the settings pages accept; when it is absent
/// the real APNs flow runs and can tell a denied permission apart.
Future<String?> requestPushTokenWithToast({
  Future<String?> Function()? request,
}) async {
  try {
    if (request != null) {
      final token = await request();
      if (token == null || token.isEmpty) {
        Toast.error(l10n.pushTokenUnavailable);
        return null;
      }
      return token;
    }
    final result = await requestApnsPushTokenResult();
    switch (result) {
      case ApnsTokenReady(:final token):
        return token;
      case ApnsTokenPermissionDenied():
        Toast.error(l10n.pushPermissionDenied);
        return null;
      case ApnsTokenUnavailable():
        Toast.error(l10n.pushTokenUnavailable);
        return null;
    }
  } catch (e) {
    Toast.error(l10n.pushTokenUnavailable, body: '$e');
    return null;
  }
}

/// The button that reads this device's APNs token and hands it to [onToken].
///
/// Owns the loading state and the guard around it so the list page and the
/// editor cannot drift apart on the spinner, the disabled tap, or resetting
/// both after a failed read. Success still belongs to [onToken]: the list
/// checks for duplicates and creates a channel, while the editor writes the
/// field.
final class LocalPushTokenButton extends StatefulWidget {
  final String text;
  final IconData icon;
  final Future<String?> Function()? requestPushToken;
  final FutureOr<void> Function(String token) onToken;

  const LocalPushTokenButton({
    super.key,
    required this.text,
    required this.icon,
    required this.onToken,
    this.requestPushToken,
  });

  @override
  State<LocalPushTokenButton> createState() => _LocalPushTokenButtonState();
}

final class _LocalPushTokenButtonState extends State<LocalPushTokenButton> {
  var _loading = false;

  Future<void> _onTap() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final token = await requestPushTokenWithToast(
        request: widget.requestPushToken,
      );
      if (!mounted || token == null) return;
      await widget.onToken(token);
    } catch (e) {
      if (mounted) Toast.error(libL10n.fail, body: '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Btn.icon(
      icon: _loading
          ? const SizedLoading(
              18,
              padding: 0,
              builder: SizedLoading.circularBuilder,
            )
          : Icon(widget.icon, size: 18),
      text: widget.text,
      onTap: _loading ? null : _onTap,
    );
  }
}
