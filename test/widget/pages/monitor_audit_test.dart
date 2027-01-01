import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/monitor/monitor_overview.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/server/monitor_overview.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/monitor/audit.dart';
import 'package:server_box/view/page/monitor/common.dart';

class _FakeMonitorOverviewNotifier extends MonitorOverviewNotifier {
  _FakeMonitorOverviewNotifier({required this.onAudit});

  final Future<MonitorAuditPage> Function({
    int? before,
    String? kind,
    String? result,
  })
  onAudit;

  @override
  MonitorOverviewState build(String serverId) =>
      const MonitorOverviewState(features: {MonitorFeature.audit});

  @override
  Future<MonitorAuditPage> audit({
    int? before,
    String? kind,
    String? result,
  }) => onAudit(before: before, kind: kind, result: result);
}

MonitorBar _testBar() => (actions, {search, searchHint}) => MonitorPaneHeader(
  title: 'Audit',
  subtitle: '',
  actions: actions,
  search: search,
  searchHint: searchHint,
);

void main() {
  Future<void> pumpView(
    WidgetTester tester, {
    required Spi spi,
    required _FakeMonitorOverviewNotifier notifier,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          monitorOverviewProvider(spi.id).overrideWith(() => notifier),
        ],
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return MonitorAuditView(spi: spi, bar: _testBar());
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets(
    'surfaces inline pagination error alongside cached entries and clears it on retry',
    (tester) async {
      const spi = Spi(id: 's1', name: 'Alpha');
      var calls = 0;
      final notifier = _FakeMonitorOverviewNotifier(
        onAudit: ({before, kind, result}) async {
          calls++;
          if (calls == 1) {
            return MonitorAuditPage(
              entries: [
                MonitorAuditEntry(
                  id: 1,
                  at: DateTime(2026, 12, 31, 10, 0),
                  kind: 'exec',
                  action: 'run',
                  subject: 'uname -a',
                  result: 'ok',
                ),
              ],
              next: 1,
            );
          }
          if (calls == 2) {
            throw Exception('page 2 failed');
          }
          return MonitorAuditPage(
            entries: [
              MonitorAuditEntry(
                id: 2,
                at: DateTime(2026, 12, 31, 9, 55),
                kind: 'exec',
                action: 'run',
                subject: 'uptime',
                result: 'ok',
              ),
            ],
            next: null,
          );
        },
      );

      await pumpView(tester, spi: spi, notifier: notifier);

      expect(find.text('uname -a'), findsOneWidget);
      expect(find.text(app_locale.l10n.monitorLoadMore), findsOneWidget);

      // Pagination fails -> cached entry stays visible alongside inline error row.
      await tester.tap(find.text(app_locale.l10n.monitorLoadMore));
      await tester.pump();
      await tester.pump();

      expect(find.text('uname -a'), findsOneWidget);
      expect(find.textContaining('page 2 failed'), findsOneWidget);
      expect(find.text(app_locale.l10n.monitorLoadMore), findsOneWidget);

      // Retrying Load More succeeds -> new entry appears and stale error clears.
      await tester.tap(find.text(app_locale.l10n.monitorLoadMore));
      await tester.pump();
      await tester.pump();

      expect(find.text('uname -a'), findsOneWidget);
      expect(find.text('uptime'), findsOneWidget);
      expect(find.textContaining('page 2 failed'), findsNothing);
    },
  );
}
