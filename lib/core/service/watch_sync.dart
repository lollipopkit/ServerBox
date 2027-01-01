import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:server_box/core/diag.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/service/scoped_token.dart';
import 'package:server_box/core/service/watch_sync_codec.dart';
import 'package:server_box/core/service/watch_sync_legacy.dart';
import 'package:server_box/core/utils/coalesced.dart';
import 'package:server_box/data/model/server/monitor/agent_endpoint.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/local_sync_state.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:watch_connectivity/watch_connectivity.dart';

/// Keeps the watch app's server list in step with this app's.
///
/// The watch is a separate process on a separate device that reaches monitor
/// agents directly; all it needs from here is *which* servers to show and how
/// to authenticate each direct `MonitorNode` endpoint (#2107).
///
/// Each `(serverId, nodeId)` direct Monitor endpoint owns an independent
/// [_EndpointTokenSlot] state machine scoped to `watch:$serverId:$nodeId`, so
/// multiple direct URLs of one server never revoke each other, and revoking
/// one URL leaves the others working. Legacy `watch:$serverId` tokens from
/// older builds are kept for the first endpoint until it mints its own
/// per-node token, then best-effort revoked.
final class WatchSync {
  WatchSync._()
    : _enabled = null,
      _readContext = null,
      _writeContext = null,
      _createWatchConnectivity = null,
      _issueEndpointToken = null,
      _revokeEndpointToken = null,
      _checkToken = null,
      _now = DateTime.now,
      _revokeRetryDelay = _defaultRevokeRetryDelay,
      _revokeCredentialTtl = _defaultRevokeCredentialTtl,
      _mintWait = _defaultMintWait;

  @visibleForTesting
  WatchSync.forTest({
    bool this._enabled = true,
    this._readContext,
    this._writeContext,
    this._createWatchConnectivity,
    this._issueEndpointToken,
    this._revokeEndpointToken,
    this._checkToken,
    DateTime Function()? now,
    this._revokeRetryDelay = Duration.zero,
    this._revokeCredentialTtl = _defaultRevokeCredentialTtl,
    this._mintWait = _defaultMintWait,
  }) : _now = now ?? DateTime.now;

  static final instance = WatchSync._();

  final bool? _enabled;
  final Future<Map<String, dynamic>?> Function()? _readContext;
  final Future<void> Function(Map<String, dynamic> payload)? _writeContext;
  final WatchConnectivity Function()? _createWatchConnectivity;
  final Future<ScopedToken> Function(
    Spi spi,
    DirectMonitorEndpoint endpoint,
    String clientId,
  )?
  _issueEndpointToken;
  final Future<void> Function(
    Spi spi,
    DirectMonitorEndpoint endpoint,
    String clientId,
    String? endpointOverride,
  )?
  _revokeEndpointToken;
  final Future<bool?> Function(DirectMonitorEndpoint endpoint, String token)?
  _checkToken;
  final DateTime Function() _now;
  final Duration _revokeRetryDelay;
  final Duration _revokeCredentialTtl;
  final Duration _mintWait;

  bool get _isEnabled => _enabled ?? isIOS;

  /// Coalesces the burst of store events one server/node edit produces.
  static const _pushDebounce = Duration(milliseconds: 500);

  /// Bounded retries and retention window for a pre-deletion / pre-change
  /// credential snapshot held in memory solely to revoke its old watch token.
  static const _maxRevokeRetries = 2;
  static const _defaultRevokeRetryDelay = Duration(seconds: 3);
  static const _defaultRevokeCredentialTtl = Duration(seconds: 30);

  /// How long a reply to the watch waits for tokens still being minted, so a
  /// fresh watch does not start from an empty list.
  static const _defaultMintWait = Duration(seconds: 5);

  /// The slots whose agent may hold a token of this phone's, in `sync_state`:
  /// from its issue until its revoke. Absent with an older build, which kept no
  /// account of them.
  static const _issuedKey = 'local:watch_issued_slots';

  /// One instance for the whole app: [MethodChannel.setMethodCallHandler] keeps
  /// a single handler, so a second `WatchConnectivity` would silently take the
  /// callbacks over — including the responder the watch depends on.
  WatchConnectivity? _wc;

  StreamSubscription<Map<String, dynamic>>? _activationSub;
  StreamSubscription<Map<String, dynamic>>? _messageSub;
  StreamSubscription<Map<String, dynamic>>? _contextSub;
  late final _storeDebouncer = MonitorStoreDebouncer(
    onTrigger: () => unawaited(push()),
    delay: _pushDebounce,
  );
  late final _pushes = Coalesced(_pushOnce);

  /// Per-`(serverId, nodeId)` token state machines.
  final Map<ScopedEndpointSlotKey, _EndpointTokenSlot> _slots = {};

  /// Shared ref-counted pre-commit deletion guard & endpoint snapshot holder.
  final _deletionGuard = ServerDeletionGuard();

  bool _isDeleting(String serverId) => _deletionGuard.isGuarded(serverId);

  late final _legacy = WatchLegacyCoordinator(
    isDisposed: () => _disposed,
    isContextSeeded: () => _contextSeeded,
    isDeleting: _isDeleting,
    hasSlotPendingLegacyRevoke: _hasSlotPendingLegacyRevoke,
    slotNeedsLegacyUpgrade: (key) => _slots[key]?.needsLegacyUpgrade == true,
    now: _now,
    revokeRetryDelay: _revokeRetryDelay,
    revokeCredentialTtl: _revokeCredentialTtl,
    maxRevokeRetries: _maxRevokeRetries,
    lookupServer: _lookupServer,
    readExistingTokens: _existingTokens,
    revokeEndpoint: _revokeEndpoint,
    queueSlotRevoke:
        (
          spi,
          ep, {
          required clientId,
          required endpointOverride,
          reusePending = false,
        }) {
          final slot = _slot((spi.id, ep.nodeId));
          if (_isDeleting(spi.id)) slot.deleting = true;
          _queueRevoke(
            slot,
            spi,
            ep,
            clientId: clientId,
            endpointOverride: endpointOverride,
            reusePending: reusePending,
          );
          _reconcileSlot(slot);
        },
    legacyClientId: legacyWatchClientId,
  );

  /// Whether `_seedFromContext()` has completed a full context read and seeded
  /// reusable per-node tokens. Kept separate from `_legacy.priorLegacyDiscovered`
  /// so an early endpoint edit never skips full seeding of unrelated nodes.
  var _contextSeeded = false;

  bool _hasSlotPendingLegacyRevoke(String serverId) {
    final legacyId = legacyWatchClientId(serverId);
    for (final entry in _slots.entries) {
      if (entry.key.$1 == serverId &&
          entry.value.pendingRevokes.any((r) => r.clientId == legacyId)) {
        return true;
      }
    }
    return false;
  }

