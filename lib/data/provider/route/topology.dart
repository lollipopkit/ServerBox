import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/provider/server/reconnect.dart';
import 'package:server_box/data/provider/server/try_limiter.dart';
import 'package:server_box/data/store/stores.dart';

/// Reactive view of all active (non-held) route [Credential]s.
final routeCredentialsProvider =
    NotifierProvider<RouteCredentialsNotifier, List<Credential>>(
      RouteCredentialsNotifier.new,
    );

class RouteCredentialsNotifier extends Notifier<List<Credential>> {
  @override
  List<Credential> build() {
    final unregister = ref
        .read(serverLifecycleProvider)
        .onTopologyChanged(() {
          if (ref.mounted) reload();
        });
    ref.onDispose(unregister);
    return Stores.credential.fetch();
  }

  void reload() {
    Stores.credential.dropCache();
    final next = Stores.credential.fetch();
    if (!listEquals(state, next)) state = next;
  }

  /// Creates or updates a shared [cred] and refreshes affected servers.
  void save(Credential cred) {
    final existing = Stores.credential.fetchOneRaw(cred.id);
    if (existing == null) {
      Stores.credential.put(cred);
    } else {
      Stores.credential.update(existing, cred);
    }
    state = Stores.credential.fetch();
    if (existing != null &&
        existing.withOwnership(name: null, ownerServerId: null) !=
            cred.withOwnership(name: null, ownerServerId: null)) {
      _refreshTopologyAffectedServers(ref, Stores.credential.dependantsOf(cred.id));
    }
  }

  /// Deletes an unreferenced shared credential. Throws
  /// `SharedObjectInUseException` if any node or server still references it.
  void delete(String id) {
    Stores.credential.deleteById(id);
    state = Stores.credential.fetch();
  }
}

/// Reactive view of all active (non-held) route [Node]s.
final routeNodesProvider = NotifierProvider<RouteNodesNotifier, List<Node>>(
  RouteNodesNotifier.new,
);

class RouteNodesNotifier extends Notifier<List<Node>> {
  Map<String, String> _pendingVias = const {};
  Map<String, String> _pendingCreds = const {};

  @override
  List<Node> build() {
    final unregister = ref
        .read(serverLifecycleProvider)
        .onTopologyChanged(() {
          if (ref.mounted) reload();
        });
    ref.onDispose(unregister);
    _pendingVias = Stores.node.allPendingVias();
    _pendingCreds = Stores.node.allPendingCreds();
    return Stores.node.fetch();
  }

  void reload() {
    Stores.node.dropCache();
    final next = Stores.node.fetch();
    final nextPendingVias = Stores.node.allPendingVias();
    final nextPendingCreds = Stores.node.allPendingCreds();
    final changed =
        !listEquals(state, next) ||
        !mapEquals(_pendingVias, nextPendingVias) ||
        !mapEquals(_pendingCreds, nextPendingCreds);
    if (!changed) return;
    _pendingVias = nextPendingVias;
    _pendingCreds = nextPendingCreds;
    state = next;
  }

  /// Creates or updates a shared [node] and refreshes affected servers.
  ///
  /// When [clearPendingVia] is false and [node.via] is null, any unresolved
  /// pending `via` reference in `sync_state` is preserved across unrelated edits
  /// (such as renaming the node). Likewise, when [clearPendingCred] is false
  /// and an optional `credentialId` (proxy, cloudflare) is null, any
  /// unresolved pending credential reference is preserved.
  void save(
    Node node, {
    bool clearPendingVia = false,
    bool clearPendingCred = false,
  }) {
    final existing = Stores.node.fetchOneRaw(node.id);
    _validateSharedNode(node, existing: existing);
    final hadPendingVia = Stores.node.pendingViaOf(node.id) != null;
    final hadPendingCred =
        node.kind.credentialOptional &&
        Stores.node.pendingCredOf(node.id) != null;
    final preservePendingVia =
        existing != null &&
        node.via == null &&
        !clearPendingVia &&
        hadPendingVia;
    final preservePendingCred =
        existing != null &&
        node.kind.credentialOptional &&
        node.credentialId == null &&
        !clearPendingCred &&
        hadPendingCred;
    if (existing == null) {
      Stores.node.put(node);
    } else if (preservePendingVia || preservePendingCred) {
      Stores.node.updatePreservingPendingLinks(
        node,
        preservePendingVia: preservePendingVia,
        preservePendingCred: preservePendingCred,
      );
    } else {
      Stores.node.update(existing, node);
    }
    _pendingVias = Stores.node.allPendingVias();
    _pendingCreds = Stores.node.allPendingCreds();
    state = Stores.node.fetch();
    final effectiveChanged =
        existing != null &&
        (existing.withOwnership(name: null, ownerServerId: null) !=
                node.withOwnership(name: null, ownerServerId: null) ||
            (clearPendingVia && hadPendingVia) ||
            (clearPendingCred && hadPendingCred));
    if (effectiveChanged) {
      _refreshTopologyAffectedServers(ref, Stores.node.dependantsOf(node.id));
    }
  }

