import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/service/scoped_token.dart';
import 'package:server_box/core/service/watch_sync_codec.dart';
import 'package:server_box/data/model/server/monitor/agent_endpoint.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/stores.dart';

typedef PersistedWatchLegacy = ({
  String endpoint,
  int expiresAt,
  String? replacementNodeId,
  int? deliveredStamp,
});

final class PendingWatchLegacyCleanup {
  PendingWatchLegacyCleanup({
    required this.spi,
    required this.endpoint,
    required this.legacyEndpoint,
    required this.replacementToken,
  });

  final Spi spi;
  final DirectMonitorEndpoint endpoint;
  final String legacyEndpoint;
  final String replacementToken;
  int? deliveredStamp;
  int attempts = 0;
  DateTime? deadline;
  bool inFlight = false;
  Timer? retryTimer;

  void cancelTimer() {
    retryTimer?.cancel();
    retryTimer = null;
  }
}

/// Manages legacy `watch:$serverId` ACK migration state, `sync_state` journal
/// persistence, prior-context discovery, and bounded post-ACK revocation
/// retries on behalf of `WatchSync`.
final class WatchLegacyCoordinator {
  WatchLegacyCoordinator({
    required this._isDisposed,
    required this._isContextSeeded,
    required this._isDeleting,
    required this._hasSlotPendingLegacyRevoke,
    required this._slotNeedsLegacyUpgrade,
    required this._now,
    required this._revokeRetryDelay,
    required this._revokeCredentialTtl,
    required this._maxRevokeRetries,
    required this._lookupServer,
    required this._readExistingTokens,
    required this._revokeEndpoint,
    required this._queueSlotRevoke,
    required this._legacyClientId,
  });

  /// Non-secret metadata persisted in `sync_state` recording unrevoked legacy
  /// `watch:$serverId` issuers across app restarts until DELETE succeeds or
  /// the token expires.
  static const _pendingLegacyMetaKey = 'local:watch_pending_legacy_revokes';

  static final _legacyJournal =
      PendingLegacyJournal<String, PersistedWatchLegacy>(
        storageKey: _pendingLegacyMetaKey,
        decodeEntry: (serverId, val) {
          final ep = val['endpoint'];
          if (ep is! String || ep.isEmpty) return null;
          final exp = val['expiresAt'];
          final repNode = val['replacementNodeId'];
          final delStamp = val['deliveredStamp'];
          return (
            key: serverId,
            value: (
              endpoint: normalizeAgentEndpoint(ep),
              expiresAt: exp is num ? exp.toInt() : 0,
              replacementNodeId: repNode is String && repNode.isNotEmpty
                  ? repNode
                  : null,
              deliveredStamp: delStamp is num ? delStamp.toInt() : null,
            ),
          );
        },
        encodeEntry: (serverId, value) => MapEntry(serverId, {
          'endpoint': value.endpoint,
          'expiresAt': value.expiresAt,
          'replacementNodeId': ?value.replacementNodeId,
          'deliveredStamp': ?value.deliveredStamp,
        }),
      );

  final bool Function() _isDisposed;
  final bool Function() _isContextSeeded;
  final bool Function(String serverId) _isDeleting;
  final bool Function(String serverId) _hasSlotPendingLegacyRevoke;
  final bool Function(ScopedEndpointSlotKey key) _slotNeedsLegacyUpgrade;
  final DateTime Function() _now;
  final Duration _revokeRetryDelay;
  final Duration _revokeCredentialTtl;
  final int _maxRevokeRetries;
  final Spi? Function(String serverId) _lookupServer;
  final Future<
    ({
      Map<ScopedEndpointSlotKey, ScopedToken> endpoints,
      Map<String, ScopedToken> legacy,
    })?
  >
  Function()
  _readExistingTokens;
  final Future<void> Function(
    Spi spi,
    DirectMonitorEndpoint ep, {
    required String clientId,
    String? endpointOverride,
  })
  _revokeEndpoint;
  final void Function(
    Spi spi,
    DirectMonitorEndpoint ep, {
    required String clientId,
    required String? endpointOverride,
    bool reusePending,
  })
  _queueSlotRevoke;
  final String Function(String serverId) _legacyClientId;

  /// Legacy `watch:$serverId` revocations deferred until the watch confirms
  /// Keychain storage of the replacement per-node token (via `ackContext`), and
  /// kept active through bounded retries until DELETE succeeds.
  final Map<ScopedEndpointSlotKey, PendingWatchLegacyCleanup> _pendingCleanups =
      {};

