import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:meta/meta.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/blake3.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/monitor/agent_endpoint.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/local_sync_state.dart';
import 'package:server_box/data/store/stores.dart';

/// Deterministic compact `client_id` for a scoped Watch or Widget token.
///
/// When [nodeId] is supplied:
/// - Without [installationId], hashes `(serverId, nodeId)` with BLAKE3 into a
///   fixed-width `${prefix}2:<32-hex>` identifier (39–40 bytes).
/// - With [installationId], hashes `(installationId, serverId, nodeId)` with
///   BLAKE3 into a fixed-width `${prefix}3:<32-hex>` identifier (39–40 bytes),
///   giving each app installation its own credential slot while retaining one
///   isolated slot per direct `MonitorNode`.
///
/// All forms stay well under the agent's 128-byte `client_id` cap, keep
/// namespaces distinct (`watch*:` vs `widget*:`), and never collide with
/// legacy `$prefix:$serverId` IDs.
String scopedEndpointClientId(
  String prefix,
  String serverId, [
  String? nodeId,
  String? installationId,
]) {
  if (nodeId == null || nodeId.isEmpty) return '$prefix:$serverId';
  if (installationId != null && installationId.isNotEmpty) {
    final installBytes = utf8.encode(installationId);
    final serverBytes = utf8.encode(serverId);
    final nodeBytes = utf8.encode(nodeId);
    final digest = blake3HexDart([
      ...utf8.encode('${installBytes.length}:'),
      ...installBytes,
      ...utf8.encode('${serverBytes.length}:'),
      ...serverBytes,
      ...nodeBytes,
    ]).substring(0, 32);
    return '${prefix}3:$digest';
  }
  final digest = blake3HexDart(
    utf8.encode('$serverId\x00$nodeId'),
  ).substring(0, 32);
  return '${prefix}2:$digest';
}

/// A read-only credential this app obtained from one `monitor` agent on behalf
/// of a second surface — an Apple Watch, or a home-screen widget.
///
/// The agent mints these at `POST /api/v1/watch-token`, scoped to a
/// `client_id` and independently revocable, and they reach exactly three
/// endpoints: `/status`, `/metrics` and `/metrics/history`. That limit is the
/// agent's route table rather than anything carried in the token, and is
/// locked there by `monitor/tests/watch_token_scope.rs`.
///
/// [endpoint] travels with the token because the token is only meaningful
/// against the agent that issued it: point a server at a different address and
/// the stored credential is not stale, it is *wrong*, and reusing it would
/// send one agent's token to another.
@immutable
class ScopedToken {
  const ScopedToken({
    required this.token,
    required this.endpoint,
    this.expiresAt = 0,
    this.opaque = false,
    this.legacySlot = false,
    this.clientId,
  });

  /// A credential this side knows *about* but cannot read.
  ///
  /// The home widgets keep theirs in the platform credential store, and the
  /// channel answers with the endpoint and the deadline only — everything the
  /// renewal decision needs, without carrying the bytes back across. [token]
  /// is then a placeholder.
  const ScopedToken.held({
    required String endpoint,
    required int expiresAt,
    bool legacySlot = false,
    String? clientId,
  }) : this(
         token: _heldPlaceholder,
         endpoint: endpoint,
         expiresAt: expiresAt,
         opaque: true,
         legacySlot: legacySlot,
         clientId: clientId,
       );

  static const _heldPlaceholder = 'held';

  final String token;

  /// Whether [token] is a placeholder rather than the credential.
  ///
  /// Publishing one of these would overwrite the real credential with the
  /// word "held", and every request after it answers 401 — which is exactly
  /// what happened: the first push issued a real token, and the next one found
  /// it reusable and wrote the placeholder over it.
  final bool opaque;

  /// Whether this token came from a legacy single-slot `watch:$serverId` /
  /// `widget:$serverId` payload (pre-#2107) and should be kept for the first
  /// endpoint until that endpoint mints its own per-node token, then revoked.
  final bool legacySlot;

  /// Non-secret agent `client_id` under which this credential was minted, when
  /// known (e.g. `widget3:<hash>`).
  final String? clientId;

