import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/status/memory.dart';
import 'package:server_box/data/model/server/status/status_history.dart';
import 'package:server_box/data/model/server/status/swap_area.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/view/page/server/detail/metric_devices.dart';
import 'package:server_box/view/page/server/detail/metric_model.dart';

void main() {
  test('sensors with only the aggregate behind them still draw one', () {
    // An agent's history has one temperature column; the sensors come with
    // the first status, before any live sample has a line per sensor.
    final status = InitStatus.status;
    status.temps.setAll(const {'coretemp': 62.0, 'nvme': 38.0});
    status.history.seed([
      const StatusHistorySample(timeMs: 1000, temp: 60),
      const StatusHistorySample(timeMs: 2000, temp: 61),
    ]);
    final si = ServerState(
      spi: const Spi(id: 's', name: 'n'),
      status: status,
    );

    final devices = MetricDevices.of(si, ServerMetricKind.temp)!;
    expect(devices.defaults, ['coretemp']);
  });

  group('swap areas (#1829)', () {
    ServerState state(List<SwapArea> areas) {
      final status = InitStatus.status
        ..swap = const Swap(total: 6 * 1024 * 1024, free: 5 * 1024 * 1024, cached: 0)
        ..swapAreas = areas;
      return ServerState(
        spi: const Spi(id: 's', name: 'n'),
        status: status,
      );
    }

    test('the total first and drawn by default, then by priority', () {
      final devices = MetricDevices.of(
        state(const [
          SwapArea(path: '/swapfile', kind: 'file', size: 2 << 30, used: 2 << 30, priority: -2),
          SwapArea(path: '/dev/zram0', kind: 'partition', size: 4 << 30, used: 1 << 30, priority: 100),
        ]),
        ServerMetricKind.swap,
      )!;
      final total = libL10n.total;
      expect(devices.names, [total, '/dev/zram0', '/swapfile']);
      expect(devices.defaults, [total]);
      expect(devices.byDevice.keys, contains(total));
      expect(devices.subtitle('/dev/zram0'), endsWith('100'));
      expect(devices.subtitle('/dev/zram0'), contains('partition'));
      expect(devices.subtitle('/dev/zram0'), startsWith('25.0%'));
    });

    test('same-priority swap areas sort deterministically by path', () {
      final devices = MetricDevices.of(
        state(const [
          SwapArea(path: '/swap-b', kind: 'file', size: 1 << 30, priority: -2),
          SwapArea(path: '/swap-a', kind: 'file', size: 1 << 30, priority: -2),
        ]),
        ServerMetricKind.swap,
      )!;
      expect(devices.names, [libL10n.total, '/swap-a', '/swap-b']);
    });

    test('swapAreaSubtitle omits empty kind without trailing separator', () {
      const withKind = SwapArea(
        path: '/swapfile',
        kind: 'file',
        size: 2 << 30,
        used: 1 << 30,
        priority: -2,
      );
      const withoutKind = SwapArea(
        path: '/swapfile',
        size: 2 << 30,
        used: 1 << 30,
        priority: -2,
      );
      expect(swapAreaSubtitle(withKind), contains(' · file · '));
      expect(swapAreaSubtitle(withoutKind), isNot(contains(' ·  · ')));
      expect(swapAreaSubtitle(withoutKind), endsWith('-2'));

      const zeroSize = SwapArea(path: '/swap0', size: 0, used: 0, priority: 0);
      expect(swapAreaSubtitle(zeroSize), startsWith('-- · '));
    });

    test('stored MetricWindow.of preserves per-device swap series', () {
      final window = MetricWindow.of(const [
        StatusHistorySample(
          timeMs: 1000,
          swap: 30,
          swaps: {'/dev/zram0': 50, '/swapfile': 10},
        ),
        StatusHistorySample(
          timeMs: 2000,
          swap: 40,
          swaps: {'/dev/zram0': 60, '/swapfile': 20},
        ),
      ]);
      final devices = MetricDevices.of(
        state(const [
          SwapArea(path: '/dev/zram0', kind: 'partition', size: 2 << 30, priority: 100),
          SwapArea(path: '/swapfile', kind: 'file', size: 2 << 30, priority: -2),
        ]),
        ServerMetricKind.swap,
        window: window,
      )!;
      expect(devices.byDevice[libL10n.total], [30.0, 40.0]);
      expect(devices.byDevice['/dev/zram0'], [50.0, 60.0]);
      expect(devices.byDevice['/swapfile'], [10.0, 20.0]);
    });

    test('one area is the total, with nothing to pick', () {
      final devices = MetricDevices.of(
        state(const [SwapArea(path: '/swapfile', size: 1 << 30)]),
        ServerMetricKind.swap,
      );
      expect(devices, isNull);
    });
  });
}
