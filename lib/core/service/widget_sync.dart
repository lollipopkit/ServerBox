import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/service/scoped_token.dart';
import 'package:server_box/core/service/widget_sync_legacy.dart';
import 'package:server_box/core/utils/blake3.dart';
import 'package:server_box/core/utils/coalesced.dart';
import 'package:server_box/core/utils/secure_token.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/local_sync_state.dart';
import 'package:server_box/data/store/stores.dart';

typedef _MintedPushState = ({
  List<Spi> published,
  Map<ScopedEndpointSlotKey, ScopedToken> tokens,
  Set<ScopedEndpointSlotKey> stale,
  Map<ScopedEndpointSlotKey, String> mintedInstallIds,
  Map<ScopedEndpointSlotKey, String> mintedLogins,
  List<WidgetLegacyRevokeCandidate> legacyRevokesAfterPublish,
  bool needsRefreshPass,
});

typedef _PublishedPushState = ({
  bool persisted,
  Map<ScopedEndpointSlotKey, String> emittedTokens,
  Set<ScopedEndpointSlotKey> confirmedSlots,
  List<WidgetLegacyRevokeCandidate> confirmedRemovedLegacy,
});

/// Keeps the home-screen widgets' idea of the server list in step with this
/// app's, and gives them per-endpoint credentials to fetch with (#2107).
///
/// Only enabled direct `MonitorNode`s (`via == null`) are published; each
/// `(installationId, serverId, nodeId)` endpoint gets its own `widget3:<hash>`
/// token so multiple direct URLs on one server and multiple synced
/// installations (e.g. iPhone + Mac) never revoke each other. Legacy
/// single-slot `widget:$serverId` and superseded per-installation `widget3:`
/// slots held locally are migrated to the current `widget3:` and revoked once
/// native persistence is confirmed; shared cross-device `widget2:<hash>` slots
/// are left to expire naturally so staggered upgrades never revoke another
/// installation's live credential. Legacy top-level single-endpoint fields
/// continue to carry the first endpoint for older native widget builds.
final class WidgetSync {
  WidgetSync._()
    : _issueEndpointToken = null,
      _revokeEndpointToken = null,
      _writePayload = null,
      _writePayloadAck = null,
      _readTokenState = null,
      _installationIdOverride = null;

  @visibleForTesting
  WidgetSync.forTest({
    this._issueEndpointToken,
    this._revokeEndpointToken,
    this._writePayload,
    this._writePayloadAck,
    this._readTokenState,
    String? installationId,
  }) : _installationIdOverride = installationId;

  static final instance = WidgetSync._();

  /// Per-installation identifier stored locally in `sync_state` (never synced)
  /// so synced devices (e.g. iPhone + Mac) mint disjoint `widget3:` slots.
  static const _installationIdKey = 'local:widget_installation_id';

  /// Bumped when the payload shape changes in a way the native side cannot
  /// read. Additive changes (such as `endpoints`) do not need it — both sides
  /// ignore keys they do not know.
  static const payloadVersion = 1;

  /// Coalesces the burst of store events one server/node edit produces.
  static const _pushDebounce = Duration(milliseconds: 500);

  late final _storeDebouncer = MonitorStoreDebouncer(
    onTrigger: () => unawaited(push()),
    delay: _pushDebounce,
  );
  late final _pushes = Coalesced(_pushOnce);

  final Future<ScopedToken> Function(
    Spi,
    DirectMonitorEndpoint,
    String clientId,
  )?
  _issueEndpointToken;
  final Future<void> Function(
    Spi,
    DirectMonitorEndpoint,
    String clientId,
  )?
  _revokeEndpointToken;
  final Future<void> Function(String)? _writePayload;
  final Future<bool> Function(String)? _writePayloadAck;
  final Future<String?> Function()? _readTokenState;
  final String? _installationIdOverride;
  String? _persistedInstallationId;
  String? _ephemeralInstallationId;

  final _deletionGuard = ServerDeletionGuard();
  final _deletions = <String, Future<void>>{};
  final _edits = <ScopedEndpointSlotKey, Future<void>>{};

  late final _legacy = WidgetLegacyMigrator(
    isDisposed: () => _disposed,
    isDeleting: _isDeleting,
    isDeletedDuringPush: _deletedDuringPush.contains,
    lookupServer: _lookupServer,
    widgetEndpointsOf: _widgetEndpointsOf,
    currentWidgetEndpointsOf: _currentWidgetEndpointsOf,
    ensureInstallationId: ensureInstallationId,
    readNativeTokenState: _readNativeTokenState,
    revokeEndpoint: _revokeEndpoint,
  );

  /// The revokes in flight, settled: for a test that must not tear its
  /// stores down under one. Loops until no newly queued slot revokes remain.
  @visibleForTesting
  Future<void> get editsSettledForTest async {
    while (_edits.isNotEmpty) {
      await Future.wait(_edits.values.toList());
    }
  }

  /// Bumped by each edit, so a token minted before one is not published.
  final _editGens = <ScopedEndpointSlotKey, int>{};
  final _deletedDuringPush = <String>{};
  final _invalidatedSlots = <ScopedEndpointSlotKey>{};
  final _invalidatedServers = <String>{};

  bool get _supported =>
      _issueEndpointToken != null ||
      _revokeEndpointToken != null ||
      isIOS ||
      isMacOS ||
      isAndroid;

  bool _isDeleting(String serverId) =>
      _deletionGuard.isGuarded(serverId) || _deletions.containsKey(serverId);

  /// Direct Monitor endpoints consumed by native widget stores.
  ///
  /// Both Android and iOS widget stores persist a single primary endpoint per
  /// server (plus `fallbackAddr` when it is the derived legacy pair of that
  /// same agent), so issuing credentials only for the leading direct endpoint
  /// avoids minting unstored secondary tokens.
  static List<DirectMonitorEndpoint> _widgetEndpointsOf(Spi spi) {
    final eps = SpiRouteQuery.directMonitorEndpointsOf(spi);
    return eps.isEmpty ? const [] : [eps.first];
  }

