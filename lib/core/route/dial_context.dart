import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/route/failures.dart';
import 'package:server_box/core/route/hop_pool.dart';
import 'package:server_box/core/route/prompt_queue.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/auth.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/core/ssh/identities.dart';
import 'package:server_box/core/ssh/key_unlock.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/transport/route_transport.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/host_cert_authority.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/res/default.dart';
import 'package:server_box/data/store/private_key.dart';
import 'package:server_box/data/store/stores.dart';

export 'package:server_box/core/transport/dial_cancel.dart' show raceCancel;

/// Address and identity metadata of the next node a hop dialer must carry.
final class DialTarget {
  const DialTarget({
    required this.host,
    required this.port,
    this.nodeId,
    this.user,
    this.originalHost,
    this.hookServer,
    this.tailscalePeerOnly = false,
  });

  final String host;
  final int port;
  final String? nodeId;
  final String? user;
  final String? originalHost;
  final Spi? hookServer;

  /// Whether a `TailscaleNode` hop must prove [host] is a peer before dialing.
  /// See [openTransportChainForNode].
  final bool tailscalePeerOnly;

  factory DialTarget.forNode(
    Node node, {
    required RouteDialContext context,
    bool tailscalePeerOnly = false,
  }) {
    switch (node) {
      case SshNode():
        final cred = context.sshCredentialOf(node);
        final serverName = node.ownerServerId != null
            ? (context.serverNamesById[node.ownerServerId!] ??
                  (node.ownerServerId == context.spi.id
                      ? context.spi.name
                      : node.name ?? node.host))
            : (node.name ?? node.host);
        return DialTarget(
          host: node.host,
          port: node.port,
          nodeId: node.id,
          user: cred?.user,
          originalHost: node.tokenOriginalHost(serverName),
          hookServer: node.ownerServerId != null
              ? context.hookServersById[node.ownerServerId!]
              : null,
          tailscalePeerOnly: tailscalePeerOnly,
        );
      case MonitorNode():
        final useTls =
            node.url.isScheme('https') || node.url.isScheme('wss');
        final port = node.url.hasPort ? node.url.port : (useTls ? 443 : 80);
        return DialTarget(
          host: node.url.host,
          port: port,
          nodeId: node.id,
          originalHost: node.name ?? node.url.host,
          tailscalePeerOnly: tailscalePeerOnly,
        );
      case ProxyNode():
        return DialTarget(
          host: node.host,
          port: node.port,
          nodeId: node.id,
          originalHost: node.name ?? node.host,
          tailscalePeerOnly: tailscalePeerOnly,
        );
      case TailscaleNode() ||
          TailcatNode() ||
          CommandNode() ||
          CloudflareNode() ||
          LocalNode():
        throw RouteConfigurationException(
          'Node ${node.id} (${node.kind.name}) has no network host:port target',
          nodeId: node.id,
        );
    }
  }
}

/// Immutable per-dial options and optional test/runtime overrides shared across
/// `RouteDialService` entry points and [RouteDialContext].
final class RouteDialOptions {
  const RouteDialOptions({
    this.timeout,
    this.unattended,
    this.allowBrowserAuth,
    this.allowProxyCommandPrompt,
    this.returnHostKeyMismatchDirectly = true,
    this.onKeyboardInteractive,
    this.onHostKeyAccepted,
    this.onHostKeyPrompt,
    this.onProxyCommandPrompt,
    this.onProxyCommandApproved,
    this.tailscaleStateRoot,
    this.promptQueue,
    this.sshHopPool,
    this.monitorHopPool,
    this.dialers,
  });

  final Duration? timeout;
  final NonInteractiveSsh? unattended;

  /// Whether interactive browser authentication (e.g. Cloudflare Access login)
  /// is allowed during this dial. Defaults to `unattended == null`.
  final bool? allowBrowserAuth;

  /// Whether interactive `ProxyCommand` approval prompts are allowed during
  /// this dial. Defaults to `unattended == null`.
  final bool? allowProxyCommandPrompt;