  /// The normalized agent address this was issued by — see
  /// [normalizeAgentEndpoint].
  final String endpoint;

  /// Seconds since epoch, as the agent reported it.
  ///
  /// Zero means "not known", which is what a token minted by a build that
  /// discarded the agent's `expires_at` looks like. Treated as due for
  /// renewal rather than as valid forever: the agent's lifetime is 90 days,
  /// and an install carrying one of those has no other way back to a known
  /// expiry.
  final int expiresAt;

  /// How long before expiry a token is replaced.
  ///
  /// Renewal only happens when something asks for the token set to be
  /// rebuilt — a launch, a server edit, a watch reconnecting — so the window
  /// has to be wide enough that one of those is likely to fall inside it.
  /// Two weeks against the agent's ninety is generous in the direction that
  /// costs one HTTP request and stingy in the direction that costs a silent
  /// 401 on a device with no way to report it.
  static const renewBefore = Duration(days: 14);

  bool get isEmpty => token.isEmpty;

  ScopedToken copyWith({bool? legacySlot, String? clientId}) => ScopedToken(
    token: token,
    endpoint: endpoint,
    expiresAt: expiresAt,
    opaque: opaque,
    legacySlot: legacySlot ?? this.legacySlot,
    clientId: clientId ?? this.clientId,
  );

  /// Whether this can be handed over again for [endpoint] with no
  /// replacement asked for.
  ///
  /// [now] is passed in rather than read here so the decision stays a pure
  /// function of its inputs.
  bool servesEndpoint(String endpoint, DateTime now) =>
      _lasts(endpoint, now, renewBefore);

  /// Whether [endpoint]'s agent still takes this, due for renewal or not. A
  /// replacement needs the agent within reach, and until there is one this is
  /// what works.
  bool worksAt(String endpoint, DateTime now) =>
      _lasts(endpoint, now, Duration.zero);

  bool _lasts(String endpoint, DateTime now, Duration margin) {
    if (isEmpty) return false;
    if (this.endpoint != normalizeAgentEndpoint(endpoint)) return false;
    if (expiresAt <= 0) return false;
    final remaining = DateTime.fromMillisecondsSinceEpoch(
      expiresAt * 1000,
      isUtc: true,
    ).difference(now.toUtc());
    return remaining > margin;
  }

  @override
  bool operator ==(Object other) =>
      other is ScopedToken &&
      other.token == token &&
      other.endpoint == endpoint &&
      other.expiresAt == expiresAt &&
      other.opaque == opaque &&
      other.legacySlot == legacySlot &&
      other.clientId == clientId;

  @override
  int get hashCode =>
      Object.hash(token, endpoint, expiresAt, opaque, legacySlot, clientId);

  @override
  String toString() => 'ScopedToken($endpoint, expires $expiresAt)';
}

/// Slot key identifying one direct `MonitorNode` endpoint on a server (#2107).
typedef ScopedEndpointSlotKey = (String serverId, String nodeId);