  bool _canPublishServer(Spi spi) =>
      !_isDeleting(spi.id) &&
      !_deletedDuringPush.contains(spi.id) &&
      _currentWidgetEndpointsOf(spi.id).isNotEmpty;

  bool _canPublishSlot(Spi spi, String nodeId) =>
      !_isDeleting(spi.id) &&
      !_deletedDuringPush.contains(spi.id) &&
      _currentWidgetEndpointOf(spi.id, nodeId) != null;

  static Spi? _lookupServer(String serverId) =>
      Stores.isReady ? Stores.server.fetchOneRaw(serverId) : null;

  List<DirectMonitorEndpoint> _currentWidgetEndpointsOf(String serverId) {
    final spi = _lookupServer(serverId);
    if (spi == null) return const [];
    return _widgetEndpointsOf(spi);
  }

  DirectMonitorEndpoint? _currentWidgetEndpointOf(
    String serverId,
    String nodeId,
  ) {
    for (final ep in _currentWidgetEndpointsOf(serverId)) {
      if (ep.nodeId == nodeId) return ep;
    }
    return null;
  }

  Future<void> init() async {
    if (!_supported || _disposed || !Stores.isReady) return;
    _storeDebouncer.start();
    await push();
  }

  Future<void> push() {
    if (!_supported || _disposed) return Future.value();
    return _pushes();
  }

  DateTime? _lookedForMissing;

  /// For when the app is opened again. A widget whose credential its agent
  /// refused has dropped it and asks for just this: [push], if one is missing.
  Future<void> pushIfMissing() async {
    if (!_supported || _disposed || !Stores.isReady) return;
    final now = DateTime.now();
    if (_lookedForMissing case final last?
        when now.difference(last) < const Duration(minutes: 1)) {
      return;
    }
    _lookedForMissing = now;
    final servers = monitorServers();
    if (servers.isEmpty) return;
    final held = await _legacy.heldTokens();
    if (_disposed || !Stores.isReady || !held.readOk) return;
    final missing = servers.any(
      (spi) => _widgetEndpointsOf(spi).any(
        (ep) =>
            !held.endpoints.containsKey((spi.id, ep.nodeId)) &&
            !held.legacy.containsKey(spi.id),
      ),
    );
    if (missing) await push();
  }

  /// Tells one password of an agent's from another. Kept in `sync_state`,
  /// which is encrypted, as the password itself is.
  static String _loginDigest(DirectMonitorEndpoint ep) =>
      blake3HexDart(
        utf8.encode('${ep.endpoint}\x00${ep.pwd ?? ''}'),
      ).substring(0, 32);

  final _tokenStateRetry = BoundedBackoffRetry();
  final _publishRetry = BoundedBackoffRetry();
  var _disposed = false;

  @visibleForTesting
  bool get hasTokenStateRetryScheduledForTest => _tokenStateRetry.isScheduled;

  @visibleForTesting
  bool get hasPublishRetryScheduledForTest => _publishRetry.isScheduled;

  void _scheduleTokenStateRetry() {
    if (_disposed) return;
    _tokenStateRetry.schedule(() {
      if (_disposed) return;
      unawaited(push());
    });
  }

  void _schedulePublishRetry() {
    if (_disposed) return;
    _publishRetry.schedule(() {
      if (_disposed) return;
      unawaited(push());
    });
  }

  Future<void> _pushOnce() async {
    if (_disposed || !Stores.isReady) return;
    _deletedDuringPush.clear();
    final servers = monitorServers();
    final held = await _legacy.heldTokens();
    if (_disposed || !Stores.isReady) return;
    if (!held.readOk) {
      // Never publish a replacement server list when native token state could
      // not be read: dropping or overwriting a server whose legacy issuer was
      // not discovered would permanently strand its `widget:<id>` token on the
      // agent. Retry with bounded backoff instead.
      _scheduleTokenStateRetry();
      return;
    }
    _tokenStateRetry.reset();

    final minted = await _mintAndRevalidateTokens(servers, held);
    if (_disposed || !Stores.isReady) return;

    try {
      final journaled = _legacy.journalDisplacedLegacy(
        held: held,
        published: minted.published,
        tokens: minted.tokens,
        stale: minted.stale,
        legacyRevokesAfterPublish: minted.legacyRevokesAfterPublish,
      );
      final publishResult = await _publishAndConfirm(held, minted, journaled);
      if (_disposed || !Stores.isReady) return;
      _commitPostPublish(held, minted, journaled, publishResult);
    } catch (e, s) {
      Loggers.app.warning('Publish widget servers', e, s);
    } finally {
      if (!_disposed && Stores.isReady && minted.needsRefreshPass) {
        unawaited(push());
      }
    }
  }