  /// Lazily seeded once from the existing watch application context.
  Future<void>? _contextSeed;

  /// Bounded retry scheduler triggered when initial context discovery fails so
  /// the watch recovers without waiting for an unrelated store change or pull.
  final _discoveryRetry = BoundedBackoffRetry();

  @visibleForTesting
  bool get hasDiscoveryRetryScheduledForTest => _discoveryRetry.isScheduled;

  void _scheduleDiscoveryRetry() {
    if (_disposed || _contextSeeded || !Stores.isReady) return;
    _discoveryRetry.schedule(() {
      if (_disposed || _contextSeeded || !Stores.isReady) return;
      unawaited(push());
    });
  }

  /// Completes once [_wc] is either connected or known to be unavailable, so
  /// callers racing app startup wait rather than silently doing nothing.
  Future<void>? _ready;

  /// Whether the phone currently has a paired watch. When false, slots only
  /// drain pending revocations and never mint new tokens or re-trigger pushes.
  var _paired = true;

  var _disposed = false;

  /// Checks whether a watch is paired with this phone.
  Future<bool> checkWatchPaired() async {
    if (!_isEnabled || _disposed) return false;
    if (_writeContext != null) return true;
    await _setupOnce();
    if (_disposed) return false;
    return await _wc?.isPaired ?? false;
  }

  Future<void> init() async {
    if (!_isEnabled) return;
    await push();
  }

  /// Rebuilds the payload and hands it to the watch.
  Future<void> push() {
    if (!_isEnabled || _disposed) return Future.value();
    return _pushes();
  }

  Future<void> _pushOnce() async {
    if (_disposed || !Stores.isReady) return;
    if (_writeContext case final writeContext?) {
      final payload = await buildPayload();
      if (_disposed || !Stores.isReady) return;
      if (!_legacy.persistPendingBeforeWrite(payload)) return;
      _legacy.markDeliveredCleanups(payload);
      await writeContext(payload);
      return;
    }

    try {
      await _setupOnce();
    } catch (e, s) {
      Loggers.app.warning('Watch sync setup failed', e, s);
      if (!_contextSeeded) _scheduleDiscoveryRetry();
      return;
    }

    final wc = _wc;
    if (wc == null || _disposed || !Stores.isReady) return;
    final bool paired;
    try {
      paired = await wc.isPaired;
    } catch (e, s) {
      Loggers.app.warning('Watch paired check failed', e, s);
      if (!_contextSeeded) _scheduleDiscoveryRetry();
      return;
    }
    if (_disposed || !Stores.isReady) return;
    _paired = paired;
    if (!paired) {
      _revokeSelectedServers();
      return;
    }

    final payload = await buildPayload();
    if (_disposed || !Stores.isReady) return;
    if (!_legacy.persistPendingBeforeWrite(payload)) return;
    _legacy.markDeliveredCleanups(payload);

    Diag.crumb(SbDiag.sync, 'watch push');
    try {
      await wc.updateApplicationContext(payload);
    } catch (e, s) {
      Loggers.app.warning('Failed to update watch application context', e, s);
      return;
    }

    try {
      if (await wc.isReachable) await wc.sendMessage(payload);
    } catch (e, s) {
      Loggers.app.info('Watch realtime update skipped: $e', e, s);
    }
  }

