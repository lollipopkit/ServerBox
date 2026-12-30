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
/// Brackets are accepted, and a name may end with a dot. This is the hint the
/// UI shows, so it also accepts an IPv6 zone id (`fd7a:…%utun0`) a user may
/// type; the proof checks do not, because `tsnet` does not index one. An IP
/// literal written with a trailing dot is a name to the resolver, not the
/// address it spells. The bare `ts.net` apex is not a host.
///
/// Every tailnet peer is in this space, so a host this rejects is provably not
/// a peer, even before a status snapshot names them.
bool isTailnetHost(String rawHost) {
  final name = normalizeHost(rawHost);
  if (name.isEmpty) return false;
  if (name.endsWith('.ts.net') &&
      name.length > '.ts.net'.length &&
      !name.startsWith('.') &&
      !name.contains('..')) {
    return true;
  }
  final bytes = _hintIpBytes(rawHost);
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

/// Whether [rawHost] could still be one of an account's peers before a status
/// snapshot names them.
///
/// A peer is a tailnet IP or, while MagicDNS is on, a peer's name — and a
/// custom control server may name peers outside `ts.net`, so any name could be
/// one. Only an IP literal outside Tailscale's space proves it cannot.
bool couldBeTailnetPeer(String rawHost) =>
    isTailnetHost(rawHost) || _ipBytes(rawHost) == null;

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
  final name = normalizeHost(rawHost);
  if (name.isEmpty) return false;
  final wanted = _ipBytes(rawHost);
  if (wanted == null) {
    // A trailing dot or zone id on an IP literal makes it a name, which may
    // resolve anywhere; only a name listed as a MagicDNS peer may match.
    if (InternetAddress.tryParse(name) != null) return false;
    return peerHosts.contains(name);
  }
  if (peerHosts.contains(name)) return true;
  for (final peer in peerHosts) {
    final bytes = _ipBytes(peer);
    if (bytes != null && _sameAddress(wanted, bytes)) return true;
  }
  return false;
}

/// Checks whether a host written as an IP address is loopback (`127.0.0.0/8`,
/// `::1`, or an IPv4-mapped loopback address).
///
/// Read from the host as written, like [isTailnetPeerHost]: `127.0.0.1.` and
/// `::1%lo0` are names, not loopback.
bool isLoopbackHost(String rawHost) {
  final bytes = _ipBytes(rawHost);
  if (bytes == null) return false;
  if (bytes.length == 4) return bytes[0] == 127;
  if (_isV4Mapped(bytes)) return bytes[12] == 127;
  return bytes.sublist(0, 15).every((b) => b == 0) && bytes[15] == 1;
}

/// The spelling names are compared in: lowercased, without IPv6 brackets or a
/// final dot. Not the spelling an IP literal is read from: a caller comparing
/// a host to a literal must pass the host as written to [isLoopbackHost] or
/// [isTailnetPeerHost].
String normalizeHost(String rawHost) {
  var host = _bareHost(rawHost);
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  return host;
}

String _bareHost(String rawHost) {
  var host = rawHost.trim().toLowerCase();
  if (host.startsWith('[') && host.endsWith(']') && host.length > 2) {
    host = host.substring(1, host.length - 1);
  }
  return host;
}

/// [rawHost] as address bytes for [isTailnetHost]'s hint.
///
/// Unlike [_ipBytes], an IPv6 zone id is dropped: it changes the interface, not
/// the address space, so the address still looks like a tailnet one. A trailing
/// dot is not dropped for an IP literal: the resolver may answer that name
/// anywhere.
List<int>? _hintIpBytes(String rawHost) {
  var host = _bareHost(rawHost);
  if (host.endsWith('.')) return null;
  final zone = host.indexOf('%');
  if (zone >= 0) {
    final literal = host.substring(0, zone);
    if (!literal.contains(':')) return null;
    host = literal;
  }
  return InternetAddress.tryParse(host)?.rawAddress;
}

/// [rawHost] as address bytes, or null when it is not an IP literal.
///
/// A trailing dot or a zone id is never stripped: `127.0.0.1.` is a name the
/// resolver may answer with anything, and `fd7a:…%en0` keeps a zone that
/// `tsnet`'s peer lookup does not index. Either would otherwise pass a check
/// and then dial somewhere else.
List<int>? _ipBytes(String rawHost) {
  final host = _bareHost(rawHost);
  if (host.isEmpty || host.endsWith('.') || host.contains('%')) return null;
  return InternetAddress.tryParse(host)?.rawAddress;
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
