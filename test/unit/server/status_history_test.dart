import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/server/status/status_history.dart';

/// The rolling buffer, and in particular the per-device series the focus chart
/// draws one line each from.
///
/// Every series shares an index with `time`, including the ones that appear
/// after the buffer already holds samples — a disk hot-plugged into a running
/// machine, an interface that comes up with a VPN. Without the backfill its
/// values line up against the wrong instants, and the line is drawn shifted
/// with no error anywhere.
void main() {
  group('per-device series', () {
    test('a device that appears mid-run is padded to the buffer length', () {
      final h = StatusHistory();

      h.add(StatusHistorySample(timeMs: 1, diskWrites: const {'sda': 10}));
      h.add(StatusHistorySample(timeMs: 2, diskWrites: const {'sda': 20}));
      h.add(StatusHistorySample(timeMs: 3, diskWrites: const {'sda': 30, 'sdb': 5}));

      expect(h.length, 3);
      expect(h.diskWritesByDevice['sda'], [10, 20, 30]);
      expect(
        h.diskWritesByDevice['sdb'],
        [null, null, 5],
        reason: 'the new device has to start where it appeared, not at index 0',
      );
    });

    test('a device that stops reporting keeps its place', () {
      final h = StatusHistory();

      h.add(StatusHistorySample(timeMs: 1, netTxs: const {'eth0': 1, 'tun0': 2}));
      h.add(StatusHistorySample(timeMs: 2, netTxs: const {'eth0': 3}));

      expect(h.netTxByDevice['eth0'], [1, 3]);
      expect(h.netTxByDevice['tun0'], [2, null]);
    });

    test('a device gone for a whole buffer is dropped', () {
      final h = StatusHistory();

      h.add(StatusHistorySample(timeMs: 0, netTxs: const {'eth0': 1, 'tun0': 2}));
      for (var t = 1; t < StatusHistory.capacity; t++) {
        h.add(StatusHistorySample(timeMs: t, netTxs: const {'eth0': 1}));
      }
      expect(h.netTxByDevice, contains('tun0'));

      h.add(StatusHistorySample(timeMs: StatusHistory.capacity, netTxs: const {'eth0': 1}));
      expect(h.netTxByDevice.keys, ['eth0']);
    });

    test('each metric keeps its own devices', () {
      final h = StatusHistory();

      h.add(StatusHistorySample(
        timeMs: 1,
        diskReads: const {'sda': 1},
        diskWrites: const {'sda': 2},
        netRxs: const {'eth0': 3},
        netTxs: const {'eth0': 4},
        temps: const {'coretemp': 42},
      ));

      expect(h.diskReadsByDevice['sda'], [1]);
      expect(h.diskWritesByDevice['sda'], [2]);
      expect(h.netRxByDevice['eth0'], [3]);
      expect(h.netTxByDevice['eth0'], [4]);
      expect(h.tempsByDevice['coretemp'], [42]);
      expect(h.diskReadsByDevice.containsKey('eth0'), isFalse);
    });

    test('a device series rolls with the buffer', () {
      final h = StatusHistory();

      for (var i = 0; i < StatusHistory.capacity + 10; i++) {
        h.add(StatusHistorySample(timeMs: i + 1, diskWrites: {'sda': i.toDouble()}));
      }

      expect(h.length, StatusHistory.capacity);
      expect(h.diskWritesByDevice['sda'], hasLength(StatusHistory.capacity));
      expect(h.diskWritesByDevice['sda']!.last, StatusHistory.capacity + 9);
    });

    test('a repeated instant is not a second sample', () {
      final h = StatusHistory();

      h.add(StatusHistorySample(timeMs: 1, diskWrites: const {'sda': 10}));
      h.add(StatusHistorySample(timeMs: 1, diskWrites: const {'sda': 20}));

      expect(h.length, 1);
      expect(h.diskWritesByDevice['sda'], [10]);
    });
  });

  group('a clock set back', () {
    test('drops what claims to be later, and goes on', () {
      final h = StatusHistory();
      for (final t in [100, 200, 300, 400]) {
        h.add(StatusHistorySample(timeMs: t, cpu: t.toDouble(), temps: {'cpu': t.toDouble()}));
      }

      h.add(const StatusHistorySample(timeMs: 250, cpu: 1, temps: {'cpu': 1}));
      h.add(const StatusHistorySample(timeMs: 350, cpu: 2, temps: {'cpu': 2}));

      expect(h.time.toList(), [100, 200, 250, 350]);
      expect(h.cpu.toList(), [100, 200, 1, 2]);
      expect(h.tempsByDevice['cpu'], [100, 200, 1, 2]);
      expect(h.hasLive, isTrue);
    });

    test('by hours leaves nothing from before', () {
      final h = StatusHistory()
        ..add(const StatusHistorySample(timeMs: 7200000, cpu: 9))
        ..add(const StatusHistorySample(timeMs: 1000, cpu: 1));
      expect(h.time.toList(), [1000]);
      expect(h.cpu.toList(), [1]);
    });
  });

  group('seed', () {
    test('fills an empty buffer', () {
      final h = StatusHistory();
      h.seed(const [StatusHistorySample(timeMs: 1, cpu: 10), StatusHistorySample(timeMs: 2, cpu: 20)]);
      expect(h.time.toList(), [1, 2]);
      expect(h.cpu.toList(), [10, 20]);
    });

    test('goes before the live samples, which keep everything they had', () {
      final h = StatusHistory();
      // The first live sample has no CPU rate yet.
      h.add(StatusHistorySample(timeMs: 100, cpu: null, mem: 50, netRxs: const {'eth0': 7}));
      h.seed(const [
        StatusHistorySample(timeMs: 10, cpu: 1),
        StatusHistorySample(timeMs: 20, cpu: 2),
        // Newer than what is live: the live sample stands.
        StatusHistorySample(timeMs: 100, cpu: 99),
        StatusHistorySample(timeMs: 150, cpu: 99),
      ]);
      expect(h.time.toList(), [10, 20, 100]);
      expect(h.cpu.toList(), [1, 2, null]);
      expect(h.mem.toList(), [null, null, 50]);
      expect(h.netRxByDevice['eth0']?.toList(), [null, null, 7]);
    });

    test('past the capacity the oldest stored samples go, never live ones', () {
      final h = StatusHistory();
      h.add(StatusHistorySample(timeMs: 1000000, cpu: 5));
      h.seed([for (var i = 0; i < StatusHistory.capacity; i++) StatusHistorySample(timeMs: i, cpu: 1)]);
      expect(h.length, StatusHistory.capacity);
      expect(h.time.last, 1000000);
      expect(h.time.first, 1);
    });
  });

  test('the network of a stored window is the interface asked for', () {
    const samples = [
      StatusHistorySample(
        timeMs: 1,
        cpu: 5,
        netRx: 30,
        netTx: 3,
        netRxs: {'eth0': 10, 'wg0': 20},
        netTxs: {'eth0': 1, 'wg0': 2},
      ),
      // Idle: the agent leaves it out of a sample that names the others.
      StatusHistorySample(timeMs: 2, netRx: 10, netRxs: {'eth0': 10}),
      StatusHistorySample(timeMs: 3, netRx: 7),
    ];
    final counted = StatusHistorySample.counting(samples, 'wg0');
    expect([for (final s in counted) s.netRx], [20, 0, null]);
    expect(counted.first.netTx, 2);
    expect(counted.first.cpu, 5);
    expect(counted.first.netRxs, samples.first.netRxs);

    expect(StatusHistorySample.counting(samples, null), same(samples));
    // An interface idle across the whole window reads 0 where per-interface
    // maps exist, rather than falling back to other interfaces' aggregate rates.
    final idle = StatusHistorySample.counting(samples, 'tun9');
    expect([for (final s in idle) s.netRx], [0, 0, null]);

    // A legacy window with no per-interface data at all is returned unchanged.
    const legacy = [
      StatusHistorySample(timeMs: 1, netRx: 10, netTx: 1),
      StatusHistorySample(timeMs: 2, netRx: 20, netTx: 2),
    ];
    expect(StatusHistorySample.counting(legacy, 'eth0'), same(legacy));

    // Recounting retained samples after changing netDev updates netRx/netTx in place.
    final h = StatusHistory()..seed(StatusHistorySample.counting(samples, 'eth0'));
    expect(h.netRx.toList(), [10, 10, null]);
    h.recountNetwork('wg0');
    expect(h.netRx.toList(), [20, 0, null]);
    expect(h.netTx.toList(), [2, null, null]);
    h.recountNetwork(null);
    expect(h.netRx.toList(), [30, 10, null]);
  });
}
