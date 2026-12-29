import 'package:server_box/core/utils/tailnet.dart'
    show isLoopbackHost, normalizeHost;

/// Whether [uri] may be used for a Monitor connection without a per-server
/// opt-in.
///
/// HTTPS always may. Plaintext HTTP may on loopback, or when
/// [encryptedTransport] says something above HTTP already encrypts the link —
/// the App's built-in Tailscale, which the route layer dials inside WireGuard.
/// An address that merely looks like a tailnet address does not:
/// `isTailnetHost` is a hint for warnings, not proof of what carries the
/// bytes.
bool isSecureRemoteEndpoint(
  Uri uri, {
  bool allowInsecure = false,
  bool encryptedTransport = false,
}) {
  if (!uri.hasScheme || uri.host.isEmpty) return false;
  if (uri.scheme.toLowerCase() == 'https') return true;
  if (uri.scheme.toLowerCase() != 'http') return false;
  if (allowInsecure || encryptedTransport) return true;
  final host = normalizeHost(uri.host);
  return host == 'localhost' || isLoopbackHost(uri.host);
}
