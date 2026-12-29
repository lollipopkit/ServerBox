import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/data/model/server/block_device.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/virt/virt.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/server/detail/detail_parts.dart';
import 'package:server_box/view/page/server/detail/metric_model.dart';

/// Localized table headers are longer than the all-caps English labels they
/// replace. Each one must fit in its column at the narrow layouts the tables
/// are shown in, not just in English.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpTable(
    WidgetTester tester,
    Locale locale,
    Widget child, {
    required double width,
  }) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates: const [...app_locale.appLocalizationsDelegates],
        supportedLocales: AppLocalizations.supportedLocales,
        home: MediaQuery(
          data: MediaQueryData(size: Size(width, 800)),
          child: Builder(
            builder: (context) {
              app_locale.l10n = AppLocalizations.of(context)!;
              context.setLibL10n();
              return Scaffold(
                body: SingleChildScrollView(child: child),
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();
  }

  void expectNotClipped(WidgetTester tester, String text, String reason) {
    final finder = find.text(text);
    expect(finder, findsOneWidget, reason: '$reason: "$text"');
    final paragraph = tester.renderObject<RenderParagraph>(finder);
    expect(
      paragraph.didExceedMaxLines,
      isFalse,
      reason:
          '$reason: "$text" is ellipsized '
          '(box=${tester.getSize(finder)}, '
          'intrinsic=${paragraph.getMaxIntrinsicWidth(double.infinity)})',
    );
  }

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('detail table headers fit in ${locale.languageCode}', (
      tester,
    ) async {
      final localeName = '${locale.languageCode}_${locale.countryCode}';

      // Process table: 328px inner width (360px card minus 16px padding).
      await pumpTable(
        tester,
        locale,
        Padding(
          padding: const EdgeInsets.all(16),
          child: DetailTopProcsTable(
            procs: const [
              TopProcessEntry(
                pid: 41822,
                command: 'python3 -m vllm.entrypoints',
                cpuPercent: 412.0,
                memPercent: 28.4,
              ),
            ],
            standalone: true,
          ),
        ),
        width: 360,
      );
      expectNotClipped(tester, libL10n.cmd, '$localeName process');
      expectNotClipped(tester, libL10n.memory, '$localeName process');

      // Network header at the 360px breakpoint where LINK is shown.
      await pumpTable(
        tester,
        locale,
        const SizedBox(width: 360, child: DetailNetTableHeader()),
        width: 360,
      );
      expectNotClipped(tester, app_locale.l10n.interface, '$localeName net');
      expectNotClipped(tester, app_locale.l10n.link, '$localeName net');
      expectNotClipped(tester, 'RX / TX', '$localeName net');
      expectNotClipped(tester, libL10n.total, '$localeName net');

      // Block devices table at the exact 360px showModel breakpoint.
      await pumpTable(
        tester,
        locale,
        SizedBox(
          width: 392,
          child: DetailBlockDevicesTable(
            devices: const [
              BlockDevice(
                name: 'nvme0n1',
                kind: 'disk',
                model: 'Amazon Elastic Block Store',
                size: 60 << 30,
                tran: 'nvme',
              ),
            ],
            onTap: () {},
          ),
        ),
        width: 392,
      );
      expectNotClipped(tester, app_locale.l10n.drive, '$localeName block');
      expectNotClipped(
        tester,
        app_locale.l10n.virtHwModel,
        '$localeName block',
      );
      expectNotClipped(tester, libL10n.size, '$localeName block');
      expectNotClipped(tester, app_locale.l10n.virtHwBus, '$localeName block');

      // Resource breakdown table in a narrow hero card.
      await pumpTable(
        tester,
        locale,
        SizedBox(
          width: 320,
          child: DetailHeroResourceTable(
            metrics: [
              DetailMetric(
                kind: ServerMetricKind.mem,
                label: 'mem',
                icon: Icons.memory,
                value: '53.1%',
                note: '',
                bigNote: '',
                series: const [],
                format: (v) => '${v.toStringAsFixed(1)}%',
              ),
            ],
            selected: ServerMetricKind.mem,
            onSelect: (_) {},
          ),
        ),
        width: 320,
      );
      expectNotClipped(tester, app_locale.l10n.metric, '$localeName resource');
      expectNotClipped(tester, app_locale.l10n.detail, '$localeName resource');
      expectNotClipped(tester, libL10n.value, '$localeName resource');

      // Guest table at the 380px inner breakpoint where MEMORY is shown.
      await pumpTable(
        tester,
        locale,
        SizedBox(
          width: 412,
          child: DetailPveGuestsTable(
            guests: const [
              VirtGuest(
                id: 'qemu/100',
                name: 'vm',
                kind: VirtGuestKind.qemu,
                state: VirtGuestState.running,
              ),
            ],
            statsOf: (_) => null,
          ),
        ),
        width: 412,
      );
      expectNotClipped(tester, app_locale.l10n.guest, '$localeName guest');
      expectNotClipped(tester, libL10n.type, '$localeName guest');
      expectNotClipped(tester, libL10n.memory, '$localeName guest');
      expectNotClipped(tester, app_locale.l10n.status, '$localeName guest');
    });
  }
}
