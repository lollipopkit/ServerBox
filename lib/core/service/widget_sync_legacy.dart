import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:meta/meta.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/service/scoped_token.dart';
import 'package:server_box/data/model/server/monitor/agent_endpoint.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/local_sync_state.dart';
import 'package:server_box/data/store/stores.dart';

typedef WidgetUpgradedSlotMeta = ({
  String nodeId,
  String endpoint,
  int expiresAt,
  String? installationId,

  /// What it was issued to (`WidgetSync._loginDigest`); null for one of an
  /// older build.
  String? login,
});

typedef WidgetPendingLegacyKey = (String serverId, String clientId);

typedef WidgetPendingLegacyMeta = ({
  String serverId,
  String clientId,
  String? legacyNodeId,
  String endpoint,
  int expiresAt,
  bool confirmed,
  String? replacementNodeId,
});

typedef WidgetHeldTokenState = ({
  Map<ScopedEndpointSlotKey, ScopedToken> endpoints,
  Map<ScopedEndpointSlotKey, ScopedToken> rawNativeEndpoints,
  Map<String, ScopedToken> legacy,
  Map<String, String> legacyClientIds,
  Map<String, String?> legacyNodeIds,
  Map<String, String> legacyRawAddrs,
  String installId,
  bool readOk,
});

typedef WidgetClassifiedNativeToken = ({
  String serverId,
  String rawEndpoint,
  String endpoint,
  int expiresAt,
  String? rawNodeId,
  String? resolvedNodeId,
  String clientId,
  bool isCurrent,
  bool hasNativeClientId,
});

/// Unified immutable candidate describing a legacy widget credential to
/// journal and revoke after native persistence is confirmed (upgraded in
/// place, displaced by primary endpoint change, or removed from published
/// servers).
@immutable
final class WidgetLegacyRevokeCandidate {
  const WidgetLegacyRevokeCandidate({
    required this.serverId,
    required this.legacyClientId,
    required this.legacyEndpoint,
    required this.legacyExpiresAt,
    this.legacyNodeId,
    this.spi,
    this.endpoint,
    this.replacementToken,
    this.replacementNodeId,
  });

  final String serverId;
  final String legacyClientId;
  final String legacyEndpoint;
  final int legacyExpiresAt;
  final String? legacyNodeId;
  final Spi? spi;
  final DirectMonitorEndpoint? endpoint;
  final String? replacementToken;
  final String? replacementNodeId;
}

typedef WidgetJournaledPushState = ({
  Map<String, Map<String, dynamic>> preservedLegacyRows,
  List<WidgetLegacyRevokeCandidate> displacedLegacyAfterPublish,
  List<WidgetLegacyRevokeCandidate> removedLegacyAfterPublish,
});

String widgetScopedClientId(
  String serverId, [
  String? nodeId,
  String? installationId,
]) => scopedEndpointClientId('widget', serverId, nodeId, installationId);

String legacyWidgetClientIdFor(String serverId) => 'widget:$serverId';

String legacyScopedWidgetClientIdFor(String serverId, String nodeId) =>
    scopedEndpointClientId('widget', serverId, nodeId);

bool isSharedLegacyWidgetClientIdValue(String clientId) =>
    clientId.startsWith('widget2:');

String _legacyClientIdForMeta(
  String serverId,
  String nodeId,
  String? installationId,
) {
  if (installationId != null && installationId.isNotEmpty) {
    return widgetScopedClientId(serverId, nodeId, installationId);
  }
  return legacyScopedWidgetClientIdFor(serverId, nodeId);
}

List<Map<Object?, Object?>>? decodeNativeWidgetTokenEntries(String? raw) {
  if (raw == null) return null;
  if (raw.isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      Loggers.app.warning('Unexpected non-list widget token state payload');
      return null;
    }
    return decoded.whereType<Map<Object?, Object?>>().toList();
  } catch (e, s) {
    Loggers.app.warning('Could not decode the widget token state', e, s);
    return null;
  }
}

