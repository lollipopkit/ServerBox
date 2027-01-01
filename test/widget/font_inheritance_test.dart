import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/setting/seq/srv_func_seq.dart';
import 'package:server_box/view/widget/chart/metric_chart.dart';

import '../helpers/test_db.dart';

const _fallback = ['Test CJK'];

Widget _app(Widget child) => MaterialApp(
  theme: ThemeData(fontFamily: 'Test UI', fontFamilyFallback: _fallback),
  locale: const Locale('zh'),
  localizationsDelegates: const [
    ...appLocalizationsDelegates,
  ],
  supportedLocales: AppLocalizations.supportedLocales,
  home: Builder(builder: (context) {
    context.setLibL10n();
    app_locale.l10n = AppLocalizations.of(context)!;
    return Scaffold(body: child);
  }),
);

void main() {
  setUp(() async {
    await openTestDb();
  });

  tearDown(() async {
    await getIt.reset();
    await closeTestDb();
  });

  testWidgets('server action labels inherit the tile typography', (tester) async {
    await tester.pumpWidget(_app(const ServerFuncBtnsOrderPage(embedded: true)));
    await tester.pumpAndSettle();
    final labels = find.byWidgetPredicate((widget) => widget is RichText &&
        widget.text.toPlainText().contains(libL10n.terminal));
    expect(labels, findsOneWidget);
    final style = tester.renderObject<RenderParagraph>(labels).text.style!;
    expect(style.fontFamily, 'Test UI');
    expect(style.fontFamilyFallback, _fallback);
  });

  testWidgets('chart tooltips retain the same fonts as their labels', (tester) async {
    await tester.pumpWidget(_app(MetricChart(MetricChartSpec(
      series: const [HistorySeries('温度', Colors.blue, [20, 21])],
      format: (value) => '$value°C',
    ))));
    await tester.pumpAndSettle();
    final plot = tester.widget<MetricChartPlot>(find.byType(MetricChartPlot));
    final tooltipStyle = plot.data.tooltipTextStyle;
    expect(tooltipStyle.fontFamily, 'Test UI');
    expect(tooltipStyle.fontFamilyFallback, _fallback);
    expect(tooltipStyle.fontSize, 11);
    expect(tooltipStyle.color, Colors.white);
    // The families come from the theme and the metrics do not: `bodyMedium`'s
    // line height (1.43) and tracking (0.25) are a 14pt body's, and a tooltip
    // is 11.
    expect(tooltipStyle.height, isNull);
    expect(tooltipStyle.letterSpacing, isNull);

    // Also verify the rendered tooltip widget on hover carries the same style.
    final rect = tester.getRect(find.byType(MetricChartPlot));
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.addPointer());
    await tester.sendEventToBinding(pointer.hover(rect.center));
    await tester.pump();
    final tip = find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText().contains('温度'),
    );
    expect(tip, findsOneWidget);
    final renderedStyle = tester.renderObject<RenderParagraph>(tip).text.style!;
    expect(renderedStyle.fontFamily, 'Test UI');
    expect(renderedStyle.fontFamilyFallback, _fallback);
  });

  testWidgets('Markdown prose and code retain the shared font fallback', (tester) async {
    await tester.pumpWidget(_app(const SimpleMarkdown(data: '正文\n\n```sh\n命令\n```')));
    await tester.pumpAndSettle();
    for (final text in ['正文', '命令']) {
      final rich = find.byWidgetPredicate((widget) => widget is RichText &&
          widget.text.toPlainText().contains(text));
      expect(rich, findsOneWidget);
      final style = tester.renderObject<RenderParagraph>(rich).text.style!;
      expect(style.fontFamilyFallback, _fallback);
    }
  });
}
