import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/utils/secure_endpoint.dart';

void main() {
  test('a remote Monitor Agent needs an explicit opt-in', () {
    final remote = Uri.parse('http://10.0.0.10:3770');
    expect(isSecureRemoteEndpoint(remote), isFalse);
    expect(
      isSecureRemoteEndpoint(remote, allowInsecure: true),
      isTrue,
    );
  });

  test('HTTPS and loopback HTTP remain available by default', () {
    expect(isSecureRemoteEndpoint(Uri.parse('https://agent:3770')), isTrue);
    expect(isSecureRemoteEndpoint(Uri.parse('http://localhost:3770')), isTrue);
    // The widget and watch accept this spelling; the app must agree.
    expect(isSecureRemoteEndpoint(Uri.parse('http://localhost.:3770')), isTrue);
    expect(isSecureRemoteEndpoint(Uri.parse('http://127.0.0.1:3770')), isTrue);
    expect(isSecureRemoteEndpoint(Uri.parse('http://127.0.0.2:3770')), isTrue);
    expect(isSecureRemoteEndpoint(Uri.parse('http://[::1]:3770')), isTrue);
    expect(
      isSecureRemoteEndpoint(Uri.parse('http://[::ffff:127.0.0.1]:3770')),
      isTrue,
    );
  });

  test('a tailnet-looking address alone proves nothing', () {
    for (final url in [
      'http://100.64.0.0:3770',
      'http://100.64.0.10:3770',
      'http://100.127.255.255:3770',
      'http://[::ffff:100.64.0.10]:3770',
      'http://[fd7a:115c:a1e0::1]:3770',
      'http://box.tail1234.ts.net:3770',
      'http://100.63.255.255:3770',
      'http://100.128.0.1:3770',
      'http://[fd7a:115c:a1e1::1]:3770',
      'http://ts.net:3770',
    ]) {
      expect(
        isSecureRemoteEndpoint(Uri.parse(url)),
        isFalse,
        reason: url,
      );
    }
  });

  test('a transport that already encrypted the link needs no opt-in', () {
    final remote = Uri.parse('http://100.64.0.10:3770');
    expect(
      isSecureRemoteEndpoint(remote, encryptedTransport: true),
      isTrue,
    );
    // Only HTTP: another scheme is still refused.
    expect(
      isSecureRemoteEndpoint(
        Uri.parse('ftp://100.64.0.10:3770'),
        encryptedTransport: true,
      ),
      isFalse,
    );
  });
}
