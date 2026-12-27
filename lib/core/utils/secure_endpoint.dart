import 'package:server_box/core/utils/tailnet.dart';

bool isSecureRemoteEndpoint(Uri uri, {bool allowInsecure = false}) {
  if (!uri.hasScheme || uri.host.isEmpty) return false;
  if (uri.scheme.toLowerCase() == 'https') return true;
  if (uri.scheme.toLowerCase() != 'http') return false;
  if (allowInsecure) return true;
  final host = normalizeHost(uri.host);
  return host == 'localhost' || isLoopbackHost(host) || isTailnetHost(host);
}
