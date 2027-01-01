import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/monitor/monitor_login_devices.dart';
import 'package:server_box/data/store/local_vault_service.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/tables.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/rescue/local_vault_unlock.dart';
import 'package:server_box/view/page/setting/app_page.dart';
import 'package:server_box/view/widget/local_vault_banner.dart';
import 'package:server_box/view/widget/local_vault_lock_gate.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ConfigurableKeystorePlatform extends TestFlutterSecureStoragePlatform {
  _ConfigurableKeystorePlatform() : super({});

  bool available = false;

  void _check() {
    if (!available) {
      throw PlatformException(
        code: 'Libsecret error',
        message:
            'secret_service_get_sync: The name org.freedesktop.secrets was not provided by any .service files',
      );
    }
  }

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) {
    _check();
    return super.read(key: key, options: options);
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) {
    _check();
    return super.write(key: key, value: value, options: options);
  }

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) {
    _check();
    return super.readAll(options: options);
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) {
    _check();
    return super.delete(key: key, options: options);
  }
}

Future<void> _waitUntil(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for async vault condition');
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Widget _wrapApp(Widget home) {
  return ProviderScope(
    child: MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (ctx, child) => ToastHost(child: child ?? const SizedBox.shrink()),
      home: Builder(
        builder: (context) {
          context.setLibL10n();
          if (AppLocalizations.of(context) case final appL10n?) {
            l10n = appL10n;
          }
          return home;
        },
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory docRoot;
  late _ConfigurableKeystorePlatform keystore;

  setUpAll(() {
    docRoot = Directory.systemTemp.createTempSync('sb_local_vault_ui_');
    Paths.doc = docRoot.path;
  });

  tearDownAll(() {
    if (docRoot.existsSync()) docRoot.deleteSync(recursive: true);
  });

  setUp(() async {
    for (final entity in docRoot.listSync()) {
      entity.deleteSync(recursive: true);
    }
    SharedPreferences.setMockInitialValues({});
    await PrefStore.shared.init();
    SecureProp.resetRateLimits();
    await closeTables();
    await SqliteDb.close();
    await getIt.reset();
    await LocalVault.resetForTest();
    keystore = _ConfigurableKeystorePlatform();
    LocalVault.systemPlatformOverride = keystore;
    FlutterSecureStoragePlatform.instance = keystore;
  });

  tearDown(() async {
    await closeTables();
    await SqliteDb.close();
    await getIt.reset();
    await LocalVault.resetForTest();
  });

  testWidgets('LocalVaultBanner shows calm non-error setup cue in ephemeral mode', (
    tester,
  ) async {
    expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);

    await tester.pumpWidget(_wrapApp(const Scaffold(body: LocalVaultBanner())));
    await tester.pumpAndSettle();

    expect(find.text('No system keystore detected'), findsOneWidget);
    expect(find.text('Set up'), findsOneWidget);

    // Ensure no error-screen phrasing appears (keeps AppImageHub OCR green).
    final allText = tester
        .widgetList<Text>(find.byType(Text))
        .map((w) => (w.data ?? '').toLowerCase())
        .join(' ');
    expect(allText, isNot(contains('could not start')));
    expect(allText, isNot(contains('error')));
    expect(allText, isNot(contains('failed')));
  });

  testWidgets('LocalVaultUnlockPage handles wrong passphrase and clears input on unlock', (
    tester,
  ) async {
    String? unlockedWith;

    await tester.pumpWidget(
      _wrapApp(
        LocalVaultUnlockPage(
          onUnlock: (pass) async {
            if (pass != 'correct-pass') throw const WrongPasswordException();
            unlockedWith = pass;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(EditableText), 'bad-pass');
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(find.text('Incorrect passphrase'), findsOneWidget);
    expect(unlockedWith, isNull);

    await tester.enterText(find.byType(EditableText), 'correct-pass');
    await tester.tap(find.text('Unlock'));
    await tester.pump();
    expect(unlockedWith, 'correct-pass');
    expect(
      tester.widget<EditableText>(find.byType(EditableText)).controller.text,
      isEmpty,
    );
  });

  testWidgets('LocalVaultUnlockPage confirms archive & reset when passphrase is forgotten', (
    tester,
  ) async {
    var resetCalled = false;

    await tester.pumpWidget(
      _wrapApp(
        LocalVaultUnlockPage(
          onUnlock: (_) async {},
          onArchiveAndReset: () async {
            resetCalled = true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Forgot passphrase?'));
    await tester.pumpAndSettle();
    expect(find.text('Archive & start fresh'), findsOneWidget);
    await tester.tap(find.text(libL10n.ok));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(resetCalled, isTrue);
  });

  testWidgets('LocalVaultKeystoreGuardPage retries and confirms archive reset', (
    tester,
  ) async {
    final choices = <bool>[];
    await tester.pumpWidget(
      _wrapApp(
        LocalVaultKeystoreGuardPage(
          key: UniqueKey(),
          detail: 'Keystore error',
          onChoice: choices.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(libL10n.retry));
    await tester.pump();
    expect(choices, [true]);

    await tester.pumpWidget(
      _wrapApp(
        LocalVaultKeystoreGuardPage(
          key: UniqueKey(),
          detail: 'Keystore error',
          onChoice: choices.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Archive existing DB & choose another mode'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('move the existing store.db aside'),
      findsOneWidget,
    );
    expect(find.textContaining('passphrase'), findsNothing);
    await tester.tap(find.text(libL10n.ok));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(choices, [true, false]);
  });

  testWidgets('ensureVaultPersisted promotes ephemeral Drift DB to encrypted 1B keyfile', (
    tester,
  ) async {
    await tester.runAsync(() async {
      expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);
      SqliteDb.openEphemeral();
      LocalVaultService.syncDbEphemeral();
      await Stores.init();
      Stores.setting.locale.put('en');
    });

    bool? persisted;
    await tester.pumpWidget(
      _wrapApp(
        Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              onPressed: () async {
                persisted = await ensureVaultPersisted(context);
              },
              child: const Text('Save'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Local keyfile'));
    await tester.pumpAndSettle();

    final okFinder = find.widgetWithText(FilledButton, libL10n.ok);
    expect(tester.widget<FilledButton>(okFinder).onPressed, isNull);

    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(okFinder).onPressed, isNotNull);

    await tester.ensureVisible(okFinder);
    await tester.pumpAndSettle();
    await tester.tap(okFinder);
    await tester.pump();
    await _waitUntil(tester, () => persisted != null);
    await tester.pumpAndSettle();

    expect(persisted, isTrue);
    expect(LocalVault.mode, LocalVaultMode.keyfile);
    expect(SqliteDb.isEphemeral, isFalse);
    expect(File('${docRoot.path}/${SqliteDb.fileName}').existsSync(), isTrue);
    expect(File('${docRoot.path}/${LocalVault.keyfileName}').existsSync(), isTrue);
    expect(Stores.setting.locale.fetch(), 'en');
  });

  testWidgets('LocalVaultLockGate overlays unlock screen, keyboard resets idle timer, and unlocks', (
    tester,
  ) async {
    await tester.runAsync(() async {
      expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);
      await LocalVaultService.enablePassphrase('serverbox-lock-test');
      await LocalVaultService.setAutoLock(VaultAutoLock.idle15m);
    });
    addTearDown(() => LocalVaultService.setAutoLock(VaultAutoLock.onLaunchOnly));

    await tester.pumpWidget(
      _wrapApp(
        LocalVaultLockGate(
          unlockBuilder: (_) => LocalVaultUnlockPage(
            onUnlock: LocalVault.unlockWithPassphrase,
          ),
          child: const Scaffold(body: Center(child: Text('Secret Dashboard'))),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(LocalVault.isLocked, isFalse);
    expect(find.text('Unlock ServerBox'), findsNothing);

    // Keyboard activity at 10 minutes resets the 15-minute idle timer.
    await tester.pump(const Duration(minutes: 10));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.pump(const Duration(minutes: 10));
    expect(LocalVault.isLocked, isFalse);
    expect(find.text('Unlock ServerBox'), findsNothing);

    await tester.pump(const Duration(minutes: 6));
    await _waitUntil(tester, () => LocalVault.isLocked);
    await tester.pumpAndSettle();
    expect(find.text('Unlock ServerBox'), findsOneWidget);

    await tester.enterText(find.byType(EditableText), 'serverbox-lock-test');
    await tester.tap(find.text('Unlock'));
    await tester.pump();
    await _waitUntil(tester, () => !LocalVault.isLocked);
    await tester.pumpAndSettle();

    expect(LocalVault.isLocked, isFalse);
    expect(find.text('Unlock ServerBox'), findsNothing);
    expect(find.text('Secret Dashboard'), findsOneWidget);
  });

  testWidgets('Privacy settings expose proactive switching from system keystore to Mode 1A and passphrase rotation', (
    tester,
  ) async {
    keystore.available = true;
    await tester.runAsync(() async {
      expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.useSystem);
      await Stores.init();
      Stores.setting.locale.put('en');
    });
    expect(LocalVault.mode, LocalVaultMode.system);

    await tester.pumpWidget(
      _wrapApp(const AppSettingsPage(section: SettingsSection.privacy)),
    );
    await tester.pumpAndSettle();

    expect(find.text('KEY STORAGE'), findsOneWidget);
    expect(find.text('System keystore'), findsOneWidget);
    expect(find.text('Switch to master passphrase'), findsOneWidget);

    // Proactively switch from healthy system keystore to Mode 1A passphrase.
    await tester.ensureVisible(find.text('Switch to master passphrase'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Switch to master passphrase'));
    await tester.pumpAndSettle();

    final setupFields = find.byType(EditableText);
    expect(setupFields, findsNWidgets(2));
    await tester.enterText(setupFields.at(0), 'initial-passphrase-1');
    await tester.enterText(setupFields.at(1), 'initial-passphrase-1');
    final setupOk = find.widgetWithText(FilledButton, libL10n.ok);
    await tester.ensureVisible(setupOk);
    await tester.pumpAndSettle();
    await tester.tap(setupOk);
    await tester.pump();
    await _waitUntil(tester, () => LocalVault.mode == LocalVaultMode.passphrase);
    await tester.pumpAndSettle();

    expect(find.text('Master passphrase'), findsOneWidget);
    expect(find.text('Change passphrase'), findsOneWidget);
    expect(find.text('Lock now'), findsOneWidget);

    // Rotate passphrase end-to-end.
    await tester.ensureVisible(find.text('Change passphrase'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change passphrase'));
    await tester.pumpAndSettle();

    final fields = find.byType(EditableText);
    expect(fields, findsNWidgets(3));
    await tester.enterText(fields.at(0), 'initial-passphrase-1');
    await tester.enterText(fields.at(1), 'rotated-passphrase-2');
    await tester.enterText(fields.at(2), 'rotated-passphrase-2');

    final sheetOk = find.widgetWithText(FilledButton, libL10n.ok);
    await tester.ensureVisible(sheetOk);
    await tester.pumpAndSettle();
    await tester.tap(sheetOk);
    await tester.pump();
    await _waitUntil(
      tester,
      () => find.text('Current passphrase').evaluate().isEmpty,
    );
    await tester.pumpAndSettle();

    await tester.runAsync(() async {
      await LocalVault.lock();
      await expectLater(
        LocalVault.unlockWithPassphrase('initial-passphrase-1'),
        throwsA(isA<WrongPasswordException>()),
      );
      await LocalVault.unlockWithPassphrase('rotated-passphrase-2');
    });
    expect(LocalVault.isLocked, isFalse);
  });

  testWidgets('ensureVaultPersisted repairs split-brain when vault persisted but DB is still ephemeral', (
    tester,
  ) async {
    await tester.runAsync(() async {
      expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);
      SqliteDb.openEphemeral();
      LocalVaultService.syncDbEphemeral();
      await Stores.init();
      await LocalVault.enableKeyfile(dir: docRoot.path);
    });
    expect(LocalVault.isEphemeral, isFalse);
    expect(SqliteDb.isEphemeral, isTrue);

    bool? persisted;
    await tester.pumpWidget(
      _wrapApp(
        Scaffold(
          body: Column(
            children: [
              const LocalVaultBanner(),
              Builder(
                builder: (context) => FilledButton(
                  onPressed: () async {
                    persisted = await ensureVaultPersisted(context);
                  },
                  child: const Text('Save'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(libL10n.retry), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pump();
    await _waitUntil(tester, () => persisted != null);
    await tester.pumpAndSettle();

    expect(persisted, isTrue);
    expect(SqliteDb.isEphemeral, isFalse);
    expect(File('${docRoot.path}/${SqliteDb.fileName}').existsSync(), isTrue);
  });

  testWidgets('LocalVaultLockGate inside MaterialApp.builder provides Overlay for tooltips and text editing', (
    tester,
  ) async {
    await tester.runAsync(() async {
      expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);
      await LocalVaultService.enablePassphrase('overlay-test-pass');
      await LocalVault.lock();
    });
    expect(LocalVault.isLocked, isTrue);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (ctx, child) => ToastHost(
            child: LocalVaultLockGate(
              unlockBuilder: (_) => LocalVaultUnlockPage(
                onUnlock: LocalVault.unlockWithPassphrase,
              ),
              child: child ?? const SizedBox.shrink(),
            ),
          ),
          home: Builder(
            builder: (context) {
              context.setLibL10n();
              if (AppLocalizations.of(context) case final appL10n?) {
                l10n = appL10n;
              }
              return const Scaffold(body: Text('Behind Gate'));
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Unlock ServerBox'), findsOneWidget);
    // Long-pressing the passphrase field and toggling obscure visibility must
    // not throw "No Overlay widget found" even above Navigator.
    final editable = find.byType(EditableText);
    await tester.enterText(editable, 'overlay-test-pass');
    await tester.longPress(editable);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Unlock'));
    await tester.pump();
    await _waitUntil(tester, () => !LocalVault.isLocked);
    await tester.pumpAndSettle();
    expect(find.text('Behind Gate'), findsOneWidget);
  });

  testWidgets('LocalVaultLockGate resets idle timer on software keyboard text edits', (
    tester,
  ) async {
    await tester.runAsync(() async {
      expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);
      await LocalVaultService.enablePassphrase('ime-idle-test-pass');
      await LocalVaultService.setAutoLock(VaultAutoLock.idle15m);
    });
    addTearDown(() => LocalVaultService.setAutoLock(VaultAutoLock.onLaunchOnly));

    final ctrl = TextEditingController();
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _wrapApp(
        LocalVaultLockGate(
          unlockBuilder: (_) => LocalVaultUnlockPage(
            onUnlock: LocalVault.unlockWithPassphrase,
          ),
          child: Scaffold(
            body: TextField(controller: ctrl, autofocus: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.pump(const Duration(minutes: 10));
    // Simulate software keyboard input without pointer or hardware key events.
    tester.testTextInput.enterText('typing on soft keyboard');
    await tester.pump();
    await tester.pump(const Duration(minutes: 10));
    expect(LocalVault.isLocked, isFalse);

    await tester.pump(const Duration(minutes: 6));
    await _waitUntil(tester, () => LocalVault.isLocked);
    expect(LocalVault.isLocked, isTrue);
  });

  testWidgets('Mode 1A cold launch shows neutral unknown-keystore copy and requires current passphrase to switch to 1B or system', (
    tester,
  ) async {
    keystore.available = true;
    await tester.runAsync(() async {
      expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.useSystem);
      await Stores.init();
      Stores.setting.locale.put('en');
      await LocalVaultService.enablePassphrase('vault-current-pass');
      // Simulate cold relaunch in Mode 1A so keystoreState is unknown.
      await LocalVault.resetForTest();
      LocalVault.systemPlatformOverride = keystore;
      FlutterSecureStoragePlatform.instance = keystore;
      expect(
        await LocalVault.probe(docRoot.path),
        LocalVaultProbe.needsPassphraseUnlock,
      );
      await LocalVault.unlockWithPassphrase('vault-current-pass');
    });
    expect(LocalVault.status.value.keystoreState, SystemKeystoreState.unknown);

    await tester.pumpWidget(
      _wrapApp(const AppSettingsPage(section: SettingsSection.privacy)),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('availability will be checked'),
      findsOneWidget,
    );
    expect(find.textContaining('currently unavailable'), findsNothing);

    // Attempt Mode 1A -> System: must require current passphrase.
    await tester.ensureVisible(find.text('Migrate to system keystore'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Migrate to system keystore'));
    await tester.pumpAndSettle();

    expect(find.text('Current passphrase'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), 'wrong-current-pass');
    final okBtn = find.widgetWithText(FilledButton, libL10n.ok);
    await tester.ensureVisible(okBtn);
    await tester.pumpAndSettle();
    await tester.tap(okBtn);
    await tester.pump();
    await _waitUntil(
      tester,
      () => find.text('Incorrect passphrase').evaluate().isNotEmpty,
    );
    await tester.pumpAndSettle();
    expect(LocalVault.mode, LocalVaultMode.passphrase);

    await tester.enterText(find.byType(EditableText), 'vault-current-pass');
    await tester.ensureVisible(okBtn);
    await tester.pumpAndSettle();
    await tester.tap(okBtn);
    await tester.pump();
    await _waitUntil(tester, () => LocalVault.mode == LocalVaultMode.system);
    await tester.pumpAndSettle();
    expect(LocalVault.mode, LocalVaultMode.system);
  });

  test('MonitorLoginDevices does not poison cache while Mode 1A is locked', () async {
    MonitorLoginDevices.resetForTest();
    final mem = MemoryDeviceTokenStore()..saved = {'node:2:n1:https://a.test': 'tok-1'};
    MonitorLoginDevices.store = mem;
    addTearDown(() {
      MonitorLoginDevices.resetForTest();
    });

    expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);
    await LocalVaultService.enablePassphrase('monitor-cache-pass');
    await LocalVault.lock();

    // Reading while locked returns null without caching an empty map.
    expect(
      await MonitorLoginDevices.of('https://a.test', nodeId: 'n1'),
      isNull,
    );
    // Writing while locked is ignored and does not wipe existing tokens.
    await MonitorLoginDevices.remember('https://b.test', 'tok-2', nodeId: 'n2');
    expect(mem.saved, {'node:2:n1:https://a.test': 'tok-1'});

    await LocalVault.unlockWithPassphrase('monitor-cache-pass');
    expect(
      await MonitorLoginDevices.of('https://a.test', nodeId: 'n1'),
      'tok-1',
    );
    await MonitorLoginDevices.remember('https://b.test', 'tok-2', nodeId: 'n2');
    expect(mem.saved, {
      'node:2:n1:https://a.test': 'tok-1',
      'node:2:n2:https://b.test': 'tok-2',
    });
  });

  test('promoteEphemeralIfNeeded retains and retries failed onPromotedFromEphemeral hook', () async {
    expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);
    SqliteDb.openEphemeral();
    LocalVaultService.syncDbEphemeral();
    await Stores.init();

    var attempts = 0;
    LocalVaultService.onPromotedFromEphemeral = () async {
      attempts++;
      if (attempts == 1) throw StateError('transient adoption error');
    };
    addTearDown(() => LocalVaultService.onPromotedFromEphemeral = null);

    await LocalVault.enableKeyfile(dir: docRoot.path);
    await expectLater(
      LocalVaultService.promoteEphemeralIfNeeded(),
      throwsStateError,
    );
    expect(SqliteDb.isEphemeral, isFalse);
    expect(attempts, 1);
    expect(LocalVaultService.onPromotedFromEphemeral, isNotNull);

    await LocalVaultService.promoteEphemeralIfNeeded();
    expect(attempts, 2);
    expect(LocalVaultService.onPromotedFromEphemeral, isNull);
  });

  testWidgets('ensureVaultPersisted retries pending onPromotedFromEphemeral hook even after DB is persistent', (
    tester,
  ) async {
    var attempts = 0;
    await tester.runAsync(() async {
      expect(await LocalVault.probe(docRoot.path), LocalVaultProbe.freshNoKeystore);
      SqliteDb.openEphemeral();
      LocalVaultService.syncDbEphemeral();
      await Stores.init();
      LocalVaultService.onPromotedFromEphemeral = () async {
        attempts++;
        if (attempts == 1) throw StateError('transient adoption error');
      };
      await LocalVault.enableKeyfile(dir: docRoot.path);
      try {
        await LocalVaultService.promoteEphemeralIfNeeded();
      } catch (_) {}
    });
    addTearDown(() => LocalVaultService.onPromotedFromEphemeral = null);

    expect(SqliteDb.isEphemeral, isFalse);
    expect(LocalVaultService.onPromotedFromEphemeral, isNotNull);

    bool? persisted;
    await tester.pumpWidget(
      _wrapApp(
        Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              onPressed: () async {
                persisted = await ensureVaultPersisted(context);
              },
              child: const Text('Save'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Save'));
    await tester.pump();
    await _waitUntil(tester, () => persisted != null);
    await tester.pumpAndSettle();

    expect(persisted, isTrue);
    expect(attempts, 2);
    expect(LocalVaultService.onPromotedFromEphemeral, isNull);
  });
}