  /// When true, a host key mismatch returns `SSHHostkeyVerdict.mismatch`
  /// directly so multi-route failover/race excludes the mismatched candidate
  /// without sending credentials. When false (single-route interactive prompt),
  /// prompts the user to confirm key replacement.
  final bool returnHostKeyMismatchDirectly;

  final SSHKeyboardInteractiveHandler? onKeyboardInteractive;
  final HostKeyPersistCallback? onHostKeyAccepted;
  final Future<bool> Function(HostKeyPromptInfo info)? onHostKeyPrompt;
  final Future<bool> Function(ProxyCommandPromptInfo info)? onProxyCommandPrompt;
  final Future<void> Function(CommandNode node)? onProxyCommandApproved;
  final String? tailscaleStateRoot;

  final PromptQueue? promptQueue;
  final HopPool<SSHClient>? sshHopPool;
  final HopPool<MonitorHttpClient>? monitorHopPool;
  final NodeDialerLookup? dialers;

  RouteDialOptions copyWith({
    Duration? Function()? timeout,
    NonInteractiveSsh? Function()? unattended,
    bool? Function()? allowBrowserAuth,
    bool? Function()? allowProxyCommandPrompt,
    bool? returnHostKeyMismatchDirectly,
    SSHKeyboardInteractiveHandler? Function()? onKeyboardInteractive,
    HostKeyPersistCallback? Function()? onHostKeyAccepted,
    Future<bool> Function(HostKeyPromptInfo info)? Function()? onHostKeyPrompt,
    Future<bool> Function(ProxyCommandPromptInfo info)? Function()?
    onProxyCommandPrompt,
    Future<void> Function(CommandNode node)? Function()? onProxyCommandApproved,
    String? Function()? tailscaleStateRoot,
    PromptQueue? Function()? promptQueue,
    HopPool<SSHClient>? Function()? sshHopPool,
    HopPool<MonitorHttpClient>? Function()? monitorHopPool,
    NodeDialerLookup? Function()? dialers,
  }) => RouteDialOptions(
    timeout: timeout != null ? timeout() : this.timeout,
    unattended: unattended != null ? unattended() : this.unattended,
    allowBrowserAuth: allowBrowserAuth != null
        ? allowBrowserAuth()
        : this.allowBrowserAuth,
    allowProxyCommandPrompt: allowProxyCommandPrompt != null
        ? allowProxyCommandPrompt()
        : this.allowProxyCommandPrompt,
    returnHostKeyMismatchDirectly:
        returnHostKeyMismatchDirectly ?? this.returnHostKeyMismatchDirectly,
    onKeyboardInteractive: onKeyboardInteractive != null
        ? onKeyboardInteractive()
        : this.onKeyboardInteractive,
    onHostKeyAccepted: onHostKeyAccepted != null
        ? onHostKeyAccepted()
        : this.onHostKeyAccepted,
    onHostKeyPrompt: onHostKeyPrompt != null
        ? onHostKeyPrompt()
        : this.onHostKeyPrompt,
    onProxyCommandPrompt: onProxyCommandPrompt != null
        ? onProxyCommandPrompt()
        : this.onProxyCommandPrompt,
    onProxyCommandApproved: onProxyCommandApproved != null
        ? onProxyCommandApproved()
        : this.onProxyCommandApproved,
    tailscaleStateRoot: tailscaleStateRoot != null
        ? tailscaleStateRoot()
        : this.tailscaleStateRoot,
    promptQueue: promptQueue != null ? promptQueue() : this.promptQueue,
    sshHopPool: sshHopPool != null ? sshHopPool() : this.sshHopPool,
    monitorHopPool: monitorHopPool != null
        ? monitorHopPool()
        : this.monitorHopPool,
    dialers: dialers != null ? dialers() : this.dialers,
  );
}

