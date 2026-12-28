import 'dart:io';

/// Checks whether a host literal or IP address looks like Tailscale's address
/// space (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, or `*.ts.net`).
///
/// A hint, not a transport guarantee: `100.64.0.0/10` is shared carrier-grade
/// NAT space, a `*.ts.net` name is only a name, and either can be reached
/// without the tailnet. Use it to warn about a tailnet-looking destination
/// dialed without the built-in Tailscale route (`tailnetWithoutTailscaleOrHop`);
/// whether plaintext is safe is decided by that route, not by this.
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

List<int>? _ipBytes(String host) =>
    InternetAddress.tryParse(host.split('%').first)?.rawAddress;

bool _isV4Mapped(List<int> bytes) =>
    bytes.length == 16 &&
    bytes.sublist(0, 10).every((b) => b == 0) &&
    bytes[10] == 0xff &&
    bytes[11] == 0xff;

bool _isTailnetV4(List<int> bytes) {
  // 100.64.0.0/10 -> first octet 100, top 2 bits of second octet == 01 (64..127).
  return bytes[0] == 100 && (bytes[1] & 0xC0) == 64;
}