/// Which of [serverIds]'s direct `MonitorNode` endpoints already hold a token
/// that can be handed over again, and which have to be issued a fresh one
/// (#2107).
///
/// [existing] holds per-endpoint tokens keyed by `(serverId, nodeId)`.
/// [legacyExisting] holds pre-#2107 single-slot tokens keyed by `serverId`;
/// when present and valid for a server's **first** direct endpoint, it is
/// returned with `legacySlot: true` so the endpoint keeps working until it
/// mints its own `watch:$serverId:$nodeId` token and revokes the legacy one.
///
/// [due] keeps a token that is due for renewal as well, for a caller that
/// asks for the replacement by itself ([ScopedToken.worksAt]).
Map<ScopedEndpointSlotKey, ScopedToken> reusableEndpointTokens({
  required List<String> serverIds,
  required Spi? Function(String id) lookup,
  required Map<ScopedEndpointSlotKey, ScopedToken> existing,
  required DateTime now,
  Map<String, ScopedToken> legacyExisting = const {},
  Set<ScopedEndpointSlotKey> invalidatedSlots = const {},
  Set<String> invalidatedServerIds = const {},
  bool due = false,
  List<DirectMonitorEndpoint> Function(Spi spi)? endpointsOf,
}) {
  bool keeps(ScopedToken token, String endpoint) =>
      due ? token.worksAt(endpoint, now) : token.servesEndpoint(endpoint, now);
  final resolveEndpoints = endpointsOf ?? SpiRouteQuery.directMonitorEndpointsOf;
  final reusable = <ScopedEndpointSlotKey, ScopedToken>{};
  for (final id in serverIds) {
    if (invalidatedServerIds.contains(id)) continue;
    final spi = lookup(id);
    if (spi == null) continue;
    final endpoints = resolveEndpoints(spi);
    for (var i = 0; i < endpoints.length; i++) {
      final ep = endpoints[i];
      final slotKey = (id, ep.nodeId);
      if (invalidatedSlots.contains(slotKey)) continue;
      final held = existing[slotKey];
      if (held != null && keeps(held, ep.endpoint)) {
        reusable[slotKey] = held;
        continue;
      }
      if (i == 0) {
        final legacy = legacyExisting[id];
        if (legacy != null && keeps(legacy, ep.endpoint)) {
          reusable[slotKey] = legacy.copyWith(legacySlot: true);
        }
      }
    }
  }
  return reusable;
}

/// Computes the direct Monitor endpoints that [old] had and [next] no longer
/// uses (removed, disabled, moved behind a `via` hop, changed URL, or server
/// renamed).
List<DirectMonitorEndpoint> directMonitorEndpointsLeftBehind(
  Spi old,
  Spi next, {
  List<DirectMonitorEndpoint>? oldEndpoints,
  List<DirectMonitorEndpoint>? nextEndpoints,
}) {
  final previous = oldEndpoints ?? SpiRouteQuery.directMonitorEndpointsOf(old);
  if (previous.isEmpty) return const [];
  if (old.id != next.id) return previous;
  final current = nextEndpoints ?? SpiRouteQuery.directMonitorEndpointsOf(next);
  final currentByNodeId = {for (final ep in current) ep.nodeId: ep.endpoint};
  return [
    for (final ep in previous)
      if (currentByNodeId[ep.nodeId] != ep.endpoint) ep,
  ];
}

/// Hands back the credentials any agent the server is *moving away from* still
/// holds.
///
/// This is the only moment they can be revoked. Once the record has been
/// edited, the old address and the old login are gone — and a scoped token is
/// revoked by an authenticated call to the agent that issued it, so nothing
/// later has anything to authenticate with. A rebuild of the token set can
/// only ever stop *handing out* a credential; the agent-side row stays valid
/// for up to ninety days.
///
/// Compares direct `MonitorNode` endpoints per `nodeId` so removing or moving
/// one URL revokes only that endpoint's scoped token and leaves every other
/// direct URL on the server working (#2107).
void revokeScopedTokensLeftBehind(
  Spi old,
  Spi next, {
  void Function(Spi)? queueWatchRevoke,
  void Function(Spi)? queueWidgetRevoke,
  void Function(Spi, DirectMonitorEndpoint)? queueWatchEndpointRevoke,
  void Function(Spi, DirectMonitorEndpoint)? queueWidgetEndpointRevoke,
  List<DirectMonitorEndpoint>? oldEndpoints,
  List<DirectMonitorEndpoint>? nextEndpoints,
}) {
  final leftBehind = directMonitorEndpointsLeftBehind(
    old,
    next,
    oldEndpoints: oldEndpoints,
    nextEndpoints: nextEndpoints,
  );
  if (leftBehind.isEmpty) return;

  if (queueWatchEndpointRevoke != null) {
    for (final ep in leftBehind) {
      queueWatchEndpointRevoke(old, ep);
    }
  } else {
    queueWatchRevoke?.call(old);
  }

  if (queueWidgetEndpointRevoke != null) {
    for (final ep in leftBehind) {
      queueWidgetEndpointRevoke(old, ep);
    }
  } else {
    queueWidgetRevoke?.call(old);
  }
}