/// Self-contained context for dialing a server's routes — works identically in
/// the main isolate (backed by `Stores`) and in worker isolates (backed by a
/// `RouteGraph` snapshot) (#2107).
final class RouteDialContext {
  RouteDialContext({
    required this.spi,
    required this.nodesById,
    required this.credentialsById,
    this.tailscaleAccountsById = const {},
    this.privateKeysByKeyId,
    this.storedPrivateKeysByKeyId,
    Map<String, String>? knownHostFingerprints,
    Map<String, String>? approvedProxyCommands,
    this.hostCertAuthorities = const [],
    this.serverNamesById = const {},
    this.hookServersById = const {},
    this.cloudflareTokens = const {},
    this.options = const RouteDialOptions(),
    this.browserSignInDeferred = false,
  }) : knownHostFingerprints =
           knownHostFingerprints ?? <String, String>{},
       approvedProxyCommands = approvedProxyCommands ?? <String, String>{};

  static final sharedSshHopPool = HopPool<SSHClient>(timerZone: Zone.root);
  static final sharedMonitorHopPool = HopPool<MonitorHttpClient>(
    timerZone: Zone.root,
  );

  final Spi spi;
  final Map<String, Node> nodesById;
  final Map<String, Credential> credentialsById;
  final Map<String, TailscaleAccount> tailscaleAccountsById;
  /// Preloaded key material (both stored `id:` keys and `IdentityFile` paths)
  /// used in worker isolates where disk/store access is disabled.
  final Map<String, String>? privateKeysByKeyId;

  /// Snapshot-captured stored (`id:`) key material for frozen `RouteGraph`
  /// acquisitions on the main isolate. Unlike [privateKeysByKeyId], this only
  /// overrides stored `id:` keys and still allows `IdentityFile` hops to read
  /// key files asynchronously from disk.
  final Map<String, String>? storedPrivateKeysByKeyId;
  final Map<String, String> knownHostFingerprints;
  final Map<String, String> approvedProxyCommands;
  final List<HostCertAuthority> hostCertAuthorities;
  final Map<String, String> serverNamesById;
  final Map<String, Spi> hookServersById;

  /// Snapshotted device-local Cloudflare Access tokens (`normalizedHost -> appToken`)
  /// used in worker isolates where `CloudflareTokenStore` is unavailable.
  final Map<String, String> cloudflareTokens;

  final RouteDialOptions options;

  /// A raced dial: a browser sign-in waits for the sequential pass, so a
  /// route that loses the race never opens one ([deferringBrowserSignIn]).
  final bool browserSignInDeferred;

  String? get tailscaleStateRoot => options.tailscaleStateRoot;
  Duration get timeout => options.timeout ?? kConnectTimeout;
  SSHKeyboardInteractiveHandler? get onKeyboardInteractive =>
      options.onKeyboardInteractive;
  HostKeyPersistCallback? get onHostKeyAccepted => options.onHostKeyAccepted;
  Future<bool> Function(HostKeyPromptInfo info)? get onHostKeyPrompt =>
      options.onHostKeyPrompt;
  Future<bool> Function(ProxyCommandPromptInfo info)?
  get onProxyCommandPrompt => options.onProxyCommandPrompt;
  Future<void> Function(CommandNode node)? get onProxyCommandApproved =>
      options.onProxyCommandApproved;
  NonInteractiveSsh? get unattended => options.unattended;
  bool? get allowBrowserAuth => options.allowBrowserAuth;
  bool? get allowProxyCommandPrompt => options.allowProxyCommandPrompt;
  PromptQueue get promptQueue => options.promptQueue ?? PromptQueue.shared;
  HopPool<SSHClient> get sshHopPool => options.sshHopPool ?? sharedSshHopPool;
  HopPool<MonitorHttpClient> get monitorHopPool =>
      options.monitorHopPool ?? sharedMonitorHopPool;
  NodeDialerLookup? get dialers => options.dialers;
  bool get returnHostKeyMismatchDirectly =>
      options.returnHostKeyMismatchDirectly;

  bool get allowsInteractiveBrowserAuth =>
      !browserSignInDeferred && (allowBrowserAuth ?? (unattended == null));

  bool get allowsInteractiveProxyCommandPrompt =>
      allowProxyCommandPrompt ?? (unattended == null);