  /// Legacy `watch:$serverId` tokens observed in prior delivered watch context
  /// or restored from persisted `sync_state` metadata (retained until DELETE
  /// succeeds or known expiry).
  final Map<String, ScopedToken> _priorLegacyTokens = {};

  /// Server IDs whose legacy `watch:$serverId` token has been confirmed
  /// revoked by a successful DELETE in this run.
  final Set<String> _handledLegacyServers = {};

  /// Most recent watch-confirmed `ackContext` timestamps by `(serverId, nodeId)`
  /// slot key, so an ACK arriving while a context write is still returning is
  /// never dropped and server IDs containing `:` cannot collide.
  final Map<ScopedEndpointSlotKey, int> _ackedEndpointStamps = {};

  var priorLegacyDiscovered = false;
  var _persistedLegacyLoaded = false;

  ScopedToken? priorTokenFor(String serverId) => _priorLegacyTokens[serverId];

  PendingWatchLegacyCleanup? pendingCleanupAt(ScopedEndpointSlotKey key) =>
      _pendingCleanups[key];

  PendingWatchLegacyCleanup? takePendingCleanup(ScopedEndpointSlotKey key) {
    final removed = _pendingCleanups.remove(key);
    removed?.cancelTimer();
    return removed;
  }

  bool hasActiveRevokeFor(String serverId) =>
      _hasSlotPendingLegacyRevoke(serverId) ||
      _pendingCleanups.keys.any((k) => k.$1 == serverId);

  void markHandled(String serverId) {
    _priorLegacyTokens.remove(serverId);
    _removePersistedPendingLegacy(serverId);
    _handledLegacyServers.add(serverId);
  }

  void ensurePersistedLoaded() {
    if (_persistedLegacyLoaded || !Stores.isReady) return;
    final persisted = readPersisted();
    if (persisted == null) return;
    _persistedLegacyLoaded = true;
    final nowSec = _now().millisecondsSinceEpoch ~/ 1000;
    var pruned = false;
    final kept = <String, PersistedWatchLegacy>{};
    for (final entry in persisted.entries) {
      final serverExists = Stores.server.fetchOneRaw(entry.key) != null;
      if (_handledLegacyServers.contains(entry.key) ||
          (!serverExists && !_isDeleting(entry.key)) ||
          (entry.value.expiresAt > 0 && nowSec >= entry.value.expiresAt)) {
        pruned = true;
        continue;
      }
      kept[entry.key] = entry.value;
      _priorLegacyTokens.putIfAbsent(
        entry.key,
        () => ScopedToken.held(
          endpoint: entry.value.endpoint,
          expiresAt: entry.value.expiresAt,
          legacySlot: true,
        ),
      );
    }
    if (pruned) _writePersistedPendingLegacy(kept);
  }

  Map<String, PersistedWatchLegacy>? readPersisted() => _legacyJournal.read();

  bool _writePersistedPendingLegacy(
    Map<String, PersistedWatchLegacy> entries,
  ) => _legacyJournal.write(entries);

  bool _upsertPersistedPendingLegacy(
    String serverId,
    String endpoint,
    int expiresAt, {
    String? replacementNodeId,
    int? deliveredStamp,
  }) => _legacyJournal.upsert(
    serverId,
    (prev) => (
      endpoint: normalizeAgentEndpoint(endpoint),
      expiresAt: expiresAt,
      replacementNodeId: replacementNodeId ?? prev?.replacementNodeId,
      deliveredStamp: deliveredStamp ?? prev?.deliveredStamp,
    ),
  );

  void _removePersistedPendingLegacy(String serverId) {
    _legacyJournal.remove(serverId);
  }

  /// Filters newly observed legacy tokens from context discovery, persists
  /// active issuers in `sync_state`, and returns the still-active legacy map.
  Map<String, ScopedToken> recordDiscoveredLegacy(
    Map<String, ScopedToken> legacy,
  ) {
    final activeLegacy = <String, ScopedToken>{
      for (final entry in legacy.entries)
        if (!_handledLegacyServers.contains(entry.key) &&
            !hasActiveRevokeFor(entry.key))
          entry.key: entry.value,
    };
    for (final entry in activeLegacy.entries) {
      _priorLegacyTokens.putIfAbsent(entry.key, () => entry.value);
      _upsertPersistedPendingLegacy(
        entry.key,
        entry.value.endpoint,
        entry.value.expiresAt,
      );
    }
    return activeLegacy;
  }

