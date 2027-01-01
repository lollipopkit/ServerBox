/// The remote desktop page is two columns where there is room for two, and the
/// form is a page rather than a dialog in either layout.
///
/// Both were reported from a phone: the add form arrived as a modal with
/// Cupertino switches on iOS, and the list never had a second column at all.
/// Neither is visible in a `flutter test` that only checks the form's fields
/// exist — the first is *where* the form is and the second is *what widget*
/// draws a switch — so both are asserted here through the rendered tree.
library;

import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/utils/app_auth.dart';
import 'package:server_box/data/model/app/tab.dart';
import 'package:server_box/data/model/server/remote_desktop.dart';
import 'package:server_box/data/model/server/server_picker_sort.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/remote_desktop.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';
import 'package:server_box/generated/l10n/l10n_ru.dart';
import 'package:server_box/generated/l10n/l10n_zh.dart';
import 'package:server_box/view/page/remote_desktop/profile_edit.dart';
import 'package:server_box/view/page/remote_desktop/profiles.dart';
import 'package:server_box/view/page/remote_desktop/tab.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/widget/group_title.dart';

import '../helpers/route_fixture.dart';
import '../helpers/rust_lib_helper.dart';
import '../helpers/test_db.dart';

class _FixedRemoteDesktopSessions extends RemoteDesktopSessions {
  _FixedRemoteDesktopSessions(this.initial);

  final RemoteDesktopSessionsState initial;

  @override
  RemoteDesktopSessionsState build() => initial;

  @override
  Future<void> close(String id) async => state = state.remove(id);
}

class _NoConnectRemoteDesktopSessions extends RemoteDesktopSessions {
  @override
  RemoteDesktopSessionsState build() => const RemoteDesktopSessionsState();

  @override
  Future<void> close(String id) async => state = state.remove(id);

  @override
  String open(
    RemoteDesktopProfile profile, {
    String? sessionPassword,
    int width = 1280,
    int height = 720,
    int scaleFactor = 100,
  }) {
    state = state
        .put(RemoteDesktopSessionView(profile: profile))
        .select(profile.id);
    return profile.id;
  }
}