  /// This context for a race (see [browserSignInDeferred]).
  RouteDialContext deferringBrowserSignIn() =>
      _copy(browserSignInDeferred: true);

  /// Whether [failure] is a Cloudflare sign-in this raced dial left for
  /// later: no hop above it may exclude the node it names.
  bool awaitsSignIn(NodeDialFailure failure) =>
      browserSignInDeferred &&
      CloudflareAccessErr.loginRequiredIn(failure.error) != null;

  /// Normalizes a [NodeDialFailure] caught from a shared hop pool before
  /// propagating it out of `SshHopDialer` / `MonitorHopDialer`:
  /// - Never inherit `excludeNode: true` from another dial's Cloudflare
  ///   `loginRequired` when this dial deferred browser sign-in.
  /// - When a hostless shared [CloudflareNode] fails under a bastion [hopId],
  ///   attribute exclusion to [hopId] (whose target host is fixed) rather than
  ///   excluding the shared [CloudflareNode] for unrelated hostnames.
  NodeDialFailure normalizeHopFailure(
    NodeDialFailure e, {
    required String hopId,
  }) {
    if (awaitsSignIn(e)) {
      return e.excludeNode == false ? e : e.copyWith(excludeNode: false);
    }
    if (e.excludeNode == true) return e;
    final cfNode = nodesById[e.nodeId];
    final isHostlessCf =
        cfNode is CloudflareNode &&
        (cfNode.hostname?.trim().isEmpty ?? true);
    return e.copyWith(
      nodeId: isHostlessCf ? hopId : e.nodeId,
      excludeNode: true,
    );
  }

  /// Whether this dial may prompt yet not open a browser for a browser
  /// sign-in [CloudflareNode] on [hop]'s `via` chain.
  bool declinesBrowserSignInFor(Node hop) {
    if (unattended != null || allowsInteractiveBrowserAuth) return false;
    final visited = <String>{};
    Node? cur = hop;
    while (cur != null && visited.add(cur.id)) {
      if (cur is CloudflareNode && cur.credentialId == null) return true;
      cur = cur.via == null ? null : nodesById[cur.via!];
    }
    return false;
  }

  /// Whether this dial may not prompt for an unapproved [CommandNode] on
  /// [hop]'s `via` chain.
  bool declinesProxyCommandPromptFor(Node hop) {
    if (unattended != null || allowsInteractiveProxyCommandPrompt) return false;
    final visited = <String>{};
    Node? cur = hop;
    while (cur != null && visited.add(cur.id)) {
      if (cur is CommandNode &&
          !ProxyCommandTrust.isApproved(
            cur.id,
            cur.command,
            snapshot: approvedProxyCommands,
          )) {
        return true;
      }
      cur = cur.via == null ? null : nodesById[cur.via!];
    }
    return false;
  }

  RouteDialContext _copy({
    RouteDialOptions? options,
    bool? browserSignInDeferred,
  }) => RouteDialContext(
    spi: spi,
    nodesById: nodesById,
    credentialsById: credentialsById,
    tailscaleAccountsById: tailscaleAccountsById,
    privateKeysByKeyId: privateKeysByKeyId,
    storedPrivateKeysByKeyId: storedPrivateKeysByKeyId,
    knownHostFingerprints: knownHostFingerprints,
    approvedProxyCommands: approvedProxyCommands,
    hostCertAuthorities: hostCertAuthorities,
    serverNamesById: serverNamesById,
    hookServersById: hookServersById,
    cloudflareTokens: cloudflareTokens,
    options: options ?? this.options,
    browserSignInDeferred: browserSignInDeferred ?? this.browserSignInDeferred,
  );

  /// Returns a copy of this context with [returnHostKeyMismatchDirectly] set
  /// to false so both destination SSH nodes and upstream SSH bastion hops
  /// prompt interactively to confirm a changed host key.
  RouteDialContext withMismatchPrompt() => returnHostKeyMismatchDirectly
      ? _copy(
          options: options.copyWith(returnHostKeyMismatchDirectly: false),
        )
      : this;

