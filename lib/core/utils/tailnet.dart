import 'dart:io';

/// Checks whether a host literal or IP address looks like Tailscale's address
/// space (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, or `*.ts.net`).
///
/// A hint only: `100.64.0.0/10` is shared carrier-grade NAT space and a
/// `*.ts.net` name is a name DNS may answer otherwise. Use it to warn about a
/// tailnet-looking destination dialed without the built-in Tailscale route
/// (`tailnetWithoutTailscaleOrHop`). Whether a plaintext link is safe is decided
/// by the route and by [isTailnetPeerHost], not by the address shape.
///
/// Brackets, a trailing dot and an IPv6 zone id are accepted. The bare
/// `ts.net` apex is not a host.
bool isTailnetHost(String rawHost) {
  final host = normalizeHost(rawHost);
  if (host.isEmpty) return false;
  if (host.endsWith('.ts.net') &&
      host.length > '.ts.net'.length &&
      !host.startsWith('.') &&
      !host.contains('..')) {
    return true;
  }
  final bytes = _ipBytes(host);
  if (bytes == null) return false;
  if (bytes.length == 4) return _isTailnetV4(bytes);
  if (_isV4Mapped(bytes)) return _isTailnetV4(bytes.sublist(12));
  // fd7a:115c:a1e0::/48
  return bytes[0] == 0xfd &&
      bytes[1] == 0x7a &&
      bytes[2] == 0x11 &&
      bytes[3] == 0x5c &&
      bytes[4] == 0xa1 &&
      bytes[5] == 0xe0;
}

/// Whether [rawHost] is one of [peerHosts], a tailnet account's peer addresses.
///
/// [peerHosts] holds the tailnet IPs of the account's peers and, while MagicDNS
/// is on, their MagicDNS names. The built-in Tailscale node dials a peer through
/// its netstack but any other address over the host network, so this — not the
/// address shape — is what proves a plaintext link stays inside WireGuard. A
/// bare host name is deliberately not a match: it may resolve outside the
/// tailnet.
bool isTailnetPeerHost(String rawHost, Set<String> peerHosts) {
  if (peerHosts.isEmpty) return false;
  final host = normalizeHost(rawHost);
  if (host.isEmpty) return false;
  if (peerHosts.contains(host)) return true;
  final wanted = _ipBytes(host);
  if (wanted == null) return false;
  for (final peer in peerHosts) {
    final bytes = _ipBytes(peer);
    if (bytes != null && _sameAddress(wanted, bytes)) return true;
  }
  return false;
}

/// Checks whether a host literal or IP address is loopback (`127.0.0.0/8`,
/// `::1`, or an IPv4-mapped loopback address).
bool isLoopbackHost(String rawHost) {
  final host = normalizeHost(rawHost);
  if (host.isEmpty) return false;
  final bytes = _ipBytes(host);
  if (bytes == null) return false;
  if (bytes.length == 4) return bytes[0] == 127;
  if (_isV4Mapped(bytes)) return bytes[12] == 127;
  return bytes.sublist(0, 15).every((b) => b == 0) && bytes[15] == 1;
}

/// The form the checks above compare: lowercased, without IPv6 brackets or a
/// trailing dot. Shared so a caller that compares a host to a name (such as
/// `localhost`) sees the same spelling.
String normalizeHost(String rawHost) {
  var host = rawHost.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']') && host.length > 2) {
    host = host.substring(1, host.length - 1);
  }
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  return host;
}

/// [host] as address bytes, or null when it is not an IP literal.
///
/// A zone id belongs to an IPv6 literal only: `127.0.0.1%en0` is a name (which
/// `getaddrinfo` may reject), not loopback, so it must not be stripped.
List<int>? _ipBytes(String host) {
  final zone = host.indexOf('%');
  if (zone < 0) return InternetAddress.tryParse(host)?.rawAddress;
  final literal = host.substring(0, zone);
  if (!literal.contains(':')) return null;
  return InternetAddress.tryParse(literal)?.rawAddress;
}

bool _isV4Mapped(List<int> bytes) =>
    bytes.length == 16 &&
    bytes.sublist(0, 10).every((b) => b == 0) &&
    bytes[10] == 0xff &&
    bytes[11] == 0xff;

bool _isTailnetV4(List<int> bytes) {
  // 100.64.0.0/10 -> first octet 100, top 2 bits of second octet == 01 (64..127).
  return bytes[0] == 100 && (bytes[1] & 0xC0) == 64;
}

bool _sameAddress(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
