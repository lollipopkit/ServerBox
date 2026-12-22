import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/view/page/ssh/agent_panel_layout.dart';
import 'package:server_box/view/page/ssh/page/page.dart';

bool _hasUnpairedSurrogate(String s) {
  for (var i = 0; i < s.length; i++) {
    final cu = s.codeUnitAt(i);
    if ((cu & 0xFC00) == 0xD800) {
      if (i + 1 >= s.length || (s.codeUnitAt(i + 1) & 0xFC00) != 0xDC00) {
        return true;
      }
      i++;
    } else if ((cu & 0xFC00) == 0xDC00) {
      return true;
    }
  }
  return false;
}

void main() {
  group('agentPanelPlacementForWidth', () {
    test('uses bottom sheet on phone and narrow tablet widths', () {
      expect(agentPanelPlacementForWidth(390), AgentPanelPlacement.bottomSheet);
      expect(agentPanelPlacementForWidth(799), AgentPanelPlacement.bottomSheet);
    });

    test('uses side panel on desktop and wide tablet widths', () {
      expect(agentPanelPlacementForWidth(800), AgentPanelPlacement.sidePanel);
      expect(agentPanelPlacementForWidth(1440), AgentPanelPlacement.sidePanel);
    });
  });

  group('limitAiCommandOutput', () {
    test('never splits UTF-16 surrogate pairs at truncation boundaries', () {
      // Odd prefix + repeated 2-code-unit emoji forces boundary hits on both ends.
      final emojiOut = 'x${'🚀' * 20000}';
      for (final maxOutput in [100, 101, 102, 103, 32000, 32001]) {
        final res = limitAiCommandOutput(
          emojiOut,
          '',
          maxOutput: maxOutput,
        );
        expect(res.truncated, isTrue);
        expect(_hasUnpairedSurrogate(res.stdout), isFalse);
        expect(() => utf8.encode(res.stdout), returnsNormally);
        expect(res.stdout.length, lessThanOrEqualTo(maxOutput));
      }
    });

    test('redistributes unused stdout budget to stderr and vice versa', () {
      final shortOut = 'ok\n';
      final hugeErr = 'E' * 40000;
      final res = limitAiCommandOutput(shortOut, hugeErr);
      expect(res.truncated, isTrue);
      expect(res.stdout, shortOut);
      // Instead of capping stderr at 10000, stderr gets 32000 - shortOut.length.
      expect(res.stderr.length, greaterThan(30000));
      expect(res.stdout.length + res.stderr.length, lessThanOrEqualTo(32000));

      final hugeOut = 'O' * 40000;
      final shortErr = 'warn\n';
      final res2 = limitAiCommandOutput(hugeOut, shortErr);
      expect(res2.truncated, isTrue);
      expect(res2.stderr, shortErr);
      expect(res2.stdout.length, greaterThan(30000));
      expect(res2.stdout.length + res2.stderr.length, lessThanOrEqualTo(32000));
    });

    test('clamps defaultStderrBudget when maxOutput is smaller', () {
      final res = limitAiCommandOutput('ok', 'E' * 200, maxOutput: 100);
      expect(res.truncated, isTrue);
      expect(res.stdout.length + res.stderr.length, lessThanOrEqualTo(100));

      final zero = limitAiCommandOutput('ok', 'err', maxOutput: 0);
      expect(zero.truncated, isTrue);
      expect(zero.stdout, isEmpty);
      expect(zero.stderr, isEmpty);
    });
  });
}
