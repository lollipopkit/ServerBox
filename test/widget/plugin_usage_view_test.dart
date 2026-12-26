import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/src/rust/api/plugin.dart';
import 'package:server_box/view/widget/plugin_diagnostics_sheet.dart';

void main() {
  testWidgets('what called a plugin is listed by the time it took', (
    tester,
  ) async {
    const usage = PluginUsage(
      loadedSecs: 60,
      peakMemory: 3 * 1024 * 1024,
      entries: [
        PluginEntryUsage(
          kind: PluginExportKind.ui,
          calls: 2,
          unanswered: 0,
          cpuUs: 4200,
          maxCpuUs: 4000,
          wallUs: 90000,
          maxWallUs: 80000,
        ),
        PluginEntryUsage(
          kind: PluginExportKind.probe,
          calls: 40,
          unanswered: 1,
          cpuUs: 1500000,
          maxCpuUs: 120000,
          wallUs: 1600000,
          maxWallUs: 130000,
        ),
      ],
      probes: [PluginProbeCadence(id: 'cpu', focusedSecs: 3, backgroundSecs: 10)],
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: PluginUsageView(usage: usage)),
        ),
      ),
    );

    final byTime = tester
        .widgetList<ListTile>(find.byType(ListTile))
        .map((t) => (t.title! as Text).data);
    expect(byTime, ['probe', 'ui', 'cpu']);
    expect(
      find.text(
        '${l10n.pluginDiagCalls}: 40 · ${l10n.pluginDiagErrors}: 1 · '
        '${l10n.pluginUsageLongest('120ms')}',
      ),
      findsOneWidget,
    );
    expect(find.text(l10n.pluginUsageEvery('10s', '3s')), findsOneWidget);
    expect(find.textContaining(usage.peakMemory.bytes2Str), findsOneWidget);
    // All of it together.
    expect(find.textContaining('${l10n.pluginUsageCpu}: 1.5s'), findsOneWidget);
  });
}