  @visibleForTesting
  static int nextRevision() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _revision = now > _revision ? now : _revision + 1;
    return _revision;
  }

  static int _revision = 0;

  /// What the watch app is told to display right now.
  ///
  /// Reads only tokens currently active in per-endpoint slots so a slow or
  /// offline monitor never blocks publishing the remaining servers/endpoints.
  /// Any selected endpoint without a ready token is reconciled in the
  /// background and triggers a follow-up [push] once minted.
  Future<Map<String, dynamic>> buildPayload({Duration? waitForMints}) async {
    await _seedFromContextOnce();

    if (waitForMints != null && _contextSeeded) {
      final missing = <_EndpointTokenSlot>[];
      _readyTokens(syncedServerIds(), missing: missing);
      final running = [
        for (final slot in missing)
          if (slot.phase == _SlotPhase.minting) ?slot.running,
      ];
      if (running.isNotEmpty) {
        await Future.wait(running).timeout(
          waitForMints,
          onTimeout: () => const [],
        );
      }
    }

    final revision = nextRevision();
    final selectedIds = syncedServerIds();
    return payloadFrom(
      selectedIds: selectedIds,
      lookup: _lookupServer,
      endpointTokens: _readyTokens(
        selectedIds,
        reconcile: _contextSeeded && waitForMints == null,
      ),
      stamp: revision,
    );
  }

  /// Active tokens for every direct Monitor endpoint of [selectedIds].
  Map<ScopedEndpointSlotKey, ScopedToken> _readyTokens(
    List<String> selectedIds, {
    List<_EndpointTokenSlot>? missing,
    bool reconcile = true,
  }) {
    if (!Stores.isReady) return const {};
    final now = _now();
    final tokens = <ScopedEndpointSlotKey, ScopedToken>{};
    for (final id in selectedIds) {
      if (_isDeleting(id)) {
        _deletionGuard.markSkippedDuringPush(id);
        continue;
      }
      final spi = _lookupServer(id);
      if (spi == null) continue;
      final endpoints = SpiRouteQuery.directMonitorEndpointsOf(spi);
      for (final ep in endpoints) {
        final slotKey = (id, ep.nodeId);
        final slot = _slot(slotKey);
        if (slot.deleting) continue;
        final key = ep.issueKey;
        if (slot.usableToken(key: key, endpoint: ep.endpoint, now: now)
            case final tok?) {
          tokens[slotKey] = tok;
          // Served on while its replacement is minted in the background: a
          // legacy `watch:$serverId` token for the `watch:$serverId:$nodeId`
          // one, or one due for renewal. A payload without a server makes the
          // watch forget it, and the agent may be out of reach for days.
          if (reconcile &&
              (slot.needsLegacyUpgrade ||
                  slot.isDue(tok, ep.endpoint, now))) {
            _reconcileSlot(slot);
          }
        } else {
          if (reconcile) _reconcileSlot(slot);
          missing?.add(slot);
        }
      }
    }
    return tokens;
  }

  Future<void> _seedFromContextOnce() {
    if (_contextSeeded) return Future.value();
    return _contextSeed ??= _seedFromContext().whenComplete(() {
      if (!_contextSeeded) _contextSeed = null;
    });
  }

  Future<void> _seedFromContext() async {
    _legacy.ensurePersistedLoaded();
    final existing = await _existingTokens();
    if (_disposed || !Stores.isReady) return;
    if (existing == null) {
      _scheduleDiscoveryRetry();
      return;
    }
    final (:endpoints, :legacy) = existing;
    _contextSeeded = true;
    _legacy.priorLegacyDiscovered = true;
    _discoveryRetry.reset();
    final activeLegacy = _legacy.recordDiscoveredLegacy(legacy);
    if (endpoints.isEmpty && activeLegacy.isEmpty) return;

    final selectedIds = syncedServerIds();
    final invalidatedSlots = <ScopedEndpointSlotKey>{
      for (final entry in _slots.entries)
        if (entry.value.revokeGen > 0 || entry.value.hasPendingRevoke)
          entry.key,
    };
    final reusable = reusableEndpointTokens(
      serverIds: selectedIds,
      lookup: _lookupServer,
      existing: endpoints,
      legacyExisting: activeLegacy,
      now: _now(),
      invalidatedSlots: invalidatedSlots,
      invalidatedServerIds: _deletionGuard.guardedServerIds,
      due: true,
    );
    for (final entry in reusable.entries) {
      final (serverId, nodeId) = entry.key;
      final spi = _lookupServer(serverId);
      if (spi == null) continue;
      final ep = SpiRouteQuery.directMonitorEndpointsOf(spi)
          .where((e) => e.nodeId == nodeId)
          .firstOrNull;
      if (ep == null) continue;
      final slot = _slot(entry.key);
      if (slot.revokeGen > 0 ||
          slot.hasPendingRevoke ||
          slot.phase != _SlotPhase.idle) {
        continue;
      }
      if (entry.value.legacySlot) {
        slot.seedLegacy(
          token: entry.value,
          key: ep.issueKey,
          endpoint: ep,
          legacyEndpoint: entry.value.endpoint,
        );
      } else {
        slot.seed(token: entry.value, key: ep.issueKey, endpoint: ep);
      }
    }

    // Track legacy cleanup targets for selected servers, AND immediately queue
    // revocation for any excluded server whose legacy token was discovered now
    // (for example after an earlier failed context read during exclusion).
    final selectedSet = selectedIds.toSet();
    final excludedSet = Stores.setting.watchExcludedServerIds.fetch().toSet();
    for (final entry in activeLegacy.entries) {
      final serverId = entry.key;
      if (_isDeleting(serverId)) continue;
      final spi = _lookupServer(serverId);
      if (spi == null) continue;
      final eps = SpiRouteQuery.directMonitorEndpointsOf(spi);
      if (!selectedSet.contains(serverId)) {
        if (excludedSet.contains(serverId)) {
          _legacy.queuePriorLegacyRevoke(spi, eps, entry.value);
        }
        continue;
      }
      final targetEp = eps
          .where((e) => e.endpoint == entry.value.endpoint)
          .firstOrNull;
      if (targetEp == null) continue;
      final slot = _slot((serverId, targetEp.nodeId));
      if (slot.revokeGen > 0 ||
          slot.hasPendingRevoke ||
          slot.legacyEndpointToRevoke != null) {
        continue;
      }
      slot.legacyEndpointToRevoke = entry.value.endpoint;
    }
  }

  _EndpointTokenSlot _slot(ScopedEndpointSlotKey key) =>
      _slots.putIfAbsent(key, () => _EndpointTokenSlot(key.$1, key.$2));

  /// Schedules a revoke for a single `(spi.id, endpoint.nodeId)` slot without
  /// affecting other direct Monitor endpoints on the same server (#2107).
  void revokeEndpoint(Spi spi, DirectMonitorEndpoint endpoint) {
    if (_disposed) return;
    final slotKey = (spi.id, endpoint.nodeId);
    final slot = _slot(slotKey);
    final pendingLegacy = _legacy.pendingCleanupAt(slotKey);
    final activeLegacyOnly =
        slot.needsLegacyUpgrade && slot.activeToken?.legacySlot == true;
    final slotLegacyMatches = slot.legacyEndpointToRevoke == endpoint.endpoint;
    final pendingLegacyMatches =
        pendingLegacy != null &&
        pendingLegacy.legacyEndpoint == endpoint.endpoint;
    if (pendingLegacyMatches) {
      _legacy.takePendingCleanup(slotKey);
    }

    if (activeLegacyOnly && slotLegacyMatches) {
      _queueRevoke(
        slot,
        spi,
        endpoint,
        clientId: legacyWatchClientId(spi.id),
        endpointOverride: endpoint.endpoint,
      );
      _reconcileSlot(slot);
      return;
    }

    _queueRevoke(
      slot,
      spi,
      endpoint,
      clientId: watchClientId(spi.id, endpoint.nodeId),
      endpointOverride: null,
    );

    if (slotLegacyMatches || pendingLegacyMatches) {
      _queueRevoke(
        slot,
        spi,
        endpoint,
        clientId: legacyWatchClientId(spi.id),
        endpointOverride: endpoint.endpoint,
      );
    } else {
      _legacy.ensurePersistedLoaded();
      if (_legacy.priorTokenFor(spi.id)?.endpoint == endpoint.endpoint) {
        _queueRevoke(
          slot,
          spi,
          endpoint,
          clientId: legacyWatchClientId(spi.id),
          endpointOverride: endpoint.endpoint,
        );
      } else if (!_legacy.priorLegacyDiscovered) {
        // Context has not been read successfully yet: inspect prior context to
        // check if this edited endpoint is the legacy `watch:$serverId` issuer,
        // revoking only on exact endpoint match so unrelated nodes stay intact.
        unawaited(_legacy.revokeLegacyEndpointFromPriorContext(spi, endpoint));
      }
    }
    _reconcileSlot(slot);
  }

  /// Drains one endpoint slot (plus any deferred post-ACK legacy cleanup on
  /// that slot), returning whether a legacy `watch:$serverId` revoke was
  /// queued.
  bool _revokeSlotEntry({
    required _EndpointTokenSlot slot,
    required Spi spi,
    required DirectMonitorEndpoint? primaryEndpoint,
    required String? primaryEndpointOverride,
  }) {
    final pendingLegacy = _legacy.takePendingCleanup(slot.key);
    if (primaryEndpoint == null && pendingLegacy == null) return false;
    final needsLegacyUpgrade = slot.needsLegacyUpgrade;
    var queuedLegacy = false;
    if (primaryEndpoint != null) {
      final clientId = needsLegacyUpgrade
          ? legacyWatchClientId(spi.id)
          : watchClientId(spi.id, slot.nodeId);
      final endpointOverride = needsLegacyUpgrade
          ? (slot.legacyEndpointToRevoke ?? primaryEndpointOverride)
          : primaryEndpointOverride;
      if (needsLegacyUpgrade) queuedLegacy = true;
      _queueRevoke(
        slot,
        spi,
        primaryEndpoint,
        clientId: clientId,
        endpointOverride: endpointOverride,
      );
    }
    if (pendingLegacy != null && !needsLegacyUpgrade) {
      queuedLegacy = true;
      _queueRevoke(
        slot,
        spi,
        pendingLegacy.endpoint,
        clientId: legacyWatchClientId(spi.id),
        endpointOverride: pendingLegacy.legacyEndpoint,
      );
    }
    _reconcileSlot(slot);
    return queuedLegacy;
  }

  void _scheduleRevokeAll(
    Spi spi, {
    bool useActiveEndpoint = true,
    List<DirectMonitorEndpoint>? preDeleteDirectEndpoints,
    List<DirectMonitorEndpoint>? preDeleteAllEndpoints,
  }) {
    if (_disposed) return;
    final endpoints =
        preDeleteDirectEndpoints ?? SpiRouteQuery.directMonitorEndpointsOf(spi);
    final handledNodeIds = <String>{};
    var queuedLegacyRevoke = false;
    for (final ep in endpoints) {
      handledNodeIds.add(ep.nodeId);
      final slot = _slot((spi.id, ep.nodeId));
      final activeEp = useActiveEndpoint ? slot.activeToken?.endpoint : null;
      if (_revokeSlotEntry(
        slot: slot,
        spi: spi,
        primaryEndpoint: ep,
        primaryEndpointOverride: activeEp,
      )) {
        queuedLegacyRevoke = true;
      }
    }
    // Also drain any pre-existing slot for this server whose node was already
    // removed from routes.
    for (final entry in List.of(_slots.entries)) {
      if (entry.key.$1 != spi.id || handledNodeIds.contains(entry.key.$2)) {
        continue;
      }
      final slot = entry.value;
      final activeTok = slot.activeToken;
      final fallbackEp = activeTok == null
          ? null
          : (slot.activeEndpoint ??
                preDeleteAllEndpoints
                    ?.where((e) => e.nodeId == slot.nodeId)
                    .firstOrNull ??
                lookupStoredMonitorEndpoint(slot.nodeId, activeTok.endpoint) ??
                DirectMonitorEndpoint(
                  nodeId: slot.nodeId,
                  url: activeTok.endpoint,
                ));
      if (_revokeSlotEntry(
        slot: slot,
        spi: spi,
        primaryEndpoint: fallbackEp,
        primaryEndpointOverride: activeTok?.endpoint,
      )) {
        queuedLegacyRevoke = true;
      }
    }
    if (!queuedLegacyRevoke) {
      _legacy.ensurePersistedLoaded();
      final priorLegacy = _legacy.priorTokenFor(spi.id);
      if (priorLegacy != null) {
        _legacy.queuePriorLegacyRevoke(
          spi,
          endpoints,
          priorLegacy,
          preDeleteSnapshot: preDeleteAllEndpoints,
        );
      } else if (!_legacy.priorLegacyDiscovered) {
        // Context has not been read successfully yet (e.g. server excluded
        // immediately after upgrade or after a transient read failure): read
        // prior context independently of reuse eligibility so any legacy
        // `watch:$serverId` token is still discovered and revoked.
        unawaited(
          _legacy.revokeLegacyFromPriorContext(
            spi,
            endpoints,
            preDeleteSnapshot: preDeleteAllEndpoints,
          ),
        );
      }
    }
  }

  /// Revokes all old direct endpoints of [spi] after a server edit is saved.
  void revokeEditedServer(Spi spi) {
    _scheduleRevokeAll(spi, useActiveEndpoint: false);
  }

  void _queueRevoke(
    _EndpointTokenSlot slot,
    Spi spi,
    DirectMonitorEndpoint endpoint, {
    required String clientId,
    required String? endpointOverride,
    bool reusePending = false,
  }) {
    final now = _now();
    slot.requestRevoke(
      _PendingRevoke(
        spi: spi,
        endpoint: endpoint,
        clientId: clientId,
        endpointOverride: endpointOverride,
        deadline: now.add(_revokeCredentialTtl),
      ),
      reusePendingAt: reusePending ? now : null,
    );
  }

  static Spi? _lookupServer(String serverId) =>
      Stores.isReady ? Stores.server.fetchOneRaw(serverId) : null;

  void _reconcileSlot(_EndpointTokenSlot slot) {
    if (_disposed) return;
    if (slot.retryTimer != null) return;
    if (slot.running != null) {
      slot.dirty = true;
      return;
    }
    slot.running = _runSlot(slot).whenComplete(() {
      slot.running = null;
      if (_disposed || slot.retryTimer != null) return;
      if (slot.dirty) {
        slot.dirty = false;
        _reconcileSlot(slot);
      } else if (slot.isSettled &&
          identical(_slots[slot.key], slot) &&
          (!_isEnabled ||
              _lookupDirectEndpoint(slot.serverId, slot.nodeId) == null)) {
        _slots.remove(slot.key);
      }
    });
  }

  (Spi, DirectMonitorEndpoint)? _lookupDirectEndpoint(
    String serverId,
    String nodeId,
  ) {
    final spi = _lookupServer(serverId);
    if (spi == null) return null;
    for (final ep in SpiRouteQuery.directMonitorEndpointsOf(spi)) {
      if (ep.nodeId == nodeId) return (spi, ep);
    }
    return null;
  }

  Future<void> _runSlot(_EndpointTokenSlot slot) async {
    while (!_disposed) {
      slot.dirty = false;

      // 1. Revoke always runs before any mint for the same endpoint slot.
      if (slot.hasPendingRevoke) {
        final shouldRetryLater = await _stepRevoke(slot);
        if (shouldRetryLater) return;
        continue;
      }

      if (!_isEnabled ||
          !_paired ||
          slot.deleting ||
          _isDeleting(slot.serverId)) {
        slot.clearActive();
        slot.phase = _SlotPhase.idle;
        return;
      }

      // 2. Check desired state from the store.
      if (!Stores.isReady) {
        slot.phase = slot.activeToken != null
            ? _SlotPhase.active
            : _SlotPhase.idle;
        return;
      }
      final found = _lookupDirectEndpoint(slot.serverId, slot.nodeId);
      if (found == null ||
          Stores.setting.watchExcludedServerIds
              .fetch()
              .contains(slot.serverId)) {
        slot.clearActive();
        slot.phase = _SlotPhase.idle;
        return;
      }

      final (spi, ep) = found;
      final key = ep.issueKey;

      // Already active with matching credentials, no renewal due, and per-node token.
      final usable = slot.usableToken(
        key: key,
        endpoint: ep.endpoint,
        now: _now(),
      );
      if (!slot.needsLegacyUpgrade &&
          usable != null &&
          !slot.isDue(usable, ep.endpoint, _now())) {
        slot.phase = _SlotPhase.active;
        return;
      }

      // One given at another address, the node having moved, is left to expire.
      final upgradingLegacy = slot.needsLegacyUpgrade;
      final legacyEndpointToRevoke = slot.legacyEndpointToRevoke;
      if (!upgradingLegacy && usable == null) slot.clearActive();

      slot.phase = _SlotPhase.minting;
      final genBeforeMint = slot.revokeGen;
      final minted = await _mintToken(spi, ep);

      if (_disposed || !Stores.isReady) {
        slot.phase = slot.activeToken != null
            ? _SlotPhase.active
            : _SlotPhase.idle;
        return;
      }

      if (slot.hasPendingRevoke || slot.revokeGen != genBeforeMint) {
        if (minted != null) {
          _queueRevoke(
            slot,
            spi,
            ep,
            clientId: watchClientId(spi.id, ep.nodeId),
            endpointOverride: ep.endpoint,
            reusePending: true,
          );
        }
        continue;
      }

      if (minted == null) {
        slot.phase = slot.activeToken != null
            ? _SlotPhase.active
            : _SlotPhase.idle;
        return;
      }

      // Re-check latest selection and credentials before activating.
      final latestFound = _lookupDirectEndpoint(slot.serverId, slot.nodeId);
      final latestExcluded = Stores.setting.watchExcludedServerIds
          .fetch()
          .contains(slot.serverId);
      if (latestFound == null ||
          latestExcluded ||
          slot.deleting ||
          _isDeleting(slot.serverId) ||
          !_paired) {
        if (_isDeleting(slot.serverId)) {
          _deletionGuard.markSkippedDuringPush(slot.serverId);
        }
        _queueRevoke(
          slot,
          spi,
          ep,
          clientId: watchClientId(spi.id, ep.nodeId),
          endpointOverride: ep.endpoint,
        );
        continue;
      }
      final (_, latestEp) = latestFound;
      if (latestEp.issueKey != key) {
        if (latestEp.endpoint != ep.endpoint) {
          _queueRevoke(
            slot,
            spi,
            ep,
            clientId: watchClientId(spi.id, ep.nodeId),
            endpointOverride: ep.endpoint,
          );
        }
        continue;
      }

      if (!minted.worksAt(ep.endpoint, _now())) {
        // Past its time by this clock, or for another address. The agent keeps
        // one token for each client id, so the one held here is gone there; a
        // legacy one has an id of its own.
        if (!upgradingLegacy) slot.clearActive();
        slot.phase = slot.activeToken != null
            ? _SlotPhase.active
            : _SlotPhase.idle;
        return;
      }

      final token = minted.copyWith(legacySlot: false);
      slot.activate(token: token, key: key, endpoint: ep);
      _noteIssued(slot.key, true);
      slot.issuedDue = token.servesEndpoint(ep.endpoint, _now()) ? null : token;

      // Defer revoking the pre-#2107 `watch:$serverId` token until the watch
      // acknowledges persisting this replacement per-node token in Keychain.
      if (upgradingLegacy && legacyEndpointToRevoke != null) {
        _legacy.registerPostUpgradeCleanup(
          spi: spi,
          endpoint: ep,
          legacyEndpoint: legacyEndpointToRevoke,
          replacementToken: minted.token,
        );
      }
      unawaited(push());
      return;
    }
  }

  /// Processes a watch-side `ackContext` confirming which structured
  /// `(serverId, nodeId)` endpoints the watch Keychain persisted, then starts
  /// legacy `watch:$serverId` revocation for those confirmed servers.
  @visibleForTesting
  bool handleWatchAck(Map<String, dynamic> ack) => _legacy.handleWatchAck(ack);

  Future<bool> _stepRevoke(_EndpointTokenSlot slot) async {
    final request = slot.pendingRevokes.first;
    if (request.attempts > 0 && !_now().isBefore(request.deadline)) {
      slot.pendingRevokes.removeAt(0);
      return false;
    }

    slot.clearActive();
    slot.phase = _SlotPhase.revoking;

    var succeeded = false;
    try {
      await _revokeEndpoint(
        request.spi,
        request.endpoint,
        clientId: request.clientId,
        endpointOverride: request.endpointOverride,
      );
      succeeded = true;
    } catch (e, s) {
      Loggers.app.warning(
        'Could not revoke watch token for ${slot.serverId}:${slot.nodeId}',
        e,
        s,
      );
    }

    if (_disposed || !identical(slot.pendingRevokes.first, request)) {
      return false;
    }

    if (succeeded &&
        request.clientId == watchClientId(slot.serverId, slot.nodeId)) {
      _noteIssued(slot.key, false);
    }
    if (succeeded && request.clientId == legacyWatchClientId(slot.serverId)) {
      _legacy.markHandled(slot.serverId);
    }

    final now = _now();
    final canRetry =
        !succeeded &&
        request.attempts < _maxRevokeRetries &&
        now.isBefore(request.deadline);
    if (canRetry) {
      request.attempts++;
      slot.phase = _SlotPhase.idle;
      final remaining = request.deadline.difference(now);
      final delay = _revokeRetryDelay < remaining
          ? _revokeRetryDelay
          : remaining;
      slot.retryTimer = Timer(delay, () {
        slot.retryTimer = null;
        if (!_disposed) _reconcileSlot(slot);
      });
      return true;
    }

    slot.pendingRevokes.removeAt(0);
    slot.phase = _SlotPhase.idle;
    if (_isEnabled && _paired && Stores.isReady) unawaited(push());
    return false;
  }

  Future<ScopedToken?> _mintToken(Spi spi, DirectMonitorEndpoint ep) async {
    final clientId = watchClientId(spi.id, ep.nodeId);
    try {
      if (_issueEndpointToken case final issue?) {
        return await issue(spi, ep, clientId);
      }
      final issued = await withDirectMonitor(
        ep.withLegacyPeer,
        (client) => client.issueWatchToken(clientId),
      );
      return ScopedToken(
        token: issued.token,
        endpoint: ep.endpoint,
        expiresAt: issued.expiresAt,
      );
    } catch (e, s) {
      Loggers.app.warning(
        'Failed to issue read-only watch token for ${spi.id}:${ep.nodeId}',
        e,
        s,
      );
      return null;
    }
  }

  /// Every server the watch is meant to show (those with at least one enabled
  /// direct `MonitorNode`), in a stable order.
  static List<String> syncedServerIds() {
    if (!Stores.isReady) return const [];
    final excluded = Stores.setting.watchExcludedServerIds.fetch().toSet();
    final servers =
        Stores.server
            .fetch()
            .where(
              (e) =>
                  !excluded.contains(e.id) &&
                  SpiRouteQuery.directMonitorEndpointsOf(e).isNotEmpty,
            )
            .toList()
          ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return servers.map((e) => e.id).toList();
  }

  /// The agent-side `client_id` a watch token is scoped to (#2107).
  ///
  /// When [nodeId] is supplied, scopes to a compact deterministic `watch2:<hash>`
  /// identifier (39 bytes, well under the agent's 128-byte cap) so multiple
  /// direct URLs of one Monitor never revoke each other.
  static String watchClientId(String serverId, [String? nodeId]) =>
      scopedEndpointClientId('watch', serverId, nodeId);

  /// Legacy pre-#2107 single-slot `client_id` kept for upgrade revocation.
  static String legacyWatchClientId(String serverId) => 'watch:$serverId';

  /// The tokens the watch is currently holding, read back out of the context
  /// this app last delivered.
  Future<
    ({
      Map<ScopedEndpointSlotKey, ScopedToken> endpoints,
      Map<String, ScopedToken> legacy,
    })?
  >
  _existingTokens() async {
    try {
      // No watch context source configured (e.g. pure in-memory unit tests):
      // treat as an empty discovery rather than a read failure.
      if (_readContext == null && _wc == null) {
        return (
          endpoints: <ScopedEndpointSlotKey, ScopedToken>{},
          legacy: <String, ScopedToken>{},
        );
      }
      final raw = _readContext != null
          ? await _readContext()
          : await _wc?.applicationContext;
      return parseWatchContextTokens(raw);
    } catch (e, s) {
      Loggers.app.info('Could not reuse the current watch token context', e, s);
      return null;
    }
  }

  /// Holds [next] back from the watch, and syncs everything else.
  void updateExclusions(List<String> next) {
    if (_disposed || !Stores.isReady) return;
    final previously = Stores.setting.watchExcludedServerIds.fetch().toSet();
    final nowExcluded = next.toSet();
    final toRevoke = <Spi>[
      for (final id in nowExcluded.where((id) => !previously.contains(id)))
        ?Stores.server.fetchOneRaw(id),
    ];
    final newlyIncluded = previously.where((id) => !nowExcluded.contains(id));

    Stores.setting.watchExcludedServerIds.put(next);

    for (final spi in toRevoke) {
      _scheduleRevokeAll(spi);
    }
    for (final id in newlyIncluded) {
      final spi = Stores.server.fetchOneRaw(id);
      if (spi == null) continue;
      for (final ep in SpiRouteQuery.directMonitorEndpointsOf(spi)) {
        _reconcileSlot(_slot((id, ep.nodeId)));
      }
    }
    unawaited(push());
  }

  /// Guards current and future pushes/mints while a server deletion
  /// transaction is being validated and committed, without revoking remote
  /// credentials yet.
  ///
  /// Snapshots the server's Monitor endpoints before SQLite cascades owned
  /// nodes/credentials so [revokeServer] can still authenticate its DELETEs
  /// after commit, while leaving live credentials untouched if the deletion
  /// impact check rejects the transaction.
  void Function() beginServerDeletion(Spi spi) {
    // Capture pre-cascade endpoints and clean up synced exclusions even when
    // `_isEnabled` is false (non-iOS platforms): `revokeServer` still revokes
    // deterministic watch tokens on the remote agent after SQLite cascades
    // owned nodes/credentials, while `push()` stays gated by `_isEnabled`.
    if (_disposed) return () {};
    final id = spi.id;
    final release = _deletionGuard.begin(
      spi,
      isDisposed: () => _disposed,
      onAllReleased: (skippedPush) {
        final hasStores = Stores.isReady;
        final deleted = hasStores && Stores.server.fetchOneRaw(id) == null;
        if (deleted) {
          final excluded = Stores.setting.watchExcludedServerIds.fetch();
          if (excluded.contains(id)) {
            Stores.setting.watchExcludedServerIds.put(
              excluded.where((excludedId) => excludedId != id).toList(),
            );
          }
        }
        for (final entry in List.of(_slots.entries)) {
          if (entry.key.$1 != id) continue;
          entry.value.deleting = false;
          _reconcileSlot(entry.value);
        }
        if (hasStores && !deleted && skippedPush) {
          unawaited(push());
        }
      },
    );
    for (final entry in _slots.entries) {
      if (entry.key.$1 == id) entry.value.deleting = true;
    }
    return release;
  }

  /// Hands every direct Monitor credential of [spi] back after deletion commits.
  void revokeServer(Spi spi) {
    if (_disposed) return;
    final id = spi.id;
    final guarded = _isDeleting(id);
    _deletionGuard.clearSkippedDuringPush(id);
    final snapshot = _deletionGuard.snapshotOrResolve(spi);
    final directEndpoints = snapshot.directEndpoints;
    final allEndpoints = snapshot.allMonitorEndpoints;
    if (guarded) {
      for (final ep in directEndpoints) {
        _slot((id, ep.nodeId)).deleting = true;
      }
      for (final entry in _slots.entries) {
        if (entry.key.$1 == id) entry.value.deleting = true;
      }
    }
    _scheduleRevokeAll(
      spi,
      preDeleteDirectEndpoints: directEndpoints,
      preDeleteAllEndpoints: allEndpoints,
    );
  }

  /// No watch is paired: the tokens issued for one go. Only those: a phone that
  /// never had a watch signs in nowhere for it.
  void _revokeSelectedServers() {
    final servers = [
      for (final id in syncedServerIds()) ?_lookupServer(id),
    ];
    final issued = _readIssued() ??
        // Not known, so each once: what is revoked is noted.
        {
          for (final spi in servers)
            for (final ep in SpiRouteQuery.directMonitorEndpointsOf(spi))
              _issuedName((spi.id, ep.nodeId)),
        };
    _writeIssued(issued);
    final legacy = _legacy.readPersisted();
    for (final spi in servers) {
      final slots = {
        for (final ep in SpiRouteQuery.directMonitorEndpointsOf(spi))
          (spi.id, ep.nodeId),
        for (final key in _slots.keys)
          if (key.$1 == spi.id) key,
      };
      if (slots.any(
            (key) =>
                _slots[key]?.activeToken != null ||
                issued.contains(_issuedName(key)),
          ) ||
          (legacy?.containsKey(spi.id) ?? false)) {
        _scheduleRevokeAll(spi);
      } else if (!_legacy.priorLegacyDiscovered) {
        final endpoints = SpiRouteQuery.directMonitorEndpointsOf(spi);
        if (endpoints.isNotEmpty) {
          unawaited(_legacy.revokeLegacyFromPriorContext(spi, endpoints));
        }
      }
    }
  }

  /// [push] with no watch paired.
  @visibleForTesting
  void pushUnpaired() {
    _paired = false;
    _revokeSelectedServers();
  }

  static String _issuedName(ScopedEndpointSlotKey key) => '${key.$1}\n${key.$2}';

  /// Null when it was never written (or unreadable).
  Set<String>? _readIssued() {
    if (!Stores.isReady) return null;
    return LocalSyncState.readJson<Set<String>>(
      _issuedKey,
      db: Stores.server.db,
      parse: (decoded) => (decoded as List).whereType<String>().toSet(),
    );
  }

  void _writeIssued(Set<String> names) {
    if (!Stores.isReady) return;
    LocalSyncState.writeJson(
      _issuedKey,
      names.toList(),
      db: Stores.server.db,
    );
  }

  void _noteIssued(ScopedEndpointSlotKey key, bool issued) {
    final names = _readIssued();
    // Not kept yet: [_revokeSelectedServers] starts it, with every slot.
    if (names == null) return;
    if (issued ? names.add(_issuedName(key)) : names.remove(_issuedName(key))) {
      _writeIssued(names);
    }
  }

  Future<void> _revokeEndpoint(
    Spi spi,
    DirectMonitorEndpoint ep, {
    required String clientId,
    String? endpointOverride,
  }) async {
    // [ep]'s password is for [ep]'s agent alone: another address may be
    // somebody else's by now. A token given there expires by itself.
    final override = endpointOverride == null
        ? ''
        : normalizeAgentEndpoint(endpointOverride);
    if (override.isNotEmpty &&
        !ep.withLegacyPeer.any((e) => e.endpoint == override)) {
      Loggers.app.info('Watch token of ${spi.id} left to expire at $override');
      return;
    }
    if (_revokeEndpointToken case final revoke?) {
      await revoke(spi, ep, clientId, endpointOverride);
      return;
    }
    try {
      await withDirectMonitor(
        switch (endpointOverride?.trim()) {
          final url? when url.isNotEmpty => ep.withLegacyPeerAt(url),
          _ => ep.withLegacyPeer,
        },
        (client) => client.revokeWatchToken(clientId),
      );
    } catch (e, s) {
      Loggers.app.warning(
        'Failed to revoke watch token for ${spi.id}:${ep.nodeId}',
        e,
        s,
      );
      rethrow;
    }
  }

  /// The payload as a pure function of the selection.
  ///
  /// Carries an `endpoints` list (one entry per ready direct `MonitorNode`
  /// with its own URL, pin, and token) AND preserves the legacy top-level
  /// single-endpoint fields from the first ready endpoint for older watch
  /// builds (#2107).
  @visibleForTesting
  static Map<String, dynamic> payloadFrom({
    required List<String> selectedIds,
    required Spi? Function(String id) lookup,
    Map<String, ScopedToken> tokens = const {},
    Map<ScopedEndpointSlotKey, ScopedToken>? endpointTokens,
    required int stamp,
  }) => buildWatchPayload(
    selectedIds: selectedIds,
    lookup: lookup,
    tokens: tokens,
    endpointTokens: endpointTokens,
    stamp: stamp,
  );

  /// How long the word of an agent about a token is taken for.
  static const _checkAgain = Duration(minutes: 1);
  final _checkedAt = <ScopedEndpointSlotKey, DateTime>{};

  /// Tries the tokens handed over at their agents. One that was set up again,
  /// or restored from a backup, knows none of them: the watch drops a token
  /// that is refused and asks here, where it would be given the same again.
  Future<void> _checkHandedOver() async {
    final now = _now();
    await Future.wait([
      for (final slot in List.of(_slots.values))
        if ((slot.activeToken, slot.activeEndpoint)
            case (final token?, final endpoint?)
            when !token.legacySlot &&
                now.difference(_checkedAt[slot.key] ?? DateTime(0)) >=
                    _checkAgain)
          _checkSlot(slot, token, endpoint, now),
    ]);
  }

  Future<void> _checkSlot(
    _EndpointTokenSlot slot,
    ScopedToken token,
    DirectMonitorEndpoint endpoint,
    DateTime now,
  ) async {
    _checkedAt[slot.key] = now;
    final bool? taken;
    try {
      taken = await switch (_checkToken) {
        final check? => check(endpoint, token.token),
        null => withDirectMonitor(
          endpoint.withLegacyPeer,
          (client) => client.takesWatchToken(token.token),
        ),
      };
    } catch (e) {
      Loggers.app.info('Watch token of ${slot.serverId} not checked: $e');
      return;
    }
    if (_disposed ||
        taken != false ||
        !identical(slot.activeToken, token) ||
        slot.running != null) {
      return;
    }
    // Another is issued, and pushed once it is there.
    slot.clearActive();
    slot.phase = _SlotPhase.idle;
    _reconcileSlot(slot);
  }

  @visibleForTesting
  Future<Map<String, dynamic>> handleWatchMessage(
    Map<String, dynamic> msg,
  ) => _onWatchAsked(msg);

  @visibleForTesting
  bool hasPendingRevokeFor(String serverId, {String? nodeId}) => nodeId != null
      ? (_slots[(serverId, nodeId)]?.hasPendingRevoke ?? false)
      : _slots.entries.any(
          (e) => e.key.$1 == serverId && e.value.hasPendingRevoke,
        );

  @visibleForTesting
  bool hasSlotFor(String serverId, {String? nodeId}) => nodeId != null
      ? _slots.containsKey((serverId, nodeId))
      : _slots.keys.any((k) => k.$1 == serverId);

  Future<Map<String, dynamic>> _onWatchAsked(Map<String, dynamic> msg) async {
    if (msg['action'] == 'ackContext') {
      final ok = handleWatchAck(msg);
      return {'acked': ok};
    }
    if (msg['action'] != 'requestData') return const {};
    if (_disposed || !Stores.isReady) return const {};

    final payload = await buildPayload(waitForMints: _mintWait);
    if (_disposed || !Stores.isReady) return const {};
    unawaited(_checkHandedOver());
    if (!_legacy.persistPendingBeforeWrite(payload)) return const {};
    _legacy.markDeliveredCleanups(payload);
    if (_writeContext case final writeContext?) {
      unawaited(
        writeContext(payload).then(
          (_) {},
          onError: (Object e, StackTrace s) =>
              Loggers.app.warning('Watch context refresh', e, s),
        ),
      );
    } else if (_wc case final wc?) {
      unawaited(
        wc.updateApplicationContext(payload).then(
          (_) {},
          onError: (Object e, StackTrace s) =>
              Loggers.app.warning('Watch context refresh', e, s),
        ),
      );
    }
    return payload;
  }

  Future<void> _setupOnce() {
    if (_disposed) return Future.value();
    final existing = _ready;
    if (existing != null) {
      if (_wc != null && Stores.isReady) {
        _storeDebouncer.start();
      }
      return existing;
    }
    final setup = _setup();
    _ready = setup;
    setup.catchError((Object _, StackTrace _) {
      if (identical(_ready, setup)) _ready = null;
    });
    return setup;
  }

  Future<void> _setup() async {
    if (_disposed) return;
    final wc = _createWatchConnectivity?.call() ?? WatchConnectivity();
    final bool supported;
    try {
      supported = await wc.isSupported;
    } catch (_) {
      wc.dispose();
      rethrow;
    }
    if (_disposed || !supported) {
      wc.dispose();
      return;
    }
    _wc = wc;

    wc.messageResponder = _onWatchAsked;
    _messageSub = wc.messageStream.listen(handleWatchAck);
    _contextSub = wc.contextStream.listen(handleWatchAck);
    List<Map<String, dynamic>> received = const [];
    try {
      received = await wc.receivedApplicationContexts;
    } catch (e, s) {
      Loggers.app.info(
        'Could not read received watch application contexts',
        e,
        s,
      );
    }
    if (_disposed) {
      // Avoid double-disposing if `dispose()` already cleared `_wc`.
      if (identical(_wc, wc)) {
        _wc = null;
        wc.dispose();
      }
      return;
    }
    for (final ctx in received) {
      handleWatchAck(ctx);
    }
    _activationSub = wc.activationStream.listen((event) {
      if (event['isActivated'] == true) unawaited(push());
    });
    _storeDebouncer.start();
  }

  void dispose() {
    _disposed = true;
    _storeDebouncer.dispose();
    _pushes.cancelPending();
    for (final slot in _slots.values) {
      slot.dispose();
    }
    _slots.clear();
    _deletionGuard.clear();
    _legacy.dispose();
    _discoveryRetry.cancel();
    _contextSeed = null;
    unawaited(_activationSub?.cancel());
    _activationSub = null;
    unawaited(_messageSub?.cancel());
    _messageSub = null;
    unawaited(_contextSub?.cancel());
    _contextSub = null;
    _wc?.dispose();
    _wc = null;
    _ready = null;
  }
}

