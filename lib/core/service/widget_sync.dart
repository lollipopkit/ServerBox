import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/service/scoped_token.dart';
import 'package:server_box/core/utils/blake3.dart';
import 'package:server_box/core/utils/coalesced.dart';
import 'package:server_box/core/utils/secure_token.dart';
import 'package:server_box/data/model/server/monitor/agent_endpoint.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/local_sync_state.dart';
import 'package:server_box/data/store/stores.dart';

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
typedef _UpgradedSlotMeta = ({
  String nodeId,
  String endpoint,
  int expiresAt,
  String? installationId,

  /// What it was issued to ([WidgetSync._loginDigest]); null for one of an
  /// older build.
  String? login,
});

typedef _PendingLegacyKey = (String serverId, String clientId);

typedef _PendingLegacyMeta = ({
  String serverId,
  String clientId,
  String? legacyNodeId,
  String endpoint,
  int expiresAt,
  bool confirmed,
  String? replacementNodeId,
});

typedef _HeldTokenState = ({
  Map<ScopedEndpointSlotKey, ScopedToken> endpoints,
  Map<ScopedEndpointSlotKey, ScopedToken> rawNativeEndpoints,
  Map<String, ScopedToken> legacy,
  Map<String, String> legacyClientIds,
  Map<String, String?> legacyNodeIds,
  Map<String, String> legacyRawAddrs,
  String installId,
  bool readOk,
});