  Future<_MintedPushState> _mintAndRevalidateTokens(
    List<Spi> servers,
    WidgetHeldTokenState held,
  ) async {
    final mintedAt = <ScopedEndpointSlotKey, int>{};
    final mintedInstallIds = <ScopedEndpointSlotKey, String>{};
    final mintedLogins = <ScopedEndpointSlotKey, String>{};
    final legacyRevokesAfterPublish = <WidgetLegacyRevokeCandidate>[];

    // An agent drops every token with a change of its password: one issued to
    // another password is asked for again.
    final issuedTo = _legacy.readUpgradedMeta();
    final otherLogin = <ScopedEndpointSlotKey>{
      for (final spi in servers)
        for (final ep in _widgetEndpointsOf(spi))
          if (issuedTo[spi.id] case final meta?
              when meta.nodeId == ep.nodeId &&
                  meta.login != null &&
                  meta.login != _loginDigest(ep))
            (spi.id, ep.nodeId),
    };
    final tokens = reusableEndpointTokens(
      serverIds: servers.map((e) => e.id).toList(),
      lookup: _lookupServer,
      existing: held.endpoints,
      legacyExisting: held.legacy,
      now: DateTime.now(),
      invalidatedSlots: {..._invalidatedSlots, ...otherLogin},
      invalidatedServerIds: _invalidatedServers,
      endpointsOf: _widgetEndpointsOf,
    );

    Future<void> issueFor(Spi spi) async {
      if (!_canPublishServer(spi)) {
        if (_deletionGuard.isGuarded(spi.id)) {
          _deletionGuard.markSkippedDuringPush(spi.id);
        }
        return;
      }
      final directEndpoints = _widgetEndpointsOf(spi);
      for (final ep in directEndpoints) {
        final slotKey = (spi.id, ep.nodeId);
        if (!_canPublishSlot(spi, ep.nodeId)) continue;
        final existingTok = tokens[slotKey];
        final upgradingLegacy = existingTok?.legacySlot ?? false;
        if (existingTok != null && !upgradingLegacy) continue;
        if (_edits.containsKey(slotKey)) continue;
        // Also track legacy `widget:$serverId` / superseded `widget3:<hash>`
        // revocation when the native store holds a due-for-renewal (within
        // 14-day window) legacy token that was intentionally excluded from
        // `reusableEndpointTokens`. Shared cross-device `widget2:` slots are
        // never revoked remotely so staggered upgrades cannot disrupt other
        // installations.
        final heldLegacy = held.legacy[spi.id];
        // Only at the address the credentials are for: another may be somebody
        // else's by now, and would be sent the password. Its token expires.
        final heldTok = upgradingLegacy ? existingTok : heldLegacy;
        final legacyEndpointToRevoke = heldTok?.endpoint == ep.endpoint
            ? ep.endpoint
            : null;
        final legacyClientIdToRevoke =
            held.legacyClientIds[spi.id] ?? legacyWidgetClientId(spi.id);

        // Capture the exact issuer identity before starting the HTTP request
        // so confirmation, persistence metadata, and failure rollback always
        // reference the slot that was actually minted even if `sync_state`
        // readability changes mid-request.
        final mintInstallId = ensureInstallationId();
        final mintClientId = widgetClientId(spi.id, ep.nodeId, mintInstallId);
        try {
          final gen = _editGens[slotKey] ?? 0;
          final issued = await _issueAt(spi, ep, clientId: mintClientId);
          tokens[slotKey] = issued;
          mintedAt[slotKey] = gen;
          mintedInstallIds[slotKey] = mintInstallId;
          mintedLogins[slotKey] = _loginDigest(ep);
          if (legacyEndpointToRevoke != null &&
              legacyClientIdToRevoke != mintClientId &&
              !isSharedLegacyWidgetClientId(legacyClientIdToRevoke)) {
            // Defer revoking the displaced legacy slot until native storage
            // confirms persistence of a payload carrying this replacement.
            legacyRevokesAfterPublish.add(
              WidgetLegacyRevokeCandidate(
                serverId: spi.id,
                spi: spi,
                endpoint: DirectMonitorEndpoint(
                  nodeId: ep.nodeId,
                  url: legacyEndpointToRevoke,
                  pwd: ep.pwd,
                  certSha256: ep.certSha256,
                  allowInsecure: ep.allowInsecure,
                ),
                replacementToken: issued.token,
                replacementNodeId: ep.nodeId,
                legacyClientId: legacyClientIdToRevoke,
                legacyNodeId: held.legacyNodeIds[spi.id],
                legacyEndpoint: legacyEndpointToRevoke,
                legacyExpiresAt:
                    existingTok?.expiresAt ?? heldLegacy?.expiresAt ?? 0,
              ),
            );
          }
        } catch (e, s) {
          Loggers.app.warning(
            'Issue widget token for ${spi.id}:${ep.nodeId}',
            e,
            s,
          );
        } finally {
          if (_disposed || !Stores.isReady) {
            tokens.remove(slotKey);
            mintedInstallIds.remove(slotKey);
            mintedLogins.remove(slotKey);
          } else if (!_canPublishSlot(spi, ep.nodeId) ||
              _movedSince(spi, ep.nodeId, ep.endpoint)) {
            tokens.remove(slotKey);
            mintedInstallIds.remove(slotKey);
            mintedLogins.remove(slotKey);
            await _revokeEndpoint(spi, ep, clientId: mintClientId);
          }
        }
      }
    }

    // All at once: one that cannot be reached holds up nobody else's.
    await Future.wait(servers.map(issueFor));
    if (_disposed || !Stores.isReady) {
      return (
        published: const <Spi>[],
        tokens: const <ScopedEndpointSlotKey, ScopedToken>{},
        stale: const <ScopedEndpointSlotKey>{},
        mintedInstallIds: const <ScopedEndpointSlotKey, String>{},
        mintedLogins: const <ScopedEndpointSlotKey, String>{},
        legacyRevokesAfterPublish: const <WidgetLegacyRevokeCandidate>[],
        needsRefreshPass: false,
      );
    }

    final stale = <ScopedEndpointSlotKey>{
      for (final MapEntry(:key, :value) in mintedAt.entries)
        if ((_editGens[key] ?? 0) != value) key,
    };
    stale.forEach(tokens.remove);
    stale.forEach(mintedInstallIds.remove);
    stale.forEach(mintedLogins.remove);

    // Re-read current server/endpoint state and revalidate every token against
    // the exact address about to be published, omitting any mismatched token
    // and scheduling a follow-up pass without blocking unchanged servers.
    final published = <Spi>[];
    var needsRefreshPass = false;
    for (final spi in servers) {
      if (!_canPublishServer(spi)) {
        if (_deletionGuard.isGuarded(spi.id)) {
          _deletionGuard.markSkippedDuringPush(spi.id);
        }
        continue;
      }
      final latest = _lookupServer(spi.id);
      if (latest == null) continue;
      final latestEps = _widgetEndpointsOf(latest);
      if (latestEps.isEmpty) continue;
      final ep = latestEps.first;
      final slotKey = (latest.id, ep.nodeId);
      final priorPrimaryNodeId = _widgetEndpointsOf(spi).firstOrNull?.nodeId;
      final tok = tokens[slotKey];
      if (tok != null && !tok.isEmpty && tok.endpoint != ep.endpoint) {
        tokens.remove(slotKey);
        mintedInstallIds.remove(slotKey);
        mintedLogins.remove(slotKey);
        stale.add(slotKey);
        needsRefreshPass = true;
      } else if (priorPrimaryNodeId != null &&
          priorPrimaryNodeId != ep.nodeId &&
          tok == null &&
          !_edits.containsKey(slotKey)) {
        // Primary direct Monitor node switched during this push: publish the
        // remaining servers now and schedule an immediate follow-up pass to
        // mint for the new primary node.
        needsRefreshPass = true;
      }
      published.add(latest);
    }

    return (
      published: published,
      tokens: tokens,
      stale: stale,
      mintedInstallIds: mintedInstallIds,
      mintedLogins: mintedLogins,
      legacyRevokesAfterPublish: legacyRevokesAfterPublish,
      needsRefreshPass: needsRefreshPass,
    );
  }