String? matchCurrentNodeForNativeClientId({
  required String serverId,
  required String endpoint,
  required String nativeClientId,
  required String currentInstallId,
  ({String nodeId, String endpoint, String? installationId})? upgraded,
  List<DirectMonitorEndpoint> Function(String serverId)? endpointsOfServer,
}) {
  if (upgraded != null &&
      upgraded.endpoint == endpoint &&
      nativeClientId ==
          widgetScopedClientId(serverId, upgraded.nodeId, currentInstallId)) {
    return upgraded.nodeId;
  }
  final endpoints = endpointsOfServer?.call(serverId) ?? const [];
  for (final ep in endpoints) {
    if (ep.endpoint == endpoint &&
        nativeClientId ==
            widgetScopedClientId(serverId, ep.nodeId, currentInstallId)) {
      return ep.nodeId;
    }
  }
  return null;
}

/// Classifies a single decoded native `widgetTokenState()` entry into this
/// installation's current `widget3:` slot or a legacy (`widget:`, shared
/// `widget2:`, or superseded `widget3:`) slot.
WidgetClassifiedNativeToken? classifyNativeWidgetTokenEntry(
  Map<Object?, Object?> entry, {
  required String currentInstallId,
  ({String nodeId, String endpoint, String? installationId})? upgraded,
  bool useUpgradedMetaFallback = true,
  List<DirectMonitorEndpoint> Function(String serverId)? endpointsOfServer,
}) {
  final id = entry['id'];
  final rawEndpoint = entry['endpoint'];
  if (id is! String || rawEndpoint is! String) return null;
  final endpoint = normalizeAgentEndpoint(rawEndpoint);
  final expiresAt = switch (entry['expiresAt']) {
    final num v => v.toInt(),
    _ => 0,
  };
  final rawNodeId = switch (entry['nodeId']) {
    final String v when v.isNotEmpty => v,
    _ => null,
  };
  final nativeClientId = switch (entry['clientId']) {
    final String v when v.isNotEmpty => v,
    _ => null,
  };
  final meta = useUpgradedMetaFallback ? upgraded : null;

  if (nativeClientId != null) {
    if (rawNodeId != null) {
      return (
        serverId: id,
        rawEndpoint: rawEndpoint,
        endpoint: endpoint,
        expiresAt: expiresAt,
        rawNodeId: rawNodeId,
        resolvedNodeId: rawNodeId,
        clientId: nativeClientId,
        isCurrent:
            nativeClientId ==
            widgetScopedClientId(id, rawNodeId, currentInstallId),
        hasNativeClientId: true,
      );
    }
    final matchedNodeId = matchCurrentNodeForNativeClientId(
      serverId: id,
      endpoint: endpoint,
      nativeClientId: nativeClientId,
      currentInstallId: currentInstallId,
      upgraded: meta,
      endpointsOfServer: endpointsOfServer,
    );
    final metaNodeId =
        meta != null && meta.endpoint == endpoint ? meta.nodeId : null;
    return (
      serverId: id,
      rawEndpoint: rawEndpoint,
      endpoint: endpoint,
      expiresAt: expiresAt,
      rawNodeId: null,
      resolvedNodeId: matchedNodeId ?? metaNodeId,
      clientId: nativeClientId,
      isCurrent: matchedNodeId != null,
      hasNativeClientId: true,
    );
  }

  if (rawNodeId != null) {
    if (meta != null &&
        meta.nodeId == rawNodeId &&
        meta.endpoint == endpoint) {
      final isCurrent = meta.installationId == currentInstallId;
      return (
        serverId: id,
        rawEndpoint: rawEndpoint,
        endpoint: endpoint,
        expiresAt: expiresAt,
        rawNodeId: rawNodeId,
        resolvedNodeId: rawNodeId,
        clientId: isCurrent
            ? widgetScopedClientId(id, rawNodeId, currentInstallId)
            : _legacyClientIdForMeta(id, meta.nodeId, meta.installationId),
        isCurrent: isCurrent,
        hasNativeClientId: false,
      );
    }
    // Legacy record written by an older publisher without `clientId` — treat
    // as a shared `widget2:` slot so it stays working until replaced by this
    // installation's `widget3:` token without revoking the shared slot.
    return (
      serverId: id,
      rawEndpoint: rawEndpoint,
      endpoint: endpoint,
      expiresAt: expiresAt,
      rawNodeId: rawNodeId,
      resolvedNodeId: rawNodeId,
      clientId: legacyScopedWidgetClientIdFor(id, rawNodeId),
      isCurrent: false,
      hasNativeClientId: false,
    );
  }

  // Single-endpoint native store confirmed a live credential for `id` at
  // `endpoint`. Local metadata distinguishes current `widget3:` slots from
  // legacy `widget2:` and `widget:` slots.
  if (meta != null && meta.endpoint == endpoint) {
    final isCurrent = meta.installationId == currentInstallId;
    return (
      serverId: id,
      rawEndpoint: rawEndpoint,
      endpoint: endpoint,
      expiresAt: expiresAt,
      rawNodeId: null,
      resolvedNodeId: meta.nodeId,
      clientId: isCurrent
          ? widgetScopedClientId(id, meta.nodeId, currentInstallId)
          : _legacyClientIdForMeta(id, meta.nodeId, meta.installationId),
      isCurrent: isCurrent,
      hasNativeClientId: false,
    );
  }

  return (
    serverId: id,
    rawEndpoint: rawEndpoint,
    endpoint: endpoint,
    expiresAt: expiresAt,
    rawNodeId: null,
    resolvedNodeId: null,
    clientId: legacyWidgetClientIdFor(id),
    isCurrent: false,
    hasNativeClientId: false,
  );
}

