import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/service/scoped_token.dart';
import 'package:server_box/data/model/server/monitor/agent_endpoint.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

/// Bumped when the Watch payload shape changes in a way an older watch app
/// cannot read. Additive changes (such as `endpoints`) do not need a bump.
const watchPayloadVersion = 3;

/// Builds the Apple Watch application-context payload as a pure function of
/// the selected server IDs and their ready tokens (#2107).
Map<String, dynamic> buildWatchPayload({
  required List<String> selectedIds,
  required Spi? Function(String id) lookup,
  Map<String, ScopedToken> tokens = const {},
  Map<ScopedEndpointSlotKey, ScopedToken>? endpointTokens,
  required int stamp,
}) {
  final servers = <Map<String, dynamic>>[];
  for (final id in selectedIds) {
    final spi = lookup(id);
    if (spi == null) continue;
    final directEndpoints = SpiRouteQuery.directMonitorEndpointsOf(spi);
    if (directEndpoints.isEmpty) continue;

    final ready = <(DirectMonitorEndpoint, ScopedToken)>[];
    for (var i = 0; i < directEndpoints.length; i++) {
      final ep = directEndpoints[i];
      final tok = endpointTokens != null
          ? endpointTokens[(id, ep.nodeId)]
          : (i == 0 ? tokens[id] : null);
      if (tok == null || tok.isEmpty) continue;
      ready.add((ep, tok));
    }
    if (ready.isEmpty) continue;

    final (firstEp, firstTok) = ready.first;
    // Publishing either member of a legacy primary/fallback pair keeps the
    // other address of that same agent.
    final legacyFallbackUrl = firstEp.legacyPeer?.url;
    servers.add({
      'id': spi.id,
      'name': spi.name,
      'addr': firstEp.url,
      'fallbackAddr': ?legacyFallbackUrl,
      'token': firstTok.token,
      'expiresAt': firstTok.expiresAt,
      'certSha256': ?firstEp.certSha256,
      'allowInsecure': firstEp.allowInsecure,
      'endpoints': [
        for (final (ep, tok) in ready)
          {
            'nodeId': ep.nodeId,
            'addr': ep.url,
            'token': tok.token,
            'expiresAt': tok.expiresAt,
            'certSha256': ?ep.certSha256,
            'allowInsecure': ep.allowInsecure,
            if (tok.legacySlot) 'legacy': true,
          },
      ],
    });
  }

  return {
    'v': watchPayloadVersion,
    'ts': stamp,
    'servers': servers,
  };
}

/// Parses previously delivered per-node and legacy `watch:$serverId` tokens
/// out of a raw WatchConnectivity application-context map.
({
  Map<ScopedEndpointSlotKey, ScopedToken> endpoints,
  Map<String, ScopedToken> legacy,
})
parseWatchContextTokens(Map<String, dynamic>? raw) {
  final endpoints = <ScopedEndpointSlotKey, ScopedToken>{};
  final legacy = <String, ScopedToken>{};
  final servers = raw?['servers'];
  if (servers is! List) return (endpoints: endpoints, legacy: legacy);
  for (final entry in servers.whereType<Map<Object?, Object?>>()) {
    final id = entry['id'];
    if (id is! String || id.isEmpty) continue;
    final eps = entry['endpoints'];
    if (eps is List && eps.isNotEmpty) {
      for (final ep in eps.whereType<Map<Object?, Object?>>()) {
        final nodeId = ep['nodeId'];
        final addr = ep['addr'];
        final token = ep['token'];
        if (nodeId is String &&
            nodeId.isNotEmpty &&
            addr is String &&
            token is String) {
          final parsed = ScopedToken(
            token: token,
            endpoint: normalizeAgentEndpoint(addr),
            expiresAt: switch (ep['expiresAt']) {
              final num v => v.toInt(),
              _ => 0,
            },
            legacySlot: ep['legacy'] == true,
          );
          if (parsed.legacySlot) {
            legacy[id] = parsed;
          } else {
            endpoints[(id, nodeId)] = parsed;
          }
        }
      }
      continue;
    }
    // Legacy pre-#2107 single-endpoint entry (`watch:$serverId`).
    if (entry['addr'] is String && entry['token'] is String) {
      legacy[id] = ScopedToken(
        token: entry['token'] as String,
        endpoint: normalizeAgentEndpoint(entry['addr'] as String),
        expiresAt: switch (entry['expiresAt']) {
          final num v => v.toInt(),
          _ => 0,
        },
        legacySlot: true,
      );
    }
  }
  return (endpoints: endpoints, legacy: legacy);
}

/// Extracts normalized legacy endpoint URLs still carried forward in [payload].
Map<String, Set<String>> extractCarriedLegacyWatchEndpoints(
  Map<String, dynamic> payload,
) {
  final servers = payload['servers'];
  if (servers is! List) return const {};
  final carried = <String, Set<String>>{};
  for (final entry in servers.whereType<Map<Object?, Object?>>()) {
    final serverId = entry['id'];
    final eps = entry['endpoints'];
    if (serverId is! String || eps is! List) continue;
    for (final ep in eps.whereType<Map<Object?, Object?>>()) {
      if (ep['legacy'] != true) continue;
      final token = ep['token'];
      final addr = ep['addr'];
      if (token is String && token.isNotEmpty && addr is String) {
        final norm = normalizeAgentEndpoint(addr);
        if (norm.isNotEmpty) {
          (carried[serverId] ??= <String>{}).add(norm);
        }
      }
    }
  }
  return carried;
}

/// Extracts non-legacy per-node replacement tokens delivered in [payload].
Map<ScopedEndpointSlotKey, String> extractDeliveredWatchReplacementTokens(
  Map<String, dynamic> payload,
) {
  final servers = payload['servers'];
  if (servers is! List) return const {};
  final delivered = <ScopedEndpointSlotKey, String>{};
  for (final entry in servers.whereType<Map<Object?, Object?>>()) {
    final serverId = entry['id'];
    final eps = entry['endpoints'];
    if (serverId is! String || eps is! List) continue;
    for (final ep in eps.whereType<Map<Object?, Object?>>()) {
      final nodeId = ep['nodeId'];
      final token = ep['token'];
      if (nodeId is String && token is String && ep['legacy'] != true) {
        delivered[(serverId, nodeId)] = token;
      }
    }
  }
  return delivered;
}

/// Parses watch-confirmed `(serverId, nodeId) -> ts` entries from an
/// `ackContext` message, returning an empty map when malformed or empty.
Map<ScopedEndpointSlotKey, int> parseWatchAckEndpoints(
  Map<String, dynamic> ack,
) {
  final ackStamp = switch (ack['ts']) {
    final num v => v.toInt(),
    _ => 0,
  };
  final rawEndpoints = ack['storedEndpoints'];
  if (rawEndpoints is! List) return const {};
  final storedEndpoints = <ScopedEndpointSlotKey, int>{};
  for (final raw in rawEndpoints) {
    if (raw is! Map<Object?, Object?>) continue;
    final serverId = raw['serverId'];
    final nodeId = raw['nodeId'];
    if (serverId is String &&
        serverId.isNotEmpty &&
        nodeId is String &&
        nodeId.isNotEmpty) {
      final epStamp = switch (raw['ts']) {
        final num v => v.toInt(),
        _ => ackStamp,
      };
      final slotKey = (serverId, nodeId);
      final prev = storedEndpoints[slotKey];
      if (prev == null || epStamp > prev) {
        storedEndpoints[slotKey] = epStamp;
      }
    }
  }
  return storedEndpoints;
}
