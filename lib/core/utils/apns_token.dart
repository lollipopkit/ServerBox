import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:plain_notification_token/plain_notification_token.dart';

/// How long to wait for platform channel calls (`requestPermission`, `getToken`).
const _apnsChannelTimeout = Duration(seconds: 8);

/// How long to wait for the user to answer the iOS notification permission
/// prompt before giving up. System prompts are modal user decisions, so this
/// must not expire while someone is still reading the alert.
const _apnsPermissionTimeout = Duration(minutes: 2);

/// How long to wait for APNs to hand over a token after permission is granted.
const _apnsTokenTimeout = Duration(seconds: 8);

/// Outcome of asking this device for its APNs token.
sealed class ApnsTokenResult {
  const ApnsTokenResult();
}

/// The device's APNs token was read.
final class ApnsTokenReady extends ApnsTokenResult {
  final String token;

  const ApnsTokenReady(this.token);
}

/// Notification permission is off, so APNs has no token to hand over.
///
/// Separate from [ApnsTokenUnavailable] because the fix is different: the
/// person has to allow notifications in system settings, not retry reading a
/// token this app was already granted permission to receive.
final class ApnsTokenPermissionDenied extends ApnsTokenResult {
  const ApnsTokenPermissionDenied();
}

/// This device's APNs token could not be read.
final class ApnsTokenUnavailable extends ApnsTokenResult {
  const ApnsTokenUnavailable();
}

Future<ApnsTokenResult>? _inFlightApnsTokenRequest;

@visibleForTesting
Future<ApnsTokenResult> runApnsTokenSingleFlight(
  Future<ApnsTokenResult> Function() run,
) {
  final existing = _inFlightApnsTokenRequest;
  if (existing != null) return existing;

  late final Future<ApnsTokenResult> future;
  future = run().whenComplete(() {
    if (identical(_inFlightApnsTokenRequest, future)) {
      _inFlightApnsTokenRequest = null;
    }
  });
  _inFlightApnsTokenRequest = future;
  return future;
}

/// This device's APNs token, reporting why it is missing when it is not read.
///
/// iOS delivers the token asynchronously after permission is granted, and can
/// have delivered it before this call starts. So this listens for both the
/// permission answer and token refreshes before requesting permission, checks
/// the token already handed to the plugin, and only then waits for a new one.
///
/// Concurrent callers share one in-flight request so [ApnsToken]'s broadcast
/// streams cannot cross-deliver a late permission callback to another caller.
Future<ApnsTokenResult> requestApnsPushTokenResult() {
  if (!isIOS) return Future.value(const ApnsTokenUnavailable());
  return runApnsTokenSingleFlight(() {
    final instance = ApnsToken();
    return requestApnsPushTokenResultWith(
      onIosSettingsRegistered: instance.onIosSettingsRegistered,
      onTokenRefresh: instance.onTokenRefresh,
      requestPermission: instance.requestPermission,
      getToken: instance.getToken,
    );
  });
}

@visibleForTesting
Future<ApnsTokenResult> requestApnsPushTokenResultWith({
  required Stream<IosNotificationSettings> onIosSettingsRegistered,
  required Stream<String> onTokenRefresh,
  required Future<void> Function() requestPermission,
  required Future<String?> Function() getToken,
  Duration channelTimeout = _apnsChannelTimeout,
  Duration permissionTimeout = _apnsPermissionTimeout,
  Duration tokenTimeout = _apnsTokenTimeout,
}) async {
  final settings = Completer<IosNotificationSettings>();
  final token = Completer<String?>();
  final settingsSub = onIosSettingsRegistered.listen((value) {
    if (!settings.isCompleted) settings.complete(value);
  });
  final tokenSub = onTokenRefresh.listen((value) {
    if (value.isNotEmpty && !token.isCompleted) token.complete(value);
  });

  try {
    await requestPermission().timeout(channelTimeout);
    final answer = await settings.future.timeout(permissionTimeout);
    if (!answer.alert && !answer.badge && !answer.sound) {
      return const ApnsTokenPermissionDenied();
    }

    final ready = await getToken().timeout(channelTimeout);
    if (ready != null && ready.isNotEmpty) return ApnsTokenReady(ready);

    final refreshed = await token.future.timeout(
      tokenTimeout,
      onTimeout: () => null,
    );
    return refreshed == null || refreshed.isEmpty
        ? const ApnsTokenUnavailable()
        : ApnsTokenReady(refreshed);
  } on TimeoutException {
    return const ApnsTokenUnavailable();
  } finally {
    await settingsSub.cancel();
    await tokenSub.cancel();
  }
}

/// This device's APNs token, or null when it could not be read.
///
/// Callers that need to tell a denied notification permission from another
/// failure use [requestApnsPushTokenResult].
Future<String?> requestApnsPushToken() async {
  final result = await requestApnsPushTokenResult();
  return switch (result) {
    ApnsTokenReady(:final token) => token,
    _ => null,
  };
}