/// Manages upgraded-slot metadata, write-ahead legacy revocation journaling,
/// native token state classification, and post-publish legacy cleanup retries
/// on behalf of `WidgetSync`.
final class WidgetLegacyMigrator {
  WidgetLegacyMigrator({
    required this._isDisposed,
    required this._isDeleting,
    required this._isDeletedDuringPush,
    required this._lookupServer,
    required this._widgetEndpointsOf,
    required this._currentWidgetEndpointsOf,
    required this._ensureInstallationId,
    required this._readNativeTokenState,
    required this._revokeEndpoint,
  });

  /// Non-secret metadata stored in `sync_state` recording which `(nodeId,
  /// installationId)` a stored widget token belongs to, so single-endpoint
  /// native builds and per-node builds can distinguish current `widget3:`
  /// slots from legacy `widget:` and `widget2:` slots without re-minting or
  /// re-revoking on every push.
  static const _upgradedMetaKey = 'local:widget_upgraded_slots';

  /// Non-secret metadata persisted in `sync_state` recording unrevoked legacy
  /// `widget:$serverId` / `widget2:<hash>` issuers across failed DELETEs and
  /// restarts until revocation succeeds or the token expires.
  static const _pendingLegacyMetaKey = 'local:widget_pending_legacy_revokes';

  static final _legacyJournal =
      PendingLegacyJournal<WidgetPendingLegacyKey, WidgetPendingLegacyMeta>(
        storageKey: _pendingLegacyMetaKey,
        decodeEntry: (rawKey, m) {
          final endpoint = m['endpoint'];
          if (endpoint is! String || endpoint.isEmpty) return null;
          final rawServerId = m['serverId'];
          final serverId = rawServerId is String && rawServerId.isNotEmpty
              ? rawServerId
              : rawKey;
          final rawClientId = m['clientId'];
          final clientId = rawClientId is String && rawClientId.isNotEmpty
              ? rawClientId
              : legacyWidgetClientIdFor(serverId);
          final expiresAt = switch (m['expiresAt']) {
            final num v => v.toInt(),
            _ => 0,
          };
          final repNodeId = m['replacementNodeId'];
          final rawLegacyNodeId = m['legacyNodeId'];
          return (
            key: (serverId, clientId),
            value: (
              serverId: serverId,
              clientId: clientId,
              legacyNodeId:
                  rawLegacyNodeId is String && rawLegacyNodeId.isNotEmpty
                  ? rawLegacyNodeId
                  : null,
              endpoint: normalizeAgentEndpoint(endpoint),
              expiresAt: expiresAt,
              confirmed: m['confirmed'] != false,
              replacementNodeId: repNodeId is String && repNodeId.isNotEmpty
                  ? repNodeId
                  : null,
            ),
          );
        },
        encodeEntry: (key, value) => MapEntry(
          '${key.$1}\u0000${key.$2}',
          {
            'serverId': value.serverId,
            'clientId': value.clientId,
            'legacyNodeId': ?value.legacyNodeId,
            'endpoint': value.endpoint,
            'expiresAt': value.expiresAt,
            'confirmed': value.confirmed,
            'replacementNodeId': ?value.replacementNodeId,
          },
        ),
      );