enum _SlotPhase { idle, minting, active, revoking }

final class _PendingRevoke {
  _PendingRevoke({
    required this.spi,
    required this.endpoint,
    required this.clientId,
    required this.endpointOverride,
    required this.deadline,
  });

  final Spi spi;
  final DirectMonitorEndpoint endpoint;
  final String clientId;
  final String? endpointOverride;
  final DateTime deadline;
  int attempts = 0;

  Object get key => (
    clientId,
    endpoint.issueKey,
    endpointOverride ?? endpoint.endpoint,
  );
}

/// Per-`(serverId, nodeId)` token lifecycle state machine.
final class _EndpointTokenSlot {
  _EndpointTokenSlot(this.serverId, this.nodeId);

  final String serverId;
  final String nodeId;
  ScopedEndpointSlotKey get key => (serverId, nodeId);

  _SlotPhase phase = _SlotPhase.idle;
  ScopedToken? activeToken;
  Object? activeKey;
  DirectMonitorEndpoint? activeEndpoint;

  /// When seeded from a legacy `watch:$serverId` payload, keeps serving that
  /// token until a new `watch:$serverId:$nodeId` token is minted, then revokes
  /// the legacy one at [legacyEndpointToRevoke].
  String? legacyEndpointToRevoke;
  bool get needsLegacyUpgrade => legacyEndpointToRevoke != null;