void main() {
  final en = AppLocalizationsEn();
  TestWidgetsFlutterBinding.ensureInitialized();
  // The profile editor's rules are `sbm_parser::desktop`, through FFI.
  setUpAll(initRustLibForTest);

  const sid = 'srv-rdp-1';
  late Spi spi;
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('server-box-rdp-');
    await openTestDb();
    spi = seedSshServer(
      id: sid,
      name: 'web',
      host: 'h',
      user: 'u',
      autoConnect: false,
    );
    Stores.remoteDesktop.put(
      const RemoteDesktopProfile(
        id: 'rdp-1',
        serverId: sid,
        name: 'Windows',
        protocol: RemoteDesktopProtocol.rdp,
        host: '127.0.0.1',
        port: 3389,
        username: 'administrator',
      ),
    );
  });

  tearDown(() async {
    await getIt.reset();
    await closeTestDb();
    await tempDir.delete(recursive: true);
  });

  /// Pumps the page at [width], so a split layout can be asked for by number
  /// rather than by device.
  Future<void> pumpPage(
    WidgetTester tester, {
    required double width,
    Widget? home,
    Locale locale = const Locale('en'),
    RemoteDesktopSessionsState? sessions,
    AppTab? homeTab,
  }) async {
    // The view, not `setSurfaceSize` — that changes layout without changing
    // what `MediaQuery` reports.
    tester.view.physicalSize = Size(width, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          if (homeTab != null)
            currentHomeTabProvider.overrideWithBuild((_, _) => homeTab),
          if (sessions != null)
            remoteDesktopSessionsProvider.overrideWith(
              () => _FixedRemoteDesktopSessions(sessions),
            ),
        ],
        child: MaterialApp(
          locale: locale,
          localizationsDelegates: const [
            ...appLocalizationsDelegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          builder: ResponsivePoints.builder,
          home:
              home ??
              RemoteDesktopProfilesPage(
                args: SpiRequiredArgs(Stores.server.fetch().single),
                onBack: () {},
              ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  testWidgets('the page title says the feature is in beta', (tester) async {
    await pumpPage(tester, width: 620);

    // Beside the title, not appended to it: the mark is the widget every other
    // beta feature carries, and it is *not* localized — the title reads
    // "Remote Desktop" in a locale whose word for it is elsewhere, and the
    // mark beside it still says Beta.
    expect(find.text('Beta'), findsOneWidget);
    final title = tester.getRect(find.text(en.remoteDesktop));
    final mark = tester.getRect(find.text('Beta'));
    expect(mark.left, greaterThan(title.right));
    expect(mark.center.dy, title.center.dy);
  });

  testWidgets('empty profiles and the editor use Chinese translations', (
    tester,
  ) async {
    final zh = AppLocalizationsZh();
    final previous = app_locale.l10n;
    app_locale.l10n = zh;
    addTearDown(() => app_locale.l10n = previous);
    for (final profile in Stores.remoteDesktop.forServer(sid)) {
      Stores.remoteDesktop.delete(profile);
    }
    await pumpPage(tester, width: 620, locale: const Locale('zh'));
    expect(find.text(zh.remoteDesktopNoProfiles), findsOneWidget);
    await tester.tap(find.text(zh.remoteDesktopAddProfile));
    await tester.pumpAndSettle();
    expect(find.text(zh.remoteDesktopAdd), findsOneWidget);
    expect(find.text(zh.remoteDesktopRoute), findsOneWidget);
    expect(find.text(zh.remoteDesktopDomain), findsOneWidget);
    expect(find.text(en.remoteDesktopRoute), findsNothing);
  });

  testWidgets(
    'the remote desktop rail opens server profiles without a session',
    (tester) async {
      await pumpPage(tester, width: 834, home: const RemoteDesktopTabPage());

      expect(find.byKey(ValueKey('server:$sid')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile:rdp-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('rd:hub:profile:rdp-1')), findsOneWidget);
      expect(find.text(libL10n.running.toUpperCase()), findsNothing);

      await tester.tap(find.byKey(ValueKey('server:$sid')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(RemoteDesktopProfilesPage), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(RemoteDesktopProfilesPage),
          matching: find.text('Windows'),
        ),
        findsOneWidget,
      );
      expect(find.byKey(ValueKey('server:$sid')), findsOneWidget);

      await tester.tap(find.widgetWithText(Btn, libL10n.edit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(RemoteDesktopProfileEditPage), findsOneWidget);
      expect(find.byKey(ValueKey('server:$sid')), findsOneWidget);
    },
  );

  testWidgets('unsaved edits are asked about before the rail replaces them', (
    tester,
  ) async {
    seedSshServer(id: 'other', name: 'other', host: 'h2', user: 'u');
    await pumpPage(tester, width: 834, home: const RemoteDesktopTabPage());
    Future<void> tap(Finder what) async {
      await tester.tap(what);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await tap(find.byKey(ValueKey('server:$sid')));
    await tap(find.widgetWithText(Btn, libL10n.edit));
    // Nothing typed: nothing asked.
    await tap(find.byKey(const ValueKey('server:other')));
    expect(find.text(en.discardUnsaved), findsNothing);
    expect(find.byType(RemoteDesktopProfileEditPage), findsNothing);

    await tap(find.byKey(ValueKey('server:$sid')));
    await tap(find.widgetWithText(Btn, libL10n.edit));
    await tester.enterText(
      find.widgetWithText(TextField, 'administrator'),
      'someone',
    );
    await tester.pump();
    await tap(find.byKey(const ValueKey('server:other')));
    expect(find.text(en.discardUnsaved), findsOneWidget);
    await tap(find.text(libL10n.cancel));
    expect(find.widgetWithText(TextField, 'someone'), findsOneWidget);

    await tap(find.byIcon(Icons.arrow_back));
    expect(find.text(en.discardUnsaved), findsOneWidget);
    await tap(find.text(libL10n.ok));
    // The sheet leaves first, and the editor after it.
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(RemoteDesktopProfileEditPage), findsNothing);
    expect(
      Stores.remoteDesktop.forServer(sid).single.username,
      'administrator',
    );
  });

  testWidgets('a server asked for from its detail page is the one shown', (
    tester,
  ) async {
    // The function row asks the tab rather than pushing a page of its own,
    // which had nothing to go back to.
    await pumpPage(tester, width: 834, home: const RemoteDesktopTabPage());
    expect(find.byType(RemoteDesktopProfilesPage), findsNothing);

    ProviderScope.containerOf(
      tester.element(find.byType(RemoteDesktopTabPage)),
    ).read(remoteDesktopServerRequestProvider.notifier).go(sid);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(RemoteDesktopProfilesPage), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(RemoteDesktopProfilesPage),
        matching: find.text('Windows'),
      ),
      findsOneWidget,
    );
    expect(
      ProviderScope.containerOf(
        tester.element(find.byType(RemoteDesktopTabPage)),
      ).read(remoteDesktopServerRequestProvider),
      isNull,
    );
  });

  testWidgets('the rail puts open sessions in a running group', (tester) async {
    final profile = Stores.remoteDesktop.forServer(sid).single;
    final session = RemoteDesktopSessionView(profile: profile);
    await pumpPage(
      tester,
      width: 834,
      home: const RemoteDesktopTabPage(),
      sessions: RemoteDesktopSessionsState(sessions: {session.id: session}),
    );

    expect(find.text(libL10n.running.toUpperCase()), findsOneWidget);
    final railSession = find.byKey(ValueKey(session.id));
    expect(railSession, findsOneWidget);
    expect(
      tester.getTopLeft(find.text(libL10n.running.toUpperCase())).dy,
      lessThan(tester.getTopLeft(railSession).dy),
    );
  });

  testWidgets('a certificate that arrived while the page was away is asked about', (
    tester,
  ) async {
    final profile = Stores.remoteDesktop.forServer(sid).single;
    await pumpPage(
      tester,
      width: 834,
      home: const RemoteDesktopTabPage(),
      sessions: RemoteDesktopSessionsState(
        sessions: {
          profile.id: RemoteDesktopSessionView(
            profile: profile,
            certificate: const RemoteDesktopCertificatePrompt(
              sha256: 'ab12',
              subject: 'CN=web',
              issuer: 'CN=web',
              validFrom: '2026-01-01',
              validTo: '2027-01-01',
            ),
          ),
        },
        activeId: profile.id,
      ),
    );
    expect(find.text(en.remoteDesktopTrustCertificate), findsOneWidget);
    expect(find.textContaining('ab12'), findsOneWidget);

    // Refusing it closes the session, as when it arrives with the page open.
    await tester.tap(find.text(libL10n.cancel));
    await tester.pumpAndSettle();
    expect(
      ProviderScope.containerOf(
        tester.element(find.byType(RemoteDesktopTabPage)),
      ).read(remoteDesktopSessionsProvider).sessions,
      isEmpty,
    );
  });

  testWidgets('a certificate is not asked about over another tab', (tester) async {
    final profile = Stores.remoteDesktop.forServer(sid).single;
    await pumpPage(
      tester,
      width: 834,
      home: const RemoteDesktopTabPage(),
      homeTab: AppTab.server,
      sessions: RemoteDesktopSessionsState(
        sessions: {
          profile.id: RemoteDesktopSessionView(
            profile: profile,
            certificate: const RemoteDesktopCertificatePrompt(
              sha256: 'ab12',
              subject: 'CN=web',
              issuer: 'CN=web',
              validFrom: '2026-01-01',
              validTo: '2027-01-01',
            ),
          ),
        },
        activeId: profile.id,
      ),
    );
    expect(find.text(en.remoteDesktopTrustCertificate), findsNothing);

    ProviderScope.containerOf(tester.element(find.byType(RemoteDesktopTabPage)))
        .read(currentHomeTabProvider.notifier)
        .update(AppTab.remoteDesktop);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text(en.remoteDesktopTrustCertificate), findsOneWidget);
  });

  testWidgets(
    'a second session waiting on the same certificate still prompts after the first closes',
    (tester) async {
      final first = Stores.remoteDesktop.forServer(sid).single;
      final second = RemoteDesktopProfile.defaults(
        id: 'rdp-2',
        serverId: sid,
        name: 'Windows 2',
        protocol: RemoteDesktopProtocol.rdp,
      );
      const cert = RemoteDesktopCertificatePrompt(
        sha256: 'same-sha',
        subject: 'CN=web',
        issuer: 'CN=web',
        validFrom: '2026-01-01',
        validTo: '2027-01-01',
      );
      await pumpPage(
        tester,
        width: 834,
        home: const RemoteDesktopTabPage(),
        sessions: RemoteDesktopSessionsState(
          sessions: {
            first.id: RemoteDesktopSessionView(
              profile: first,
              certificate: cert,
            ),
            second.id: RemoteDesktopSessionView(
              profile: second,
              certificate: cert,
            ),
          },
          activeId: first.id,
        ),
      );
      expect(find.text(en.remoteDesktopTrustCertificate), findsOneWidget);

      // Refusing the first session closes it and activates the second, which
      // shares the same certificate hash and must still prompt.
      await tester.tap(find.text(libL10n.cancel));
      await tester.pumpAndSettle();
      expect(find.text(en.remoteDesktopTrustCertificate), findsOneWidget);
      expect(
        ProviderScope.containerOf(
          tester.element(find.byType(RemoteDesktopTabPage)),
        ).read(remoteDesktopSessionsProvider).activeId,
        second.id,
      );
    },
  );

  testWidgets('closing the active session keeps the server editor open', (
    tester,
  ) async {
    final profile = Stores.remoteDesktop.forServer(sid).single;
    final other = profile.copyWith(id: 'rdp-2', name: 'Other');
    final sessions = RemoteDesktopSessionsState(
      sessions: {
        profile.id: RemoteDesktopSessionView(profile: profile),
        other.id: RemoteDesktopSessionView(profile: other),
      },
      activeId: profile.id,
    );
    await pumpPage(
      tester,
      width: 834,
      home: const RemoteDesktopTabPage(),
      sessions: sessions,
    );
    await tester.tap(find.text('web'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(Btn, libL10n.edit));
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(RemoteDesktopTabPage)),
    );
    container
        .read(remoteDesktopSessionsProvider.notifier)
        .close(profile.id);
    await tester.pumpAndSettle();

    expect(container.read(remoteDesktopSessionsProvider).activeId, other.id);
    expect(find.byType(RemoteDesktopProfileEditPage), findsOneWidget);
  });

  testWidgets('switching servers slides the right pane', (tester) async {
    seedSshServer(
      id: 'srv-other',
      name: 'other',
      host: 'other',
      autoConnect: false,
    );
    await pumpPage(tester, width: 834, home: const RemoteDesktopTabPage());

    await tester.tap(find.text('web'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('other'));
    await tester.pump();
    expect(find.byType(RemoteDesktopProfilesPage), findsNWidgets(2));
    final incoming = find.widgetWithText(CustomAppBar, 'other');
    final startingX = tester.getTopLeft(incoming).dx;

    await tester.pumpAndSettle();
    expect(find.byType(RemoteDesktopProfilesPage), findsOneWidget);
    expect(tester.getTopLeft(incoming).dx, lessThan(startingX));
  });

  testWidgets('adding a profile slides the editor in the right pane', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await pumpPage(tester, width: 834, home: const RemoteDesktopTabPage());
      await tester.tap(find.text('web'));
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(
          of: find.byType(RemoteDesktopProfilesPage),
          matching: find.byTooltip(libL10n.add),
        ),
      );
      await tester.pump();
      final editor = find.byType(RemoteDesktopProfileEditPage);
      expect(editor, findsOneWidget);
      final startingX = tester.getTopLeft(editor).dx;

      await tester.pumpAndSettle();
      final restingX = tester.getTopLeft(editor).dx;
      expect(restingX, lessThan(startingX));
      await tester.tap(find.byTooltip(const DefaultMaterialLocalizations().backButtonTooltip));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getTopLeft(editor).dx, greaterThan(restingX));
      await tester.pumpAndSettle();
      expect(editor, findsNothing);
      expect(
        find.descendant(
          of: find.byType(RemoteDesktopProfilesPage),
          matching: find.text('Windows'),
        ),
        findsOneWidget,
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
    'a narrow remote desktop tab shows the desktop hub when profiles exist and server picker when none exist',
    (tester) async {
      await pumpPage(tester, width: 500, home: const RemoteDesktopTabPage());

      // Flattened hub shows configured desktop card directly on narrow screens.
      expect(find.byType(SideBarTile), findsNothing);
      expect(find.byKey(const ValueKey('rd:hub:profile:rdp-1')), findsOneWidget);

      // Removing all profiles falls back to the server picker cards with sort.
      Stores.remoteDesktop.clearServer(sid);
      await pumpPage(tester, width: 500, home: const RemoteDesktopTabPage());
      expect(find.byType(CardTile), findsOneWidget);
      expect(find.byTooltip(libL10n.sort), findsOneWidget);
      await tester.tap(find.byType(CardTile));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(RemoteDesktopProfilesPage), findsOneWidget);
    },
  );

  testWidgets('the rail sorts servers and groups them by tag', (tester) async {
    seedSshServer(
      id: 'srv-lower',
      name: 'aardvark',
      host: 'lower',
      tags: ['prod'],
      autoConnect: false,
    );
    seedSshServer(
      id: 'srv-alpha',
      name: 'Alpha',
      host: 'alpha',
      tags: ['prod'],
      autoConnect: false,
    );
    seedSshServer(
      id: 'srv-beta',
      name: 'Beta',
      host: 'beta',
      tags: ['prod'],
      autoConnect: false,
    );
    await pumpPage(tester, width: 834, home: const RemoteDesktopTabPage());
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.text('Beta'), findsOneWidget);
    expect(find.text('PROD'), findsOneWidget);
    expect(find.text(libL10n.servers.toUpperCase()), findsNothing);

    await tester.tap(find.byTooltip(libL10n.sort));
    await tester.pumpAndSettle();
    expect(find.byType(SheetChoiceTile), findsNWidgets(5));
    expect(find.text(libL10n.sequence), findsOneWidget);
    expect(find.byType(SwitchListTile), findsNothing);
    await tester.tap(find.text('${libL10n.sortByName} (Z-A)'));
    await tester.pumpAndSettle();

    expect(
      Stores.setting.remoteDesktopSortBy.fetch(),
      ServerPickerSortField.name,
    );
    expect(Stores.setting.remoteDesktopSortAsc.fetch(), isFalse);
    expect(find.text('PROD'), findsOneWidget);
    expect(find.text('Alpha'), findsOneWidget);
    expect(find.text('Beta'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Beta')).dy,
      lessThan(tester.getTopLeft(find.text('Alpha')).dy),
    );
    expect(
      tester.getTopLeft(find.text('Alpha')).dy,
      lessThan(tester.getTopLeft(find.text('aardvark')).dy),
    );
  });

  testWidgets('a narrow window keeps the list and opens the editor over it', (
    tester,
  ) async {
    await pumpPage(tester, width: 320);

    expect(find.byType(SideBarTile), findsNothing);
    expect(find.byType(CardTile), findsOneWidget);

    expect(find.byTooltip(en.connect), findsOneWidget);
    expect(find.byTooltip(libL10n.edit), findsOneWidget);

    await tester.tap(find.byTooltip(libL10n.edit));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(RemoteDesktopProfileEditPage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('profile cards show connect and edit within a capped list', (
    tester,
  ) async {
    await pumpPage(
      tester,
      width: 1200,
      home: RemoteDesktopProfilesPage(
        args: SpiRequiredArgs(spi),
        onBack: () {},
      ),
    );

    expect(find.widgetWithText(Btn, en.connect), findsOneWidget);
    expect(find.widgetWithText(Btn, libL10n.edit), findsOneWidget);
    expect(tester.getSize(find.byType(CardTile)).width, lessThanOrEqualTo(620));

    await tester.tap(find.widgetWithText(Btn, en.connect));
    await tester.pumpAndSettle();
    expect(find.text('RDP ${libL10n.pwd}'), findsOneWidget);
    expect(find.byType(RemoteDesktopProfileEditPage), findsNothing);
  });

  testWidgets('the form uses server editor sections and Material switches', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await pumpPage(tester, width: 1200);
      await tester.tap(find.widgetWithText(Btn, libL10n.edit));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final editor = find.byType(RemoteDesktopProfileEditPage);
      expect(find.byType(GroupTitle), findsNWidgets(3));
      expect(
        find.descendant(of: editor, matching: find.byType(CardX)),
        findsNWidgets(4),
      );
      expect(find.byType(SegmentedTabs<RemoteDesktopProtocol>), findsOneWidget);
      expect(find.byType(SegmentedButton<RemoteDesktopProtocol>), findsNothing);
      expect(find.byType(SwitchX), findsOneWidget);
      expect(find.byType(PageColumns), findsNothing);
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.widgetWithText(FilledButton, libL10n.save), findsOneWidget);
      expect(find.widgetWithText(TextButton, libL10n.test), findsOneWidget);

      // Switching to VNC adds the shared-session switch while keeping 4 grouped cards.
      await tester.tap(find.text('VNC'));
      await tester.pumpAndSettle();
      expect(find.byType(SwitchX), findsNWidgets(2));
      expect(
        find.descendant(of: editor, matching: find.byType(CardX)),
        findsNWidgets(4),
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('the fl_lib protocol selector updates the default port', (
    tester,
  ) async {
    await pumpPage(tester, width: 1200);
    await tester.tap(find.widgetWithText(Btn, libL10n.edit));
    await tester.pumpAndSettle();

    final port = find.byWidgetPredicate(
      (widget) => widget is Input && widget.label == libL10n.port,
    );
    expect(tester.widget<Input>(port).controller?.text, '3389');

    await tester.tap(find.text('VNC'));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<SegmentedTabs<RemoteDesktopProtocol>>(
            find.byType(SegmentedTabs<RemoteDesktopProtocol>),
          )
          .selected,
      RemoteDesktopProtocol.vnc,
    );
    expect(tester.widget<Input>(port).controller?.text, '5900');
    expect(find.text(en.remoteDesktopShareSession), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) => widget is Input && widget.label == libL10n.user,
      ),
      findsNothing,
    );
  });

  testWidgets('the form is not a dialog', (tester) async {
    await pumpPage(tester, width: 500);
    await tester.tap(find.widgetWithText(Btn, libL10n.edit));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(SheetScaffold), findsNothing);
    // The editor keeps Save in its own app bar.
    expect(
      find.descendant(
        of: find.byType(RemoteDesktopProfileEditPage),
        matching: find.widgetWithText(FilledButton, libL10n.save),
      ),
      findsOneWidget,
    );
  });

  testWidgets('connecting refuses a password that could not be sent', (
    tester,
  ) async {
    // A non-ASCII VNC password cannot be sent at all, so Test must reject it
    // before starting a session rather than failing later at authentication.
    Stores.remoteDesktop.put(
      const RemoteDesktopProfile(
        id: 'vnc-1',
        serverId: sid,
        name: 'Screen',
        protocol: RemoteDesktopProtocol.vnc,
        host: '127.0.0.1',
        port: 5900,
      ),
    );
    await pumpPage(tester, width: 1200);
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(CardTile, 'Screen'),
        matching: find.widgetWithText(Btn, libL10n.edit),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.enterText(
      find.byType(TextField).last,
      '密码密码',
    );
    await tester.tap(find.widgetWithText(TextButton, libL10n.test));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Still on the form, and no session was started for it — which is what the
    // refusal is for: the alternative is a session that opens and then fails at
    // authentication.
    expect(find.byType(RemoteDesktopProfileEditPage), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RemoteDesktopProfilesPage)),
    );
    expect(container.read(remoteDesktopSessionsProvider).sessions, isEmpty);
  });

  testWidgets('Test preserves unsaved edits through the password prompt', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          remoteDesktopSessionsProvider.overrideWith(
            _NoConnectRemoteDesktopSessions.new,
          ),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            ...appLocalizationsDelegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          builder: ResponsivePoints.builder,
          home: const RemoteDesktopTabPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('web'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(Btn, libL10n.edit));
    await tester.pumpAndSettle();
    final hostInput = find.byWidgetPredicate(
      (widget) => widget is Input && widget.label == libL10n.host,
    );
    await tester.enterText(
      find.descendant(of: hostInput, matching: find.byType(TextField)),
      '192.0.2.10',
    );
    await tester.tap(find.widgetWithText(TextButton, libL10n.test));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(SheetScaffold),
        matching: find.byType(TextField),
      ),
      'temporary-password',
    );
    await tester.tap(find.widgetWithText(TextButton, libL10n.ok));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(RemoteDesktopProfileEditPage), findsOneWidget);
    expect(tester.widget<Input>(hostInput).controller?.text, '192.0.2.10');
    expect(Stores.remoteDesktop.fetchOneRaw('rdp-1')?.host, '127.0.0.1');
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RemoteDesktopTabPage)),
    );
    expect(
      container.read(remoteDesktopSessionsProvider).active?.profile.host,
      '192.0.2.10',
    );
  });

  testWidgets(
    'non-empty password saves directly (preserving spaces) and clearing removes it',
    (tester) async {
      await pumpPage(
        tester,
        width: 834,
        home: RemoteDesktopProfilesPage(
          args: SpiRequiredArgs(spi),
          onBack: () {},
        ),
      );
      await tester.tap(find.widgetWithText(Btn, libL10n.edit));
      await tester.pumpAndSettle();

      final passwordInput = find.byWidgetPredicate(
        (widget) =>
            widget is Input && widget.label == en.remoteDesktopPassword,
      );
      expect(tester.widget<Input>(passwordInput).onReveal, isNull);

      await tester.enterText(
        find.descendant(of: passwordInput, matching: find.byType(TextField)),
        ' secret-123 ',
      );
      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();

      expect(
        Stores.remoteDesktop.fetchOneRaw('rdp-1')?.password,
        ' secret-123 ',
      );

      await tester.tap(find.widgetWithText(Btn, libL10n.edit));
      await tester.pumpAndSettle();
      expect(tester.widget<Input>(passwordInput).onReveal, AppAuth.confirm);

      await tester.enterText(
        find.descendant(of: passwordInput, matching: find.byType(TextField)),
        '',
      );
      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();

      expect(Stores.remoteDesktop.fetchOneRaw('rdp-1')?.password, isNull);
    },
  );

  testWidgets(
    'route summary shows only via server, filters out local servers, and clears cert trust on switch',
    (tester) async {
      seedSshServer(
        id: 'srv-other',
        name: 'bastion',
        host: '10.0.0.2',
        autoConnect: false,
      );
      seedLocalServer(
        id: 'srv-local',
        name: 'this-device',
        autoConnect: false,
      );
      Stores.remoteDesktop.put(
        const RemoteDesktopProfile(
          id: 'rdp-1',
          serverId: sid,
          name: 'Windows',
          protocol: RemoteDesktopProtocol.rdp,
          host: '127.0.0.1',
          port: 3389,
          username: 'administrator',
          trustedCertSha256: 'deadbeef',
        ),
      );
      await pumpPage(
        tester,
        width: 834,
        home: RemoteDesktopProfilesPage(
          args: SpiRequiredArgs(spi),
          onBack: () {},
        ),
      );
      await tester.tap(find.widgetWithText(Btn, libL10n.edit));
      await tester.pumpAndSettle();

      // Via server: GroupTitle right summary and server picker row are shown.
      expect(find.byKey(const ValueKey('rd:edit:tunnel')), findsOneWidget);
      expect(find.text('SSH · web → 127.0.0.1:3389'), findsOneWidget);
      expect(find.byKey(const ValueKey('rd:edit:server-select')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('rd:edit:server-select')));
      await tester.pumpAndSettle();
      // Local server cannot relay TCP and must be excluded from the picker.
      expect(find.text('this-device'), findsNothing);
      await tester.tap(find.text('bastion'));
      await tester.pumpAndSettle();

      expect(find.text('SSH · bastion → 127.0.0.1:3389'), findsOneWidget);

      // Clearing host in via-server mode falls back to 127.0.0.1 on save.
      final hostInput = find.byWidgetPredicate(
        (widget) => widget is Input && widget.label == libL10n.host,
      );
      await tester.enterText(
        find.descendant(of: hostInput, matching: find.byType(TextField)),
        '',
      );
      await tester.tap(find.widgetWithText(FilledButton, libL10n.save));
      await tester.pumpAndSettle();

      final saved = Stores.remoteDesktop.fetchOneRaw('rdp-1');
      expect(saved?.serverId, 'srv-other');
      expect(saved?.host, '127.0.0.1');
      expect(saved?.trustedCertSha256, isNull);
    },
  );

  testWidgets('deleted serverId hides transport badge and allows recovery', (
    tester,
  ) async {
    const staleProfile = RemoteDesktopProfile(
      id: 'rdp-stale',
      serverId: 'deleted-srv',
      name: 'Orphan',
      protocol: RemoteDesktopProtocol.rdp,
      host: '127.0.0.1',
      port: 3389,
      username: 'admin',
    );
    await pumpPage(
      tester,
      width: 834,
      home: RemoteDesktopProfileEditPage(
        args: RemoteDesktopProfileEditArgs(
          profile: staleProfile,
          onClose: () {},
        ),
      ),
    );

    expect(find.text('SSH'), findsNothing);
    expect(find.text('deleted-srv → 127.0.0.1:3389'), findsOneWidget);
    expect(find.text('deleted-srv'), findsOneWidget);

    await tester.tap(find.text(en.remoteDesktopDirect));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('rd:edit:tunnel')), findsNothing);
    expect(find.byKey(const ValueKey('rd:edit:server-select')), findsNothing);
  });

  testWidgets(
    'narrow layout with long server name, long locale, and large text scale does not overflow',
    (tester) async {
      final ru = AppLocalizationsRu();
      final previous = app_locale.l10n;
      app_locale.l10n = ru;
      addTearDown(() => app_locale.l10n = previous);

      final longSpi = seedSshServer(
        id: 'srv-long',
        name: 'production-eu-west-bastion-very-long-hostname-01',
        host: '10.0.0.9',
        autoConnect: false,
      );
      Stores.remoteDesktop.put(
        RemoteDesktopProfile(
          id: 'rdp-long',
          serverId: longSpi.id,
          name: 'Workstation',
          protocol: RemoteDesktopProtocol.rdp,
          host: '127.0.0.1',
          port: 3389,
          username: 'admin',
        ),
      );
      await pumpPage(
        tester,
        width: 320,
        locale: const Locale('ru'),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 1600),
            textScaler: TextScaler.linear(1.5),
          ),
          child: RemoteDesktopProfileEditPage(
            args: RemoteDesktopProfileEditArgs(
              profile: Stores.remoteDesktop.fetchOneRaw('rdp-long'),
              onClose: () {},
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('VNC'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.text(ru.remoteDesktopDirect));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'backing out of standalone editor pops left-to-right back to hub',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        await pumpPage(tester, width: 834, home: const RemoteDesktopTabPage());

        // Enter standalone Add editor from Hub: slides in right-to-left.
        await tester.tap(find.byTooltip(libL10n.add).first);
        await tester.pump();
        final editor = find.byType(RemoteDesktopProfileEditPage);
        expect(editor, findsOneWidget);
        final enterStartX = tester.getTopLeft(editor).dx;
        await tester.pumpAndSettle();
        final restingX = tester.getTopLeft(editor).dx;
        expect(restingX, lessThan(enterStartX));

        // Back to Hub: editor pops out left-to-right (dx increases).
        await tester.tap(
          find.byTooltip(const DefaultMaterialLocalizations().backButtonTooltip),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.getTopLeft(editor).dx, greaterThan(restingX));
        await tester.pumpAndSettle();
        expect(editor, findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'backing out of standalone editor pops left-to-right back to active session',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final profile = Stores.remoteDesktop.forServer(sid).single;
        final session = RemoteDesktopSessionView(profile: profile);
        await pumpPage(
          tester,
          width: 834,
          home: const RemoteDesktopTabPage(),
          sessions: RemoteDesktopSessionsState(
            sessions: {session.id: session},
            activeId: session.id,
          ),
        );
        await tester.tap(find.byTooltip(libL10n.add).first);
        await tester.pumpAndSettle();
        final editor = find.byType(RemoteDesktopProfileEditPage);
        final sessionRestingX = tester.getTopLeft(editor).dx;

        await tester.tap(
          find.byTooltip(const DefaultMaterialLocalizations().backButtonTooltip),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.getTopLeft(editor).dx, greaterThan(sessionRestingX));
        await tester.pumpAndSettle();
        expect(editor, findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