  Future<_PublishedPushState> _publishAndConfirm(
    WidgetHeldTokenState held,
    _MintedPushState minted,
    WidgetJournaledPushState journaled,
  ) async {
    final payloadMap = payloadFrom(
      servers: minted.published,
      endpointTokens: minted.tokens,
    );
    if (journaled.preservedLegacyRows.isNotEmpty &&
        payloadMap['servers'] is List) {
      final list = payloadMap['servers'] as List;
      final replacedIds = <String>{};
      for (var i = 0; i < list.length; i++) {
        final entry = list[i];
        if (entry is Map &&
            journaled.preservedLegacyRows.containsKey(entry['id'])) {
          final id = entry['id'] as String;
          list[i] = journaled.preservedLegacyRows[id]!;
          replacedIds.add(id);
        }
      }
      for (final entry in journaled.preservedLegacyRows.entries) {
        if (!replacedIds.contains(entry.key)) {
          list.add(entry.value);
        }
      }
    }

    final emittedTokens = <ScopedEndpointSlotKey, String>{};
    final emittedClientIds = <ScopedEndpointSlotKey, String>{};
    final rawEntries = payloadMap['servers'];
    if (rawEntries is List) {
      for (final entry in rawEntries.whereType<Map<Object?, Object?>>()) {
        final serverId = entry['id'];
        final eps = entry['endpoints'];
        if (serverId is! String || eps is! List) continue;
        for (final ep in eps.whereType<Map<Object?, Object?>>()) {
          final nodeId = ep['nodeId'];
          final token = ep['token'];
          final clientId = ep['clientId'];
          if (nodeId is String && token is String && token.isNotEmpty) {
            emittedTokens[(serverId, nodeId)] = token;
            if (clientId is String && clientId.isNotEmpty) {
              emittedClientIds[(serverId, nodeId)] = clientId;
            }
          }
        }
      }
    }

    final encoded = jsonEncode(payloadMap);
    bool persisted;
    try {
      if (_writePayloadAck != null) {
        persisted = await _writePayloadAck(encoded);
      } else if (_writePayload != null) {
        await _writePayload(encoded);
        persisted = true;
      } else {
        persisted = await MethodChans.publishWidgetServers(encoded);
      }
    } catch (e, s) {
      Loggers.app.warning('Publish widget servers failed', e, s);
      persisted = false;
    }

    if (_disposed || !Stores.isReady) {
      return (
        persisted: persisted,
        emittedTokens: emittedTokens,
        confirmedSlots: const <ScopedEndpointSlotKey>{},
        confirmedRemovedLegacy: const <WidgetLegacyRevokeCandidate>[],
      );
    }

    if (persisted) {
      _publishRetry.reset();
    } else {
      // Retain a bounded retry whenever native reports partial persistence,
      // failed stale-Keychain cleanup, or throws on publish so writes converge.
      _schedulePublishRetry();
    }

    // When native reports partial persistence or throws (`persisted == false`),
    // consult `widgetTokenState()` per slot so slots whose replacement token +
    // nodeId actually persisted on disk are recorded without re-minting (which
    // would invalidate their stored token on the agent), and servers already
    // removed from the native list still get their remote legacy credential
    // revoked while local Keychain cleanup retries.
    final confirmedSlots = <ScopedEndpointSlotKey>{};
    final confirmedRemovedLegacy = <WidgetLegacyRevokeCandidate>[];
    if (persisted) {
      for (final spi in minted.published) {
        final eps = _widgetEndpointsOf(spi);
        if (eps.isEmpty) continue;
        final ep = eps.first;
        final slotKey = (spi.id, ep.nodeId);
        final tok = minted.tokens[slotKey];
        if (tok != null &&
            !tok.isEmpty &&
            !tok.legacySlot &&
            tok.endpoint == ep.endpoint) {
          confirmedSlots.add(slotKey);
        }
      }
      confirmedRemovedLegacy.addAll(journaled.removedLegacyAfterPublish);
    } else {
      Loggers.app.warning(
        'Native widget store reported partial or failed persistence; '
        'reconciling per-slot stored state',
      );
      final nativeNow = await _legacy.heldTokens(
        useUpgradedMetaFallback: false,
      );
      for (final spi in minted.published) {
        final eps = _widgetEndpointsOf(spi);
        if (eps.isEmpty) continue;
        final ep = eps.first;
        final slotKey = (spi.id, ep.nodeId);
        final stored = nativeNow.rawNativeEndpoints[slotKey];
        if (stored == null || stored.endpoint != ep.endpoint) continue;
        final tok = minted.tokens[slotKey];
        final emittedNew = emittedTokens.containsKey(slotKey);
        final priorRaw = held.rawNativeEndpoints[slotKey];
        if (!emittedNew && held.endpoints[slotKey] == null) continue;
        if (emittedNew && priorRaw != null) {
          // Native already carried a token for this `(id, nodeId)` before this
          // push; native preserves prior metadata on same-endpoint write
          // failure, so only treat this write as confirmed if the stored
          // clientId, endpoint, or expiry actually advanced.
          final newExp = tok?.expiresAt ?? 0;
          final newClientId = emittedClientIds[slotKey];
          final clientIdAdvanced =
              newClientId != null &&
              stored.clientId == newClientId &&
              priorRaw.clientId != newClientId;
          final advanced =
              clientIdAdvanced ||
              (priorRaw.endpoint != ep.endpoint) ||
              (newExp > 0 &&
                  newExp != priorRaw.expiresAt &&
                  stored.expiresAt == newExp);
          if (!advanced) continue;
        }
        confirmedSlots.add(slotKey);
      }
      if (nativeNow.readOk) {
        for (final item in journaled.removedLegacyAfterPublish) {
          final stillHeld =
              nativeNow.legacy.containsKey(item.serverId) ||
              nativeNow.endpoints.keys.any((k) => k.$1 == item.serverId) ||
              nativeNow.rawNativeEndpoints.keys.any(
                (k) => k.$1 == item.serverId,
              );
          if (!stillHeld) {
            confirmedRemovedLegacy.add(item);
          }
        }
      }
    }

    return (
      persisted: persisted,
      emittedTokens: emittedTokens,
      confirmedSlots: confirmedSlots,
      confirmedRemovedLegacy: confirmedRemovedLegacy,
    );
  }

