import 'dart:ui' show Locale;

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:fl_lib/generated/l10n/lib_l10n_en.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:server_box/core/service/theme_host.dart';
import 'package:server_box/data/model/app/tray.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/status/conn.dart';
import 'package:server_box/data/model/server/status/cpu.dart';
import 'package:server_box/data/model/server/status/disk.dart';
import 'package:server_box/data/model/server/status/memory.dart';
import 'package:server_box/data/model/server/status/net_speed.dart';
import 'package:server_box/data/model/server/status/status_history.dart';
import 'package:server_box/data/model/server/status/temp.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/data/res/misc.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/tray.dart';

import '../helpers/test_db.dart';

/// What the tray shows, without the tray.
///
/// The rows are strings a native menu draws verbatim, so what is worth holding
/// is the text: which glyph a connection reads as, what stands in for a
/// measurement that has not arrived, and when the icon says something is wrong.
void main() {
  group('what a connection reads as', () {
    test('a machine that answered is a dot', () {
      expect(trayStateOf(ServerConn.connected), TrayLineState.ok);
      expect(trayStateOf(ServerConn.finished), TrayLineState.ok);
    });

    test('one on its way is neither up nor down', () {
      expect(trayStateOf(ServerConn.connecting), TrayLineState.working);
      expect(trayStateOf(ServerConn.loading), TrayLineState.working);
    });

    test('and a failure is told from never having tried', () {
      // Different glyphs, because they are different situations: one is a
      // machine that would not answer, the other is one nobody has asked.
      expect(trayStateOf(ServerConn.failed), TrayLineState.failed);
      expect(trayStateOf(ServerConn.disconnected), TrayLineState.offline);
    });
  });

  group('a row', () {
    test(
      'carries the id, and reads as one line where that is all there is',
      () {
        const row = TrayLine(
          id: 'srv-1',
          name: 'prod-web',
          state: TrayLineState.ok,
          readings: [
            TrayReading(TrayMetric.cpu, '12%'),
            TrayReading(TrayMetric.mem, '40%'),
          ],
        );

        expect(row.id, 'srv-1');
        expect(row.label, startsWith(TrayLineState.ok.glyph));
        expect(row.label, contains('prod-web'));
        expect(row.label, contains('CPU 12%'));
        expect(row.label, contains('MEM 40%'));
      },
    );

    test('and to a name alone when nothing was asked for', () {
      // Every reading turned off is a choice the settings allow: the dot still
      // says whether the machine is up.
      const row = TrayLine(id: 'a', name: 'nas', state: TrayLineState.offline);

      expect(row.label.trim(), '${TrayLineState.offline.glyph}  nas'.trim());
    });
  });

  group('what a row is built from', () {
    test('a metric the machine cannot answer is left out, not zeroed', () {
      // A machine with no temperature sensor is not a machine at 0 degrees.
      final readings = trayReadings(
        status: _emptyStatus(),
        metrics: TrayMetric.values,
      );

      expect(readings.map((r) => r.metric), isNot(contains(TrayMetric.temp)));
    });

    test('a chart is refused for a metric a chart says nothing about', () {
      // A disk that is 41% full for a week is a flat line spending the width
      // of the row on nothing.
      expect(TrayMetric.disk.chartable, isFalse);
      expect(TrayMetric.temp.chartable, isFalse);
      expect(TrayMetric.cpu.chartable, isTrue);
    });

    test('and for a series too short to be a trend', () {
      final status = _emptyStatus();
      status.history.add(StatusHistorySample(timeMs: 1, cpu: 10));
      status.history.add(StatusHistorySample(timeMs: 2, cpu: 20));

      expect(trayChart(status: status, metric: TrayMetric.cpu), isEmpty);
    });

    test('a series is scaled against the whole range, not its own', () {
      // A machine idling between 1% and 3% would otherwise draw the same
      // alarming shape as one swinging between 10% and 90%.
      final status = _emptyStatus();
      // Rising timestamps: a repeated instant is dropped, since it means the
      // source has not advanced.
      for (final (i, v) in [1.0, 2.0, 3.0, 2.0].indexed) {
        status.history.add(StatusHistorySample(timeMs: i + 1, cpu: v));
      }

      final chart = trayChart(status: status, metric: TrayMetric.cpu);

      expect(chart, hasLength(4));
      expect(chart.reduce((a, b) => a > b ? a : b), lessThan(0.05));
    });

    test('the swap chart reads swap history rather than memory history', () {
      final status = _emptyStatus();
      for (final (i, values) in [
        (10.0, 90.0),
        (20.0, 80.0),
        (30.0, 70.0),
      ].indexed) {
        status.history.add(StatusHistorySample(timeMs: i + 1, mem: values.$1, swap: values.$2));
      }

      expect(trayChart(status: status, metric: TrayMetric.swap), [
        0.9,
        0.8,
        0.7,
      ]);
    });

    test(
      'the network chart combines both directions and scales to its peak',
      () {
        final status = _emptyStatus();
        status.history.add(StatusHistorySample(timeMs: 1, netRx: 100, netTx: 0));
        status.history.add(StatusHistorySample(timeMs: 2, netRx: 100, netTx: 100));
        status.history.add(StatusHistorySample(timeMs: 3, netRx: 100, netTx: 300));

        expect(trayChart(status: status, metric: TrayMetric.net), [
          0.25,
          0.5,
          1.0,
        ]);
      },
    );

    test('the network chart omits samples with neither direction measured', () {
      final status = _emptyStatus();
      status.history.add(StatusHistorySample(timeMs: 1));
      status.history.add(StatusHistorySample(timeMs: 2, netRx: 10));
      status.history.add(StatusHistorySample(timeMs: 3, netTx: 20));
      status.history.add(StatusHistorySample(timeMs: 4, netRx: 30, netTx: 10));

      expect(trayChart(status: status, metric: TrayMetric.net), [
        0.25,
        0.5,
        1.0,
      ]);
    });
  });

  group('pushing the same thing twice', () {
    TrayModel modelWith(String cpu) => TrayModel(
      lines: [
        TrayLine(
          id: 'a',
          name: 'one',
          state: TrayLineState.ok,
          readings: [TrayReading(TrayMetric.cpu, cpu)],
        ),
      ],
    );

    test('is one push', () {
      // The menu is replaced whole on every platform, which closes it if it is
      // open. Equality is what stops that happening at the refresh rate.
      expect(modelWith('12%'), modelWith('12%'));
    });

    test('and a changed reading is not', () {
      expect(modelWith('12%'), isNot(modelWith('13%')));
    });

    test('nor is the same rows drawn a different way', () {
      const rows = [TrayLine(id: 'a', name: 'one', state: TrayLineState.ok)];

      expect(
        const TrayModel(lines: rows, config: TrayConfig(compact: true)),
        isNot(const TrayModel(lines: rows)),
      );
    });

    test('nor are readings in a different display order', () {
      const first = TrayConfig(metrics: [TrayMetric.cpu, TrayMetric.mem]);
      const reversed = TrayConfig(metrics: [TrayMetric.mem, TrayMetric.cpu]);

      expect(first, isNot(reversed));
    });

    test('nor is the same menu in a different language', () {
      const english = TrayModel(lines: []);
      const chinese = TrayModel(
        lines: [],
        labels: TrayMenuLabels(
          open: '打开 ServerBox',
          servers: '服务器',
          empty: '空',
          settings: '设置',
          quit: '退出',
        ),
      );

      expect(english, isNot(chinese));
    });

    test('nor is the same menu in a different theme mode', () {
      const system = TrayModel(lines: []);
      const dark = TrayModel(lines: [], themeMode: ThemeMode.dark);
      const light = TrayModel(lines: [], themeMode: ThemeMode.light);

      expect(system, isNot(dark));
      expect(system, isNot(light));
      expect(dark, isNot(light));
      expect(dark.hashCode, const TrayModel(lines: [], themeMode: ThemeMode.dark).hashCode);
    });

    test('serialisation carries native menu labels and theme mode', () {
      const labels = TrayMenuLabels(
        open: '打开 ServerBox',
        servers: '服务器',
        empty: '空',
        settings: '设置',
        quit: '退出',
      );

      final json = const TrayModel(
        lines: [],
        labels: labels,
        themeMode: ThemeMode.dark,
      ).toJson();

      expect(json['labels'], labels.toJson());
      expect(json['themeMode'], 'dark');
    });

    test('serialisation preserves metric keys and chart samples', () {
      const model = TrayModel(
        config: TrayConfig(metrics: [TrayMetric.swap], chart: TrayMetric.swap),
        lines: [
          TrayLine(
            id: 'srv',
            name: 'one',
            state: TrayLineState.ok,
            readings: [TrayReading(TrayMetric.swap, '25%')],
            chart: [0.1, 0.2, 0.3],
          ),
        ],
      );

      final json = model.toJson();
      final line = (json['lines']! as List).single as Map<String, Object?>;
      final reading =
          (line['readings']! as List).single as Map<String, Object?>;
      expect(reading['key'], 'swap');
      expect(line['chart'], [0.1, 0.2, 0.3]);
    });
  });

  group('menu label locale resolution', () {
    test('resolves explicit stored locale directly without relying on global libL10n', () {
      expect(libL10n.localeName, 'en');
      final zh = lookupLibLocalizations(const Locale('zh'));
      final labels = TrayService.resolveMenuLabels(
        localeSetting: 'zh',
        platformLocales: const [Locale('en', 'US')],
      );

      expect(labels.open, '${zh.open} ServerBox');
      expect(labels.servers, zh.servers);
      expect(labels.empty, zh.empty);
      expect(labels.settings, zh.setting);
      expect(labels.quit, zh.exit);
      expect(labels.settings, isNot(LibLocalizationsEn().setting));
    });

    test('falls back to platformLocales when stored locale is empty, and to English when unsupported', () {
      final ja = lookupLibLocalizations(const Locale('ja'));
      final fromPlatform = TrayService.resolveMenuLabels(
        localeSetting: '',
        platformLocales: const [Locale('ja', 'JP')],
      );
      expect(fromPlatform.settings, ja.setting);
      expect(fromPlatform.quit, ja.exit);

      final en = LibLocalizationsEn();
      final fallback = TrayService.resolveMenuLabels(
        localeSetting: '',
        platformLocales: const [Locale('zz')],
      );
      expect(fallback.open, '${en.open} ServerBox');
      expect(fallback.settings, en.setting);
      expect(fallback.quit, en.exit);
    });

    test('TrayService pushes localized labels before any widget tree syncs global libL10n', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await openTestDb();
      initThemeHost();
      addTearDown(() async {
        await getIt.reset();
        await closeTestDb();
      });

      expect(libL10n.localeName, 'en');
      Stores.setting.locale.put('zh');
      const channel = MethodChannel('${Miscs.pkgName}/tray');
      final updates = <Map<Object?, Object?>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'update' && call.arguments is Map) {
              updates.add(call.arguments as Map<Object?, Object?>);
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(trayServiceProvider);
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(updates, isNotEmpty);
      final zh = lookupLibLocalizations(const Locale('zh'));
      final labels = updates.last['labels'] as Map<Object?, Object?>;
      expect(labels['open'], '${zh.open} ServerBox');
      expect(labels['servers'], zh.servers);
      expect(labels['empty'], zh.empty);
      expect(labels['settings'], zh.setting);
      expect(labels['quit'], zh.exit);
    });
  });
}

/// A status with nothing measured, which is what a server looks like before
/// its first refresh.
ServerStatus _emptyStatus() => ServerStatus(
  cpu: Cpus(),
  mem: const Memory(total: 0, free: 0, avail: 0),
  disk: const [],
  tcp: const Conn(maxConn: 0, fail: 0),
  netSpeed: NetSpeed(),
  swap: const Swap(total: 0, free: 0, cached: 0),
  temps: Temperatures(),
  system: SystemType.linux,
  diskIO: DiskIO(),
);