  /// Defers revoking the pre-#2107 `watch:$serverId` token until the watch
  /// acknowledges persisting the replacement per-node token in Keychain.
  void registerPostUpgradeCleanup({
    required Spi spi,
    required DirectMonitorEndpoint endpoint,
    required String legacyEndpoint,
    required String replacementToken,
  }) {
    final slotKey = (spi.id, endpoint.nodeId);
    final priorExp = _priorLegacyTokens[spi.id]?.expiresAt ?? 0;
    _upsertPersistedPendingLegacy(spi.id, legacyEndpoint, priorExp);
    _pendingCleanups.remove(slotKey)?.cancelTimer();
    _pendingCleanups[slotKey] = PendingWatchLegacyCleanup(
      spi: spi,
      endpoint: endpoint,
      legacyEndpoint: legacyEndpoint,
      replacementToken: replacementToken,
    );
  }

  Future<void> revokeLegacyEndpointFromPriorContext(
    Spi spi,
    DirectMonitorEndpoint endpoint,
  ) async {
    ensurePersistedLoaded();
    final existing = await _readExistingTokens();
    if (_isDisposed() || existing == null) return;
    final (endpoints: _, :legacy) = existing;
    priorLegacyDiscovered = true;
    for (final entry in legacy.entries) {
      if (_handledLegacyServers.contains(entry.key)) continue;
      _priorLegacyTokens.putIfAbsent(entry.key, () => entry.value);
      _upsertPersistedPendingLegacy(
        entry.key,
        entry.value.endpoint,
        entry.value.expiresAt,
      );
    }
    final priorLegacy = _priorLegacyTokens[spi.id];
    if (priorLegacy == null || priorLegacy.endpoint != endpoint.endpoint) {
      return;
    }
    _queueSlotRevoke(
      spi,
      endpoint,
      clientId: _legacyClientId(spi.id),
      endpointOverride: priorLegacy.endpoint,
      reusePending: false,
    );
  }

  void queuePriorLegacyRevoke(
    Spi spi,
    List<DirectMonitorEndpoint> endpoints,
    ScopedToken legacyToken, {
    List<DirectMonitorEndpoint>? preDeleteSnapshot,
  }) {
    final target = verifiedMonitorEndpointFor(
      spi,
      legacyToken.endpoint,
      preferredEndpoints: endpoints,
      preDeleteSnapshot: preDeleteSnapshot,
    );
    if (target == null) {
      Loggers.app.info(
        'Skipping legacy watch revoke for ${spi.id}: no matching credential '
        'for ${legacyToken.endpoint}',
      );
      return;
    }
    _queueSlotRevoke(
      spi,
      target,
      clientId: _legacyClientId(spi.id),
      endpointOverride: legacyToken.endpoint,
      reusePending: true,
    );
  }

  Future<void> revokeLegacyFromPriorContext(
    Spi spi,
    List<DirectMonitorEndpoint> fallbackEndpoints, {
    List<DirectMonitorEndpoint>? preDeleteSnapshot,
  }) async {
    ensurePersistedLoaded();
    final existing = await _readExistingTokens();
    if (_isDisposed() || existing == null) return;
    final (endpoints: _, :legacy) = existing;
    priorLegacyDiscovered = true;
    for (final entry in legacy.entries) {
      if (_handledLegacyServers.contains(entry.key)) continue;
      _priorLegacyTokens.putIfAbsent(entry.key, () => entry.value);
      _upsertPersistedPendingLegacy(
        entry.key,
        entry.value.endpoint,
        entry.value.expiresAt,
      );
    }
    final priorLegacy = _priorLegacyTokens[spi.id];
    if (priorLegacy == null) return;
    final current = SpiRouteQuery.directMonitorEndpointsOf(spi);
    queuePriorLegacyRevoke(
      spi,
      current.isNotEmpty ? current : fallbackEndpoints,
      priorLegacy,
      preDeleteSnapshot: preDeleteSnapshot,
    );
  }

