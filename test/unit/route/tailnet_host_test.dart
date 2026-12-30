import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/utils/tailnet.dart';

void main() {
  group('normalizeHost', () {
    test('strips brackets, one trailing dot and case', () {
      expect(normalizeHost('  [::1]  '), '::1');
      expect(normalizeHost('LocalHost.'), 'localhost');
      expect(normalizeHost('EXAMPLE.com'), 'example.com');
      // One dot only: a second one is still a different name.
      expect(normalizeHost('localhost..'), 'localhost.');
    });
  });

  group('isLoopbackHost', () {
    test('accepts loopback literals of either family', () {
      for (final host in [
        '127.0.0.1',
        '127.0.0.2',
        '127.255.255.255',
        '::1',
        '[::1]',
        '::ffff:127.0.0.1',
      ]) {
        expect(isLoopbackHost(host), isTrue, reason: host);
      }
    });

    test('reads an IP literal as written, never through a name spelling', () {
      // `getaddrinfo` and tsnet treat both as names, so the check must too.
      for (final host in ['127.0.0.1.', '::1%lo0', '[::1%25en0]', '::1.']) {
        expect(isLoopbackHost(host), isFalse, reason: host);
      }
    });

    test('rejects anything else, including a non-IPv6 zone id', () {
      for (final host in [
        'localhost',
        '128.0.0.1',
        '10.0.0.1',
        '0.0.0.0',
        '::2',
        '',
        // A zone id belongs to an IPv6 literal; this is a name, not loopback.
        '127.0.0.1%en0',
      ]) {
        expect(isLoopbackHost(host), isFalse, reason: host);
      }
    });
  });

  group('isTailnetHost', () {
    test('matches Tailscale address space and MagicDNS names', () {
      for (final host in [
        '100.64.0.1',
        '100.127.255.255',
        'fd7a:115c:a1e0::1',
        '::ffff:100.64.0.1',
        'box.tail1234.ts.net',
        'box.tail1234.ts.net.',
        // A hint, not proof: the zone changes the interface, not the space.
        'fd7a:115c:a1e0::1%en0',
      ]) {
        expect(isTailnetHost(host), isTrue, reason: host);
      }
    });

    test('does not treat the edges or unrelated names as tailnet', () {
      for (final host in [
        '100.63.255.255',
        '100.128.0.1',
        '10.0.0.1',
        'fd7a:115c:a1e1::1',
        'ts.net',
        'a..ts.net',
        '.ts.net',
        'box.tail1234.ts.net.evil.com',
        '100.64.0.1.',
      ]) {
        expect(isTailnetHost(host), isFalse, reason: host);
      }
    });
  });

  group('couldBeTailnetPeer', () {
    test('only an address outside the tailnet space rules a peer out', () {
      for (final host in [
        '100.64.0.10',
        '[fd7a:115c:a1e0::10]',
        'box.tail1234.ts.net',
        // A custom control server may use any domain for MagicDNS.
        'box.corp.internal',
        // Decorated spellings are names, which may resolve to a peer.
        '100.64.0.10.',
        'fd7a:115c:a1e0::10%en0',
      ]) {
        expect(couldBeTailnetPeer(host), isTrue, reason: host);
      }
      for (final host in [
        '10.0.0.1',
        '[fd07::1]',
        '127.0.0.1',
        '100.63.255.255',
        '100.128.0.1',
      ]) {
        expect(couldBeTailnetPeer(host), isFalse, reason: host);
      }
    });
  });

  group('isTailnetPeerHost', () {
    const peers = {
      '100.64.0.10',
      'fd7a:115c:a1e0::10',
      'box.tail1234.ts.net',
    };

    test('matches the account peers, not the address shape', () {
      for (final host in [
        '100.64.0.10',
        '[100.64.0.10]',
        'fd7a:115c:a1e0::10',
        '[fd7a:115c:a1e0::10]',
        'box.tail1234.ts.net',
        'box.tail1234.ts.net.',
      ]) {
        expect(isTailnetPeerHost(host, peers), isTrue, reason: host);
      }
      for (final host in [
        '100.64.0.11',
        'fd7a:115c:a1e0::11',
        'other.tail1234.ts.net',
        // A bare host name is not a MagicDNS name.
        'box',
        'example.com',
        '10.0.0.10',
        // A trailing dot or zone id makes the literal a name the resolver may
        // answer anywhere, even though it spells a peer's IP.
        '100.64.0.10.',
        'fd7a:115c:a1e0::10%en0',
        '100.64.0.10%en0',
      ]) {
        expect(isTailnetPeerHost(host, peers), isFalse, reason: host);
      }
    });

    test('compares IPv6 spellings by address, never across families', () {
      expect(
        isTailnetPeerHost('fd7a:115c:a1e0:0:0:0:0:10', {'fd7a:115c:a1e0::10'}),
        isTrue,
      );
      expect(
        isTailnetPeerHost('::ffff:100.64.0.10', {'100.64.0.10'}),
        isFalse,
      );
    });

    test('an unknown peer set fails closed', () {
      expect(isTailnetPeerHost('100.64.0.10', const {}), isFalse);
    });
  });
}