  /// Returns a copy of this context whose hops get [timeout].
  RouteDialContext withTimeout(Duration timeout) => timeout == this.timeout
      ? this
      : _copy(options: options.copyWith(timeout: () => timeout));

  /// The key material [ref] (`SshCredential.keyRefsAt`) names: from the
  /// preloaded map when there is one (worker isolates), else snapshot-captured
  /// stored keys (frozen main-isolate graphs), else the live key store.
  String? keyMaterial(String ref) {
    if (privateKeysByKeyId case final preloaded?) return preloaded[ref];
    if (!ref.startsWith('id:')) return null;
    if (storedPrivateKeysByKeyId case final captured?) return captured[ref];
    if (!getIt.isRegistered<PrivateKeyStore>()) return null;
    return Stores.key.fetchOne(ref.substring(3))?.key;
  }

  /// [keyMaterial] of a stored key, for pool keys.
  String? storedKeyMaterial(String keyId) => keyMaterial('id:$keyId');

  SshCredential? sshCredentialOf(SshNode node) {
    final c = credentialsById[node.credentialId];
    return c is SshCredential ? c : null;
  }

  MonitorCredential? monitorCredentialOf(MonitorNode node) {
    final c = credentialsById[node.credentialId];
    return c is MonitorCredential ? c : null;
  }

  CloudflareCredential? cloudflareCredentialOf(CloudflareNode node) {
    final cid = node.credentialId;
    if (cid == null) return null;
    final c = credentialsById[cid];
    return c is CloudflareCredential ? c : null;
  }

  ProxyCredential? proxyCredentialOf(ProxyNode node) {
    final cid = node.credentialId;
    if (cid == null) return null;
    final c = credentialsById[cid];
    return c is ProxyCredential ? c : null;
  }

  Spi spiForNode(Node node) {
    if (node.ownerServerId case final oid?) {
      if (oid == spi.id) return spi;
      if (hookServersById[oid] case final s?) return s;
      return Spi(id: oid, name: serverNamesById[oid] ?? node.name ?? oid);
    }
    return Spi(id: node.id, name: node.name ?? node.id);
  }

  /// Additional host principals accepted for SSH host certificates on [node]
  /// (i.e. the server's primary non-Tailcat SSH host when dialing a secondary
  /// route such as an alternate address).
  List<String> hostCertAlsoKnownAs(SshNode node) {
    final nodeSpi = spiForNode(node);
    final primaryNode = SpiRouteQuery.primarySshNodeOf(
      nodeSpi,
      nodesById: nodesById,
    );
    final String? primaryHost;
    if (primaryNode != null) {
      final primaryVia = primaryNode.via == null
          ? null
          : nodesById[primaryNode.via!];
      primaryHost = primaryVia is TailcatNode ? null : primaryNode.host.trim();
    } else {
      primaryHost = null;
    }
    if (primaryHost == null ||
        primaryHost.isEmpty ||
        primaryHost == node.host.trim()) {
      return const <String>[];
    }
    return [primaryHost];
  }

  bool hasRecordedHostKeyOrCertTrust(SshNode node) {
    for (final k in knownHostFingerprints.keys) {
      if (splitHostKeyStorageKey(k).$1 == node.id) return true;
    }
    final lastHop = node.via == null ? null : nodesById[node.via!];
    if (lastHop is! TailcatNode && hostCertAuthorities.isNotEmpty) {
      if (HostCertAuthority.trustFor(
            hostCertAuthorities,
            host: node.host,
            port: node.port,
            alsoKnownAs: hostCertAlsoKnownAs(node),
          ) !=
          null) {
        return true;
      }
    }
    return false;
  }

