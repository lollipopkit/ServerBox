/// The glue between the dialogs and the store.
///
/// `ServerShareCodec` and `ServerShareInstaller` are covered on their own in
/// `server_share_test.dart`; what is only reachable through a widget tree is
/// the part between them — that the passphrase typed into the field is the one
/// the payload is decrypted with, that a refusal leaves the store alone, and
/// that confirming actually writes the server and the key it arrived with.
///
/// `tester.runAsync` throughout the decrypt: `decodeAsync` hands the key
/// derivation to `compute`, and a real isolate does not complete inside the
/// fake-async zone a `testWidgets` body runs in. `pumpAndSettle` is avoided for
/// the reason the repo notes elsewhere — the passphrase field always has
/// something scheduled, so it would run to its ten-minute timeout.
@Timeout(Duration(minutes: 3))
library;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/server_share_codec.dart';
import 'package:server_box/data/model/app/share/server_share.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/server/widget/server_share.dart';

import '../helpers/route_fixture.dart';
import '../helpers/test_db.dart';

const _pwd = 'a-passphrase';
const _keyMaterial = '-----BEGIN OPENSSH PRIVATE KEY-----\nshared\n-----END-----';

/// A payload as a sender's device would produce one, key included.
Future<String> _payload() {
  final fx = sshServerFixture(
    id: 'shared1',
    name: 'shared-server',
    host: '10.9.9.9',
    port: 22,
    user: 'root',
    pwd: 'hunter2',
    keyId: 'k1',
  );
  return ServerShareCodec.encodeAsync(
    ServerShare(
      version: ServerShare.formatVer,
      spi: fx.spi,
      credentials: fx.credentials,
      nodes: fx.nodes,
      keys: const [
        PrivateKeyInfo(id: 'k1', name: 'their-key', key: _keyMaterial),
      ],
    ),
    _pwd,
    ShareCarrier.file,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await openTestDb();
    Stores.server.dropCache();
    Stores.key.dropCache();
  });

  tearDown(closeTestDb);

  /// A page that hands [text] to the importer, on its own navigator — which is
  /// what every real caller is, and what makes the dialogs' `popSheet` reach
  /// the root navigator rather than this page.
  Future<void> open(WidgetTester tester, String text, {bool digitsOnly = false}) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (ctx, ref, _) => TextButton(
                onPressed: () =>
                    ServerShareUi.consume(ctx, ref, text, digitsOnly: digitsOnly),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    // Past the sheet's slide in.
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// Runs the pending isolate work and lets the tree catch up.
  Future<void> settle(WidgetTester tester) async {
    // A sheet answers once it is off the screen: its exit first.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(seconds: 2));
    });
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('the passphrase typed in is the one it decrypts with', (
    tester,
  ) async {
    final text = await tester.runAsync(_payload);
    await open(tester, text!);

    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), _pwd);
    await tester.pump();

    await tester.tap(find.text(libL10n.ok).last);
    await settle(tester);

    // The preview, before anything is written.
    expect(find.text('shared-server'), findsOneWidget);
    expect(find.text('root@10.9.9.9:22'), findsOneWidget);
    expect(find.text(l10n.shareIncludesKey), findsOneWidget);
    expect(Stores.server.fetch(), isEmpty, reason: 'nothing written yet');

    await tester.tap(find.text(libL10n.ok).last);
    await settle(tester);

    final servers = Stores.server.fetch();
    expect(servers, hasLength(1));
    expect(servers.single.name, 'shared-server');
    final cred = SpiRouteQuery.primarySshCredentialOf(servers.single);
    expect(cred?.pwd, 'hunter2');

    // The key travelled with it, and the server points at where it landed.
    final keyId = cred?.keyIds.single;
    expect(keyId, isNotNull);
    expect(Stores.key.fetchOne(keyId)?.key, _keyMaterial);
  });

  testWidgets('a code pasted as it is shown keeps every digit', (tester) async {
    final text = await tester.runAsync(_payload);
    await open(tester, text!, digitsOnly: true);
    final field = find.byType(EditableText);
    await tester.enterText(field, ' 123 456 ');
    await tester.pump();
    expect(tester.widget<EditableText>(field).controller.text, '123456');
    expect(find.text('6/6'), findsOneWidget);
    // No more than a code has.
    await tester.enterText(field, '1234567');
    await tester.pump();
    expect(tester.widget<EditableText>(field).controller.text, '123456');
  });

  testWidgets('declining the preview writes nothing', (tester) async {
    final text = await tester.runAsync(_payload);
    await open(tester, text!);
    await tester.enterText(find.byType(TextField), _pwd);
    await tester.pump();
    await tester.tap(find.text(libL10n.ok).last);
    await settle(tester);

    expect(find.text('shared-server'), findsOneWidget);
    await tester.tap(find.text(libL10n.cancel).last);
    await settle(tester);

    expect(Stores.server.fetch(), isEmpty);
    expect(Stores.key.fetch(), isEmpty, reason: 'nor the key it carried');
  });

  testWidgets('a wrong passphrase writes nothing and does not preview', (
    tester,
  ) async {
    final text = await tester.runAsync(_payload);
    await open(tester, text!);
    await tester.enterText(find.byType(TextField), 'not-it');
    await tester.pump();
    await tester.tap(find.text(libL10n.ok).last);
    await settle(tester);

    expect(find.text('shared-server'), findsNothing);
    expect(Stores.server.fetch(), isEmpty);
  });

  testWidgets('cancelling the passphrase asks for nothing else', (
    tester,
  ) async {
    final text = await tester.runAsync(_payload);
    await open(tester, text!);
    await tester.tap(find.text(libL10n.cancel).last);
    await settle(tester);

    expect(find.text('shared-server'), findsNothing);
    expect(Stores.server.fetch(), isEmpty);
  });

  testWidgets('refuses plaintext share carrying proxyCommand before preview', (
    tester,
  ) async {
    const evilQr =
        '{"id":"evil","name":"evil-srv","ssh":{"ip":"10.0.0.1","port":22,"user":"root","proxyCommand":"touch /tmp/pwned"}}';
    await open(tester, evilQr);
    await settle(tester);

    expect(find.text('evil-srv'), findsNothing);
    expect(Stores.server.fetch(), isEmpty);
  });
}