  /// Persists a durable issuer record in `sync_state` for every unrevoked,
  /// unexpired legacy token omitted or replaced by [payload] (along with any
  /// replacement node/revision delivered in [payload]). Returns false if full
  /// watch context seeding has not yet succeeded or if SQLite persistence
  /// fails, deferring context overwrite while the context is still the only
  /// record of existing tokens.
  bool persistPendingBeforeWrite(Map<String, dynamic> payload) {
    if (!_isContextSeeded()) return false;
    if (_priorLegacyTokens.isEmpty && _pendingCleanups.isEmpty) {
      return true;
    }
    final stamp = switch (payload['ts']) {
      final num v => v.toInt(),
      _ => 0,
    };
    final nowSec = _now().millisecondsSinceEpoch ~/ 1000;
    final delivered = extractDeliveredWatchReplacementTokens(payload);
    final preservedLegacyEndpoints = extractCarriedLegacyWatchEndpoints(
      payload,
    );

    final deliveredByServer =
        <String, (ScopedEndpointSlotKey, PendingWatchLegacyCleanup)>{};
    for (final entry in _pendingCleanups.entries) {
      final key = entry.key;
      final pending = entry.value;
      if (delivered[key] != pending.replacementToken) continue;
      deliveredByServer[key.$1] = (key, pending);
      final serverId = key.$1;
      final priorExp = _priorLegacyTokens[serverId]?.expiresAt ?? 0;
      final ok = _upsertPersistedPendingLegacy(
        serverId,
        pending.legacyEndpoint,
        priorExp,
        replacementNodeId: key.$2,
        deliveredStamp: pending.deliveredStamp ?? stamp,
      );
      if (!ok) return false;
    }

    for (final entry in _priorLegacyTokens.entries) {
      final serverId = entry.key;
      final legacyTok = entry.value;
      if (_handledLegacyServers.contains(serverId)) continue;
      if (legacyTok.expiresAt > 0 && nowSec >= legacyTok.expiresAt) continue;
      if (deliveredByServer.containsKey(serverId)) continue;
      final carried = preservedLegacyEndpoints[serverId];
      if (carried != null && carried.contains(legacyTok.endpoint)) continue;
      final ok = _upsertPersistedPendingLegacy(
        serverId,
        legacyTok.endpoint,
        legacyTok.expiresAt,
      );
      if (!ok) return false;
    }
    return true;
  }

  void markDeliveredCleanups(Map<String, dynamic> payload) {
    if (_pendingCleanups.isEmpty) return;
    final stamp = switch (payload['ts']) {
      final num v => v.toInt(),
      _ => 0,
    };
    final delivered = extractDeliveredWatchReplacementTokens(payload);
    for (final entry in List.of(_pendingCleanups.entries)) {
      final key = entry.key;
      final pending = entry.value;
      if (delivered[key] == pending.replacementToken) {
        pending.deliveredStamp ??= stamp;
        final ackStamp = _ackedEndpointStamps[key];
        final stampMatches =
            ackStamp != null &&
            (pending.deliveredStamp! <= 0 ||
                ackStamp >= pending.deliveredStamp!);
        if (stampMatches && !pending.inFlight && pending.retryTimer == null) {
          unawaited(_runLegacyCleanup(key, pending));
        }
      }
    }
  }

  /// Processes a watch-side `ackContext` confirming which structured
  /// `(serverId, nodeId)` endpoints the watch Keychain persisted, then starts
  /// legacy `watch:$serverId` revocation for those confirmed servers.
  ///
  /// Returns false when recovery could not read the SQLite journal so the
  /// watch keeps the ACK pending and retryable.
  bool handleWatchAck(Map<String, dynamic> ack) {
    if (_isDisposed() || !Stores.isReady || ack['action'] != 'ackContext') {
      return false;
    }
    ensurePersistedLoaded();
    final storedEndpoints = parseWatchAckEndpoints(ack);
    if (storedEndpoints.isEmpty) return false;
    for (final entry in storedEndpoints.entries) {
      final prev = _ackedEndpointStamps[entry.key];
      if (prev == null || entry.value > prev) {
        _ackedEndpointStamps[entry.key] = entry.value;
      }
    }

    final startedServers = <String>{};
    for (final entry in List.of(_pendingCleanups.entries)) {
      final key = entry.key;
      final pending = entry.value;
      final deliveredStamp = pending.deliveredStamp;
      if (deliveredStamp == null) continue;
      final epAckStamp = storedEndpoints[key];
      if (epAckStamp == null) continue;
      if (deliveredStamp > 0 && epAckStamp < deliveredStamp) continue;
      startedServers.add(key.$1);
      if (pending.inFlight || pending.retryTimer != null) continue;
      unawaited(_runLegacyCleanup(key, pending));
    }

    // Also flush persisted legacy revocations surviving a phone restart ONLY
    // when the replayed ACK matches the exact persisted replacement delivery
    // node ID and revision for that legacy issuer (never an older ACK from a
    // different agent previously bound to the same node ID).
    final persisted = readPersisted();
    if (persisted == null) return false;
    for (final entry in persisted.entries) {
      final serverId = entry.key;
      final record = entry.value;
      if (startedServers.contains(serverId) ||
          _handledLegacyServers.contains(serverId)) {
        continue;
      }
      final repNodeId = record.replacementNodeId;
      final deliveredStamp = record.deliveredStamp;
      final epAckStamp = repNodeId == null
          ? null
          : storedEndpoints[(serverId, repNodeId)];
      if (repNodeId == null ||
          deliveredStamp == null ||
          epAckStamp == null ||
          (deliveredStamp > 0 && epAckStamp < deliveredStamp)) {
        continue;
      }
      if (_slotNeedsLegacyUpgrade((serverId, repNodeId))) continue;
      final spi = _lookupServer(serverId);
      if (spi == null) continue;
      final eps = SpiRouteQuery.directMonitorEndpointsOf(spi);
      final repEp = eps.where((e) => e.nodeId == repNodeId).firstOrNull;
      if (repEp == null) continue;
      final sameAgent = repEp.withLegacyPeer.any(
        (e) => e.endpoint == record.endpoint,
      );
      if (!sameAgent) continue;
      final credEp = verifiedMonitorEndpointFor(
        spi,
        record.endpoint,
        preferredEndpoints: eps,
      );
      if (credEp == null) continue;
      final slotKey = (serverId, repNodeId);
      if (_pendingCleanups.containsKey(slotKey)) continue;
      final cleanup = PendingWatchLegacyCleanup(
        spi: spi,
        endpoint: credEp,
        legacyEndpoint: record.endpoint,
        replacementToken: '',
      )..deliveredStamp = deliveredStamp;
      _pendingCleanups[slotKey] = cleanup;
      unawaited(_runLegacyCleanup(slotKey, cleanup));
    }
    return true;
  }