  final bool Function() _isDisposed;
  final bool Function(String serverId) _isDeleting;
  final bool Function(String serverId) _isDeletedDuringPush;
  final Spi? Function(String serverId) _lookupServer;
  final List<DirectMonitorEndpoint> Function(Spi spi) _widgetEndpointsOf;
  final List<DirectMonitorEndpoint> Function(String serverId)
  _currentWidgetEndpointsOf;
  final String Function() _ensureInstallationId;
  final Future<String?> Function() _readNativeTokenState;
  final Future<bool> Function(
    Spi spi,
    DirectMonitorEndpoint ep, {
    required String clientId,
  })
  _revokeEndpoint;

  final _legacyCleanupInFlight = <WidgetPendingLegacyKey>{};

  static ({String nodeId, String endpoint, String? installationId})?
  _upgradedRef(WidgetUpgradedSlotMeta? meta) => meta == null
      ? null
      : (
          nodeId: meta.nodeId,
          endpoint: meta.endpoint,
          installationId: meta.installationId,
        );

  Map<String, WidgetUpgradedSlotMeta> readUpgradedMeta() {
    if (!Stores.isReady) return const {};
    final decoded = LocalSyncState.readJsonMap(
      _upgradedMetaKey,
      db: Stores.server.db,
    );
    if (decoded == null || decoded.isEmpty) return const {};
    final out = <String, WidgetUpgradedSlotMeta>{};
    for (final e in decoded.entries) {
      final raw = e.value;
      if (raw is! Map<Object?, Object?>) {
        Loggers.app.warning(
          'Skipping malformed entry "${e.key}" in sync_state["$_upgradedMetaKey"]',
        );
        continue;
      }
      final nodeId = raw['nodeId'];
      final endpoint = raw['endpoint'];
      if (nodeId is! String || endpoint is! String) continue;
      final installId = raw['installationId'];
      final login = raw['login'];
      out[e.key] = (
        nodeId: nodeId,
        endpoint: normalizeAgentEndpoint(endpoint),
        expiresAt: switch (raw['expiresAt']) {
          final num v => v.toInt(),
          _ => 0,
        },
        installationId: installId is String && installId.isNotEmpty
            ? installId
            : null,
        login: login is String && login.isNotEmpty ? login : null,
      );
    }
    return out;
  }

  void writeUpgradedMeta(Map<String, WidgetUpgradedSlotMeta> meta) {
    if (!Stores.isReady) return;
    LocalSyncState.writeJson(
      _upgradedMetaKey,
      {
        for (final e in meta.entries)
          e.key: {
            'nodeId': e.value.nodeId,
            'endpoint': e.value.endpoint,
            'expiresAt': e.value.expiresAt,
            'installationId': ?e.value.installationId,
            'login': ?e.value.login,
          },
      },
      db: Stores.server.db,
    );
  }

  bool _shouldPrunePendingLegacy(
    WidgetPendingLegacyKey key,
    WidgetPendingLegacyMeta value,
  ) {
    if (!Stores.isReady) return false;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final serverExists = Stores.server.fetchOneRaw(value.serverId) != null;
    return (!serverExists && !_isDeleting(value.serverId)) ||
        (value.expiresAt > 0 && nowSec >= value.expiresAt) ||
        isSharedLegacyWidgetClientIdValue(value.clientId);
  }

  Map<WidgetPendingLegacyKey, WidgetPendingLegacyMeta>?
  readPendingLegacyMeta() =>
      _legacyJournal.read(shouldPrune: _shouldPrunePendingLegacy);

