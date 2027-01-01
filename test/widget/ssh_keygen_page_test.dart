import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/ssh/keygen.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/private_key/generate.dart';

import '../helpers/test_db.dart';

/// The algorithm list is closed to begin with.
///
/// There is a right answer for almost everyone and it is the default, so the
/// four choices are something to open when a server refuses that one — not
/// four rows of key algorithms between the name field and everything else.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('server-box-keygen-page-');
    await openTestDb();
  });

  tearDown(() async {
    await closeTestDb();
    await tempDir.delete(recursive: true);
  });

  Future<void> pump(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(500, 900);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: const [
            ...appLocalizationsDelegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          builder: ResponsivePoints.builder,
          home: const PrivateKeyGeneratePage(),
        ),
      ),
    );
    // Counted out rather than settled: the name field autofocuses, and
    // `pumpAndSettle` on a tree with a text field in it waits its full ten
    // minutes before giving up.
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  testWidgets('the choices are closed, and the default is ECDSA (P-384)', (
    tester,
  ) async {
    await pump(tester);

    // The tile says what it is set to without being opened.
    expect(find.text('ECDSA (P-384)'), findsOneWidget);
    // And the rest are not in the tree at all.
    expect(find.text('RSA'), findsNothing);
    expect(find.text('Ed25519'), findsNothing);
    expect(find.byType(RadioListTile<SshKeyAlgorithm>), findsNothing);
  });

  testWidgets('opening it shows every supported algorithm', (tester) async {
    final savedBackend = sshCryptoBackend;
    sshCryptoBackend = const _FakeMlDsaBackend();
    addTearDown(() => sshCryptoBackend = savedBackend);

    await pump(tester);

    await tester.tap(
      find.text(
        AppLocalizations.of(
          tester.element(find.byType(PrivateKeyGeneratePage)),
        )!.sshKeyAlgorithm,
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.text('ML-DSA-87 + P-384'), findsOneWidget);
    expect(find.text('ML-DSA-44 + Ed25519'), findsOneWidget);
    expect(find.text('ECDSA (P-521)'), findsOneWidget);
    expect(find.text('Ed25519'), findsOneWidget);
    expect(find.text('ECDSA (P-256)'), findsOneWidget);
    expect(find.text('RSA'), findsOneWidget);
    // Twice now: once as the tile's subtitle, once as a choice.
    expect(find.text('ECDSA (P-384)'), findsNWidgets(2));
  });

  testWidgets('choosing RSA closes the list and reveals key-size presets and custom input', (
    tester,
  ) async {
    await pump(tester);
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PrivateKeyGeneratePage)),
    )!;

    await tester.tap(find.text(l10n.sshKeyAlgorithm));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.tap(find.text('RSA'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    // Closed, showing default RSA 3072 in the subtitle and the size selector.
    expect(find.text('RSA 3072'), findsOneWidget);
    expect(find.text('ECDSA (P-384)'), findsNothing);
    expect(find.byType(RadioListTile<SshKeyAlgorithm>), findsNothing);
    expect(find.text('2048'), findsOneWidget);
    expect(find.text('3072'), findsOneWidget);
    expect(find.text('4096'), findsOneWidget);
    expect(find.text(libL10n.custom), findsOneWidget);

    await tester.tap(find.text('4096'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('RSA 4096'), findsOneWidget);

    await tester.tap(find.text(libL10n.custom));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final bitsField = find.widgetWithText(Input, l10n.sshKeyBits);
    expect(bitsField, findsOneWidget);

    await tester.enterText(bitsField, '2049');
    await tester.pump();
    expect(find.text('RSA'), findsOneWidget);
    expect(
      find.text(
        l10n.sshKeyBitsInvalidFmt(
          minRsaKeyBits,
          maxRsaKeyBits,
          rsaKeyBitsStep,
        ),
      ),
      findsOneWidget,
    );

    // Hex-prefixed strings must not be accepted as decimal bit counts.
    await tester.enterText(bitsField, '0x1000');
    await tester.pump();
    expect(find.text('RSA'), findsOneWidget);
    expect(
      find.text(
        l10n.sshKeyBitsInvalidFmt(
          minRsaKeyBits,
          maxRsaKeyBits,
          rsaKeyBitsStep,
        ),
      ),
      findsOneWidget,
    );

    // Tapping Generate with an invalid custom bit length must not save a key.
    await tester.enterText(find.widgetWithText(Input, libL10n.name), 'my-rsa');
    await tester.pump();
    await tester.tap(find.byType(FloatingActionButton));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(Stores.key.readAll(), isEmpty);
    expect(find.text(l10n.sshKeyPublicKey), findsNothing);

    // Empty custom bit length is also blocked without saving.
    await tester.enterText(bitsField, '');
    await tester.pump();
    await tester.tap(find.byType(FloatingActionButton));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(Stores.key.readAll(), isEmpty);

    await tester.enterText(bitsField, '2560');
    await tester.pump();
    expect(find.text('RSA 2560'), findsOneWidget);
    expect(
      find.text(
        l10n.sshKeyBitsInvalidFmt(
          minRsaKeyBits,
          maxRsaKeyBits,
          rsaKeyBitsStep,
        ),
      ),
      findsNothing,
    );
  });

  testWidgets('hides ML-DSA variants when no native backend is installed', (
    tester,
  ) async {
    final savedBackend = sshCryptoBackend;
    sshCryptoBackend = null;
    addTearDown(() => sshCryptoBackend = savedBackend);

    await pump(tester);
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PrivateKeyGeneratePage)),
    )!;
    await tester.tap(find.text(l10n.sshKeyAlgorithm));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('ML-DSA-87 + P-384'), findsNothing);
    expect(find.text('ML-DSA-44 + Ed25519'), findsNothing);
  });

  testWidgets('shows only backend-supported ML-DSA variant', (tester) async {
    final savedBackend = sshCryptoBackend;
    sshCryptoBackend = const _FakeMlDsaBackend(mlDsa44: false, mlDsa87: true);
    addTearDown(() => sshCryptoBackend = savedBackend);

    await pump(tester);
    final l10n = AppLocalizations.of(
      tester.element(find.byType(PrivateKeyGeneratePage)),
    )!;
    await tester.tap(find.text(l10n.sshKeyAlgorithm));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('ML-DSA-87 + P-384'), findsOneWidget);
    expect(find.text('ML-DSA-44 + Ed25519'), findsNothing);
  });
}

final class _FakeMlDsaBackend extends SSHCryptoBackend {
  const _FakeMlDsaBackend({this.mlDsa44 = true, this.mlDsa87 = true});

  final bool mlDsa44;
  final bool mlDsa87;

  @override
  bool get supportsMlDsa44 => mlDsa44;

  @override
  bool get supportsMlDsa87 => mlDsa87;
}
