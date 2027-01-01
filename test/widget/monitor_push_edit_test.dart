/// `MonitorPushEditPage` offers the settings of a channel's type that the
/// channel does not have yet, and saves one only once it is filled in — left
/// alone, the agent's default for it keeps applying.
library;

import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/utils/apns_token.dart';
import 'package:server_box/data/model/server/monitor/monitor_push.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/monitor/settings/lists.dart';
import 'package:server_box/view/page/monitor/settings/push_edit.dart';
import 'package:server_box/view/page/monitor/settings/push_local.dart';

import '../helpers/l10n.dart';
import '../helpers/route_fixture.dart';

void main() {
  tearDown(Toast.dismissAll);

  const entry = MonitorPushEntry(
    name: 'phone',
    pushType: 'bark',
    config: {'key': null, 'server': 'https://api.day.app'},
    fromIndex: 0,
  );

  Future<Future<MonitorPushEntry?>> openEdit(
    WidgetTester tester, {
    MonitorPushEntry initial = entry,
    List<String> pushTypes = const ['webhook', 'bark', 'ios', 'smtp'],
    LocalPushTokenRequest? requestPushToken,
  }) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final client = MonitorHttpClient(
      monitorNodeAt('http://127.0.0.1:9'),
      pwd: 'b',
    );
    addTearDown(client.dispose);

    late Future<MonitorPushEntry?> result;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) =>
              ResponsivePoints.builder(context, ToastHost(child: child!)),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => result = Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => MonitorPushEditPage(
                    args: MonitorPushEditArgs(
                      entry: initial,
                      pushTypes: pushTypes,
                      run: <T>(fn) => fn(client),
                      requestPushToken: requestPushToken,
                    ),
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    return result;
  }

  Future<List<List<MonitorPushEntry>>> openList(
    WidgetTester tester, {
    required List<MonitorPushEntry> pushes,
    MonitorPushList? push,
    LocalPushTokenRequest? requestPushToken,
  }) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final client = MonitorHttpClient(
      monitorNodeAt('http://127.0.0.1:9'),
      pwd: 'b',
    );
    addTearDown(client.dispose);

    final rateCtrl = TextEditingController(text: '1/1m');
    addTearDown(rateCtrl.dispose);

    final updates = <List<MonitorPushEntry>>[];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) =>
              ResponsivePoints.builder(context, ToastHost(child: child!)),
          home: MonitorPushListPage(
            args: MonitorPushListArgs(
              pushes: pushes,
              push: push ?? const MonitorPushList(pushTypes: ['webhook', 'ios']),
              rateCtrl: rateCtrl,
              run: <T>(fn) => fn(client),
              onChanged: updates.add,
              requestPushToken: requestPushToken,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return updates;
  }

  Finder field(String label) => find.widgetWithText(TextField, label);

  test('a local iOS channel starts from the ios template', () {
    final entry = localIosPushEntry(token: 'apns-token', name: 'phone');
    expect(entry.name, 'phone');
    expect(entry.pushType, 'ios');
    expect(entry.fromIndex, isNull);
    expect(entry.config, {
      'token': 'apns-token',
      'title': 'ServerBox Monitor',
      'content': '{{message}}',
      'body_regex': '.*',
      'code': 200,
    });
  });

  test('an iOS channel holding this device token is found', () {
    const local = MonitorPushEntry(
      name: 'phone',
      pushType: 'ios',
      config: {'token': 'apns-token'},
    );
    const other = MonitorPushEntry(
      name: 'other-ios',
      pushType: 'ios',
      config: {'token': 'other-token'},
    );
    const withheld = MonitorPushEntry(
      name: 'withheld',
      pushType: 'ios',
      config: {'token': null},
    );
    const nonIos = MonitorPushEntry(
      name: 'bark',
      pushType: 'bark',
      config: {'token': 'apns-token'},
    );

    expect(
      findIosPushByToken([other, withheld, nonIos, local], 'apns-token'),
      same(local),
    );
    expect(findIosPushByToken([other, withheld, nonIos], 'apns-token'), isNull);
    expect(findWithheldIosPushes([other, withheld, nonIos]).toList(), [
      same(withheld),
    ]);
  });

  test('localIosPushName strips .local suffix, falls back, and numbers duplicates', () {
    expect(
      localIosPushName(const [], fallback: 'This device', hostname: 'My-iPhone.local'),
      'My-iPhone',
    );
    expect(
      localIosPushName(const [], fallback: 'This device', hostname: '.local'),
      'This device',
    );
    expect(
      localIosPushName(
        const [
          MonitorPushEntry(name: 'My-iPhone', pushType: 'ios'),
          MonitorPushEntry(name: 'My-iPhone 2', pushType: 'ios'),
        ],
        fallback: 'This device',
        hostname: 'My-iPhone.local',
      ),
      'My-iPhone 3',
    );
  });

  testWidgets("a type's settings the channel lacks are offered blank", (
    tester,
  ) async {
    await openEdit(tester);
    expect(field('subtitle'), findsOneWidget);
    expect(field('cipher_key'), findsOneWidget);
    expect(
      tester.widget<TextField>(field('subtitle')).controller!.text,
      isEmpty,
    );
  });

  testWidgets('an offered setting is saved only once filled in', (
    tester,
  ) async {
    final result = await openEdit(tester);
    await tester.enterText(field('subtitle'), 'on {{name}}');
    await tester.tap(find.byIcon(Icons.save));
    await tester.pump(const Duration(milliseconds: 500));

    final saved = await result;
    expect(saved!.config, {
      'key': null,
      'server': 'https://api.day.app',
      'subtitle': 'on {{name}}',
    });
  });

  testWidgets(
    'iOS editor keeps local token button in the fields column and unlocks withheld token',
    (tester) async {
      const withheldIos = MonitorPushEntry(
        name: 'phone',
        pushType: 'ios',
        config: {'token': null, 'title': 'ServerBox Monitor'},
        fromIndex: 0,
      );
      final result = await openEdit(
        tester,
        initial: withheldIos,
        requestPushToken: () async => const ApnsTokenReady('apns-local-123'),
      );

      final tokenField = field('token');
      final fillButton = find.byType(LocalPushTokenButton);
      expect(tokenField, findsOneWidget);
      expect(fillButton, findsOneWidget);
      expect(find.text(l10n.pushFillThisDeviceToken), findsOneWidget);
      expect(find.byIcon(Icons.lock_outline), findsOneWidget);

      // In wide two-column PageColumns, the button must stay in the same
      // Column group as the token field rather than spilling into another column.
      final tokenColumn = find.ancestor(
        of: tokenField,
        matching: find.byType(Column),
      );
      final buttonColumn = find.ancestor(
        of: fillButton,
        matching: find.byType(Column),
      );
      expect(
        tester.widgetList<Column>(tokenColumn).any(
          (col) => tester.widgetList<Column>(buttonColumn).contains(col),
        ),
        isTrue,
      );

      await tester.tap(fillButton);
      await tester.pumpAndSettle();

      expect(
        tester.widget<TextField>(tokenField).controller!.text,
        'apns-local-123',
      );
      expect(find.byIcon(Icons.lock_outline), findsNothing);

      await tester.tap(find.byIcon(Icons.save));
      await tester.pump(const Duration(milliseconds: 500));

      final saved = await result;
      expect(saved!.config['token'], 'apns-local-123');
    },
  );

  testWidgets(
    'clearing a filled withheld token restores the lock and preserves null on save',
    (tester) async {
      const withheldIos = MonitorPushEntry(
        name: 'phone',
        pushType: 'ios',
        config: {'token': null, 'title': 'ServerBox Monitor'},
        fromIndex: 0,
      );
      final result = await openEdit(
        tester,
        initial: withheldIos,
        requestPushToken: () async => const ApnsTokenReady('apns-local-123'),
      );

      final tokenField = field('token');
      await tester.tap(find.byType(LocalPushTokenButton));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.lock_outline), findsNothing);

      // Clearing the replacement value reverts to keeping the stored secret.
      await tester.enterText(tokenField, '');
      await tester.pump();
      expect(find.byIcon(Icons.lock_outline), findsOneWidget);

      await tester.tap(find.byIcon(Icons.save));
      await tester.pump(const Duration(milliseconds: 500));

      final saved = await result;
      expect(saved!.config.containsKey('token'), isTrue);
      expect(saved.config['token'], isNull);
    },
  );

  testWidgets('denied permission shows dedicated toast and keeps withheld lock', (
    tester,
  ) async {
    const withheldIos = MonitorPushEntry(
      name: 'phone',
      pushType: 'ios',
      config: {'token': null},
      fromIndex: 0,
    );
    await openEdit(
      tester,
      initial: withheldIos,
      requestPushToken: () async => const ApnsTokenPermissionDenied(),
    );

    await tester.tap(find.byType(LocalPushTokenButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byIcon(Icons.lock_outline), findsOneWidget);
    expect(find.text(l10n.pushPermissionDenied), findsOneWidget);
  });

  testWidgets('list page pairs add-this-device with add, adds once, and reports duplicate', (
    tester,
  ) async {
    final updates = await openList(
      tester,
      pushes: const [],
      requestPushToken: () async => const ApnsTokenReady('apns-device-token'),
    );

    final localBtn = find.byType(LocalPushTokenButton);
    final addLabel = find.text(libL10n.add);
    expect(find.text(l10n.pushAddThisDevice), findsOneWidget);
    expect(addLabel, findsOneWidget);
    // Equal-width paired action row: both buttons sit side by side on one line.
    expect(
      (tester.getCenter(localBtn).dy - tester.getCenter(addLabel).dy).abs(),
      lessThan(2),
    );

    await tester.tap(localBtn);
    await tester.pumpAndSettle();

    expect(updates, hasLength(1));
    expect(updates.single, hasLength(1));
    expect(updates.single.single.pushType, 'ios');
    expect(updates.single.single.config['token'], 'apns-device-token');

    // Second tap detects duplicate token and does not append another channel.
    await tester.tap(localBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(updates, hasLength(1));
    expect(
      find.textContaining(startOf(l10n.pushDeviceAlreadyAdded(l10nHole))),
      findsOneWidget,
    );
  });

  testWidgets('list page falls back to Empty when duplicate iOS channel is unnamed', (
    tester,
  ) async {
    final updates = await openList(
      tester,
      pushes: const [
        MonitorPushEntry(
          name: '',
          pushType: 'ios',
          config: {'token': 'apns-device-token'},
        ),
      ],
      requestPushToken: () async => const ApnsTokenReady('apns-device-token'),
    );

    await tester.tap(find.byType(LocalPushTokenButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(updates, isEmpty);
    expect(
      find.text(l10n.pushDeviceAlreadyAdded(libL10n.empty)),
      findsOneWidget,
    );
  });

  testWidgets('list page asks before adding when a withheld iOS channel exists', (
    tester,
  ) async {
    final updates = await openList(
      tester,
      pushes: const [
        MonitorPushEntry(
          name: 'Work Phone',
          pushType: 'ios',
          config: {'token': null},
        ),
      ],
      requestPushToken: () async => const ApnsTokenReady('apns-device-token'),
    );

    await tester.tap(find.byType(LocalPushTokenButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Work Phone'), findsWidgets);

    // Cancel leaves the list unchanged.
    await tester.tap(find.text(libL10n.cancel));
    await tester.pumpAndSettle();
    expect(updates, isEmpty);

    // Confirm appends the new local iOS channel.
    await tester.tap(find.byType(LocalPushTokenButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(libL10n.ok));
    await tester.pumpAndSettle();
    expect(updates, hasLength(1));
    expect(updates.single, hasLength(2));
    expect(updates.single.last.config['token'], 'apns-device-token');
  });

  testWidgets('list page hides local iOS action when agent does not support ios', (
    tester,
  ) async {
    await openList(
      tester,
      pushes: const [],
      push: const MonitorPushList(pushTypes: ['webhook', 'bark']),
      requestPushToken: () async => const ApnsTokenReady('apns-device-token'),
    );

    expect(find.byType(LocalPushTokenButton), findsNothing);
  });

  testWidgets('local push button ignores repeated taps while loading', (
    tester,
  ) async {
    final gate = Completer<ApnsTokenResult>();
    var calls = 0;
    final updates = await openList(
      tester,
      pushes: const [],
      requestPushToken: () {
        calls++;
        return gate.future;
      },
    );

    final btn = find.byType(LocalPushTokenButton);
    await tester.tap(btn);
    await tester.pump();
    await tester.tap(btn);
    await tester.pump();
    expect(calls, 1);

    gate.complete(const ApnsTokenReady('apns-device-token'));
    await tester.pumpAndSettle();
    expect(updates, hasLength(1));
  });

  testWidgets('switching away from ios while loading suppresses stale error toast', (
    tester,
  ) async {
    final gate = Completer<ApnsTokenResult>();
    const iosEntry = MonitorPushEntry(
      name: 'phone',
      pushType: 'ios',
      config: {'token': null},
      fromIndex: 0,
    );
    await openEdit(
      tester,
      initial: iosEntry,
      requestPushToken: () => gate.future,
    );

    await tester.tap(find.byType(LocalPushTokenButton));
    await tester.pump();

    // Switch type away from ios while the spinner is still animating (use
    // bounded pumps so the indeterminate indicator does not block settling).
    await tester.tap(find.text('ios'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('bark').last);
    await tester.pumpAndSettle();
    expect(find.byType(LocalPushTokenButton), findsNothing);

    // Late permission failure must not toast on the unrelated bark form.
    gate.complete(const ApnsTokenPermissionDenied());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(l10n.pushPermissionDenied), findsNothing);
  });

  testWidgets('a webhook is offered the headers and the body it has not', (
    tester,
  ) async {
    const bare = MonitorPushEntry(
      name: 'hook',
      pushType: 'webhook',
      config: {'url': 'https://example.com', 'method': 'POST'},
      fromIndex: 0,
    );
    final result = await openEdit(tester, initial: bare);
    expect(find.text(l10n.pushHeaders), findsOneWidget);
    await tester.tap(find.byTooltip(libL10n.add));
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, 'Authorization'),
      'X-Key',
    );
    await tester.enterText(find.byType(TextField).at(4), 'k');
    await tester.enterText(field('body_template'), '{"text": "{{message}}"}');
    await tester.tap(find.byIcon(Icons.save));
    await tester.pump(const Duration(milliseconds: 500));
    expect((await result)!.config, {
      ...bare.config,
      'headers': {'X-Key': 'k'},
      'body_template': {'text': '{{message}}'},
    });
  });

  testWidgets('a message keeps its lines when it is edited', (tester) async {
    final result = await openEdit(
      tester,
      initial: const MonitorPushEntry(
        name: 'mail',
        pushType: 'smtp',
        config: {'host': 'mail.example.com', 'body': 'Hello\n{{message}}\nBye'},
        fromIndex: 0,
      ),
    );
    await tester.enterText(field('body'), 'Hello!\n{{message}}\nBye');
    await tester.tap(find.byIcon(Icons.save));
    await tester.pump(const Duration(milliseconds: 500));
    expect((await result)!.config['body'], 'Hello!\n{{message}}\nBye');
  });
}