  bool upsertPendingLegacyMeta(
    String serverId,
    String clientId,
    String endpoint,
    int expiresAt, {
    required bool confirmed,
    String? legacyNodeId,
    String? replacementNodeId,
    bool clearReplacementNodeId = false,
  }) => _legacyJournal.upsert(
    (serverId, clientId),
    (prev) => (
      serverId: serverId,
      clientId: clientId,
      legacyNodeId: legacyNodeId ?? prev?.legacyNodeId,
      endpoint: normalizeAgentEndpoint(endpoint),
      expiresAt: expiresAt,
      confirmed: confirmed || (prev?.confirmed ?? false),
      replacementNodeId: clearReplacementNodeId
          ? null
          : (replacementNodeId ?? prev?.replacementNodeId),
    ),
    shouldPrune: _shouldPrunePendingLegacy,
  );

  void removePendingLegacyMeta(String serverId, String clientId) {
    _legacyJournal.remove(
      (serverId, clientId),
      shouldPrune: _shouldPrunePendingLegacy,
    );
  }

  Future<void> revokeLegacyAndClearPending(
    Spi spi,
    DirectMonitorEndpoint ep, {
    required String clientId,
  }) async {
    final key = (spi.id, clientId);
    if (!_legacyCleanupInFlight.add(key)) return;
    try {
      final ok = await _revokeEndpoint(spi, ep, clientId: clientId);
      if (ok) removePendingLegacyMeta(spi.id, clientId);
    } finally {
      _legacyCleanupInFlight.remove(key);
    }
  }

  Future<void> retryPendingLegacyCleanups(
    List<Spi> servers, {
    Set<WidgetPendingLegacyKey> skipKeys = const {},
  }) async {
    final pending = readPendingLegacyMeta();
    if (pending == null || pending.isEmpty) return;
    final hasUnconfirmed = pending.values.any((e) => !e.confirmed);
    final nativeHeld = hasUnconfirmed ? await heldTokens() : null;
    if (_isDisposed() || !Stores.isReady) return;
    final byId = {for (final s in servers) s.id: s};
    for (final entry in pending.entries) {
      final key = entry.key;
      final serverId = key.$1;
      final clientId = key.$2;
      final record = entry.value;
      if (skipKeys.contains(key) ||
          _legacyCleanupInFlight.contains(key) ||
          _isDeleting(serverId) ||
          isSharedLegacyWidgetClientIdValue(clientId)) {
        continue;
      }
      var eligible = record.confirmed;
      if (!eligible && nativeHeld != null) {
        final repNodeId = record.replacementNodeId;
        final isV1Legacy = clientId == legacyWidgetClientIdFor(serverId);
        final confirmedV3 = repNodeId != null
            ? nativeHeld.endpoints[(serverId, repNodeId)]
            : nativeHeld.endpoints.entries
                  .where((e) => e.key.$1 == serverId)
                  .map((e) => e.value)
                  .firstOrNull;
        final rawStored = repNodeId != null
            ? nativeHeld.rawNativeEndpoints[(serverId, repNodeId)]
            : nativeHeld.rawNativeEndpoints.entries
                  .where((e) => e.key.$1 == serverId)
                  .map((e) => e.value)
                  .firstOrNull;
        final replacementVerified =
            confirmedV3 != null ||
            (isV1Legacy && rawStored != null) ||
            (rawStored != null &&
                ((rawStored.clientId != null &&
                        rawStored.clientId != clientId) ||
                    rawStored.endpoint != record.endpoint ||
                    (record.expiresAt > 0 &&
                        rawStored.expiresAt > record.expiresAt)));
        final removedFromNative =
            nativeHeld.readOk &&
            !byId.containsKey(serverId) &&
            !nativeHeld.legacy.containsKey(serverId) &&
            !nativeHeld.endpoints.keys.any((k) => k.$1 == serverId) &&
            !nativeHeld.rawNativeEndpoints.keys.any((k) => k.$1 == serverId);
        if (replacementVerified || removedFromNative) {
          eligible = true;
          upsertPendingLegacyMeta(
            serverId,
            clientId,
            record.endpoint,
            record.expiresAt,
            confirmed: true,
            replacementNodeId: replacementVerified ? repNodeId : null,
            clearReplacementNodeId: !replacementVerified,
          );
        }
      }
      if (!eligible) continue;
      final spi = byId[serverId] ?? _lookupServer(serverId);
      if (spi == null) continue;
      final match = verifiedMonitorEndpointFor(spi, record.endpoint);
      if (match == null) continue;
      unawaited(
        revokeLegacyAndClearPending(spi, match, clientId: clientId),
      );
    }
  }