  void _commitPostPublish(
    WidgetHeldTokenState held,
    _MintedPushState minted,
    WidgetJournaledPushState journaled,
    _PublishedPushState publish,
  ) {
    if (!publish.persisted &&
        publish.confirmedSlots.isEmpty &&
        publish.confirmedRemovedLegacy.isEmpty) {
      // Complete failure (or native build without per-slot confirmation): skip
      // upgrade metadata updates and legacy token revocations while leaving the
      // bounded publish retry scheduled.
      return;
    }

    final publishedSlots = <ScopedEndpointSlotKey>{
      for (final spi in minted.published)
        for (final ep in _widgetEndpointsOf(spi)) (spi.id, ep.nodeId),
    };
    final publishedIds = minted.published.map((spi) => spi.id).toSet();

    // Record non-secret slot metadata for slots confirmed persisted. Preserve
    // prior metadata whenever native keeps the existing credential in place
    // (partial failure, `preserveStored: true`, or same-endpoint publish with
    // no replacement token such as an offline renewal attempt).
    final existingMeta = _legacy.readUpgradedMeta();
    final upgradedForDisk = <String, WidgetUpgradedSlotMeta>{};
    for (final spi in minted.published) {
      final eps = _widgetEndpointsOf(spi);
      if (eps.isEmpty) continue;
      final ep = eps.first;
      final slotKey = (spi.id, ep.nodeId);
      final existing = existingMeta[spi.id];
      if (publish.confirmedSlots.contains(slotKey)) {
        final tok = minted.tokens[slotKey];
        final slotInstallId = minted.mintedInstallIds[slotKey] ?? held.installId;
        upgradedForDisk[spi.id] = (
          nodeId: ep.nodeId,
          endpoint: ep.endpoint,
          expiresAt:
              tok?.expiresAt ??
              held.endpoints[slotKey]?.expiresAt ??
              existing?.expiresAt ??
              0,
          installationId: slotInstallId,
          login:
              minted.mintedLogins[slotKey] ??
              existing?.login ??
              _loginDigest(ep),
        );
      } else if (existing != null &&
          (!publish.persisted ||
              journaled.preservedLegacyRows.containsKey(spi.id) ||
              (existing.endpoint == ep.endpoint &&
                  !publish.emittedTokens.containsKey(slotKey)))) {
        upgradedForDisk[spi.id] = existing;
      }
    }
    for (final id in journaled.preservedLegacyRows.keys) {
      if (!upgradedForDisk.containsKey(id)) {
        if (existingMeta[id] case final existing?) {
          upgradedForDisk[id] = existing;
        }
      }
    }
    _legacy.writeUpgradedMeta(upgradedForDisk);

    // Promote confirmed legacy issuers in the write-ahead journal and fire
    // DELETE; unconfirmed entries stay ineligible for background DELETE until
    // native persistence is verified.
    final attemptedLegacyThisPass = <WidgetPendingLegacyKey>{};
    for (final item in minted.legacyRevokesAfterPublish) {
      final spi = item.spi!;
      final ep = item.endpoint!;
      final slotKey = (spi.id, ep.nodeId);
      if (minted.stale.contains(slotKey)) continue;
      if (!publish.confirmedSlots.contains(slotKey)) continue;
      if (publish.emittedTokens[slotKey] != item.replacementToken) continue;
      attemptedLegacyThisPass.add((spi.id, item.legacyClientId));
      _legacy.upsertPendingLegacyMeta(
        spi.id,
        item.legacyClientId,
        ep.endpoint,
        item.legacyExpiresAt,
        confirmed: true,
        legacyNodeId: item.legacyNodeId,
        replacementNodeId: ep.nodeId,
      );
      unawaited(
        _legacy.revokeLegacyAndClearPending(
          spi,
          ep,
          clientId: item.legacyClientId,
        ),
      );
    }
    // Also confirm and revoke legacy issuers displaced by a primary endpoint
    // change (e.g. routes reordered from A,B to B,A) ONLY once a replacement
    // token for the new primary actually persisted on disk. When the new
    // primary was published without a token yet, keep the journaled legacy
    // issuer unconfirmed so deletion/edit still discovers it without revoking
    // the old token prematurely.
    for (final item in journaled.displacedLegacyAfterPublish) {
      final spi = item.spi!;
      final legacyKey = (spi.id, item.legacyClientId);
      if (attemptedLegacyThisPass.contains(legacyKey)) continue;
      final repNodeId = item.replacementNodeId;
      if (repNodeId == null ||
          !publish.confirmedSlots.contains((spi.id, repNodeId))) {
        continue;
      }
      attemptedLegacyThisPass.add(legacyKey);
      _legacy.upsertPendingLegacyMeta(
        spi.id,
        item.legacyClientId,
        item.legacyEndpoint,
        item.legacyExpiresAt,
        confirmed: true,
        legacyNodeId: item.legacyNodeId,
        replacementNodeId: repNodeId,
      );
      final match = verifiedMonitorEndpointFor(spi, item.legacyEndpoint);
      if (match != null) {
        unawaited(
          _legacy.revokeLegacyAndClearPending(
            spi,
            match,
            clientId: item.legacyClientId,
          ),
        );
      }
    }
    // Confirm and revoke legacy issuers for servers that left `published`
    // once native persisted the updated server list without them (confirmed
    // either by full ack or by readback when stale Keychain cleanup failed).
    for (final item in publish.confirmedRemovedLegacy) {
      final legacyKey = (item.serverId, item.legacyClientId);
      if (attemptedLegacyThisPass.contains(legacyKey)) continue;
      if (isSharedLegacyWidgetClientId(item.legacyClientId)) continue;
      attemptedLegacyThisPass.add(legacyKey);
      _legacy.upsertPendingLegacyMeta(
        item.serverId,
        item.legacyClientId,
        item.legacyEndpoint,
        item.legacyExpiresAt,
        confirmed: true,
        legacyNodeId: item.legacyNodeId,
      );
      final spi = _lookupServer(item.serverId);
      if (spi == null) continue;
      final match = verifiedMonitorEndpointFor(spi, item.legacyEndpoint);
      if (match != null) {
        unawaited(
          _legacy.revokeLegacyAndClearPending(
            spi,
            match,
            clientId: item.legacyClientId,
          ),
        );
      }
    }

    // Retry any confirmed (or post-crash native-verified) pending legacy
    // revocations without touching active working widget tokens.
    unawaited(
      _legacy.retryPendingLegacyCleanups(
        minted.published,
        skipKeys: attemptedLegacyThisPass,
      ),
    );

    bool slotSettled(ScopedEndpointSlotKey slotKey) =>
        !_deletedDuringPush.contains(slotKey.$1) &&
        !_edits.containsKey(slotKey) &&
        !minted.stale.contains(slotKey) &&
        (!publishedSlots.contains(slotKey) ||
            (publish.confirmedSlots.contains(slotKey) &&
                minted.tokens[slotKey]?.opaque == false));
    _invalidatedSlots.removeWhere(slotSettled);
    _invalidatedServers.removeWhere((id) {
      if (_deletedDuringPush.contains(id)) return false;
      if (!publishedIds.contains(id)) return true;
      final serverSlots = publishedSlots.where((k) => k.$1 == id);
      return serverSlots.isNotEmpty && serverSlots.every(slotSettled);
    });
  }

