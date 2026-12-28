import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/route/node.dart';

import '../../helpers/route_fixture.dart';

void main() {
  group('needsInsecureOptIn', () {
    test('plaintext away from loopback needs the opt-in', () {
      expect(monitorNodeAt('http://10.0.0.1:3770').needsInsecureOptIn, isTrue);
      // The address the app actually reaches an OrbStack VM on.
      expect(monitorNodeAt('http://[fd07::1]:3770').needsInsecureOptIn, isTrue);
      // Looking like a tailnet address is not proof of a tailnet link.
      for (final url in [
        'http://100.64.0.10:3770',
        'http://100.127.255.255:3770',
        'http://[fd7a:115c:a1e0::1]:3770',
        'http://box.tail1234.ts.net:3770',
        'http://100.63.255.255:3770',
        'http://100.128.0.1:3770',
        'http://ts.net:3770',
      ]) {
        expect(monitorNodeAt(url).needsInsecureOptIn, isTrue, reason: url);
      }
    });

    test('but https, loopback and an existing opt-in do not', () {
      for (final node in [
        monitorNodeAt('https://10.0.0.1:3770'),
        monitorNodeAt('http://localhost:3770'),
        monitorNodeAt('http://127.0.0.1:3770'),
        monitorNodeAt('http://10.0.0.1:3770', allowInsecure: true),
      ]) {
        expect(node.needsInsecureOptIn, isFalse, reason: '${node.url}');
      }
    });

    test('a built-in Tailscale first hop needs no opt-in', () {
      const hop = TailscaleNode(id: 'ts', accountId: 'acct');
      for (final url in [
        'http://100.64.0.10:3770',
        'http://box.tail1234.ts.net:3770',
        'http://10.0.0.1:3770',
      ]) {
        final node = monitorNodeAt(url, via: hop.id);
        expect(node.needsInsecureOptIn, isTrue, reason: url);
        expect(
          node.needsInsecureOptInVia(hop),
          isFalse,
          reason: url,
        );
      }
    });

    test('any other first hop still needs it', () {
      const hop = SshNode(
        id: 'jump',
        host: '10.0.0.2',
        credentialId: 'jump-cred',
      );
      final node = monitorNodeAt('http://100.64.0.10:3770', via: hop.id);
      expect(node.needsInsecureOptInVia(hop), isTrue);
      expect(node.needsInsecureOptInVia(null), isTrue);
    });

    test('an address no opt-in lets through is not offered one', () {
      for (final url in ['ftp://10.0.0.1:3770', 'http:///api', 'file:///tmp/x']) {
        expect(monitorNodeAt(url).needsInsecureOptIn, isFalse, reason: url);
      }
    });

    test('allowing it changes that and nothing else', () {
      final before = monitorNodeAt(
        'http://10.0.0.1:3770',
        certSha256: 'abababababababababababababababababababababababababababababababab',
      );
      final after = before.copyWith(allowInsecure: true);

      expect(after.needsInsecureOptIn, isFalse);
      expect(after.url, before.url);
      expect(after.certSha256, before.certSha256);
      // A changed node is what reconnects after the one-tap fix.
      expect(after, isNot(before));
    });
  });
}