  /// Resolves whether native widget storage or persisted pending cleanup
  /// metadata holds unrevoked, installation-owned legacy `widget:$serverId` or
  /// non-excluded `widget3:<hash>` tokens for [serverId], returning each
  /// `(endpoint, clientId, nodeId)` tuple. Shared cross-device `widget2:`
  /// slots are excluded so one installation cannot revoke another's live token.
  Future<List<({String endpoint, String clientId, String? nodeId})>>
  liveLegacyTargetsFor(
    String serverId, {
    Set<String> excludeClientIds = const {},
  }) async {
    final targets = <({String endpoint, String clientId, String? nodeId})>[];
    final seen = <(String, String)>{};
    void add(String endpoint, String clientId, {String? nodeId}) {
      if (isSharedLegacyWidgetClientIdValue(clientId) ||
          excludeClientIds.contains(clientId)) {
        return;
      }
      if (seen.add((endpoint, clientId))) {
        targets.add((endpoint: endpoint, clientId: clientId, nodeId: nodeId));
      }
    }

    final pending = readPendingLegacyMeta();
    if (pending != null) {
      for (final record in pending.values) {
        if (record.serverId == serverId) {
          add(
            record.endpoint,
            record.clientId,
            nodeId: record.legacyNodeId,
          );
        }
      }
    }

    final upgraded = _upgradedRef(readUpgradedMeta()[serverId]);
    final currentInstallId = _ensureInstallationId();
    final preEndpoints = _currentWidgetEndpointsOf(serverId);
    final entries = decodeNativeWidgetTokenEntries(
      await _readNativeTokenState(),
    );
    if (_isDisposed()) return const [];
    if (entries == null || entries.isEmpty) return targets;
    for (final entry in entries) {
      if (entry['id'] != serverId) continue;
      final classified = classifyNativeWidgetTokenEntry(
        entry,
        currentInstallId: currentInstallId,
        upgraded: upgraded,
        endpointsOfServer: (id) =>
            id == serverId ? preEndpoints : _currentWidgetEndpointsOf(id),
      );
      if (classified == null) continue;
      add(
        classified.endpoint,
        classified.clientId,
        nodeId: classified.resolvedNodeId,
      );
    }
    return targets;
  }

  Future<WidgetHeldTokenState> heldTokens({
    bool useUpgradedMetaFallback = true,
  }) async {
    final endpoints = <ScopedEndpointSlotKey, ScopedToken>{};
    final rawNativeEndpoints = <ScopedEndpointSlotKey, ScopedToken>{};
    final legacy = <String, ScopedToken>{};
    final legacyClientIds = <String, String>{};
    final legacyNodeIds = <String, String?>{};
    final legacyRawAddrs = <String, String>{};
    final currentInstallId = _ensureInstallationId();
    final upgradedMeta = useUpgradedMetaFallback
        ? readUpgradedMeta()
        : const <String, WidgetUpgradedSlotMeta>{};
    final entries = decodeNativeWidgetTokenEntries(
      await _readNativeTokenState(),
    );
    if (entries != null) {
      for (final entry in entries) {
        final serverId = entry['id'];
        final classified = classifyNativeWidgetTokenEntry(
          entry,
          currentInstallId: currentInstallId,
          upgraded: serverId is String
              ? _upgradedRef(upgradedMeta[serverId])
              : null,
          useUpgradedMetaFallback: useUpgradedMetaFallback,
          endpointsOfServer: _currentWidgetEndpointsOf,
        );
        if (classified == null) continue;
        if (classified.rawNodeId case final nodeId?) {
          rawNativeEndpoints[(classified.serverId, nodeId)] = ScopedToken.held(
            endpoint: classified.endpoint,
            expiresAt: classified.expiresAt,
            clientId: classified.hasNativeClientId ? classified.clientId : null,
          );
        }
        if (classified.isCurrent && classified.resolvedNodeId != null) {
          endpoints[(classified.serverId, classified.resolvedNodeId!)] =
              ScopedToken.held(
                endpoint: classified.endpoint,
                expiresAt: classified.expiresAt,
                clientId: classified.clientId,
              );
        } else {
          legacy[classified.serverId] = ScopedToken.held(
            endpoint: classified.endpoint,
            expiresAt: classified.expiresAt,
            legacySlot: true,
            clientId: classified.hasNativeClientId ? classified.clientId : null,
          );
          legacyClientIds[classified.serverId] = classified.clientId;
          legacyNodeIds[classified.serverId] = classified.resolvedNodeId;
          legacyRawAddrs[classified.serverId] = classified.rawEndpoint;
        }
      }
    }
    return (
      endpoints: endpoints,
      rawNativeEndpoints: rawNativeEndpoints,
      legacy: legacy,
      legacyClientIds: legacyClientIds,
      legacyNodeIds: legacyNodeIds,
      legacyRawAddrs: legacyRawAddrs,
      installId: currentInstallId,
      readOk: entries != null,
    );
  }