/// Minimal bounded exponential-backoff retry scheduler (`2 << attempts` seconds).
final class BoundedBackoffRetry {
  BoundedBackoffRetry({this.maxAttempts = 5});

  final int maxAttempts;
  Timer? _timer;
  var _attempts = 0;

  bool get isScheduled => _timer != null;

  @visibleForTesting
  int get attempts => _attempts;

  void schedule(void Function() action) {
    if (_timer != null || _attempts >= maxAttempts) return;
    final delaySec = 2 << _attempts;
    _attempts++;
    _timer = Timer(Duration(seconds: delaySec), () {
      _timer = null;
      action();
    });
  }

  void reset() {
    _attempts = 0;
    cancel();
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }
}

/// `LocalSyncState`-backed JSON map journal for tracking unrevoked legacy
/// Watch/Widget tokens across failed DELETEs and app restarts.
///
/// Distinguishes an absent row (returns `{}`) from SQLite errors or corrupt /
/// non-map JSON (returns `null`, logged via [LocalSyncState]) so callers defer
/// destructive writes while the journal is unreadable.
final class PendingLegacyJournal<K, V> {
  const PendingLegacyJournal({
    required this.storageKey,
    required this.decodeEntry,
    required this.encodeEntry,
  });

  final String storageKey;
  final ({K key, V value})? Function(
    String rawKey,
    Map<Object?, Object?> rawValue,
  )
  decodeEntry;
  final MapEntry<String, Map<String, Object?>> Function(K key, V value)
  encodeEntry;

  Map<K, V>? read({bool Function(K key, V value)? shouldPrune}) {
    if (!Stores.isReady) return null;
    final decoded = LocalSyncState.readJsonMap(
      storageKey,
      db: Stores.server.db,
    );
    if (decoded == null) return null;
    if (decoded.isEmpty) return const {};
    final out = <K, V>{};
    var pruned = false;
    for (final entry in decoded.entries) {
      final rawValue = entry.value;
      if (rawValue is! Map<Object?, Object?>) {
        Loggers.app.warning(
          'Skipping malformed entry "${entry.key}" in sync_state["$storageKey"]',
        );
        continue;
      }
      final parsed = decodeEntry(entry.key, rawValue);
      if (parsed == null) {
        Loggers.app.warning(
          'Skipping invalid entry "${entry.key}" in sync_state["$storageKey"]',
        );
        continue;
      }
      if (shouldPrune != null && shouldPrune(parsed.key, parsed.value)) {
        pruned = true;
        continue;
      }
      out[parsed.key] = parsed.value;
    }
    if (pruned) write(out);
    return out;
  }

  bool write(Map<K, V> entries) {
    if (!Stores.isReady) return false;
    final db = Stores.server.db;
    if (entries.isEmpty) {
      return LocalSyncState.delete(storageKey, db: db);
    }
    final encoded = <String, Map<String, Object?>>{};
    for (final entry in entries.entries) {
      final pair = encodeEntry(entry.key, entry.value);
      encoded[pair.key] = pair.value;
    }
    return LocalSyncState.writeJson(storageKey, encoded, db: db);
  }

  bool upsert(
    K key,
    V Function(V? previous) update, {
    bool Function(K key, V value)? shouldPrune,
  }) {
    final current = read(shouldPrune: shouldPrune);
    if (current == null) return false;
    final existing = Map<K, V>.of(current);
    final prev = existing[key];
    final next = update(prev);
    if (prev == next) return true;
    existing[key] = next;
    return write(existing);
  }

  bool remove(K key, {bool Function(K key, V value)? shouldPrune}) {
    final current = read(shouldPrune: shouldPrune);
    if (current == null) return false;
    final existing = Map<K, V>.of(current);
    if (existing.remove(key) == null) return true;
    return write(existing);
  }
}

