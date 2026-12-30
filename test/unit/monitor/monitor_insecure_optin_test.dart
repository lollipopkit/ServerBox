import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/route/node.dart';

import '../../helpers/route_fixture.dart';

void main() {
  group('plaintextNeedsOptIn', () {
    bool needsOptIn(String url, {bool allowInsecure = false}) =>
        plaintextNeedsOptIn(Uri.parse(url), allowInsecure: allowInsecure);

    test('plaintext away from loopback needs the opt-in', () {
      expect(needsOptIn('http://10.0.0.1:3770'), isTrue);
      // The address the app actually reaches an OrbStack VM on.
      expect(needsOptIn('http://[fd07::1]:3770'), isTrue);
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
        expect(needsOptIn(url), isTrue, reason: url);
      }
    });

    test('but https, loopback and an existing opt-in do not', () {
      for (final node in [
        monitorNodeAt('https://10.0.0.1:3770'),
        monitorNodeAt('http://localhost:3770'),
        monitorNodeAt('http://127.0.0.1:3770'),
        monitorNodeAt('http://10.0.0.1:3770', allowInsecure: true),
      ]) {
        expect(
          needsOptIn(node.url.toString(), allowInsecure: node.allowInsecure),
          isFalse,
          reason: '${node.url}',
        );
      }
    });

    test('a built-in Tailscale first hop needs no opt-in only for a peer', () {
      const hop = TailscaleNode(id: 'ts', accountId: 'acct');
      const peers = {
        '100.64.0.10',
        'fd7a:115c:a1e0::10',
        'box.tail1234.ts.net',
      };
      for (final url in [
        'http://100.64.0.10:3770',
        'http://[fd7a:115c:a1e0::10]:3770',
        'http://box.tail1234.ts.net:3770',
      ]) {
        final node = monitorNodeAt(url, via: hop.id);
        expect(needsOptIn(node.url.toString()), isTrue, reason: url);
        expect(
          node.needsInsecureOptInVia(
            hop,
            tailscalePeerHostsByAccountId: const {'acct': peers},
          ),
          isFalse,
          reason: url,
        );
      }
      // A destination that is not one of the account's peers is dialled over
      // the host network, where plaintext is not encrypted; it keeps the
      // opt-in even though the address may look like a tailnet one.
      for (final url in [
        'http://100.64.0.10:3770',
        'http://10.0.0.1:3770',
        'http://example.com:3770',
      ]) {
        final node = monitorNodeAt(url, via: hop.id);
        expect(
          node.needsInsecureOptInVia(
            hop,
            tailscalePeerHostsByAccountId: const {
              'acct': {'100.64.0.11'},
            },
          ),
          isTrue,
          reason: url,
        );
      }
      // Peers unknown: a tailnet-looking address may be a peer, so a cold
      // start neither warns nor blocks on it; the dial layer still refuses
      // plaintext it cannot prove.
      final node = monitorNodeAt('http://100.64.0.10:3770', via: hop.id);
      expect(node.needsInsecureOptInVia(hop), isFalse);
      expect(
        plaintextOptIn(node.url, firstHop: hop),
        PlaintextOptIn.unknown,
      );
      // Without a snapshot, anything that cannot be a tailnet peer is still
      // known to need the opt-in.
      expect(
        plaintextOptIn(Uri.parse('http://10.0.0.1:3770'), firstHop: hop),
        PlaintextOptIn.needed,
      );
      // A custom control server names its peers outside `ts.net`; with no
      // snapshot such a name may still be a peer, so it raises no warning.
      expect(
        plaintextOptIn(
          Uri.parse('http://box.corp.internal:3770'),
          firstHop: hop,
        ),
        PlaintextOptIn.unknown,
      );
    });

    test('a decorated IP literal is a name, not a peer', () {
      const hop = TailscaleNode(id: 'ts', accountId: 'acct');
      const peers = {'100.64.0.10', 'fd7a:115c:a1e0::10'};
      for (final url in [
        'http://100.64.0.10.:3770',
        'http://[fd7a:115c:a1e0::10%25en0]:3770',
      ]) {
        expect(
          plaintextOptIn(
            Uri.parse(url),
            firstHop: hop,
            tailscalePeerHostsByAccountId: const {'acct': peers},
          ),
          PlaintextOptIn.needed,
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
        expect(needsOptIn(url), isFalse, reason: url);
      }
    });

    test('allowing it changes that and nothing else', () {
      final before = monitorNodeAt(
        'http://10.0.0.1:3770',
        certSha256: 'abababababababababababababababababababababababababababababababab',
      );
      final after = before.copyWith(allowInsecure: true);

      expect(needsOptIn(after.url.toString(), allowInsecure: true), isFalse);
      expect(after.url, before.url);
      expect(after.certSha256, before.certSha256);
      // A changed node is what reconnects after the one-tap fix.
      expect(after, isNot(before));
    });
  });
}