  int revokeGen = 0;
  final pendingRevokes = <_PendingRevoke>[];
  Timer? retryTimer;
  var deleting = false;

  Future<void>? running;
  var dirty = false;

  bool get hasPendingRevoke => pendingRevokes.isNotEmpty;

  bool get isSettled =>
      !hasPendingRevoke && !deleting && activeToken == null && running == null;

  /// The active token, when it was due for renewal from the start: the clocks
  /// disagree, or the agent issues them for less. Another would be no better,
  /// and each one issued is a push that asks again.
  ScopedToken? issuedDue;

  /// Whether to ask for a replacement of [token].
  bool isDue(ScopedToken token, String endpoint, DateTime now) =>
      token != issuedDue && !token.servesEndpoint(endpoint, now);

  /// The active token while the agent still takes it, due for renewal or not.
  ScopedToken? usableToken({
    required Object key,
    required String endpoint,
    required DateTime now,
  }) {
    if (hasPendingRevoke || phase == _SlotPhase.revoking) return null;
    final token = activeToken;
    if (token == null || activeKey != key) return null;
    if (!token.worksAt(endpoint, now)) return null;
    return token;
  }

  void seed({
    required ScopedToken token,
    required Object key,
    required DirectMonitorEndpoint endpoint,
  }) {
    activeToken = token;
    activeKey = key;
    activeEndpoint = endpoint;
    legacyEndpointToRevoke = null;
    issuedDue = null;
    phase = _SlotPhase.active;
  }

