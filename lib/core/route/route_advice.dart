import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

final _whitespaceRe = RegExp(r'\s');

/// Contextual quick route setup actions triggered from Simple mode,
/// the topology canvas, the routing guide, or a failed server notice.
enum RouteQuickAction { via, jump, proxy, tailscale, multiRoute }

/// Parses a Monitor HTTP/HTTPS URL candidate, assuming `https://` when no
/// scheme is present yet so half-typed Tailscale addresses still get detected.
Uri? parseMonitorCandidateUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || _whitespaceRe.hasMatch(trimmed)) return null;

  final String candidate;
  if (trimmed.contains('://')) {
    candidate = trimmed;
  } else if (InternetAddress.tryParse(trimmed)?.type ==
      InternetAddressType.IPv6) {
    candidate = 'https://[$trimmed]';
  } else {
    candidate = 'https://$trimmed';
  }

  final uri = Uri.tryParse(candidate);
  if (uri == null || uri.host.isEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  return uri;
}

/// Whether [raw] is a private RFC 1918 IPv4 (`10/8`, `172.16/12`,
/// `192.168/16`) or non-Tailscale IPv6 ULA (`fc00::/7`) literal.
///
/// Tailscale CGNAT (`100.64.0.0/10`) and Tailscale ULA (`fd7a:115c:a1e0::/48`)
/// return `false` so Tailscale addresses stay classified by [isTailnetHost].
bool isPrivateLanHost(String raw) {
  final stripped = ProxyNode.stripBrackets(raw.trim()).split('%').first;
  if (stripped.isEmpty) return false;
  if (isTailnetHost(stripped)) return false;
  final addr = InternetAddress.tryParse(stripped);
  if (addr == null) return false;
  final b = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && b.length == 4) {
    if (b[0] == 10) return true;
    if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
    if (b[0] == 192 && b[1] == 168) return true;
    return false;
  }
  if (addr.type == InternetAddressType.IPv6 && b.length == 16) {
    return (b[0] & 0xfe) == 0xfc;
  }
  return false;
}

/// Whether a Monitor URL candidate points at a private LAN IP.
bool isPrivateLanMonitorUrl(String raw) {
  final uri = parseMonitorCandidateUri(raw);
  if (uri == null) return false;
  return isPrivateLanHost(uri.host);
}

/// Suggests a contextual route setup action for a failed network connection
/// when all enabled routes on [spi] are still direct (no hops configured).
///
/// Matches strictly on typed network-layer errors (`SSHErrType.connect` and
/// `MonitorHttpErrType.net`) rather than error strings.
RouteQuickAction? suggestRouteActionForFailedConnection({
  required Err? err,
  required Spi spi,
  required Map<String, Node> nodesById,
}) {
  final isNetworkFailure = switch (err) {
    SSHErr(type: SSHErrType.connect) => true,
    MonitorHttpErr(type: MonitorHttpErrType.net) => true,
    _ => false,
  };
  if (!isNetworkFailure) return null;

  final enabledNodes = <Node>[];
  for (final r in spi.routes) {
    if (!r.enabled) continue;
    final n = nodesById[r.nodeId];
    if (n != null) enabledNodes.add(n);
  }
  if (enabledNodes.isEmpty) return null;
  if (enabledNodes.any((n) => n is LocalNode || n.via != null)) {
    return null;
  }

  var hasPrivateLan = false;
  for (final node in enabledNodes) {
    final host = switch (node) {
      SshNode(:final host) => host,
      MonitorNode(:final url) => url.host,
      _ => '',
    };
    if (host.isEmpty) continue;
    if (isTailnetHost(host)) return RouteQuickAction.tailscale;
    if (isPrivateLanHost(host)) hasPrivateLan = true;
  }
  if (hasPrivateLan) return RouteQuickAction.multiRoute;
  return RouteQuickAction.via;
}