  bool _movedSince(Spi spi, String nodeId, String endpoint) {
    final slotKey = (spi.id, nodeId);
    if (_edits.containsKey(slotKey)) return true;
    final latest = _currentWidgetEndpointOf(spi.id, nodeId);
    return latest == null || latest.endpoint != endpoint;
  }

  Future<ScopedToken> _issueAt(
    Spi spi,
    DirectMonitorEndpoint ep, {
    required String clientId,
  }) async {
    if (_issueEndpointToken case final issue?) {
      final tok = await issue(spi, ep, clientId);
      return tok.copyWith(clientId: clientId);
    }
    final issued = await withDirectMonitor(
      ep.withLegacyPeer,
      (client) => client.issueWatchToken(clientId),
    );
    return ScopedToken(
      token: issued.token,
      endpoint: ep.endpoint,
      expiresAt: issued.expiresAt,
      clientId: clientId,
    );
  }

  /// Ensures a stable, device-local installation identifier exists in
  /// `sync_state` (never synced) so each device holds an independent `widget3:`
  /// credential slot on shared monitor agents.
  @visibleForTesting
  String ensureInstallationId() {
    if (_installationIdOverride case final id? when id.isNotEmpty) return id;
    if (_persistedInstallationId case final id? when id.isNotEmpty) return id;
    if (Stores.isReady) {
      final db = Stores.server.db;
      switch (LocalSyncState.readStringEntry(_installationIdKey, db: db)) {
        case SyncStateFound(:final value) when value.isNotEmpty:
          return _persistedInstallationId = value;
        case SyncStateMissing() || SyncStateFound():
          final candidate = _ephemeralInstallationId ?? _generateInstallationId();
          final persisted = LocalSyncState.putIfAbsent(
            _installationIdKey,
            candidate,
            db: db,
          );
          if (persisted != null && persisted.isNotEmpty) {
            return _persistedInstallationId = persisted;
          }
        case SyncStateError():
          break;
      }
    }
    return _ephemeralInstallationId ??= _generateInstallationId();
  }

  static String _generateInstallationId() => secureHexToken(16);

  String _clientIdFor(String serverId, String nodeId) =>
      widgetClientId(serverId, nodeId, ensureInstallationId());

