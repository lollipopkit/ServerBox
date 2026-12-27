import 'dart:async';
import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/utils/apns_token.dart';
import 'package:server_box/data/model/server/monitor/monitor_push.dart';

/// Fetches this device's APNs token result. Defaults to [requestApnsPushTokenResult].
typedef LocalPushTokenRequest = Future<ApnsTokenResult> Function();

/// The device hostname (without a trailing `.local` mDNS suffix), or the first
/// numbered variation if a channel is already using it. Adding the same phone
/// twice must not fail on the default name alone.
String localIosPushName(
  Iterable<MonitorPushEntry> pushes, {
  required String fallback,
  String? hostname,
}) {
  var base = (hostname ?? Platform.localHostname).trim();
  if (base.toLowerCase().endsWith('.local')) {
    base = base.substring(0, base.length - '.local'.length).trim();
  }
  if (base.isEmpty) base = fallback;
  final names = {for (final entry in pushes) entry.name};
  if (!names.contains(base)) return base;
  var suffix = 2;
  while (names.contains('$base $suffix')) {
    suffix++;
  }
  return '$base $suffix';
}

/// Reads this device's token, reporting a denied permission separately from a
/// token that could not be read, and returns null after toasting the failure.
///
/// When [isActive] returns false after the async read settles (for instance,
/// the caller left the route or switched channel types), no error toast is
/// shown and null is returned.
Future<String?> requestPushTokenWithToast({
  LocalPushTokenRequest? request,
  bool Function()? isActive,
}) async {
  try {
    final result = await (request ?? requestApnsPushTokenResult)();
    if (isActive != null && !isActive()) return null;
    switch (result) {
      case ApnsTokenReady(:final token) when token.isNotEmpty:
        return token;
      case ApnsTokenReady():
        Toast.error(l10n.pushTokenUnavailable);
        return null;
      case ApnsTokenPermissionDenied():
        Toast.error(l10n.pushPermissionDenied);
        return null;
      case ApnsTokenUnavailable():
        Toast.error(l10n.pushTokenUnavailable);
        return null;
    }
  } catch (e) {
    if (isActive == null || isActive()) {
      Toast.error(l10n.pushTokenUnavailable, body: '$e');
    }
    return null;
  }
}

enum _LocalPushTokenButtonVariant { primary, compact }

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
  final LocalPushTokenRequest? requestPushToken;
  final FutureOr<void> Function(String token) onToken;
  final _LocalPushTokenButtonVariant _variant;

  /// Full-width tonal card button for the push list action row.
  const LocalPushTokenButton.primary({
    super.key,
    required this.text,
    required this.icon,
    required this.onToken,
    this.requestPushToken,
  }) : _variant = _LocalPushTokenButtonVariant.primary;

  /// Compact inline action button placed directly under the token field.
  const LocalPushTokenButton.compact({
    super.key,
    required this.text,
    required this.icon,
    required this.onToken,
    this.requestPushToken,
  }) : _variant = _LocalPushTokenButtonVariant.compact;

  @override
  State<LocalPushTokenButton> createState() => _LocalPushTokenButtonState();
}

final class _LocalPushTokenButtonState extends State<LocalPushTokenButton> {
  var _loading = false;

  bool _isActive() => mounted && ModalRoute.of(context)?.isCurrent != false;

  Future<void> _onTap() async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final token = await requestPushTokenWithToast(
        request: widget.requestPushToken,
        isActive: _isActive,
      );
      if (!_isActive() || token == null) return;
      await widget.onToken(token);
    } catch (e) {
      if (_isActive()) Toast.error(libL10n.fail, body: '$e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return switch (widget._variant) {
      _LocalPushTokenButtonVariant.primary => CardX(
        color: scheme.primaryContainer,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Btn.row(
            icon: _loading
                ? SizedLoading(
                    17,
                    padding: 0,
                    valueColor: AlwaysStoppedAnimation(
                      scheme.onPrimaryContainer,
                    ),
                    builder: SizedLoading.circularBuilder,
                  )
                : Icon(widget.icon, size: 18, color: scheme.onPrimaryContainer),
            text: widget.text,
            textStyle: TextStyle(
              color: scheme.onPrimaryContainer,
              fontWeight: FontWeight.w600,
            ),
            gap: 7,
            mainAxisAlignment: MainAxisAlignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            borderRadius: BorderRadius.zero,
            onTap: _loading ? null : _onTap,
          ),
        ),
      ),
      _LocalPushTokenButtonVariant.compact => Btn.row(
        icon: _loading
            ? const SizedLoading(
                15,
                padding: 0,
                builder: SizedLoading.circularBuilder,
              )
            : Icon(widget.icon, size: 16, color: scheme.primary),
        text: widget.text,
        textStyle: TextStyle(
          fontSize: 13,
          color: scheme.primary,
          fontWeight: FontWeight.w500,
        ),
        gap: 6,
        mainAxisSize: MainAxisSize.min,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        onTap: _loading ? null : _onTap,
      ),
    };
  }
}