typedef _ClassifiedNativeToken = ({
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

typedef _LegacyUpgradeRevoke = ({
  Spi spi,
  DirectMonitorEndpoint endpoint,
  String replacementToken,
  String legacyClientId,
  String? legacyNodeId,
  int legacyExpiresAt,
});

typedef _DisplacedLegacyRevoke = ({
  Spi spi,
  String legacyClientId,
  String? legacyNodeId,
  String legacyEndpoint,
  int legacyExpiresAt,
  String? replacementNodeId,
});

typedef _RemovedLegacyRevoke = ({
  String serverId,
  String legacyClientId,
  String? legacyNodeId,
  String legacyEndpoint,
  int legacyExpiresAt,
});

typedef _MintedPushState = ({
  List<Spi> published,
  Map<ScopedEndpointSlotKey, ScopedToken> tokens,
  Set<ScopedEndpointSlotKey> stale,
  Map<ScopedEndpointSlotKey, String> mintedInstallIds,
  Map<ScopedEndpointSlotKey, String> mintedLogins,
  List<_LegacyUpgradeRevoke> legacyRevokesAfterPublish,
  bool needsRefreshPass,
});

typedef _JournaledPushState = ({
  Map<String, Map<String, dynamic>> preservedLegacyRows,
  List<_DisplacedLegacyRevoke> displacedLegacyAfterPublish,
  List<_RemovedLegacyRevoke> removedLegacyAfterPublish,
});

typedef _PublishedPushState = ({
  bool persisted,
  Map<ScopedEndpointSlotKey, String> emittedTokens,
  Set<ScopedEndpointSlotKey> confirmedSlots,
  List<_RemovedLegacyRevoke> confirmedRemovedLegacy,
});

final class WidgetSync {
  WidgetSync._()
    : _issueToken = null,
      _revokeToken = null,
      _issueEndpointToken = null,
      _revokeEndpointToken = null,
      _writePayload = null,
      _writePayloadAck = null,
      _readTokenState = null,
      _installationIdOverride = null;

  @visibleForTesting
  WidgetSync.forTest({
    this._issueToken,
    this._revokeToken,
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

  /// Bumped when the payload shape changes in a way the native side cannot
  /// read. Additive changes (such as `endpoints`) do not need it — both sides
  /// ignore keys they do not know.
  static const payloadVersion = 1;

  /// Coalesces the burst of store events one server/node edit produces.
  static const _pushDebounce = Duration(milliseconds: 500);

  StreamSubscription<dynamic>? _serverStoreSub;
  StreamSubscription<dynamic>? _nodeStoreSub;
  StreamSubscription<dynamic>? _credStoreSub;
  Timer? _pushDebouncer;
  late final _pushes = Coalesced(_pushOnce);

  final Future<ScopedToken> Function(Spi, String)? _issueToken;
  final Future<void> Function(Spi, DirectMonitorEndpoint)? _revokeToken;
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

  final _deletionGuards = <String, Set<Object>>{};
  final _guardedDuringPush = <String>{};
  final _deletionSnapshots =
      <
        String,
        ({
          List<DirectMonitorEndpoint> directEndpoints,
          List<DirectMonitorEndpoint> allMonitorEndpoints,
        })
      >{};
  final _deletions = <String, Future<void>>{};
  final _edits = <ScopedEndpointSlotKey, Future<void>>{};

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
      _issueToken != null ||
      _issueEndpointToken != null ||
      _revokeToken != null ||
      _revokeEndpointToken != null ||
      isIOS ||
      isMacOS ||
      isAndroid;

  bool _isDeleting(String serverId) =>
      _deletionGuards.containsKey(serverId) || _deletions.containsKey(serverId);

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
    _serverStoreSub ??= Stores.server.watch().listen((_) => _schedulePush());
    _nodeStoreSub ??= Stores.node.watch().listen((_) => _schedulePush());
    _credStoreSub ??= Stores.credential.watch().listen((_) => _schedulePush());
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
    if (_lookedForMissing case final last? when now.difference(last) < const Duration(minutes: 1)) return;
    _lookedForMissing = now;
    final servers = monitorServers();
    if (servers.isEmpty) return;
    final held = await _heldTokens();
    if (_disposed || !Stores.isReady || !held.readOk) return;
    final missing = servers.any(
      (spi) => _widgetEndpointsOf(spi).any(
        (ep) => !held.endpoints.containsKey((spi.id, ep.nodeId)) && !held.legacy.containsKey(spi.id),
      ),
    );
    if (missing) await push();
  }

  /// Tells one password of an agent's from another. Kept in `sync_state`,
  /// which is encrypted, as the password itself is.
  static String _loginDigest(DirectMonitorEndpoint ep) =>
      blake3HexDart(utf8.encode('${ep.endpoint}\x00${ep.pwd ?? ''}')).substring(0, 32);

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
    final held = await _heldTokens();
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
      final journaled = _journalDisplacedLegacy(held, minted);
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
    _HeldTokenState held,
  ) async {
    final mintedAt = <ScopedEndpointSlotKey, int>{};
    final mintedInstallIds = <ScopedEndpointSlotKey, String>{};
    final mintedLogins = <ScopedEndpointSlotKey, String>{};
    final legacyRevokesAfterPublish = <_LegacyUpgradeRevoke>[];

    // An agent drops every token with a change of its password: one issued to
    // another password is asked for again.
    final issuedTo = _readUpgradedMeta();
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
        if (_deletionGuards.containsKey(spi.id)) {
          _guardedDuringPush.add(spi.id);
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
            legacyRevokesAfterPublish.add((
              spi: spi,
              endpoint: DirectMonitorEndpoint(
                nodeId: ep.nodeId,
                url: legacyEndpointToRevoke,
                pwd: ep.pwd,
                certSha256: ep.certSha256,
                allowInsecure: ep.allowInsecure,
              ),
              replacementToken: issued.token,
              legacyClientId: legacyClientIdToRevoke,
              legacyNodeId: held.legacyNodeIds[spi.id],
              legacyExpiresAt:
                  existingTok?.expiresAt ?? heldLegacy?.expiresAt ?? 0,
            ));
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
        legacyRevokesAfterPublish: const <_LegacyUpgradeRevoke>[],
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
        if (_deletionGuards.containsKey(spi.id)) {
          _guardedDuringPush.add(spi.id);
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

  _JournaledPushState _journalDisplacedLegacy(
    _HeldTokenState held,
    _MintedPushState minted,
  ) {
    // Write-ahead journal every native legacy issuer that this outgoing
    // payload will displace — whether by writing a replacement per-node
    // token OR by changing the primary endpoint address (e.g. reordering
    // routes from A,B to B,A). If journaling fails for a server, preserve
    // that server's existing native row (same address, no token) while
    // continuing to publish all unaffected servers.
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final preservedLegacyRows = <String, Map<String, dynamic>>{};
    final displacedLegacyAfterPublish = <_DisplacedLegacyRevoke>[];
    final removedLegacyAfterPublish = <_RemovedLegacyRevoke>[];
    final journaledLegacyKeys = <_PendingLegacyKey>{};
    final publishedPrimaryNodes = <String, String>{
      for (final spi in minted.published)
        if (_widgetEndpointsOf(spi).firstOrNull case final ep?)
          spi.id: ep.nodeId,
    };

    for (final spi in minted.published) {
      final eps = _widgetEndpointsOf(spi);
      if (eps.isEmpty) continue;
      final ep = eps.first;
      final slotKey = (spi.id, ep.nodeId);
      final heldLegacy = held.legacy[spi.id];
      if (heldLegacy == null) continue;
      if (heldLegacy.expiresAt > 0 && nowSec >= heldLegacy.expiresAt) continue;
      final legacyClientId =
          held.legacyClientIds[spi.id] ?? legacyWidgetClientId(spi.id);
      if (isSharedLegacyWidgetClientId(legacyClientId)) continue;
      final legacyNodeId = held.legacyNodeIds[spi.id];
      final tok = minted.tokens[slotKey];
      final hasReplacement =
          !minted.stale.contains(slotKey) &&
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
      final journaled = _upsertPendingLegacyMeta(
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
        minted.tokens.remove(slotKey);
        minted.stale.add(slotKey);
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
          displacedLegacyAfterPublish.add((
            spi: spi,
            legacyClientId: legacyClientId,
            legacyNodeId: legacyNodeId,
            legacyEndpoint: heldLegacy.endpoint,
            legacyExpiresAt: heldLegacy.expiresAt,
            replacementNodeId: hasReplacement ? ep.nodeId : null,
          ));
        }
      }
    }

    // Also journal every native legacy issuer whose server is leaving
    // `published` (for example because its only direct Monitor route became
    // proxied or disabled) before native removes the row from disk.
    final publishedIdSet = minted.published.map((s) => s.id).toSet();
    for (final entry in held.legacy.entries) {
      final serverId = entry.key;
      final heldLegacy = entry.value;
      if (publishedIdSet.contains(serverId) ||
          _isDeleting(serverId) ||
          _deletedDuringPush.contains(serverId)) {
        continue;
      }
      if (heldLegacy.expiresAt > 0 && nowSec >= heldLegacy.expiresAt) continue;
      final legacyClientId =
          held.legacyClientIds[serverId] ?? legacyWidgetClientId(serverId);
      if (isSharedLegacyWidgetClientId(legacyClientId)) continue;
      final legacyNodeId = held.legacyNodeIds[serverId];
      final journaled = _upsertPendingLegacyMeta(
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
        removedLegacyAfterPublish.add((
          serverId: serverId,
          legacyClientId: legacyClientId,
          legacyNodeId: legacyNodeId,
          legacyEndpoint: heldLegacy.endpoint,
          legacyExpiresAt: heldLegacy.expiresAt,
        ));
      }
    }

    for (final item in minted.legacyRevokesAfterPublish) {
      final slotKey = (item.spi.id, item.endpoint.nodeId);
      if (minted.stale.contains(slotKey)) continue;
      if (journaledLegacyKeys.contains((item.spi.id, item.legacyClientId))) {
        continue;
      }
      if (publishedPrimaryNodes[item.spi.id] != item.endpoint.nodeId) continue;
      final tok = minted.tokens[slotKey];
      if (tok == null || tok.token != item.replacementToken) continue;
      final journaled = _upsertPendingLegacyMeta(
        item.spi.id,
        item.legacyClientId,
        item.endpoint.endpoint,
        item.legacyExpiresAt,
        confirmed: false,
        legacyNodeId: item.legacyNodeId,
        replacementNodeId: item.endpoint.nodeId,
      );
      if (!journaled) {
        minted.tokens.remove(slotKey);
        minted.stale.add(slotKey);
      }
    }

    return (
      preservedLegacyRows: preservedLegacyRows,
      displacedLegacyAfterPublish: displacedLegacyAfterPublish,
      removedLegacyAfterPublish: removedLegacyAfterPublish,
    );
  }

  Future<_PublishedPushState> _publishAndConfirm(
    _HeldTokenState held,
    _MintedPushState minted,
    _JournaledPushState journaled,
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
        confirmedRemovedLegacy: const <_RemovedLegacyRevoke>[],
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
    final confirmedRemovedLegacy = <_RemovedLegacyRevoke>[];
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
      final nativeNow = await _heldTokens(useUpgradedMetaFallback: false);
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
    _HeldTokenState held,
    _MintedPushState minted,
    _JournaledPushState journaled,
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
    final existingMeta = _readUpgradedMeta();
    final upgradedForDisk = <String, _UpgradedSlotMeta>{};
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
    _writeUpgradedMeta(upgradedForDisk);

    // Promote confirmed legacy issuers in the write-ahead journal and fire
    // DELETE; unconfirmed entries stay ineligible for background DELETE until
    // native persistence is verified.
    final attemptedLegacyThisPass = <_PendingLegacyKey>{};
    for (final item in minted.legacyRevokesAfterPublish) {
      final slotKey = (item.spi.id, item.endpoint.nodeId);
      if (minted.stale.contains(slotKey)) continue;
      if (!publish.confirmedSlots.contains(slotKey)) continue;
      if (publish.emittedTokens[slotKey] != item.replacementToken) continue;
      attemptedLegacyThisPass.add((item.spi.id, item.legacyClientId));
      _upsertPendingLegacyMeta(
        item.spi.id,
        item.legacyClientId,
        item.endpoint.endpoint,
        item.legacyExpiresAt,
        confirmed: true,
        legacyNodeId: item.legacyNodeId,
        replacementNodeId: item.endpoint.nodeId,
      );
      unawaited(
        _revokeLegacyAndClearPending(
          item.spi,
          item.endpoint,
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
      final legacyKey = (item.spi.id, item.legacyClientId);
      if (attemptedLegacyThisPass.contains(legacyKey)) continue;
      final repNodeId = item.replacementNodeId;
      if (repNodeId == null ||
          !publish.confirmedSlots.contains((item.spi.id, repNodeId))) {
        continue;
      }
      attemptedLegacyThisPass.add(legacyKey);
      _upsertPendingLegacyMeta(
        item.spi.id,
        item.legacyClientId,
        item.legacyEndpoint,
        item.legacyExpiresAt,
        confirmed: true,
        legacyNodeId: item.legacyNodeId,
        replacementNodeId: repNodeId,
      );
      final match = verifiedMonitorEndpointFor(item.spi, item.legacyEndpoint);
      if (match != null) {
        unawaited(
          _revokeLegacyAndClearPending(
            item.spi,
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
      _upsertPendingLegacyMeta(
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
          _revokeLegacyAndClearPending(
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
      _retryPendingLegacyCleanups(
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
    if (_issueToken case final issue?) {
      final tok = await issue(spi, ep.endpoint);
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
  ]) => scopedEndpointClientId('widget', serverId, nodeId, installationId);

  /// Legacy pre-#2107 single-slot `client_id` kept for upgrade revocation.
  static String legacyWidgetClientId(String serverId) => 'widget:$serverId';

  /// Legacy pre-installation-scoped per-node `client_id` (`widget2:<hash>`).
  ///
  /// Shared across synced installations on older builds, so it is left to
  /// expire naturally rather than revoked remotely during staggered upgrades.
  static String legacyScopedWidgetClientId(String serverId, String nodeId) =>
      scopedEndpointClientId('widget', serverId, nodeId);

  /// Whether [clientId] identifies a cross-device shared `widget2:` slot whose
  /// live agent row may belong to another synced installation.
  static bool isSharedLegacyWidgetClientId(String clientId) =>
      clientId.startsWith('widget2:');

  static String _legacyClientIdForMeta(
    String serverId,
    String nodeId,
    String? installationId,
  ) {
    if (installationId != null && installationId.isNotEmpty) {
      return widgetClientId(serverId, nodeId, installationId);
    }
    return legacyScopedWidgetClientId(serverId, nodeId);
  }

  /// Servers a widget can show: those with at least one enabled direct
  /// `MonitorNode` (`via == null`).
  static List<Spi> monitorServers() {
    if (!Stores.isReady) return const [];
    return Stores.server
        .fetch()
        .where((e) => SpiRouteQuery.directMonitorEndpointsOf(e).isNotEmpty)
        .toList();
  }

  Map<String, _UpgradedSlotMeta> _readUpgradedMeta() {
    if (!Stores.isReady) return const {};
    final decoded = LocalSyncState.readJsonMap(
      _upgradedMetaKey,
      db: Stores.server.db,
    );
    if (decoded == null || decoded.isEmpty) return const {};
    final out = <String, _UpgradedSlotMeta>{};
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

  void _writeUpgradedMeta(Map<String, _UpgradedSlotMeta> meta) {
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

  static final _legacyJournal =
      PendingLegacyJournal<_PendingLegacyKey, _PendingLegacyMeta>(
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
              : legacyWidgetClientId(serverId);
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

  bool _shouldPrunePendingLegacy(
    _PendingLegacyKey key,
    _PendingLegacyMeta value,
  ) {
    if (!Stores.isReady) return false;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final serverExists = Stores.server.fetchOneRaw(value.serverId) != null;
    return (!serverExists && !_isDeleting(value.serverId)) ||
        (value.expiresAt > 0 && nowSec >= value.expiresAt) ||
        isSharedLegacyWidgetClientId(value.clientId);
  }

  Map<_PendingLegacyKey, _PendingLegacyMeta>? _readPendingLegacyMeta() =>
      _legacyJournal.read(shouldPrune: _shouldPrunePendingLegacy);

  bool _upsertPendingLegacyMeta(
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

  void _removePendingLegacyMeta(String serverId, String clientId) {
    _legacyJournal.remove(
      (serverId, clientId),
      shouldPrune: _shouldPrunePendingLegacy,
    );
  }

  final _legacyCleanupInFlight = <_PendingLegacyKey>{};

  Future<void> _revokeLegacyAndClearPending(
    Spi spi,
    DirectMonitorEndpoint ep, {
    required String clientId,
  }) async {
    final key = (spi.id, clientId);
    if (!_legacyCleanupInFlight.add(key)) return;
    try {
      final ok = await _revokeEndpoint(spi, ep, clientId: clientId);
      if (ok) _removePendingLegacyMeta(spi.id, clientId);
    } finally {
      _legacyCleanupInFlight.remove(key);
    }
  }

  Future<void> _retryPendingLegacyCleanups(
    List<Spi> servers, {
    Set<_PendingLegacyKey> skipKeys = const {},
  }) async {
    final pending = _readPendingLegacyMeta();
    if (pending == null || pending.isEmpty) return;
    final hasUnconfirmed = pending.values.any((e) => !e.confirmed);
    final nativeHeld = hasUnconfirmed ? await _heldTokens() : null;
    if (_disposed || !Stores.isReady) return;
    final byId = {for (final s in servers) s.id: s};
    for (final entry in pending.entries) {
      final key = entry.key;
      final serverId = key.$1;
      final clientId = key.$2;
      final record = entry.value;
      if (skipKeys.contains(key) ||
          _legacyCleanupInFlight.contains(key) ||
          _isDeleting(serverId) ||
          isSharedLegacyWidgetClientId(clientId)) {
        continue;
      }
      var eligible = record.confirmed;
      if (!eligible && nativeHeld != null) {
        final repNodeId = record.replacementNodeId;
        final isV1Legacy = clientId == legacyWidgetClientId(serverId);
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
          _upsertPendingLegacyMeta(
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
        _revokeLegacyAndClearPending(spi, match, clientId: clientId),
      );
    }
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

  static List<Map<Object?, Object?>>? _decodeNativeTokenEntries(String? raw) {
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

  static String? _matchCurrentNodeForNativeClientId({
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
            widgetClientId(serverId, upgraded.nodeId, currentInstallId)) {
      return upgraded.nodeId;
    }
    final endpoints = endpointsOfServer?.call(serverId) ?? const [];
    for (final ep in endpoints) {
      if (ep.endpoint == endpoint &&
          nativeClientId ==
              widgetClientId(serverId, ep.nodeId, currentInstallId)) {
        return ep.nodeId;
      }
    }
    return null;
  }

  /// Classifies a single decoded native `widgetTokenState()` entry into this
  /// installation's current `widget3:` slot or a legacy (`widget:`, shared
  /// `widget2:`, or superseded `widget3:`) slot.
  static _ClassifiedNativeToken? _classifyNativeTokenEntry(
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
              nativeClientId == widgetClientId(id, rawNodeId, currentInstallId),
          hasNativeClientId: true,
        );
      }
      final matchedNodeId = _matchCurrentNodeForNativeClientId(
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
              ? widgetClientId(id, rawNodeId, currentInstallId)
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
        clientId: legacyScopedWidgetClientId(id, rawNodeId),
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
            ? widgetClientId(id, meta.nodeId, currentInstallId)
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
      clientId: legacyWidgetClientId(id),
      isCurrent: false,
      hasNativeClientId: false,
    );
  }

  @visibleForTesting
  static ({
    String serverId,
    String rawEndpoint,
    String endpoint,
    int expiresAt,
    String? rawNodeId,
    String? resolvedNodeId,
    String clientId,
    bool isCurrent,
    bool hasNativeClientId,
  })?
  classifyNativeTokenEntryForTest(
    Map<Object?, Object?> entry, {
    required String currentInstallId,
    ({String nodeId, String endpoint, String? installationId})? upgraded,
    bool useUpgradedMetaFallback = true,
    List<DirectMonitorEndpoint> Function(String serverId)? endpointsOfServer,
  }) => _classifyNativeTokenEntry(
    entry,
    currentInstallId: currentInstallId,
    upgraded: upgraded,
    useUpgradedMetaFallback: useUpgradedMetaFallback,
    endpointsOfServer: endpointsOfServer,
  );

  static ({String nodeId, String endpoint, String? installationId})?
  _upgradedRef(_UpgradedSlotMeta? meta) => meta == null
      ? null
      : (
          nodeId: meta.nodeId,
          endpoint: meta.endpoint,
          installationId: meta.installationId,
        );

  /// Resolves whether native widget storage or persisted pending cleanup
  /// metadata holds unrevoked, installation-owned legacy `widget:$serverId` or
  /// non-excluded `widget3:<hash>` tokens for [serverId], returning each
  /// `(endpoint, clientId, nodeId)` tuple. Shared cross-device `widget2:`
  /// slots are excluded so one installation cannot revoke another's live token.
  Future<List<({String endpoint, String clientId, String? nodeId})>>
  _liveLegacyTargetsFor(
    String serverId, {
    Set<String> excludeClientIds = const {},
  }) async {
    final targets = <({String endpoint, String clientId, String? nodeId})>[];
    final seen = <(String, String)>{};
    void add(String endpoint, String clientId, {String? nodeId}) {
      if (isSharedLegacyWidgetClientId(clientId) ||
          excludeClientIds.contains(clientId)) {
        return;
      }
      if (seen.add((endpoint, clientId))) {
        targets.add((endpoint: endpoint, clientId: clientId, nodeId: nodeId));
      }
    }

    final pending = _readPendingLegacyMeta();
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

    final upgraded = _upgradedRef(_readUpgradedMeta()[serverId]);
    final currentInstallId = ensureInstallationId();
    final preEndpoints = _currentWidgetEndpointsOf(serverId);
    final entries = _decodeNativeTokenEntries(await _readNativeTokenState());
    if (_disposed) return const [];
    if (entries == null || entries.isEmpty) return targets;
    for (final entry in entries) {
      if (entry['id'] != serverId) continue;
      final classified = _classifyNativeTokenEntry(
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

  Future<_HeldTokenState> _heldTokens({
    bool useUpgradedMetaFallback = true,
  }) async {
    final endpoints = <ScopedEndpointSlotKey, ScopedToken>{};
    final rawNativeEndpoints = <ScopedEndpointSlotKey, ScopedToken>{};
    final legacy = <String, ScopedToken>{};
    final legacyClientIds = <String, String>{};
    final legacyNodeIds = <String, String?>{};
    final legacyRawAddrs = <String, String>{};
    final currentInstallId = ensureInstallationId();
    final upgradedMeta = useUpgradedMetaFallback
        ? _readUpgradedMeta()
        : const <String, _UpgradedSlotMeta>{};
    final entries = _decodeNativeTokenEntries(await _readNativeTokenState());
    if (entries != null) {
      for (final entry in entries) {
        final serverId = entry['id'];
        final classified = _classifyNativeTokenEntry(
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

  void _schedulePush() {
    _pushDebouncer?.cancel();
    _pushDebouncer = Timer(_pushDebounce, () => unawaited(push()));
  }

  /// Revokes a single `(old.id, ep.nodeId)` widget token ahead of the next
  /// mint for that endpoint without disrupting other endpoints on [old].
  void revokeEndpoint(Spi old, DirectMonitorEndpoint ep) {
    if (!_supported || _disposed) return;
    final slotKey = (old.id, ep.nodeId);
    _editGens.update(slotKey, (gen) => gen + 1, ifAbsent: () => 1);
    _invalidatedSlots.add(slotKey);
    final directClientId = _clientIdFor(old.id, ep.nodeId);
    final legacyCheck = _liveLegacyTargetsFor(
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
          if (ok) _removePendingLegacyMeta(old.id, target.clientId);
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
    final guardToken = Object();
    (_deletionGuards[id] ??= <Object>{}).add(guardToken);
    _deletedDuringPush.add(id);
    _deletionSnapshots.putIfAbsent(
      id,
      () => (
        directEndpoints: SpiRouteQuery.directMonitorEndpointsOf(spi),
        allMonitorEndpoints: allMonitorEndpointsOf(spi),
      ),
    );
    var released = false;
    return () {
      if (released || _disposed) return;
      released = true;
      final guards = _deletionGuards[id];
      if (guards != null) {
        guards.remove(guardToken);
        if (guards.isEmpty) _deletionGuards.remove(id);
      }
      if (_deletionGuards.containsKey(id)) return;
      final activeRevoke = _deletions[id];
      if (activeRevoke != null) {
        unawaited(
          activeRevoke.then((_) {
            if (_deletionGuards.containsKey(id) ||
                !identical(_deletions[id], activeRevoke)) {
              return;
            }
            _deletions.remove(id);
            if (!_isDeleting(id)) {
              _deletionSnapshots.remove(id);
              if (!_disposed && _currentWidgetEndpointsOf(id).isNotEmpty) {
                unawaited(push());
              }
            }
          }),
        );
      } else if (!_isDeleting(id)) {
        _deletionSnapshots.remove(id);
        final skippedPush = _guardedDuringPush.remove(id);
        _deletedDuringPush.remove(id);
        if (skippedPush && _currentWidgetEndpointsOf(id).isNotEmpty) {
          unawaited(push());
        }
      }
    };
  }

  /// Revokes this installation's widget credentials for a deleted [spi] after
  /// the database deletion commits.
  void revokeServer(Spi spi) {
    if (!_supported || _disposed) return;
    final id = spi.id;
    _deletedDuringPush.add(id);
    _guardedDuringPush.remove(id);
    _invalidatedServers.add(id);
    final snapshot = _deletionSnapshots[id];
    final endpoints =
        snapshot?.directEndpoints ?? SpiRouteQuery.directMonitorEndpointsOf(spi);
    final allEndpoints =
        snapshot?.allMonitorEndpoints ?? allMonitorEndpointsOf(spi);
    final directClientIds = <String, String>{};
    for (final ep in endpoints) {
      _invalidatedSlots.add((id, ep.nodeId));
      directClientIds[ep.nodeId] = _clientIdFor(spi.id, ep.nodeId);
    }
    final legacyCheck = _liveLegacyTargetsFor(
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
          if (ok) _removePendingLegacyMeta(spi.id, target.clientId);
        }
      }(),
    ]).then<void>((_) {
      if (!_deletionGuards.containsKey(id) &&
          identical(_deletions[id], revoke)) {
        _deletions.remove(id);
        _deletionSnapshots.remove(id);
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
      if (_revokeToken case final revoke?) {
        await revoke(spi, ep);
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
    _pushDebouncer?.cancel();
    _pushDebouncer = null;
    _pushes.cancelPending();
    unawaited(_serverStoreSub?.cancel());
    _serverStoreSub = null;
    unawaited(_nodeStoreSub?.cancel());
    _nodeStoreSub = null;
    unawaited(_credStoreSub?.cancel());
    _credStoreSub = null;
  }
}
