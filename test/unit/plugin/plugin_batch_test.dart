import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_batch.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/src/rust/api/plugin.dart';

import '../../helpers/plugin_commands.dart';
import '../../helpers/route_fixture.dart';

void main() {
  /// What each server's run waits for, by the server.
  late Map<String, Completer<PluginCommandAnswer>> gates;
  late List<PluginCancelHandle> handles;

  setUp(() {
    gates = {};
    handles = [];
  });

  PluginBatch batchOf(int servers) {
    final commands = RecordingCommands(const []);
    final batch = PluginBatch(
      servers: [
        for (var i = 0; i < servers; i++)
          sshServerFixture(id: 's$i', name: 's$i').spi,
      ],
      createCancelHandle: () {
        final handle = commands.createCancelHandle();
        handles.add(handle);
        return handle;
      },
      runOn: (spi, cancel) {
        unawaited(
          cancel.onCancel.then((_) {
            final gate = gates[spi.id]!;
            if (!gate.isCompleted) {
              gate.completeError(const PluginBridgeError.cancelled());
            }
          }),
        );
        return (gates[spi.id] = Completer()).future;
      },
    );
    addTearDown(batch.dispose);
    return batch;
  }

  List<PluginBatchStatus> statuses(PluginBatch batch) => [
    for (final e in batch.entries) e.status,
  ];

  test('a few run at once, and one that fails holds up no other', () async {
    final batch = batchOf(6);
    final ended = batch.run();
    await pumpEventQueue();
    expect(gates.keys, ['s0', 's1', 's2', 's3']);
    expect(batch.count(PluginBatchStatus.waiting), 2);

    gates['s1']!.completeError(StateError('lost'));
    gates['s2']!.complete(const PluginCommandAnswer.done(text: ' ok\n'));
    gates['s3']!.complete(
      const PluginCommandAnswer.refused(problems: [], detail: 'old version'),
    );
    await pumpEventQueue();
    expect(gates.keys, hasLength(6));
    for (final id in ['s0', 's4', 's5']) {
      gates[id]!.complete(const PluginCommandAnswer.done());
    }
    await ended;
    expect(batch.isRunning, isFalse);
    expect(batch.count(PluginBatchStatus.done), 4);
    expect(batch.entries[2].said, 'ok');
    expect(batch.entries[1].error, isStateError);
    expect(
      batch.entries[3].error,
      const PluginBridgeError.invalidArguments(detail: 'old version'),
    );
  });

  test('cancelling ends what runs and what waits, to be run again', () async {
    final batch = batchOf(5);
    final ended = batch.run();
    await pumpEventQueue();
    gates['s0']!.complete(const PluginCommandAnswer.done());
    await pumpEventQueue();
    batch.cancel();
    await ended;
    expect(statuses(batch), [
      PluginBatchStatus.done,
      for (var i = 1; i < 5; i++) PluginBatchStatus.cancelled,
    ]);
    expect(handles.skip(1).every((h) => h.isCancelled), isTrue);

    gates.clear();
    final again = batch.retry();
    await pumpEventQueue();
    expect(gates.keys, ['s1', 's2', 's3', 's4']);
    for (final gate in gates.values) {
      gate.complete(const PluginCommandAnswer.done());
    }
    await again;
    expect(batch.count(PluginBatchStatus.done), 5);
  });
}
