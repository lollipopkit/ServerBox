import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/server/wol_cfg.dart';

void main() {
  group('WakeOnLanCfg.wake', () {
    test('rejects asynchronously with FormatException for invalid MAC', () async {
      const cfg = WakeOnLanCfg(mac: 'not-a-mac', ip: '192.168.1.255');
      // Must return a rejected Future instead of throwing synchronously.
      final future = cfg.wake();
      await expectLater(future, throwsA(isA<FormatException>()));
    });

    test('rejects asynchronously with FormatException for invalid IP', () async {
      const cfg = WakeOnLanCfg(mac: 'AA:BB:CC:DD:EE:FF', ip: '999.999.999.999');
      final future = cfg.wake();
      await expectLater(future, throwsA(isA<FormatException>()));
    });

    test(
      'rejects asynchronously with FormatException for invalid SecureON password',
      () async {
        const cfg = WakeOnLanCfg(
          mac: 'AA:BB:CC:DD:EE:FF',
          ip: '192.168.1.255',
          pwd: 'too-short',
        );
        final future = cfg.wake();
        await expectLater(future, throwsA(isA<FormatException>()));
      },
    );
  });
}