  void seedLegacy({
    required ScopedToken token,
    required Object key,
    required DirectMonitorEndpoint endpoint,
    required String legacyEndpoint,
  }) {
    activeToken = token;
    activeKey = key;
    activeEndpoint = endpoint;
    legacyEndpointToRevoke = legacyEndpoint;
    issuedDue = null;
    phase = _SlotPhase.active;
  }

  void activate({
    required ScopedToken token,
    required Object key,
    required DirectMonitorEndpoint endpoint,
  }) {
    activeToken = token;
    activeKey = key;
    activeEndpoint = endpoint;
    legacyEndpointToRevoke = null;
    phase = _SlotPhase.active;
  }

  void clearActive() {
    activeToken = null;
    activeKey = null;
    activeEndpoint = null;
    legacyEndpointToRevoke = null;
    issuedDue = null;
  }

  void requestRevoke(_PendingRevoke request, {DateTime? reusePendingAt}) {
    final key = request.key;
    final index = pendingRevokes.indexWhere((pending) => pending.key == key);
    if (reusePendingAt != null &&
        index >= 0 &&
        reusePendingAt.isBefore(pendingRevokes[index].deadline)) {
      return;
    }
    revokeGen++;
    clearActive();
    if (index < 0) {
      pendingRevokes.add(request);
    } else {
      pendingRevokes[index] = request;
      if (index == 0) {
        retryTimer?.cancel();
        retryTimer = null;
      }
    }
  }

  void dispose() {
    clearActive();
    retryTimer?.cancel();
    retryTimer = null;
    pendingRevokes.clear();
    phase = _SlotPhase.idle;
    dirty = false;
  }
}
