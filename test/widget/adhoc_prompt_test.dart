import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/ssh/adhoc_prompt.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';

import '../helpers/test_db.dart';

void main() {
  setUp(openTestDb);
  tearDown(closeTestDb);

  testWidgets('a stored key is offered by its name', (tester) async {
    Stores.key.put(
      const PrivateKeyInfo(id: 'k7Gx2p', name: 'laptop', key: 'PEM'),
    );
    late BuildContext context;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (ctx) {
              app_locale.l10n = AppLocalizations.of(ctx)!;
              ctx.setLibL10n();
              context = ctx;
              return const Scaffold();
            },
          ),
        ),
      ),
    );
    final answer = promptAdHocSshCredential(
      user: 'root',
      host: 'example.com',
      port: 22,
      context: context,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    await tester.tap(find.text(app_locale.l10n.agentAuthMethod));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('k7Gx2p'), findsNothing);
    await tester.tap(find.text('laptop').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text(libL10n.ok));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect((await answer)?.keyId, 'k7Gx2p');
  });
}
