import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/ssh_discovery/lan.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';

void main() {
  group('LanSshDiscovery', () {
    const discovery = LanSshDiscovery();

    setUpAll(() {
      l10n = AppLocalizationsEn();
    });

    test('exposes static metadata and platform support', () {
      expect(discovery.id, 'lan');
      expect(discovery.label, l10n.lan);
      expect(discovery.icon, Icons.wifi);
      expect(discovery.auto, isFalse);
      expect(discovery.credential, isNull);
      expect(
        LanSshDiscovery.isSupported,
        Platform.isLinux ||
            Platform.isMacOS ||
            Platform.isAndroid ||
            Platform.isIOS,
      );
    });

    test('a tool is read until it is ended, also one that will not', () async {
      Future<String?> sh(String script) => LanSshDiscovery.runTool(
        'sh',
        ['-c', script],
        timeout: const Duration(milliseconds: 300),
      );
      expect(await sh('echo one'), 'one\n');
      expect(await sh('exit 1'), isNull);
      expect(await sh('echo two; exec sleep 9'), 'two\n');
      final watch = Stopwatch()..start();
      expect(await sh('trap "" TERM; echo three; sleep 9; echo no'), 'three\n');
      expect(watch.elapsed, lessThan(const Duration(seconds: 8)));
    }, skip: Platform.isWindows);

    test('scope returns null or comma-separated CIDR strings without throwing', () async {
      final scope = await discovery.scope();
      if (scope != null) {
        final parts = scope.split(', ');
        expect(parts, isNotEmpty);
        for (final part in parts) {
          expect(part, matches(RegExp(r'^\d+\.\d+\.\d+\.\d+/(2[4-9]|30)$')));
        }
      }
    });

    test('classifies iOS local network denial errors conservatively', () {
      expect(
        LanSshDiscovery.isLocalNetworkError(
          const SocketException('No route to host', osError: OSError('', 65)),
        ),
        isTrue,
      );
      expect(
        LanSshDiscovery.isLocalNetworkError(
          const SocketException('Operation not permitted', osError: OSError('', 1)),
        ),
        isTrue,
      );
      expect(
        LanSshDiscovery.isLocalNetworkError(
          const SocketException('Connection refused', osError: OSError('', 61)),
        ),
        isFalse,
      );
      expect(
        LanSshDiscovery.shouldReportLocalNetworkDenied(
          isIos: true,
          total: 253,
          found: 0,
          denied: 253,
        ),
        isTrue,
      );
      expect(
        LanSshDiscovery.shouldReportLocalNetworkDenied(
          isIos: true,
          total: 253,
          found: 0,
          denied: 12,
        ),
        isFalse,
      );
      expect(
        LanSshDiscovery.shouldReportLocalNetworkDenied(
          isIos: true,
          total: 0,
          found: 0,
          denied: 0,
        ),
        isFalse,
      );
      expect(
        LanSshDiscovery.shouldReportLocalNetworkDenied(
          isIos: false,
          total: 253,
          found: 0,
          denied: 253,
        ),
        isFalse,
      );
    });
  });
}