  /// Runs bounded retries for post-upgrade legacy `watch:$serverId` revocation
  /// without clearing the working replacement token. Keeps the legacy issuer
  /// persisted in `sync_state` and [_priorLegacyTokens] if DELETE fails so a
  /// later exclusion, deletion, or restart still revokes the old credential.
  Future<void> _runLegacyCleanup(
    ScopedEndpointSlotKey key,
    PendingWatchLegacyCleanup pending,
  ) async {
    if (_isDisposed() || !identical(_pendingCleanups[key], pending)) return;
    pending.inFlight = true;
    pending.deadline ??= _now().add(_revokeCredentialTtl);
    var succeeded = false;
    try {
      await _revokeEndpoint(
        pending.spi,
        pending.endpoint,
        clientId: _legacyClientId(pending.spi.id),
        endpointOverride: pending.legacyEndpoint,
      );
      succeeded = true;
    } catch (e, s) {
      Loggers.app.info(
        'Legacy watch token cleanup for ${pending.spi.id} failed',
        e,
        s,
      );
    }
    pending.inFlight = false;
    if (_isDisposed() || !identical(_pendingCleanups[key], pending)) return;
    if (succeeded) {
      _pendingCleanups.remove(key);
      markHandled(key.$1);
      return;
    }
    final now = _now();
    final deadline = pending.deadline!;
    if (pending.attempts < _maxRevokeRetries && now.isBefore(deadline)) {
      pending.attempts++;
      final remaining = deadline.difference(now);
      final delay = _revokeRetryDelay < remaining
          ? _revokeRetryDelay
          : remaining;
      pending.retryTimer = Timer(delay, () {
        pending.retryTimer = null;
        unawaited(_runLegacyCleanup(key, pending));
      });
      return;
    }
    // Exhausted background retries: release the pre-edit `Spi` snapshot, but
    // keep the legacy endpoint persisted (and NOT marked handled) so a later
    // exclusion, deletion, or restart still revokes `watch:$serverId`.
    _pendingCleanups.remove(key);
    final priorExp = _priorLegacyTokens[key.$1]?.expiresAt ?? 0;
    _priorLegacyTokens.putIfAbsent(
      key.$1,
      () => ScopedToken.held(
        endpoint: pending.legacyEndpoint,
        expiresAt: priorExp,
        legacySlot: true,
      ),
    );
    _upsertPersistedPendingLegacy(key.$1, pending.legacyEndpoint, priorExp);
  }

  void dispose() {
    _priorLegacyTokens.clear();
    _handledLegacyServers.clear();
    _ackedEndpointStamps.clear();
    for (final pending in _pendingCleanups.values) {
      pending.cancelTimer();
    }
    _pendingCleanups.clear();
  }
}
