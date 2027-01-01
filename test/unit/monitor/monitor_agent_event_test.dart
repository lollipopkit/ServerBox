import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/server/monitor/monitor_agent.dart';

void main() {
  group('MonitorAgentEvent.fromJson', () {
    test('decodes valid SSE event frames', () {
      final flow = MonitorAgentEvent.fromJson({
        'type': 'flow',
        'flow': {
          'id': 'f1',
          'title': 'Check disk',
          'status': 'running',
          'mode': 'auto',
          'createdAt': '2026-01-01T00:00:00Z',
          'updatedAt': '2026-01-01T00:00:01Z',
          'model': {'provider': 'openai', 'id': 'gpt-5', 'name': 'GPT-5'},
        },
      });
      expect(flow, isA<MonitorAgentFlowEvent>());
      final decodedFlow = (flow! as MonitorAgentFlowEvent).flow;
      expect(decodedFlow.id, 'f1');
      expect(decodedFlow.title, 'Check disk');
      expect(decodedFlow.status, MonitorAgentStatus.running);
      expect(decodedFlow.model?.name, 'GPT-5');

      final removed = MonitorAgentEvent.fromJson({
        'type': 'removed',
        'id': 'f1',
      });
      expect(removed, isA<MonitorAgentRemovedEvent>());
      expect((removed! as MonitorAgentRemovedEvent).id, 'f1');

      final pending = MonitorAgentEvent.fromJson({
        'type': 'pending',
        'id': 'f1',
        'pending': {'id': 'p1', 'kind': 'confirm'},
      });
      expect(pending, isA<MonitorAgentPendingEvent>());
      expect((pending! as MonitorAgentPendingEvent).pending?.id, 'p1');

      final output = MonitorAgentEvent.fromJson({
        'type': 'output',
        'id': 'f1',
        'toolCallId': 'tc1',
        'attempt': 2,
        'offset': 4,
        'lines': [
          [1, 'stdout line'],
          [2, 'stderr line'],
          ['bad'],
        ],
      });
      expect(output, isA<MonitorAgentOutputEvent>());
      final decodedOutput = output! as MonitorAgentOutputEvent;
      expect(decodedOutput.toolCallId, 'tc1');
      expect(decodedOutput.attempt, 2);
      expect(decodedOutput.offset, 4);
      expect(decodedOutput.lines, [
        'stdout line',
        'stderr line',
      ]);

      final piEvent = MonitorAgentEvent.fromJson({
        'type': 'event',
        'id': 'f1',
        'event': {'kind': 'delta'},
      });
      expect(piEvent, isA<MonitorAgentPiEvent>());
      expect((piEvent! as MonitorAgentPiEvent).event, {'kind': 'delta'});

      expect(
        MonitorAgentEvent.fromJson({'type': 'resync'}),
        isA<MonitorAgentResyncEvent>(),
      );
    });

    test('returns null or safe defaults for malformed frames without throwing', () {
      expect(MonitorAgentEvent.fromJson({'type': 'unknown'}), isNull);
      expect(
        MonitorAgentEvent.fromJson({'type': 'flow', 'flow': 'not-a-map'}),
        isNull,
      );
      expect(
        MonitorAgentEvent.fromJson({'type': 'flow', 'flow': <String, dynamic>{}}),
        isNull,
      );
      final badTitleFlow = MonitorAgentEvent.fromJson({
        'type': 'flow',
        'flow': {'id': 'f1', 'title': 123},
      });
      expect(badTitleFlow, isA<MonitorAgentFlowEvent>());
      expect((badTitleFlow! as MonitorAgentFlowEvent).flow.title, '');

      final badModelNameFlow = MonitorAgentEvent.fromJson({
        'type': 'flow',
        'flow': {
          'id': 'f1',
          'model': {'provider': 'openai', 'id': 'gpt-5', 'name': 42},
        },
      });
      expect(badModelNameFlow, isA<MonitorAgentFlowEvent>());
      final decodedFlow = (badModelNameFlow! as MonitorAgentFlowEvent).flow;
      expect(decodedFlow.model?.provider, 'openai');
      expect(decodedFlow.model?.id, 'gpt-5');
      expect(decodedFlow.model?.name, isNull);
      expect(MonitorAgentEvent.fromJson({'type': 'removed'}), isNull);

      final malformedPending = MonitorAgentEvent.fromJson({
        'type': 'pending',
        'id': 'f1',
        'pending': {'kind': 'confirm'},
      });
      expect(malformedPending, isA<MonitorAgentPendingEvent>());
      expect((malformedPending! as MonitorAgentPendingEvent).pending, isNull);

      final malformedOutput = MonitorAgentEvent.fromJson({
        'type': 'output',
        'id': 'f1',
        'toolCallId': 123,
        'attempt': 'bad',
        'offset': 'not-a-number',
        'lines': 'not-a-list',
      });
      expect(malformedOutput, isA<MonitorAgentOutputEvent>());
      final badOutput = malformedOutput! as MonitorAgentOutputEvent;
      expect(badOutput.toolCallId, '');
      expect(badOutput.attempt, isNull);
      expect(badOutput.offset, isNull);
      expect(badOutput.lines, isEmpty);

      final malformedPiEvent = MonitorAgentEvent.fromJson({
        'type': 'event',
        'id': 'f1',
        'event': 'not-a-map',
      });
      expect(malformedPiEvent, isA<MonitorAgentPiEvent>());
      expect((malformedPiEvent! as MonitorAgentPiEvent).event, isEmpty);
    });
  });
}
