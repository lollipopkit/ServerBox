import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:plain_notification_token/plain_notification_token.dart';
import 'package:server_box/core/utils/apns_token.dart';

void main() {
  test('returns cached token after permission is granted', () async {
    final settings = StreamController<IosNotificationSettings>.broadcast();
    final tokens = StreamController<String>.broadcast();
    addTearDown(() async {
      await settings.close();
      await tokens.close();
    });

    final result = await requestApnsPushTokenResultWith(
      onIosSettingsRegistered: settings.stream,
      onTokenRefresh: tokens.stream,
      requestPermission: () async {
        settings.add(const IosNotificationSettings());
      },
      getToken: () async => 'cached-token',
    );

    expect(
      result,
      isA<ApnsTokenReady>().having((r) => r.token, 'token', 'cached-token'),
    );
  });

  test('waits for token refresh when getToken returns null', () async {
    final settings = StreamController<IosNotificationSettings>.broadcast();
    final tokens = StreamController<String>.broadcast();
    addTearDown(() async {
      await settings.close();
      await tokens.close();
    });

    final future = requestApnsPushTokenResultWith(
      onIosSettingsRegistered: settings.stream,
      onTokenRefresh: tokens.stream,
      requestPermission: () async {
        settings.add(const IosNotificationSettings());
      },
      getToken: () async {
        scheduleMicrotask(() => tokens.add('refreshed-token'));
        return null;
      },
      tokenTimeout: const Duration(milliseconds: 200),
    );

    final result = await future;
    expect(
      result,
      isA<ApnsTokenReady>().having((r) => r.token, 'token', 'refreshed-token'),
    );
  });

  test('reports denied permission separately from unavailable token', () async {
    final settings = StreamController<IosNotificationSettings>.broadcast();
    final tokens = StreamController<String>.broadcast();
    addTearDown(() async {
      await settings.close();
      await tokens.close();
    });

    var getTokenCalled = false;
    final result = await requestApnsPushTokenResultWith(
      onIosSettingsRegistered: settings.stream,
      onTokenRefresh: tokens.stream,
      requestPermission: () async {
        settings.add(
          const IosNotificationSettings(alert: false, badge: false, sound: false),
        );
      },
      getToken: () async {
        getTokenCalled = true;
        return 'should-not-read';
      },
    );

    expect(result, isA<ApnsTokenPermissionDenied>());
    expect(getTokenCalled, isFalse);
  });

  test('returns unavailable when permission prompt never answers', () async {
    final settings = StreamController<IosNotificationSettings>.broadcast();
    final tokens = StreamController<String>.broadcast();
    addTearDown(() async {
      await settings.close();
      await tokens.close();
    });

    final result = await requestApnsPushTokenResultWith(
      onIosSettingsRegistered: settings.stream,
      onTokenRefresh: tokens.stream,
      requestPermission: () async {},
      getToken: () async => 'unreachable',
      permissionTimeout: const Duration(milliseconds: 30),
    );

    expect(result, isA<ApnsTokenUnavailable>());
  });

  test('returns unavailable when token refresh times out', () async {
    final settings = StreamController<IosNotificationSettings>.broadcast();
    final tokens = StreamController<String>.broadcast();
    addTearDown(() async {
      await settings.close();
      await tokens.close();
    });

    final result = await requestApnsPushTokenResultWith(
      onIosSettingsRegistered: settings.stream,
      onTokenRefresh: tokens.stream,
      requestPermission: () async {
        settings.add(const IosNotificationSettings());
      },
      getToken: () async => null,
      tokenTimeout: const Duration(milliseconds: 30),
    );

    expect(result, isA<ApnsTokenUnavailable>());
  });

  test('returns unavailable when getToken channel call times out', () async {
    final settings = StreamController<IosNotificationSettings>.broadcast();
    final tokens = StreamController<String>.broadcast();
    addTearDown(() async {
      await settings.close();
      await tokens.close();
    });

    final result = await requestApnsPushTokenResultWith(
      onIosSettingsRegistered: settings.stream,
      onTokenRefresh: tokens.stream,
      requestPermission: () async {
        settings.add(const IosNotificationSettings());
      },
      getToken: () => Completer<String?>().future,
      channelTimeout: const Duration(milliseconds: 30),
    );

    expect(result, isA<ApnsTokenUnavailable>());
  });

  test('captures token refresh arriving before getToken returns null and ignores empty refresh', () async {
    final settings = StreamController<IosNotificationSettings>.broadcast();
    final tokens = StreamController<String>.broadcast();
    addTearDown(() async {
      await settings.close();
      await tokens.close();
    });

    final result = await requestApnsPushTokenResultWith(
      onIosSettingsRegistered: settings.stream,
      onTokenRefresh: tokens.stream,
      requestPermission: () async {
        settings.add(const IosNotificationSettings());
        tokens.add('');
        tokens.add('early-token');
      },
      getToken: () async => null,
    );

    expect(
      result,
      isA<ApnsTokenReady>().having((r) => r.token, 'token', 'early-token'),
    );
  });

  test('cancels stream subscriptions when requestPermission throws', () async {
    final settings = StreamController<IosNotificationSettings>.broadcast();
    final tokens = StreamController<String>.broadcast();
    addTearDown(() async {
      await settings.close();
      await tokens.close();
    });

    await expectLater(
      requestApnsPushTokenResultWith(
        onIosSettingsRegistered: settings.stream,
        onTokenRefresh: tokens.stream,
        requestPermission: () async => throw StateError('plugin failure'),
        getToken: () async => 'unreachable',
      ),
      throwsStateError,
    );

    expect(settings.hasListener, isFalse);
    expect(tokens.hasListener, isFalse);
  });

  test('single-flight shares an in-flight request and clears after completion', () async {
    final gate = Completer<ApnsTokenResult>();
    var calls = 0;

    final first = runApnsTokenSingleFlight(() {
      calls++;
      return gate.future;
    });
    final second = runApnsTokenSingleFlight(() {
      calls++;
      return Future.value(const ApnsTokenReady('second'));
    });

    expect(identical(first, second), isTrue);
    expect(calls, 1);

    gate.complete(const ApnsTokenReady('first'));
    expect(
      await first,
      isA<ApnsTokenReady>().having((r) => r.token, 'token', 'first'),
    );

    final third = await runApnsTokenSingleFlight(() {
      calls++;
      return Future.value(const ApnsTokenReady('third'));
    });
    expect(calls, 2);
    expect(
      third,
      isA<ApnsTokenReady>().having((r) => r.token, 'token', 'third'),
    );
  });
}