  /// The agent-side `client_id` a widget token is scoped to (#2107).
  ///
  /// - Without [nodeId]: legacy single-slot `widget:$serverId`.
  /// - With [nodeId] only: legacy cross-device `widget2:<hash>`.
  /// - With [nodeId] and [installationId]: per-installation `widget3:<hash>`
  ///   (40 bytes, well under the agent's 128-byte cap), distinct from
  ///   WatchSync's `watch2:` namespace and isolated across devices.
  static String widgetClientId(
    String serverId, [
    String? nodeId,
    String? installationId,
  ]) => widgetScopedClientId(serverId, nodeId, installationId);

  /// Legacy pre-#2107 single-slot `client_id` kept for upgrade revocation.
  static String legacyWidgetClientId(String serverId) =>
      legacyWidgetClientIdFor(serverId);

  /// Legacy pre-installation-scoped per-node `client_id` (`widget2:<hash>`).
  ///
  /// Shared across synced installations on older builds, so it is left to
  /// expire naturally rather than revoked remotely during staggered upgrades.
  static String legacyScopedWidgetClientId(String serverId, String nodeId) =>
      legacyScopedWidgetClientIdFor(serverId, nodeId);

  /// Whether [clientId] identifies a cross-device shared `widget2:` slot whose
  /// live agent row may belong to another synced installation.
  static bool isSharedLegacyWidgetClientId(String clientId) =>
      isSharedLegacyWidgetClientIdValue(clientId);

  /// Servers a widget can show: those with at least one enabled direct
  /// `MonitorNode` (`via == null`).
  static List<Spi> monitorServers() {
    if (!Stores.isReady) return const [];
    return Stores.server
        .fetch()
        .where((e) => SpiRouteQuery.directMonitorEndpointsOf(e).isNotEmpty)
        .toList();
  }

  Future<String?> _readNativeTokenState() async {
    try {
      if (_readTokenState case final reader?) return await reader();
      if (_writePayload != null || _writePayloadAck != null) {
        // Pure in-memory test harness with no native channel reader configured.
        return '[]';
      }
      return await MethodChans.widgetTokenState();
    } catch (e, s) {
      Loggers.app.info('Could not read the widget token state', e, s);
      return null;
    }
  }

  @visibleForTesting
  static WidgetClassifiedNativeToken? classifyNativeTokenEntryForTest(
    Map<Object?, Object?> entry, {
    required String currentInstallId,
    ({String nodeId, String endpoint, String? installationId})? upgraded,
    bool useUpgradedMetaFallback = true,
    List<DirectMonitorEndpoint> Function(String serverId)? endpointsOfServer,
  }) => classifyNativeWidgetTokenEntry(
    entry,
    currentInstallId: currentInstallId,
    upgraded: upgraded,
    useUpgradedMetaFallback: useUpgradedMetaFallback,
    endpointsOfServer: endpointsOfServer,
  );

  /// The payload as a pure function of its inputs.
  ///
  /// Publishes the primary direct `MonitorNode` consumed by native widget
  /// stores (plus `fallbackAddr` when the second endpoint is the derived legacy
  /// pair of the same agent). Every token is revalidated against the resolved
  /// endpoint immediately before serialization so a token minted for an older
  /// address is never emitted for a different endpoint (#2107).
  @visibleForTesting
  static Map<String, dynamic> payloadFrom({
    required List<Spi> servers,
    Map<String, ScopedToken> tokens = const {},
    Map<ScopedEndpointSlotKey, ScopedToken>? endpointTokens,
  }) {
    final ordered = [...servers]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final entries = <Map<String, dynamic>>[];
    for (final spi in ordered) {
      final directEndpoints = SpiRouteQuery.directMonitorEndpointsOf(spi);
      if (directEndpoints.isEmpty) continue;
      final firstEp = directEndpoints.first;
      final rawFirstToken = endpointTokens != null
          ? endpointTokens[(spi.id, firstEp.nodeId)]
          : tokens[spi.id];
      final firstToken =
          rawFirstToken != null && rawFirstToken.endpoint == firstEp.endpoint
          ? rawFirstToken
          : null;
      entries.add({
        'id': spi.id,
        'name': spi.name,
        'addr': firstEp.endpoint,
        'fallbackAddr': ?firstEp.legacyPeer?.endpoint,
        if (firstToken != null && !firstToken.isEmpty && !firstToken.opaque) ...{
          'token': firstToken.token,
          if (firstToken.clientId != null && firstToken.clientId!.isNotEmpty)
            'clientId': firstToken.clientId,
        },
        'expiresAt': firstToken?.expiresAt ?? 0,
        'certSha256': ?firstEp.certSha256,
        'allowInsecure': firstEp.allowInsecure,
        'endpoints': [
          {
            'nodeId': firstEp.nodeId,
            'addr': firstEp.endpoint,
            if (firstToken != null &&
                !firstToken.isEmpty &&
                !firstToken.opaque) ...{
              'token': firstToken.token,
              if (firstToken.clientId != null &&
                  firstToken.clientId!.isNotEmpty)
                'clientId': firstToken.clientId,
            },
            'expiresAt': firstToken?.expiresAt ?? 0,
            'certSha256': ?firstEp.certSha256,
            'allowInsecure': firstEp.allowInsecure,
          },
        ],
      });
    }

    return {'v': payloadVersion, 'servers': entries};
  }

