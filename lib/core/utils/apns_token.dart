import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:plain_notification_token/plain_notification_token.dart';

/// How long to wait for APNs to hand over a token after permission is granted.
const _apnsTokenTimeout = Duration(seconds: 8);

/// How long to wait for the permission prompt or its registered settings.
const _apnsPermissionTimeout = Duration(seconds: 8);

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

/// This device's APNs token, reporting why it is missing when it is not read.
///
/// iOS delivers the token asynchronously after permission is granted, and can
/// have delivered it before this call starts. So this listens for both the
/// permission answer and token refreshes before requesting permission, checks
/// the token already handed to the plugin, and only then waits for a new one.
///
/// Every wait is bounded: a prompt that never answers must not leave the
/// calling button spinning forever.
Future<ApnsTokenResult> requestApnsPushTokenResult() async {
  if (!isIOS) return const ApnsTokenUnavailable();
  final instance = ApnsToken();

  final settings = Completer<IosNotificationSettings>();
  final token = Completer<String?>();
  final settingsSub = instance.onIosSettingsRegistered.listen((value) {
    if (!settings.isCompleted) settings.complete(value);
  });
  final tokenSub = instance.onTokenRefresh.listen((value) {
    if (value.isNotEmpty && !token.isCompleted) token.complete(value);
  });

  try {
    await instance.requestPermission().timeout(_apnsPermissionTimeout);
    final answer = await settings.future.timeout(_apnsPermissionTimeout);
    if (!answer.alert && !answer.badge && !answer.sound) {
      return const ApnsTokenPermissionDenied();
    }

    final ready = await instance.getToken();
    if (ready != null && ready.isNotEmpty) return ApnsTokenReady(ready);

    final refreshed = await token.future.timeout(
      _apnsTokenTimeout,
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