  void _validateSharedNode(Node node, {Node? existing}) {
    final errors = <RouteValidationError>[];
    if (!node.isShared) {
      errors.add(
        RouteValidationError(
          kind: RouteValidationErrorKind.invalidOwnership,
          nodeId: node.id,
        ),
      );
    }
    if (node is LocalNode) {
      errors.add(
        RouteValidationError(
          kind: RouteValidationErrorKind.nonDestinationRoute,
          nodeId: node.id,
        ),
      );
    }
    if (node is TailscaleNode) {
      if (Stores.tailscaleAccount.fetchOne(node.accountId) == null) {
        errors.add(
          RouteValidationError(
            kind: RouteValidationErrorKind.missingTailscaleAccount,
            nodeId: node.id,
            relatedId: node.accountId,
          ),
        );
      }
    }
    if (node.credentialId case final cid?) {
      final cred = Stores.credential.fetchOneRaw(cid);
      if (cred == null) {
        errors.add(
          RouteValidationError(
            kind: RouteValidationErrorKind.missingCredential,
            nodeId: node.id,
            relatedId: cid,
          ),
        );
      } else {
        if (!cred.isShared) {
          errors.add(
            RouteValidationError(
              kind: RouteValidationErrorKind.invalidOwnership,
              nodeId: node.id,
              relatedId: cid,
            ),
          );
        }
        if (cred.kind != node.credentialKind) {
          errors.add(
            RouteValidationError(
              kind: RouteValidationErrorKind.credentialKindMismatch,
              nodeId: node.id,
              relatedId: cid,
            ),
          );
        }
      }
    }
    if (node.via case final viaId?) {
      if (node.kind.isDeviceLocalHop) {
        errors.add(
          RouteValidationError(
            kind: RouteValidationErrorKind.deviceLocalNodeHasVia,
            nodeId: node.id,
            relatedId: viaId,
          ),
        );
      }
      final allNodes = {for (final n in Stores.node.fetch()) n.id: n}
        ..[node.id] = node;
      final viaNode = allNodes[viaId];
      if (viaNode == null) {
        errors.add(
          RouteValidationError(
            kind: RouteValidationErrorKind.missingNode,
            nodeId: node.id,
            relatedId: viaId,
          ),
        );
      } else {
        if (!viaNode.isShared) {
          errors.add(
            RouteValidationError(
              kind: RouteValidationErrorKind.invalidOwnership,
              nodeId: node.id,
              relatedId: viaId,
            ),
          );
        }
        if (viaNode is LocalNode) {
          errors.add(
            RouteValidationError(
              kind: RouteValidationErrorKind.localAsVia,
              nodeId: node.id,
              relatedId: viaId,
            ),
          );
        }
        if (viaNode is TailcatNode && node is! SshNode) {
          errors.add(
            RouteValidationError(
              kind: RouteValidationErrorKind.tailcatOnlyForSsh,
              nodeId: node.id,
              relatedId: viaId,
            ),
          );
        }
        if (viaNode is CommandNode && node is! SshNode) {
          errors.add(
            RouteValidationError(
              kind: RouteValidationErrorKind.commandOnlyForSsh,
              nodeId: node.id,
              relatedId: viaId,
            ),
          );
        }
        if (viaNode is CloudflareNode && node is! SshNode) {
          errors.add(
            RouteValidationError(
              kind: RouteValidationErrorKind.cloudflareOnlyForSsh,
              nodeId: node.id,
              relatedId: viaId,
            ),
          );
        }
        // Check for cycles and unresolved pending links along the `via` chain.
        final path = <String>[node.id];
        final seen = <String>{node.id};
        final pendingVias = Stores.node.allPendingVias();
        var cur = viaId;
        while (true) {
          if (!seen.add(cur)) {
            errors.add(
              RouteValidationError(
                kind: RouteValidationErrorKind.viaCycle,
                nodeId: node.id,
                relatedId: cur,
                cyclePath: [...path, cur],
              ),
            );
            break;
          }
          path.add(cur);
          final next = allNodes[cur]?.via;
          if (next != null) {
            cur = next;
            continue;
          }
          final hopChainUnchanged = existing != null && existing.via == node.via;
          if (!hopChainUnchanged) {
            if (pendingVias[cur] case final pendingTarget?) {
              errors.add(
                RouteValidationError(
                  kind: RouteValidationErrorKind.pendingReference,
                  nodeId: node.id,
                  relatedId: pendingTarget,
                ),
              );
            }
          }
          break;
        }
      }
    }
    if (errors.isNotEmpty) {
      throw RouteValidationException(errors);
    }
  }

  /// Deletes an unreferenced shared node. Throws `SharedObjectInUseException`
  /// if any downstream node or server still references it.
  void delete(String id) {
    Stores.node.deleteById(id);
    unawaited(ProxyCommandTrust.forget(id));
    _pendingVias = Stores.node.allPendingVias();
    _pendingCreds = Stores.node.allPendingCreds();
    state = Stores.node.fetch();
  }

  /// Promotes an owned node and its upstream closure to shared in one
  /// transaction.
  Node promote(String nodeId, {Map<String, String> names = const {}}) {
    final promoted = Stores.node.promoteToShared(nodeId, names: names);
    _pendingVias = Stores.node.allPendingVias();
    _pendingCreds = Stores.node.allPendingCreds();
    state = Stores.node.fetch();
    ref.read(routeCredentialsProvider.notifier).reload();
    unawaited(
      ref.read(serversProvider.notifier).reloadRoutes(refreshConnections: false),
    );
    return promoted;
  }
}

void _refreshTopologyAffectedServers(Ref ref, Set<String> serverIds) {
  if (serverIds.isEmpty) return;
  // What stopped them before is what has changed.
  serverIds.forEach(TryLimiter.reset);
  final kept = serversKeptConnected(ref.read, serverIds);
  unawaited(() async {
    try {
      await ref
          .read(serversProvider.notifier)
          .reloadRoutes(refreshConnections: false);
    } catch (e, s) {
      Loggers.app.warning('Reload routes after topology change', e, s);
    }
    if (!ref.mounted) return;
    reconnectServers(ref.read, kept, why: 'topology change');
  }());
}