/// Returns every Monitor endpoint configured on [spi] with resolvable
/// credentials: enabled direct endpoints first, followed by any proxied or
/// disabled `MonitorNode` routes so pre-deletion snapshots and legacy
/// revocations can still authenticate without borrowing unrelated nodes'
/// credentials.
List<DirectMonitorEndpoint> allMonitorEndpointsOf(Spi spi) {
  final out = <DirectMonitorEndpoint>[];
  final direct = SpiRouteQuery.directMonitorEndpointsOf(spi);
  out.addAll(direct);
  final seenNodeIds = {for (final ep in direct) ep.nodeId};
  if (spi.routes.isNotEmpty && Stores.isReady) {
    for (final r in spi.routes) {
      if (!seenNodeIds.add(r.nodeId)) continue;
      final node = Stores.node.fetchOne(r.nodeId);
      if (node is! MonitorNode) continue;
      final cred = Stores.credential.fetchOne(node.credentialId);
      if (cred is! route.MonitorCredential) continue;
      out.add(
        DirectMonitorEndpoint(
          nodeId: node.id,
          url: normalizeAgentEndpoint(node.url.toString()),
          pwd: cred.pwd,
          certSha256: node.certSha256,
          allowInsecure: node.allowInsecure,
        ),
      );
    }
  }
  return out;
}

/// Resolves a stored `MonitorNode`'s credentials by [nodeId], using
/// [fallbackUrl] as the target URL.
DirectMonitorEndpoint? lookupStoredMonitorEndpoint(
  String nodeId,
  String fallbackUrl,
) {
  if (!Stores.isReady) return null;
  final node = Stores.node.fetchOne(nodeId);
  if (node is! MonitorNode) return null;
  final cred = Stores.credential.fetchOne(node.credentialId);
  if (cred is! route.MonitorCredential) return null;
  return DirectMonitorEndpoint(
    nodeId: node.id,
    url: fallbackUrl,
    pwd: cred.pwd,
    certSha256: node.certSha256,
    allowInsecure: node.allowInsecure,
  );
}

/// Resolves verified Monitor credentials for [targetEndpoint] on [spi]
/// (checking [preDeleteSnapshot], [preferredEndpoints], then all Monitor
/// routes on [spi]), returning `null` when only unrelated endpoints exist so
/// another node's password is never sent to [targetEndpoint].
DirectMonitorEndpoint? verifiedMonitorEndpointFor(
  Spi spi,
  String targetEndpoint, {
  List<DirectMonitorEndpoint>? preferredEndpoints,
  List<DirectMonitorEndpoint>? preDeleteSnapshot,
}) {
  final normalized = normalizeAgentEndpoint(targetEndpoint);
  if (normalized.isEmpty) return null;
  if (preDeleteSnapshot != null) {
    for (final ep in preDeleteSnapshot) {
      if (ep.endpoint == normalized) return ep;
    }
  }
  if (preferredEndpoints != null) {
    for (final ep in preferredEndpoints) {
      if (ep.endpoint == normalized) return ep;
    }
  }
  for (final ep in allMonitorEndpointsOf(spi)) {
    if (ep.endpoint == normalized) return ep;
  }
  return null;
}

/// Pre-delete Monitor endpoint snapshot captured before SQLite cascades owned
/// nodes and credentials.
typedef MonitorEndpointSnapshot = ({
  List<DirectMonitorEndpoint> directEndpoints,
  List<DirectMonitorEndpoint> allMonitorEndpoints,
});

/// Ref-counted pre-commit deletion guard shared by companion sync services
/// (`WatchSync` and `WidgetSync`).
///
/// Captures a server's Monitor endpoints before SQLite cascades owned nodes
/// and credentials, blocks concurrent mints/pushes while a deletion
/// transaction is validated and committed, and records whether a push skipped
/// the server so an aborted deletion can trigger a follow-up push.
final class ServerDeletionGuard {
  final _guards = <String, Set<Object>>{};
  final _guardedDuringPush = <String>{};
  final _snapshots = <String, MonitorEndpointSnapshot>{};

  bool isGuarded(String serverId) => _guards.containsKey(serverId);

  Set<String> get guardedServerIds => _guards.keys.toSet();

  void markSkippedDuringPush(String serverId) =>
      _guardedDuringPush.add(serverId);

