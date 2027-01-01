import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/model/server/block_device.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/virt/virt.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/server/detail/detail_network.dart';
import 'package:server_box/view/page/server/detail/detail_storage.dart';
import 'package:server_box/view/page/server/detail/detail_tables.dart';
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
    double textScale = 1.0,
  }) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;

    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates: const [...appLocalizationsDelegates],
        supportedLocales: AppLocalizations.supportedLocales,
        home: MediaQuery(
          data: MediaQueryData(
            size: Size(width, 800),
            textScaler: TextScaler.linear(textScale),
          ),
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

  List<Rect> childGlobalBounds(RenderFlex flex) {
    final out = <Rect>[];
    var child = flex.firstChild;
    while (child != null) {
      final data = child.parentData! as FlexParentData;
      if (data.flex != null) {
        final topLeft = child.localToGlobal(Offset.zero);
        out.add(topLeft & child.size);
      }
      child = data.nextSibling;
    }
    return out;
  }

  for (final locale in AppLocalizations.supportedLocales) {
    final localeTag = locale.toLanguageTag();
    testWidgets('detail table headers fit in $localeTag', (
      tester,
    ) async {
      addTearDown(tester.view.reset);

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
      expectNotClipped(tester, 'PID', '$localeTag process');
      expectNotClipped(tester, libL10n.cmd, '$localeTag process');
      expectNotClipped(tester, 'CPU', '$localeTag process');
      expectNotClipped(tester, libL10n.memory, '$localeTag process');

      // Network header + rows (with and without linkType) at 360px (4 cols).
      await pumpTable(
        tester,
        locale,
        const SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DetailNetTableHeader(),
              DetailIfaceRow(
                name: 'eth0',
                subtitle: '10.0.0.2',
                linkType: '10G',
                speedIn: '12.3 MB/s',
                speedOut: '4.5 MB/s',
                sizeIn: '123 GB',
                sizeOut: '45 GB',
              ),
              DetailIfaceRow(
                name: 'wg0',
                linkType: null,
                speedIn: '1.2 MB/s',
                speedOut: '0.8 MB/s',
                sizeIn: '12 GB',
                sizeOut: '8 GB',
                showDivider: true,
              ),
            ],
          ),
        ),
        width: 360,
      );
      expectNotClipped(tester, app_locale.l10n.interface, '$localeTag net');
      expectNotClipped(tester, app_locale.l10n.link, '$localeTag net');
      expectNotClipped(tester, 'RX / TX', '$localeTag net');
      expectNotClipped(tester, libL10n.total, '$localeTag net');

      final headerRow = tester.renderObject<RenderFlex>(
        find.descendant(
          of: find.byType(DetailNetTableHeader),
          matching: find.byType(Row),
        ),
      );
      final dataRows = tester
          .renderObjectList<RenderFlex>(
            find.descendant(
              of: find.byType(DetailIfaceRow),
              matching: find.byType(Row),
            ),
          )
          .toList();
      final hCols = childGlobalBounds(headerRow);
      expect(hCols.length, 4, reason: '$localeTag net header cols');
      for (final (rowIdx, dataRow) in dataRows.indexed) {
        final dCols = childGlobalBounds(dataRow);
        expect(dCols.length, 4, reason: '$localeTag net row $rowIdx cols');
        for (var i = 0; i < hCols.length; i++) {
          expect(
            hCols[i].left,
            closeTo(dCols[i].left, 0.5),
            reason: '$localeTag net row $rowIdx col $i left mismatch',
          );
          expect(
            hCols[i].width,
            closeTo(dCols[i].width, 0.5),
            reason: '$localeTag net row $rowIdx col $i width mismatch',
          );
        }
      }

      // Network header + row below 360px breakpoint (3 cols, LINK hidden).
      await pumpTable(
        tester,
        locale,
        const SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DetailNetTableHeader(),
              DetailIfaceRow(
                name: 'eth0',
                linkType: '10G',
                speedIn: '12.3 MB/s',
                speedOut: '4.5 MB/s',
                sizeIn: '123 GB',
                sizeOut: '45 GB',
              ),
            ],
          ),
        ),
        width: 320,
      );
      final narrowHCols = childGlobalBounds(
        tester.renderObject<RenderFlex>(
          find.descendant(
            of: find.byType(DetailNetTableHeader),
            matching: find.byType(Row),
          ),
        ),
      );
      final narrowDCols = childGlobalBounds(
        tester.renderObject<RenderFlex>(
          find.descendant(
            of: find.byType(DetailIfaceRow),
            matching: find.byType(Row),
          ),
        ),
      );
      expect(narrowHCols.length, 3, reason: '$localeTag narrow net header');
      expect(narrowDCols.length, 3, reason: '$localeTag narrow net row');
      for (var i = 0; i < narrowHCols.length; i++) {
        expect(narrowHCols[i].left, closeTo(narrowDCols[i].left, 0.5));
        expect(narrowHCols[i].width, closeTo(narrowDCols[i].width, 0.5));
      }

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
      expectNotClipped(tester, app_locale.l10n.drive, '$localeTag block');
      expectNotClipped(
        tester,
        app_locale.l10n.virtHwModel,
        '$localeTag block',
      );
      expectNotClipped(tester, libL10n.size, '$localeTag block');
      expectNotClipped(tester, app_locale.l10n.virtHwBus, '$localeTag block');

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
      expectNotClipped(tester, app_locale.l10n.metric, '$localeTag resource');
      expectNotClipped(tester, app_locale.l10n.detail, '$localeTag resource');
      expectNotClipped(tester, libL10n.value, '$localeTag resource');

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
      expectNotClipped(tester, 'ID', '$localeTag guest');
      expectNotClipped(tester, app_locale.l10n.guest, '$localeTag guest');
      expectNotClipped(tester, libL10n.type, '$localeTag guest');
      expectNotClipped(tester, 'CPU', '$localeTag guest');
      expectNotClipped(tester, libL10n.memory, '$localeTag guest');
      expectNotClipped(tester, app_locale.l10n.status, '$localeTag guest');
    });
  }

  testWidgets(
    'DetailTopProcsTable stays overflow-free and preserves command column at 294px and 2.0x textScale',
    (tester) async {
      addTearDown(tester.view.reset);

      for (final locale in const [Locale('nl'), Locale('de'), Locale('fa')]) {
        await pumpTable(
          tester,
          locale,
          SizedBox(
            width: 294,
            child: DetailTopProcsTable(
              procs: const [
                TopProcessEntry(
                  pid: 4182299,
                  command: 'python3 -m vllm.entrypoints',
                  cpuPercent: 412.0,
                  memPercent: 28.4,
                ),
              ],
              standalone: true,
            ),
          ),
          width: 294,
          textScale: 2.0,
        );
        expect(tester.takeException(), isNull, reason: '${locale.languageCode} overflow');
        final cmdBox = tester.getSize(find.text('python3 -m vllm.entrypoints'));
        expect(
          cmdBox.width,
          greaterThanOrEqualTo(72.0),
          reason: '${locale.languageCode} command column starved',
        );
      }
    },
  );

  testWidgets(
    'RTL (fa) network table aligns link badge to start and speed/total to end',
    (tester) async {
      addTearDown(tester.view.reset);

      await pumpTable(
        tester,
        const Locale('fa'),
        const SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DetailNetTableHeader(),
              DetailIfaceRow(
                name: 'eth0',
                linkType: '10G',
                speedIn: '12.3 MB/s',
                speedOut: '4.5 MB/s',
                sizeIn: '123 GB',
                sizeOut: '45 GB',
              ),
            ],
          ),
        ),
        width: 360,
      );

      Rect paintedGlyphRect(String text) {
        final finder = find.text(text);
        final p = tester.renderObject<RenderParagraph>(finder);
        final boxes = p.getBoxesForSelection(
          TextSelection(baseOffset: 0, extentOffset: text.length),
        );
        expect(boxes, isNotEmpty, reason: 'No glyph box for "$text"');
        final origin = p.localToGlobal(Offset.zero);
        var rect = boxes.first.toRect().shift(origin);
        for (final b in boxes.skip(1)) {
          rect = rect.expandToInclude(b.toRect().shift(origin));
        }
        return rect;
      }

      final linkHeader = paintedGlyphRect(app_locale.l10n.link);
      final linkBadge = tester.getRect(find.text('10G'));
      // In RTL, start is the right edge; the badge container has 6px padding.
      expect(linkBadge.right, closeTo(linkHeader.right - 6, 1.5));

      final speedHeader = paintedGlyphRect('RX / TX');
      final speedCell = paintedGlyphRect('↓ 12.3 MB/s');
      expect(speedCell.left, closeTo(speedHeader.left, 1.5));

      final totalHeader = paintedGlyphRect(libL10n.total);
      final totalCell = paintedGlyphRect('↓ 123 GB');
      // In RTL, end is the left edge; TextAlign.end aligns with CrossAxisAlignment.end.
      expect(totalCell.left, closeTo(totalHeader.left, 1.5));
    },
  );
}