  /// Whether authenticating or verifying [node] as an SSH hop may require
  /// user interaction (no recorded host-key pin / cert CA, a key that needs a
  /// passphrase, or no noninteractive auth material) — such hops are never
  /// launched in parallel during a race (#2107 Dial layer).
  bool sshHopRequiresInteraction(SshNode node) {
    // An unpinned bastion hop could raise a first-contact host-key prompt
    // while a direct route is still verifying, so keep it out of parallel races.
    if (unattended == null && !hasRecordedHostKeyOrCertTrust(node)) {
      return true;
    }
    final cred = sshCredentialOf(node);
    if (cred == null) return true;
    var usableKey = false;
    final keyRefs = cred.keyRefsAt(node.id);
    if (privateKeysByKeyId == null &&
        cred.keyIds.isEmpty &&
        cred.identityFiles.isNotEmpty) {
      // Never block the main isolate reading IdentityFile off disk during
      // race classification. If every file key is already unlocked in memory
      // it is usable without prompting; otherwise in interactive mode defer
      // the hop to sequential fallback where async resolution runs.
      var anyUnopened = false;
      for (final ref in keyRefs) {
        if (PrivateKeyUnlock.isOpen(ref)) {
          usableKey = true;
        } else {
          anyUnopened = true;
        }
      }
      if (anyUnopened) {
        if (unattended == null) return true;
        usableKey = true;
      }
    } else {
      for (final ref in keyRefs) {
        final raw = keyMaterial(ref);
        if (raw == null) continue;
        if (PrivateKeyUnlock.isLocked(raw) &&
            !PrivateKeyUnlock.isOpen(ref, pem: raw)) {
          // The hop unlocks its keys before authenticating, whatever else it
          // holds: a prompt mid-race.
          if (unattended == null) return true;
        } else {
          usableKey = true;
        }
      }
    }
    if (usableKey) return false;
    if (cred.pwd?.isNotEmpty == true) return false;
    return cred.identityAgent?.isNotEmpty != true;
  }

  /// Resolves `IdentityFile` material for every [SshNode] along [root]'s
  /// `via` chain asynchronously (or from [privateKeysByKeyId] when preloaded)
  /// so hop pool keys reflect on-disk key rotations without blocking the main
  /// isolate.
  Future<Map<String, String>> resolveChainIdentityFiles(
    Node root, {
    required DialCancel cancel,
  }) async {
    final resolved = <String, String>{};
    final visited = <String>{};
    Node? cur = root;
    while (cur != null && visited.add(cur.id)) {
      cancel.throwIfCancelled();
      if (cur is SshNode) {
        final cred = sshCredentialOf(cur);
        if (cred != null &&
            cred.keyIds.isEmpty &&
            cred.identityFiles.isNotEmpty) {
          if (privateKeysByKeyId case final preloaded?) {
            for (final path in cred.identityFiles) {
              final ref = SshCredential.identityFileRef(path, cur.id);
              final pem = preloaded[ref];
              if (pem != null) resolved[ref] = pem;
            }
          } else {
            try {
              final read = await raceCancel(
                resolvePrivateKeysAsync(
                  cur,
                  cred,
                  via: cur.via == null ? null : nodesById[cur.via!],
                  originalHost: cur.tokenOriginalHost(spiForNode(cur).name),
                ),
                cancel,
                onLateComplete: (_) {},
              );
              resolved.addAll(read);
            } on DialCancelledException {
              rethrow;
            } catch (_) {
              // Unreadable/missing files stay absent from the digest; the
              // actual auth path surfaces the localized error.
            }
          }
        }
      }
      cur = cur.via == null ? null : nodesById[cur.via!];
    }
    return resolved;
  }
}

/// Opens a [RouteTransport] carrying [next] through [node] (optionally riding
/// on top of an already-opened [via] transport) (#2107).
abstract interface class NodeDialer {
  Future<RouteTransport> open(
    Node node, {
    required DialTarget next,
    required RouteDialContext context,
    RouteTransport? via,
    required DialCancel cancel,
  });
}

/// Lookup surface read from [RouteDialContext.dialers] so standalone dialers
/// and `RouteDialer` can resolve hops and readiness predicates without
/// importing `NodeDialerRegistry`.
abstract interface class NodeDialerLookup {
  NodeDialer get directTcp;
  NodeDialer dialerForHop(Node hop);
  bool Function(TailscaleAccount account) get isTailscaleRunning;
  bool Function(String host) get hasCloudflareToken;
}