  /// Revokes a single `(old.id, ep.nodeId)` widget token ahead of the next
  /// mint for that endpoint without disrupting other endpoints on [old].
  void revokeEndpoint(Spi old, DirectMonitorEndpoint ep) {
    if (!_supported || _disposed) return;
    final slotKey = (old.id, ep.nodeId);
    _editGens.update(slotKey, (gen) => gen + 1, ifAbsent: () => 1);
    _invalidatedSlots.add(slotKey);
    final directClientId = _clientIdFor(old.id, ep.nodeId);
    final legacyCheck = _legacy.liveLegacyTargetsFor(
      old.id,
      excludeClientIds: {directClientId},
    );
    late final Future<void> revoke;
    revoke = Future.wait<void>([
      ?_edits[slotKey],
      _revokeEndpoint(
        old,
        ep,
        clientId: directClientId,
      ),
      () async {
        final legacyTargets = await legacyCheck;
        if (_disposed) return;
        final v1Id = legacyWidgetClientId(old.id);
        for (final target in legacyTargets) {
          if (_disposed) return;
          if (isSharedLegacyWidgetClientId(target.clientId)) continue;
          if (target.endpoint != ep.endpoint) continue;
          final matchesNode =
              target.clientId == v1Id || target.nodeId == ep.nodeId;
          if (!matchesNode) continue;
          final ok = await _revokeEndpoint(
            old,
            ep,
            clientId: target.clientId,
          );
          if (ok) _legacy.removePendingLegacyMeta(old.id, target.clientId);
        }
      }(),
    ]).then<void>((_) {
      if (!identical(_edits[slotKey], revoke)) return;
      _edits.remove(slotKey);
      if (_disposed) return;
      if (_currentWidgetEndpointsOf(old.id).isNotEmpty) unawaited(push());
    });
    _edits[slotKey] = revoke;
  }

  /// Revokes every direct Monitor endpoint of [old] ahead of the next mint.
  void revokeEditedServer(Spi old) {
    if (!_supported || _disposed) return;
    final endpoints = SpiRouteQuery.directMonitorEndpointsOf(old);
    for (final ep in endpoints) {
      revokeEndpoint(old, ep);
    }
  }

  /// Guards current and future pushes while a server deletion transaction is
  /// being validated and committed, without revoking remote credentials yet.
  ///
  /// Snapshots the server's Monitor endpoints before SQLite cascades owned
  /// nodes/credentials so [revokeServer] can still authenticate its DELETEs
  /// after commit, while leaving live credentials untouched if the deletion
  /// impact check rejects the transaction.
  void Function() beginServerDeletion(Spi spi) {
    if (!_supported || _disposed) return () {};
    final id = spi.id;
    _deletedDuringPush.add(id);
    return _deletionGuard.begin(
      spi,
      isDisposed: () => _disposed,
      shouldRetainSnapshot: () => _deletions.containsKey(id),
      onAllReleased: (skippedPush) {
        final activeRevoke = _deletions[id];
        if (activeRevoke != null) {
          unawaited(
            activeRevoke.then((_) {
              if (_deletionGuard.isGuarded(id) ||
                  !identical(_deletions[id], activeRevoke)) {
                return;
              }
              _deletions.remove(id);
              if (!_isDeleting(id)) {
                _deletionGuard.clearSnapshot(id);
                if (!_disposed && _currentWidgetEndpointsOf(id).isNotEmpty) {
                  unawaited(push());
                }
              }
            }),
          );
        } else if (!_isDeleting(id)) {
          _deletedDuringPush.remove(id);
          if (skippedPush && _currentWidgetEndpointsOf(id).isNotEmpty) {
            unawaited(push());
          }
        }
      },
    );
  }

  /// Revokes this installation's widget credentials for a deleted [spi] after
  /// the database deletion commits.
  void revokeServer(Spi spi) {
    if (!_supported || _disposed) return;
    final id = spi.id;
    _deletedDuringPush.add(id);
    _deletionGuard.clearSkippedDuringPush(id);
    _invalidatedServers.add(id);
    final snapshot = _deletionGuard.snapshotOrResolve(spi);
    final endpoints = snapshot.directEndpoints;
    final allEndpoints = snapshot.allMonitorEndpoints;
    final directClientIds = <String, String>{};
    for (final ep in endpoints) {
      _invalidatedSlots.add((id, ep.nodeId));
      directClientIds[ep.nodeId] = _clientIdFor(spi.id, ep.nodeId);
    }
    final legacyCheck = _legacy.liveLegacyTargetsFor(
      id,
      excludeClientIds: directClientIds.values.toSet(),
    );
    late final Future<void> revoke;
    revoke = Future.wait<void>([
      ?_deletions[id],
      for (final ep in endpoints)
        _revokeEndpoint(
          spi,
          ep,
          clientId: directClientIds[ep.nodeId]!,
        ),
      () async {
        final legacyTargets = await legacyCheck;
        if (_disposed) return;
        for (final target in legacyTargets) {
          if (_disposed) return;
          if (isSharedLegacyWidgetClientId(target.clientId)) continue;
          final match = verifiedMonitorEndpointFor(
            spi,
            target.endpoint,
            preDeleteSnapshot: allEndpoints,
          );
          if (match == null) continue;
          final ok = await _revokeEndpoint(
            spi,
            match,
            clientId: target.clientId,
          );
          if (ok) _legacy.removePendingLegacyMeta(spi.id, target.clientId);
        }
      }(),
    ]).then<void>((_) {
      if (!_deletionGuard.isGuarded(id) && identical(_deletions[id], revoke)) {
        _deletions.remove(id);
        _deletionGuard.clearSnapshot(id);
        if (!_disposed && _currentWidgetEndpointsOf(id).isNotEmpty) {
          unawaited(push());
        }
      }
    });
    _deletions[id] = revoke;
  }

  Future<bool> _revokeEndpoint(
    Spi spi,
    DirectMonitorEndpoint ep, {
    required String clientId,
  }) async {
    try {
      if (_revokeEndpointToken case final revoke?) {
        await revoke(spi, ep, clientId);
        return true;
      }
      await withDirectMonitor(
        ep.withLegacyPeer,
        (client) => client.revokeWatchToken(clientId),
      );
      return true;
    } catch (e, s) {
      Loggers.app.warning(
        'Revoke widget token for ${spi.id}:${ep.nodeId}',
        e,
        s,
      );
      return false;
    }
  }

  void dispose() {
    _disposed = true;
    _tokenStateRetry.cancel();
    _publishRetry.cancel();
    _storeDebouncer.dispose();
    _pushes.cancelPending();
    _deletionGuard.clear();
  }
}
