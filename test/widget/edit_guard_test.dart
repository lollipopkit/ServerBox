/// The editors beside a list: what is typed in one is asked about before another
/// record, or another page, takes its place.
library;

import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/bmc/bmc_credential.dart';
import 'package:server_box/data/model/bmc/bmc_target.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/port_forward.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/bmc/common.dart';
import 'package:server_box/view/page/bmc/credential/list.dart';
import 'package:server_box/view/page/bmc/edit.dart';
import 'package:server_box/view/page/port_forward.dart';
import 'package:server_box/view/page/private_key/list.dart';
import 'package:server_box/view/page/route/credentials_page.dart';
import 'package:server_box/view/page/route/nodes_page.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/page/server/edit/edit.dart';
import 'package:server_box/view/page/setting/entry.dart';
import 'package:server_box/view/page/tailscale/list.dart';

import '../helpers/route_fixture.dart';
import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

void main() {
  setUpAll(initRustLibForTest);
  setUp(openTestDb);
  tearDown(closeTestDb);

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// [page] pushed over a page saying `below`, wide enough for its pane.
  Future<NavigatorState> open(WidgetTester tester, Widget page) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 900);
    addTearDown(tester.view.reset);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          navigatorKey: navigator,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return const Scaffold(body: Text('below'));
            },
          ),
        ),
      ),
    );
    unawaited(navigator.currentState!.push(AppPageRoute<void>(builder: (_) => Scaffold(body: page))));
    await frames(tester);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    return navigator.currentState!;
  }

  final asks = find.text;
  Finder field(String text) => find.widgetWithText(TextField, text);

  Future<void> answer(WidgetTester tester, String text) async {
    expect(asks(app_locale.l10n.discardUnsaved), findsOneWidget);
    await tester.tap(find.text(text));
    await frames(tester);
    expect(asks(app_locale.l10n.discardUnsaved), findsNothing);
  }

  final pages = <String, (Widget, void Function(), List<String>)>{
    'private keys': (
      const PrivateKeysListPage(),
      () {
        for (final name in ['alpha', 'beta']) {
          Stores.key.put(PrivateKeyInfo(id: name, name: name, key: 'k-$name'));
        }
      },
      ['alpha', 'beta'],
    ),
    'BMC accounts': (
      const BmcCredentialsListPage(),
      () {
        for (final name in ['alpha', 'beta']) {
          Stores.bmcCredential.put(BmcCredential(id: name, name: name, user: 'u-$name', pwd: 'p'));
        }
      },
      ['alpha', 'beta'],
    ),
    'Tailscale accounts': (
      const TailscaleAccountsListPage(),
      () {
        for (final name in ['alpha', 'beta']) {
          Stores.tailscaleAccount.put(TailscaleAccount(id: name, name: name));
        }
      },
      ['alpha', 'beta'],
    ),
    'shared credentials': (
      const SharedCredentialsPage(),
      () {
        for (final name in ['alpha', 'beta']) {
          Stores.credential.put(SshCredential(id: name, name: name, user: 'u-$name'));
        }
      },
      ['alpha', 'beta'],
    ),
    'shared nodes': (
      const SharedNodesPage(),
      () {
        for (final name in ['alpha', 'beta']) {
          Stores.node.put(CommandNode(id: name, name: name, command: 'run $name'));
        }
      },
      ['alpha', 'beta'],
    ),
  };

  for (final MapEntry(key: what, value: (page, seed, names)) in pages.entries) {
    testWidgets('$what: an edit is asked about before it goes', (tester) async {
      seed();
      final navigator = await open(tester, page);
      final [first, second] = names;
      await tester.tap(find.text(first).first);
      await frames(tester);
      expect(field(first), findsOneWidget);

      // Nothing typed: nothing asked.
      await tester.tap(find.text(second).first);
      await frames(tester);
      expect(asks(app_locale.l10n.discardUnsaved), findsNothing);
      expect(field(second), findsOneWidget);

      await tester.enterText(field(second), 'renamed');
      await tester.pump();
      await tester.tap(find.text(first).first);
      await frames(tester);
      await answer(tester, libL10n.cancel);
      expect(field('renamed'), findsOneWidget);

      // Nor does the page go with it.
      unawaited(navigator.maybePop());
      await frames(tester);
      await answer(tester, libL10n.cancel);
      expect(field('renamed'), findsOneWidget);

      await tester.tap(find.text(first).first);
      await frames(tester);
      await answer(tester, libL10n.ok);
      expect(field(first), findsOneWidget);
      unawaited(navigator.maybePop());
      await frames(tester);
      expect(find.text('below'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('picking the kind of a new one is no edit', (tester) async {
    pages['shared credentials']!.$2();
    await open(tester, const SharedCredentialsPage());
    await tester.tap(find.byTooltip(libL10n.add).first);
    await frames(tester);
    await tester.tap(find.text(credentialKindLabel(CredentialKind.proxy)).last);
    await frames(tester);
    await tester.tap(find.text(credentialKindLabel(CredentialKind.ssh)).last);
    await frames(tester);
    await tester.tap(find.text('alpha').first);
    await frames(tester);
    expect(asks(app_locale.l10n.discardUnsaved), findsNothing);
    expect(field('alpha'), findsOneWidget);
  });

  testWidgets('port forwards: an edit is asked about before it goes', (
    tester,
  ) async {
    Stores.setting.portForwardBetaWarned.put(true);
    final spi = seedSshServer(
      id: 'pf-srv',
      name: 'pf-srv',
      host: '192.0.2.10',
      user: 'root',
    );
    Stores.portForward.put(
      const PortForwardConfig(
        id: 'pf-1',
        serverId: 'pf-srv',
        name: 'alpha',
        type: PortForwardType.local,
        localPort: 8080,
        remoteHost: '127.0.0.1',
        remotePort: 80,
      ),
    );
    Stores.portForward.put(
      const PortForwardConfig(
        id: 'pf-2',
        serverId: 'pf-srv',
        name: 'beta',
        type: PortForwardType.local,
        localPort: 8081,
        remoteHost: '127.0.0.1',
        remotePort: 81,
      ),
    );

    final navigator = await open(
      tester,
      PortForwardPage(args: SpiRequiredArgs(spi)),
    );
    await tester.tap(find.text('alpha').first);
    await frames(tester);
    expect(field('alpha'), findsOneWidget);

    await tester.enterText(field('alpha'), 'renamed');
    await tester.pump();
    await tester.tap(find.text('beta').first);
    await frames(tester);
    await answer(tester, libL10n.cancel);
    expect(field('renamed'), findsOneWidget);

    await tester.tap(find.text('beta').first);
    await frames(tester);
    await answer(tester, libL10n.ok);
    expect(field('beta'), findsOneWidget);
    unawaited(navigator.maybePop());
    await frames(tester);
    expect(find.text('below'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SettingsPage asks before leaving a dirty inline editor via tab or menu', (
    tester,
  ) async {
    Stores.key.put(PrivateKeyInfo(id: 'k1', name: 'alpha', key: 'k-alpha'));
    await open(tester, const SettingsPage());

    // Open Credentials -> Private Keys tab.
    await tester.tap(find.text(app_locale.l10n.settingsCredentials).first);
    await frames(tester);
    await tester.tap(find.text(app_locale.l10n.privateKey).first);
    await frames(tester);
    expect(field('alpha'), findsOneWidget);

    await tester.enterText(field('alpha'), 'dirty-key');
    await tester.pump();

    // Switching category in the settings sidebar must ask first.
    await tester.tap(find.text(libL10n.app).first);
    await frames(tester);
    await answer(tester, libL10n.cancel);
    expect(field('dirty-key'), findsOneWidget);

    // Switching sibling tab inside Credentials must also ask first.
    await tester.tap(find.text(app_locale.l10n.bmcAccounts).first);
    await frames(tester);
    await answer(tester, libL10n.cancel);
    expect(field('dirty-key'), findsOneWidget);

    // Confirming discard lets the switch proceed.
    await tester.tap(find.text(app_locale.l10n.bmcAccounts).first);
    await frames(tester);
    await answer(tester, libL10n.ok);
    await frames(tester);
    expect(field('dirty-key'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the entry shown first is chosen by a tap, and stays', (
    tester,
  ) async {
    pages['private keys']!.$2();
    await open(tester, const PrivateKeysListPage());
    // Searched for, so it is the first match and shown without being chosen.
    final search = find.byType(TextField).first;
    await tester.enterText(search, 'beta');
    await frames(tester);
    expect(field('beta'), findsNWidgets(2), reason: 'searched, and shown');
    // The search field's own text comes before the row's.
    await tester.tap(find.text('beta').at(1));
    await frames(tester);
    await tester.enterText(search, '');
    await frames(tester);
    expect(field('beta'), findsOneWidget);
    expect(field('alpha'), findsNothing);
  });

  for (final what in ['private keys', 'shared credentials', 'shared nodes']) {
    testWidgets(
      '$what: offstage draft survives wide->narrow->wide and guards narrow reopen',
      (tester) async {
        final (page, seed, names) = pages[what]!;
        seed();
        await open(tester, page);
        final [first, _] = names;

        await tester.tap(find.text(first).first);
        await frames(tester);
        expect(field(first), findsOneWidget);

        await tester.enterText(field(first), 'draft-$first');
        await tester.pump();

        // Shrink below AdaptivePanes.kSplitWidth (800): editor moves offstage.
        tester.view.physicalSize = const Size(AdaptivePanes.kSplitWidth - 1, 900);
        await frames(tester);
        expect(field('draft-$first'), findsNothing);

        // Tapping the same record in narrow mode asks before dropping the draft.
        await tester.tap(find.text(first).first);
        await frames(tester);
        await answer(tester, libL10n.cancel);

        // Widening back to AdaptivePanes.kSplitWidth restores the exact draft.
        tester.view.physicalSize = const Size(AdaptivePanes.kSplitWidth, 900);
        await frames(tester);
        expect(field('draft-$first'), findsOneWidget);

        // Shrink again, confirm discard on narrow tap: standalone editor opens clean.
        tester.view.physicalSize = const Size(AdaptivePanes.kSplitWidth - 1, 900);
        await frames(tester);
        await tester.tap(find.text(first).first);
        await frames(tester);
        await answer(tester, libL10n.ok);
        expect(field(first), findsOneWidget);
        expect(field('draft-$first'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  group('an editor that is a page of its own', () {
    Future<void> asksOnce(WidgetTester tester, Widget page, String typed) async {
      final navigator = await open(tester, page);
      // Filled in, and opened on a server that says nothing else: no edit.
      unawaited(navigator.maybePop());
      await frames(tester);
      expect(asks(app_locale.l10n.discardUnsaved), findsNothing);
      expect(find.text('below'), findsOneWidget);

      unawaited(navigator.push(AppPageRoute<void>(builder: (_) => page)));
      await frames(tester);
      await tester.enterText(field(typed), 'renamed');
      await tester.pump();
      unawaited(navigator.maybePop());
      await frames(tester);
      await answer(tester, libL10n.cancel);
      expect(field('renamed'), findsOneWidget);

      // Typed back, there is nothing to ask about.
      await tester.enterText(field('renamed'), typed);
      await tester.pump();
      unawaited(navigator.maybePop());
      await frames(tester);
      expect(find.text('below'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    testWidgets('a server', (tester) async {
      final spi = seedSshServer(
        id: 'srv',
        name: 'alpha',
        host: '192.0.2.10',
        user: 'root',
      );
      await asksOnce(
        tester,
        ServerEditPage(args: ServerEditArgs(spi)),
        'alpha',
      );
    });

    testWidgets('a BMC', (tester) async {
      await asksOnce(
        tester,
        const BmcTargetEditPage(
          args: BmcTargetEditArgs(
            target: BmcTarget(
              id: 'bmc',
              name: 'alpha',
              addr: 'https://192.0.2.20',
              credId: 'cred',
            ),
          ),
        ),
        'alpha',
      );
    });
  });
}