  /// Write-ahead journals every native legacy issuer that this outgoing
  /// payload will displace — whether by writing a replacement per-node token,
  /// changing the primary endpoint address, or removing a server from
  /// [published]. If journaling fails for a server, preserves that server's
  /// existing native row while continuing to publish all unaffected servers.
  WidgetJournaledPushState journalDisplacedLegacy({
    required WidgetHeldTokenState held,
    required List<Spi> published,
    required Map<ScopedEndpointSlotKey, ScopedToken> tokens,
    required Set<ScopedEndpointSlotKey> stale,
    required List<WidgetLegacyRevokeCandidate> legacyRevokesAfterPublish,
  }) {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final preservedLegacyRows = <String, Map<String, dynamic>>{};
    final displacedLegacyAfterPublish = <WidgetLegacyRevokeCandidate>[];
    final removedLegacyAfterPublish = <WidgetLegacyRevokeCandidate>[];
    final journaledLegacyKeys = <WidgetPendingLegacyKey>{};
    final publishedPrimaryNodes = <String, String>{
      for (final spi in published)
        if (_widgetEndpointsOf(spi).firstOrNull case final ep?)
          spi.id: ep.nodeId,
    };

    for (final spi in published) {
      final eps = _widgetEndpointsOf(spi);
      if (eps.isEmpty) continue;
      final ep = eps.first;
      final slotKey = (spi.id, ep.nodeId);
      final heldLegacy = held.legacy[spi.id];
      if (heldLegacy == null) continue;
      if (heldLegacy.expiresAt > 0 && nowSec >= heldLegacy.expiresAt) continue;
      final legacyClientId =
          held.legacyClientIds[spi.id] ?? legacyWidgetClientIdFor(spi.id);
      if (isSharedLegacyWidgetClientIdValue(legacyClientId)) continue;
      final legacyNodeId = held.legacyNodeIds[spi.id];
      final tok = tokens[slotKey];
      final hasReplacement =
          !stale.contains(slotKey) &&
          tok != null &&
          !tok.isEmpty &&
          !tok.legacySlot;
      final changesEndpoint = ep.endpoint != heldLegacy.endpoint;
      if (!hasReplacement && !changesEndpoint) continue;
      // If `sync_state` recovered mid-push and the replacement minted under
      // the exact same `clientId` that native already held, overwriting the
      // agent slot replaced it in-place — never schedule a DELETE for it.
      if (!changesEndpoint && hasReplacement && tok.clientId == legacyClientId) {
        continue;
      }
      final journaled = upsertPendingLegacyMeta(
        spi.id,
        legacyClientId,
        heldLegacy.endpoint,
        heldLegacy.expiresAt,
        confirmed: false,
        legacyNodeId: legacyNodeId,
        replacementNodeId: hasReplacement ? ep.nodeId : null,
        clearReplacementNodeId: !hasReplacement,
      );
      if (!journaled) {
        tokens.remove(slotKey);
        stale.add(slotKey);
        if (changesEndpoint) {
          final preservedAddr =
              held.legacyRawAddrs[spi.id] ?? heldLegacy.endpoint;
          preservedLegacyRows[spi.id] = {
            'id': spi.id,
            'name': spi.name,
            'addr': preservedAddr,
            'preserveStored': true,
            'expiresAt': 0,
            'endpoints': const <Map<String, dynamic>>[],
          };
        }
      } else {
        journaledLegacyKeys.add((spi.id, legacyClientId));
        if (changesEndpoint) {
          displacedLegacyAfterPublish.add(
            WidgetLegacyRevokeCandidate(
              serverId: spi.id,
              spi: spi,
              legacyClientId: legacyClientId,
              legacyNodeId: legacyNodeId,
              legacyEndpoint: heldLegacy.endpoint,
              legacyExpiresAt: heldLegacy.expiresAt,
              replacementNodeId: hasReplacement ? ep.nodeId : null,
            ),
          );
        }
      }
    }

    // Also journal every native legacy issuer whose server is leaving
    // `published` (for example because its only direct Monitor route became
    // proxied or disabled) before native removes the row from disk.
    final publishedIdSet = published.map((s) => s.id).toSet();
    for (final entry in held.legacy.entries) {
      final serverId = entry.key;
      final heldLegacy = entry.value;
      if (publishedIdSet.contains(serverId) ||
          _isDeleting(serverId) ||
          _isDeletedDuringPush(serverId)) {
        continue;
      }
      if (heldLegacy.expiresAt > 0 && nowSec >= heldLegacy.expiresAt) continue;
      final legacyClientId =
          held.legacyClientIds[serverId] ?? legacyWidgetClientIdFor(serverId);
      if (isSharedLegacyWidgetClientIdValue(legacyClientId)) continue;
      final legacyNodeId = held.legacyNodeIds[serverId];
      final journaled = upsertPendingLegacyMeta(
        serverId,
        legacyClientId,
        heldLegacy.endpoint,
        heldLegacy.expiresAt,
        confirmed: false,
        legacyNodeId: legacyNodeId,
        clearReplacementNodeId: true,
      );
      if (!journaled) {
        final preservedAddr =
            held.legacyRawAddrs[serverId] ?? heldLegacy.endpoint;
        final existingSpi = _lookupServer(serverId);
        preservedLegacyRows[serverId] = {
          'id': serverId,
          'name': existingSpi?.name ?? preservedAddr,
          'addr': preservedAddr,
          'preserveStored': true,
          'expiresAt': 0,
          'endpoints': const <Map<String, dynamic>>[],
        };
      } else {
        journaledLegacyKeys.add((serverId, legacyClientId));
        removedLegacyAfterPublish.add(
          WidgetLegacyRevokeCandidate(
            serverId: serverId,
            legacyClientId: legacyClientId,
            legacyNodeId: legacyNodeId,
            legacyEndpoint: heldLegacy.endpoint,
            legacyExpiresAt: heldLegacy.expiresAt,
          ),
        );
      }
    }

    for (final item in legacyRevokesAfterPublish) {
      final ep = item.endpoint!;
      final slotKey = (item.serverId, ep.nodeId);
      if (stale.contains(slotKey)) continue;
      if (journaledLegacyKeys.contains((item.serverId, item.legacyClientId))) {
        continue;
      }
      if (publishedPrimaryNodes[item.serverId] != ep.nodeId) continue;
      final tok = tokens[slotKey];
      if (tok == null || tok.token != item.replacementToken) continue;
      final journaled = upsertPendingLegacyMeta(
        item.serverId,
        item.legacyClientId,
        ep.endpoint,
        item.legacyExpiresAt,
        confirmed: false,
        legacyNodeId: item.legacyNodeId,
        replacementNodeId: ep.nodeId,
      );
      if (!journaled) {
        tokens.remove(slotKey);
        stale.add(slotKey);
      }
    }

    return (
      preservedLegacyRows: preservedLegacyRows,
      displacedLegacyAfterPublish: displacedLegacyAfterPublish,
      removedLegacyAfterPublish: removedLegacyAfterPublish,
    );
  }
}
