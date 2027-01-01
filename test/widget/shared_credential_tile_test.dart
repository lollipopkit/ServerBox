/// A node's credential row names the credential it uses even when that one is
/// owned by a server (as a share installs it) and so not among the shared ones.
library;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/widget/shared_credential_tile.dart';

import '../helpers/test_db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async => openTestDb());
  tearDown(closeTestDb);

  testWidgets('an owned Cloudflare token shows its client id', (tester) async {
    Stores.server.put(const Spi(id: 's1', name: 'srv'));
    Stores.credential.put(
      const CloudflareCredential(
        id: 'tok',
        ownerServerId: 's1',
        clientId: 'abc.access',
        clientSecret: 'secret',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: const [...appLocalizationsDelegates],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) {
            app_locale.l10n = AppLocalizations.of(context)!;
            context.setLibL10n();
            return Scaffold(
              body: SharedCredentialTile(
                kind: CredentialKind.cloudflare,
                credentials: const [],
                selectedId: 'tok',
                required: true,
                onChanged: (_) {},
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    expect(find.text('abc.access'), findsOneWidget);
  });

  testWidgets('tapping add delegates credential creation via onCreate', (
    tester,
  ) async {
    String? selected;
    const created = CloudflareCredential(
      id: 'tok-new',
      name: 'CF Token',
      clientId: 'new.access',
      clientSecret: 'secret',
    );
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: const [...appLocalizationsDelegates],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) {
            app_locale.l10n = AppLocalizations.of(context)!;
            context.setLibL10n();
            return Scaffold(
              body: SharedCredentialTile(
                kind: CredentialKind.cloudflare,
                credentials: const [],
                selectedId: null,
                required: true,
                onChanged: (id) => selected = id,
                onCreate: (_) async => created,
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    expect(selected, 'tok-new');
  });
}