  bool clearSkippedDuringPush(String serverId) =>
      _guardedDuringPush.remove(serverId);

  MonitorEndpointSnapshot snapshotOrResolve(Spi spi) =>
      _snapshots[spi.id] ??
      (
        directEndpoints: SpiRouteQuery.directMonitorEndpointsOf(spi),
        allMonitorEndpoints: allMonitorEndpointsOf(spi),
      );

  void clearSnapshot(String serverId) => _snapshots.remove(serverId);

  void clear() {
    _guards.clear();
    _guardedDuringPush.clear();
    _snapshots.clear();
  }

  /// Acquires a ref-counted deletion guard for [spi] and returns an idempotent
  /// release callback.
  ///
  /// When the last guard for `spi.id` is released, clears the pre-delete
  /// snapshot unless [shouldRetainSnapshot] returns `true` (e.g. while an
  /// in-flight post-commit revocation is still reading it), then invokes
  /// [onAllReleased] with whether a push skipped this server while guarded.
  void Function() begin(
    Spi spi, {
    required bool Function() isDisposed,
    required void Function(bool skippedPush) onAllReleased,
    bool Function()? shouldRetainSnapshot,
  }) {
    if (isDisposed()) return () {};
    final id = spi.id;
    final token = Object();
    (_guards[id] ??= <Object>{}).add(token);
    _snapshots.putIfAbsent(
      id,
      () => (
        directEndpoints: SpiRouteQuery.directMonitorEndpointsOf(spi),
        allMonitorEndpoints: allMonitorEndpointsOf(spi),
      ),
    );
    var released = false;
    return () {
      if (released || isDisposed()) return;
      released = true;
      final guards = _guards[id];
      if (guards != null) {
        guards.remove(token);
        if (guards.isEmpty) _guards.remove(id);
      }
      if (_guards.containsKey(id)) return;
      if (!(shouldRetainSnapshot?.call() ?? false)) {
        _snapshots.remove(id);
      }
      final skippedPush = _guardedDuringPush.remove(id);
      onAllReleased(skippedPush);
    };
  }
}

/// Coalesces bursts of `Stores.server`, `Stores.node`, and `Stores.credential`
/// mutations into a single debounced callback.
///
/// Tracks the bound store instances so repeated [start] calls cleanly rebind
/// after `getIt.reset()` in tests or store re-initialization.
final class MonitorStoreDebouncer {
  MonitorStoreDebouncer({
    required this._onTrigger,
    this._delay = const Duration(milliseconds: 500),
  });

  final void Function() _onTrigger;
  final Duration _delay;

  StreamSubscription<void>? _serverSub;
  StreamSubscription<void>? _nodeSub;
  StreamSubscription<void>? _credSub;
  Object? _boundServerStore;
  Object? _boundNodeStore;
  Object? _boundCredStore;
  Timer? _timer;
  var _disposed = false;

  void start() {
    if (_disposed || !Stores.isReady) return;
    final serverStore = Stores.server;
    final nodeStore = Stores.node;
    final credStore = Stores.credential;
    if (!identical(_boundServerStore, serverStore)) {
      unawaited(_serverSub?.cancel());
      _boundServerStore = serverStore;
      _serverSub = serverStore.watch().listen((_) => schedule());
    }
    if (!identical(_boundNodeStore, nodeStore)) {
      unawaited(_nodeSub?.cancel());
      _boundNodeStore = nodeStore;
      _nodeSub = nodeStore.watch().listen((_) => schedule());
    }
    if (!identical(_boundCredStore, credStore)) {
      unawaited(_credSub?.cancel());
      _boundCredStore = credStore;
      _credSub = credStore.watch().listen((_) => schedule());
    }
  }

  void schedule() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = Timer(_delay, () {
      _timer = null;
      if (!_disposed) _onTrigger();
    });
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    unawaited(_serverSub?.cancel());
    _serverSub = null;
    _boundServerStore = null;
    unawaited(_nodeSub?.cancel());
    _nodeSub = null;
    _boundNodeStore = null;
    unawaited(_credSub?.cancel());
    _credSub = null;
    _boundCredStore = null;
  }
}
