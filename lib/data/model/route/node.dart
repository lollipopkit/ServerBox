import 'dart:convert';
import 'dart:io';

import 'package:server_box/core/utils/secure_endpoint.dart';
import 'package:server_box/core/utils/tailnet.dart' show isTailnetPeerHost;
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/server/ssh_proxy.dart' show SshProxyType;

/// Kind discriminator stored in `node.kind`.
enum NodeKind {
  ssh,
  monitor,
  proxy,
  tailscale,
  tailcat,
  command,
  cloudflare,
  local;

  /// Whether nodes of this kind can appear as a destination in `Spi.routes`.
  bool get isDestination => switch (this) {
    ssh || monitor || local => true,
    proxy || tailscale || tailcat || command || cloudflare => false,
  };

  /// Whether nodes of this kind can appear as another node's `via` hop.
  bool get canBeVia => this != local;

  /// Whether nodes of this kind originate on this device and therefore cannot
  /// carry a `via` hop of their own.
  bool get isDeviceLocalHop => switch (this) {
    tailscale || tailcat || command || cloudflare => true,
    ssh || monitor || proxy || local => false,
  };

  /// Required [CredentialKind] for nodes of this kind when a credential is set.
  CredentialKind? get credentialKind => switch (this) {
    ssh => CredentialKind.ssh,
    monitor => CredentialKind.monitor,
    proxy => CredentialKind.proxy,
    cloudflare => CredentialKind.cloudflare,
    tailscale || tailcat || command || local => null,
  };

  /// Whether a node of this kind may carry no credential at all: its
  /// `credential_id` is then written after the credential row, and a missing
  /// one waits in `PendingRefs`.
  bool get credentialOptional => this == proxy || this == cloudflare;

  static NodeKind? tryFromName(Object? raw) {
    if (raw is! String) return null;
    for (final v in values) {
      if (v.name == raw) return v;
    }
    return null;
  }
}

/// Supported network proxy protocols for [ProxyNode].
enum ProxyType {
  socks5,
  http;

  String get scheme => switch (this) {
    socks5 => 'socks5',
    http => 'http',
  };

  SshProxyType toLegacy() => switch (this) {
    socks5 => SshProxyType.socks5,
    http => SshProxyType.http,
  };

  static ProxyType fromLegacy(SshProxyType type) => switch (type) {
    SshProxyType.socks5 => ProxyType.socks5,
    SshProxyType.http => ProxyType.http,
  };

  static ProxyType fromName(Object? raw) => values.firstWhere(
    (e) => e.name == raw,
    orElse: () => socks5,
  );
}

/// Somewhere reachable in a connection topology.
///
/// `via` points toward this device; `null` means dialed directly from this
/// device.
sealed class Node {
  const Node({
    required this.id,
    this.name,
    this.ownerServerId,
  });

  final String id;
  final String? name;
  final String? ownerServerId;

  NodeKind get kind;

  /// Upstream hop node ID toward this device, or null when dialed directly.
  String? get via => null;

  /// Referenced [Credential.id], if any.
  String? get credentialId => null;

  /// Expected [CredentialKind] stored alongside [credentialId] in SQLite.
  CredentialKind? get credentialKind =>
      credentialId == null ? null : kind.credentialKind;

  /// Referenced `TailscaleAccount.id`, for [TailscaleNode].
  String? get accountId => null;

  bool get isOwned => ownerServerId != null && name == null;
  bool get isShared => name != null && ownerServerId == null;
  /// Derived display label when [name] is null (owned node).
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  });

  Node withOwnership({
    required String? name,
    required String? ownerServerId,
  });

  Node withId(String id);

  Map<String, dynamic> toJson();

  static Node fromJson(Map<String, dynamic> json) {
    final kind = NodeKind.tryFromName(json['kind']);
    if (kind == null) {
      throw FormatException('Unknown node kind: ${json['kind']}');
    }
    return switch (kind) {
      NodeKind.ssh => SshNode.fromJson(json),
      NodeKind.monitor => MonitorNode.fromJson(json),
      NodeKind.proxy => ProxyNode.fromJson(json),
      NodeKind.tailscale => TailscaleNode.fromJson(json),
      NodeKind.tailcat => TailcatNode.fromJson(json),
      NodeKind.command => CommandNode.fromJson(json),
      NodeKind.cloudflare => CloudflareNode.fromJson(json),
      NodeKind.local => LocalNode.fromJson(json),
    };
  }
}

/// SSH endpoint, usable as either a destination or a hop (`direct-tcpip`).
final class SshNode extends Node {
  const SshNode({
    required super.id,
    super.name,
    super.ownerServerId,
    required this.host,
    this.port = 22,
    required this.credentialId,
    this.via,
    this.legacyAlgorithms = false,
    this.controlPath,
    this.alias,
  });

  final String host;
  final int port;
  @override
  final String credentialId;
  @override
  final String? via;
  final bool legacyAlgorithms;
  final String? controlPath;

  /// Original OpenSSH `Host` alias as written in `~/.ssh/config` (kept apart
  /// from display names like `bastion (ops@2200)` so `%n` expands to the
  /// alias, matching OpenSSH) (#2145).
  final String? alias;

  /// Trims [raw] and returns null when unset or whitespace-only.
  static String? normalizeAlias(String? raw) {
    final trimmed = raw?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  /// Trimmed [alias], or null when unset or whitespace-only.
  String? get normalizedAlias => normalizeAlias(alias);

  /// What `%h` expands to in this node's `IdentityFile` and `IdentityAgent`
  /// when it goes through [hop] (its [via], resolved): [host], or nothing
  /// behind a [TailcatNode], whose peer address is secret and [host] only a
  /// label, as before routes.
  String tokenHostThrough(Node? hop) => hop is TailcatNode ? '' : host;

  /// What `%n` expands to for this node: its OpenSSH [alias] when set,
  /// otherwise [fallback] (typically the owning server's name or node name).
  String tokenOriginalHost(String fallback) => normalizedAlias ?? fallback;

  @override
  NodeKind get kind => NodeKind.ssh;

  @override
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  }) {
    final endpoint = _formatHostPort(host, port);
    return (sshUser != null && sshUser.isNotEmpty)
        ? '$sshUser@$endpoint'
        : endpoint;
  }

  SshNode copyWith({
    String? id,
    String? Function()? name,
    String? Function()? ownerServerId,
    String? host,
    int? port,
    String? credentialId,
    String? Function()? via,
    bool? legacyAlgorithms,
    String? Function()? controlPath,
    String? Function()? alias,
  }) => SshNode(
    id: id ?? this.id,
    name: name != null ? name() : this.name,
    ownerServerId: ownerServerId != null ? ownerServerId() : this.ownerServerId,
    host: host ?? this.host,
    port: port ?? this.port,
    credentialId: credentialId ?? this.credentialId,
    via: via != null ? via() : this.via,
    legacyAlgorithms: legacyAlgorithms ?? this.legacyAlgorithms,
    controlPath: controlPath != null ? controlPath() : this.controlPath,
    alias: alias != null ? alias() : this.alias,
  );

  @override
  SshNode withOwnership({
    required String? name,
    required String? ownerServerId,
  }) => copyWith(name: () => name, ownerServerId: () => ownerServerId);

  @override
  SshNode withId(String id) => copyWith(id: id);

  factory SshNode.fromJson(Map<String, dynamic> json) => SshNode(
    id: json['id'] as String,
    name: json['name'] as String?,
    ownerServerId: json['ownerServerId'] as String?,
    host: json['host'] as String,
    port: (json['port'] as num?)?.toInt() ?? 22,
    credentialId: json['credentialId'] as String,
    via: json['via'] as String?,
    legacyAlgorithms: (json['legacyAlgorithms'] as bool?) ?? false,
    controlPath: json['controlPath'] as String?,
    alias: normalizeAlias(json['alias'] as String?),
  );

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name != null) 'name': name,
    if (ownerServerId != null) 'ownerServerId': ownerServerId,
    'host': host,
    'port': port,
    'credentialId': credentialId,
    if (via != null) 'via': via,
    if (legacyAlgorithms) 'legacyAlgorithms': legacyAlgorithms,
    if (controlPath != null) 'controlPath': controlPath,
    'alias': ?normalizedAlias,
  };

  @override
  bool operator ==(Object other) =>
      other is SshNode &&
      other.id == id &&
      other.name == name &&
      other.ownerServerId == ownerServerId &&
      other.host == host &&
      other.port == port &&
      other.credentialId == credentialId &&
      other.via == via &&
      other.legacyAlgorithms == legacyAlgorithms &&
      other.controlPath == controlPath &&
      other.alias == alias;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    ownerServerId,
    host,
    port,
    credentialId,
    via,
    legacyAlgorithms,
    controlPath,
    alias,
  );

  @override
  String toString() => 'SshNode($id, $host:$port, via=$via)';
}

/// Monitor HTTP API endpoint, usable as a destination or `/stream/ws` hop.
final class MonitorNode extends Node {
  const MonitorNode({
    required super.id,
    super.name,
    super.ownerServerId,
    required this.url,
    required this.credentialId,
    this.certSha256,
    this.allowInsecure = false,
    this.via,
  });

  final Uri url;
  @override
  final String credentialId;
  final String? certSha256;
  final bool allowInsecure;
  @override
  final String? via;

  @override
  NodeKind get kind => NodeKind.monitor;

  /// Whether [url] is refused for being plaintext, and turning
  /// [allowInsecure] on is what would let it through.
  bool get needsInsecureOptIn => plaintextNeedsOptIn(
    url,
    allowInsecure: allowInsecure,
  );

  /// [needsInsecureOptIn] for this node when [firstHop] is its `via`.
  ///
  /// A `TailscaleNode` first hop is the App's own userspace tailnet, but the
  /// route layer only keeps plaintext inside WireGuard when the destination is
  /// one of that account's peers ([tailscalePeerHostsByAccountId]); any other
  /// address falls back to the host network, so it still needs the opt-in.
  ///
  /// An account missing from the map means its peers are not known yet, which
  /// answers `false`: a cold start must not call a legitimate peer route
  /// insecure. The dial layer proves the peer before any byte leaves.
  bool needsInsecureOptInVia(
    Node? firstHop, {
    Map<String, Set<String>>? tailscalePeerHostsByAccountId,
  }) => plaintextNeedsOptIn(
    url,
    allowInsecure: allowInsecure,
    firstHop: firstHop,
    tailscalePeerHostsByAccountId: tailscalePeerHostsByAccountId,
  );

  @override
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  }) => url.host.isNotEmpty ? url.host : url.toString();

  MonitorNode copyWith({
    String? id,
    String? Function()? name,
    String? Function()? ownerServerId,
    Uri? url,
    String? credentialId,
    String? Function()? certSha256,
    bool? allowInsecure,
    String? Function()? via,
  }) => MonitorNode(
    id: id ?? this.id,
    name: name != null ? name() : this.name,
    ownerServerId: ownerServerId != null ? ownerServerId() : this.ownerServerId,
    url: url ?? this.url,
    credentialId: credentialId ?? this.credentialId,
    certSha256: certSha256 != null ? certSha256() : this.certSha256,
    allowInsecure: allowInsecure ?? this.allowInsecure,
    via: via != null ? via() : this.via,
  );

  @override
  MonitorNode withOwnership({
    required String? name,
    required String? ownerServerId,
  }) => copyWith(name: () => name, ownerServerId: () => ownerServerId);

  @override
  MonitorNode withId(String id) => copyWith(id: id);

  factory MonitorNode.fromJson(Map<String, dynamic> json) => MonitorNode(
    id: json['id'] as String,
    name: json['name'] as String?,
    ownerServerId: json['ownerServerId'] as String?,
    url: Uri.parse(json['url'] as String),
    credentialId: json['credentialId'] as String,
    certSha256: json['certSha256'] as String?,
    allowInsecure: (json['allowInsecure'] as bool?) ?? false,
    via: json['via'] as String?,
  );

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name != null) 'name': name,
    if (ownerServerId != null) 'ownerServerId': ownerServerId,
    'url': url.toString(),
    'credentialId': credentialId,
    if (certSha256 != null) 'certSha256': certSha256,
    if (allowInsecure) 'allowInsecure': allowInsecure,
    if (via != null) 'via': via,
  };

  @override
  bool operator ==(Object other) =>
      other is MonitorNode &&
      other.id == id &&
      other.name == name &&
      other.ownerServerId == ownerServerId &&
      other.url == url &&
      other.credentialId == credentialId &&
      other.certSha256 == certSha256 &&
      other.allowInsecure == allowInsecure &&
      other.via == via;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    ownerServerId,
    url,
    credentialId,
    certSha256,
    allowInsecure,
    via,
  );

  @override
  String toString() => 'MonitorNode($id, $url, via=$via)';
}

/// What a plaintext Monitor link needs before the App may send its password.
enum PlaintextOptIn {
  /// HTTPS, loopback, or a proven tailnet peer.
  notNeeded,

  /// The built-in tailnet carries it, but no status has named that account's
  /// peers yet. A cold start knows no peers, and a peer route must not look
  /// like a misconfiguration: neither warn nor block on this alone.
  unknown,

  /// The link would leave the encrypted overlay: ask for the per-server opt-in.
  needed,
}

/// [PlaintextOptIn] for [url] reached through [firstHop].
///
/// HTTPS, loopback, a malformed URL and a non-HTTP scheme are
/// [PlaintextOptIn.notNeeded]: no opt-in would change their answer. A
/// `TailscaleNode` [firstHop] keeps the link encrypted only when [url]'s host
/// is one of that account's peers ([tailscalePeerHostsByAccountId]); every
/// other destination leaves the netstack for the host network, where plaintext
/// is not encrypted.
PlaintextOptIn plaintextOptIn(
  Uri url, {
  bool allowInsecure = false,
  Node? firstHop,
  Map<String, Set<String>>? tailscalePeerHostsByAccountId,
}) {
  if (isSecureRemoteEndpoint(url, allowInsecure: allowInsecure)) {
    return PlaintextOptIn.notNeeded;
  }
  if (!isSecureRemoteEndpoint(url, allowInsecure: true)) {
    return PlaintextOptIn.notNeeded;
  }
  final hop = firstHop;
  if (hop is! TailscaleNode) return PlaintextOptIn.needed;
  final peers = tailscalePeerHostsByAccountId?[hop.accountId];
  if (peers == null) return PlaintextOptIn.unknown;
  return isTailnetPeerHost(url.host, peers)
      ? PlaintextOptIn.notNeeded
      : PlaintextOptIn.needed;
}

/// Whether plaintext [url] needs the per-server opt-in, that is
/// [plaintextOptIn] is [PlaintextOptIn.needed].
bool plaintextNeedsOptIn(
  Uri url, {
  bool allowInsecure = false,
  Node? firstHop,
  Map<String, Set<String>>? tailscalePeerHostsByAccountId,
}) => plaintextOptIn(
  url,
  allowInsecure: allowInsecure,
  firstHop: firstHop,
  tailscalePeerHostsByAccountId: tailscalePeerHostsByAccountId,
) ==
    PlaintextOptIn.needed;

/// SOCKS5 or HTTP CONNECT proxy hop.
final class ProxyNode extends Node {
  const ProxyNode({
    required super.id,
    super.name,
    super.ownerServerId,
    required this.type,
    required this.host,
    required this.port,
    this.credentialId,
    this.via,
  });

  final ProxyType type;
  final String host;
  final int port;
  @override
  final String? credentialId;
  @override
  final String? via;

  @override
  NodeKind get kind => NodeKind.proxy;

  @override
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  }) => '${type.scheme}://${_formatHostPort(host, port)}';

  ProxyNode copyWith({
    String? id,
    String? Function()? name,
    String? Function()? ownerServerId,
    ProxyType? type,
    String? host,
    int? port,
    String? Function()? credentialId,
    String? Function()? via,
  }) => ProxyNode(
    id: id ?? this.id,
    name: name != null ? name() : this.name,
    ownerServerId: ownerServerId != null ? ownerServerId() : this.ownerServerId,
    type: type ?? this.type,
    host: host ?? this.host,
    port: port ?? this.port,
    credentialId: credentialId != null ? credentialId() : this.credentialId,
    via: via != null ? via() : this.via,
  );

  @override
  ProxyNode withOwnership({
    required String? name,
    required String? ownerServerId,
  }) => copyWith(name: () => name, ownerServerId: () => ownerServerId);

  @override
  ProxyNode withId(String id) => copyWith(id: id);

  factory ProxyNode.fromJson(Map<String, dynamic> json) => ProxyNode(
    id: json['id'] as String,
    name: json['name'] as String?,
    ownerServerId: json['ownerServerId'] as String?,
    type: ProxyType.fromName(json['type']),
    host: json['host'] as String,
    port: (json['port'] as num).toInt(),
    credentialId: json['credentialId'] as String?,
    via: json['via'] as String?,
  );

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name != null) 'name': name,
    if (ownerServerId != null) 'ownerServerId': ownerServerId,
    'type': type.name,
    'host': host,
    'port': port,
    if (credentialId != null) 'credentialId': credentialId,
    if (via != null) 'via': via,
  };

  @override
  bool operator ==(Object other) =>
      other is ProxyNode &&
      other.id == id &&
      other.name == name &&
      other.ownerServerId == ownerServerId &&
      other.type == type &&
      other.host == host &&
      other.port == port &&
      other.credentialId == credentialId &&
      other.via == via;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    ownerServerId,
    type,
    host,
    port,
    credentialId,
    via,
  );

  @override
  String toString() => 'ProxyNode($id, ${type.scheme}://$host:$port, via=$via)';

  /// Whether [user] and [pwd] are valid for SOCKS5 RFC 1929 authentication:
  /// both absent is allowed; when either is supplied, both must be 1..255 UTF-8
  /// bytes.
  static bool isValidSocks5Auth(String? user, String? pwd) {
    final hasUser = user != null && user.isNotEmpty;
    final hasPwd = pwd != null && pwd.isNotEmpty;
    if (!hasUser && !hasPwd) return true;
    if (!hasUser || !hasPwd) return false;
    final uLen = utf8.encode(user).length;
    final pLen = utf8.encode(pwd).length;
    return uLen >= 1 && uLen <= 255 && pLen >= 1 && pLen <= 255;
  }

  static final _invalidHostnameChars = RegExp(
    r'[\r\n\t\x00-\x1F\x7F /?#@:\[\]]',
  );

  /// Strips one pair of surrounding IPv6 brackets when present.
  static String stripBrackets(String host) {
    final trimmed = host.trim();
    if (trimmed.startsWith('[') &&
        trimmed.endsWith(']') &&
        trimmed.length > 2) {
      return trimmed.substring(1, trimmed.length - 1);
    }
    return trimmed;
  }

  static final _validZoneId = RegExp(r'^[a-zA-Z0-9._-]+$');

  /// Whether [raw] is a valid IPv4, IPv6 (with optional `%zone`), or hostname
  /// (rejecting whitespace, control chars, URI delimiters, and stray colons).
  static bool isValidHost(String raw) {
    final host = stripBrackets(raw);
    if (host.isEmpty) return false;
    final zoneIdx = host.indexOf('%');
    if (zoneIdx != -1) {
      final addrPart = host.substring(0, zoneIdx);
      final zonePart = host.substring(zoneIdx + 1);
      if (zonePart.isEmpty || !_validZoneId.hasMatch(zonePart)) return false;
      final addr = InternetAddress.tryParse(addrPart);
      return addr != null && addr.type == InternetAddressType.IPv6;
    }
    if (InternetAddress.tryParse(host) != null) return true;
    return !_invalidHostnameChars.hasMatch(host);
  }
}

/// Userspace Tailscale dialer on this device, backed by a `TailscaleAccount`.
final class TailscaleNode extends Node {
  const TailscaleNode({
    required super.id,
    super.name,
    super.ownerServerId,
    required this.accountId,
  });

  @override
  final String accountId;

  @override
  NodeKind get kind => NodeKind.tailscale;

  @override
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  }) => (tailscaleAccountName != null && tailscaleAccountName.isNotEmpty)
      ? tailscaleAccountName
      : 'tailscale';

  TailscaleNode copyWith({
    String? id,
    String? Function()? name,
    String? Function()? ownerServerId,
    String? accountId,
  }) => TailscaleNode(
    id: id ?? this.id,
    name: name != null ? name() : this.name,
    ownerServerId: ownerServerId != null ? ownerServerId() : this.ownerServerId,
    accountId: accountId ?? this.accountId,
  );

  @override
  TailscaleNode withOwnership({
    required String? name,
    required String? ownerServerId,
  }) => copyWith(name: () => name, ownerServerId: () => ownerServerId);

  @override
  TailscaleNode withId(String id) => copyWith(id: id);

  factory TailscaleNode.fromJson(Map<String, dynamic> json) => TailscaleNode(
    id: json['id'] as String,
    name: json['name'] as String?,
    ownerServerId: json['ownerServerId'] as String?,
    accountId: json['accountId'] as String,
  );

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name != null) 'name': name,
    if (ownerServerId != null) 'ownerServerId': ownerServerId,
    'accountId': accountId,
  };

  @override
  bool operator ==(Object other) =>
      other is TailscaleNode &&
      other.id == id &&
      other.name == name &&
      other.ownerServerId == ownerServerId &&
      other.accountId == accountId;

  @override
  int get hashCode => Object.hash(id, name, ownerServerId, accountId);

  @override
  String toString() => 'TailscaleNode($id, account=$accountId)';
}

/// Native Tailcat capability dialer on this device (`libtailcat`).
///
/// [address] is a secret capability token and must never appear in display
/// labels or logs.
final class TailcatNode extends Node {
  const TailcatNode({
    required super.id,
    super.name,
    super.ownerServerId,
    required this.address,
    this.derpMapUrl,
  });

  final String address;
  final String? derpMapUrl;

  /// Non-secret host placeholder used in display strings and on `SshNode.host`
  /// when dialing via a [TailcatNode].
  static const displayHost = 'tailcat';

  @override
  NodeKind get kind => NodeKind.tailcat;

  @override
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  }) => displayHost;

  TailcatNode copyWith({
    String? id,
    String? Function()? name,
    String? Function()? ownerServerId,
    String? address,
    String? Function()? derpMapUrl,
  }) => TailcatNode(
    id: id ?? this.id,
    name: name != null ? name() : this.name,
    ownerServerId: ownerServerId != null ? ownerServerId() : this.ownerServerId,
    address: address ?? this.address,
    derpMapUrl: derpMapUrl != null ? derpMapUrl() : this.derpMapUrl,
  );

  @override
  TailcatNode withOwnership({
    required String? name,
    required String? ownerServerId,
  }) => copyWith(name: () => name, ownerServerId: () => ownerServerId);

  @override
  TailcatNode withId(String id) => copyWith(id: id);

  factory TailcatNode.fromJson(Map<String, dynamic> json) => TailcatNode(
    id: json['id'] as String,
    name: json['name'] as String?,
    ownerServerId: json['ownerServerId'] as String?,
    address: json['address'] as String,
    derpMapUrl: json['derpMapUrl'] as String?,
  );

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name != null) 'name': name,
    if (ownerServerId != null) 'ownerServerId': ownerServerId,
    'address': address,
    if (derpMapUrl != null) 'derpMapUrl': derpMapUrl,
  };

  @override
  bool operator ==(Object other) =>
      other is TailcatNode &&
      other.id == id &&
      other.name == name &&
      other.ownerServerId == ownerServerId &&
      other.address == address &&
      other.derpMapUrl == derpMapUrl;

  @override
  int get hashCode => Object.hash(id, name, ownerServerId, address, derpMapUrl);

  @override
  String toString() => 'TailcatNode($id)';
}

/// Local `ProxyCommand` subprocess hop on this device.
final class CommandNode extends Node {
  const CommandNode({
    required super.id,
    super.name,
    super.ownerServerId,
    required this.command,
  });

  final String command;

  @override
  NodeKind get kind => NodeKind.command;

  @override
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  }) => 'command';

  CommandNode copyWith({
    String? id,
    String? Function()? name,
    String? Function()? ownerServerId,
    String? command,
  }) => CommandNode(
    id: id ?? this.id,
    name: name != null ? name() : this.name,
    ownerServerId: ownerServerId != null ? ownerServerId() : this.ownerServerId,
    command: command ?? this.command,
  );

  @override
  CommandNode withOwnership({
    required String? name,
    required String? ownerServerId,
  }) => copyWith(name: () => name, ownerServerId: () => ownerServerId);

  @override
  CommandNode withId(String id) => copyWith(id: id);

  factory CommandNode.fromJson(Map<String, dynamic> json) => CommandNode(
    id: json['id'] as String,
    name: json['name'] as String?,
    ownerServerId: json['ownerServerId'] as String?,
    command: json['command'] as String,
  );

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name != null) 'name': name,
    if (ownerServerId != null) 'ownerServerId': ownerServerId,
    'command': command,
  };

  @override
  bool operator ==(Object other) =>
      other is CommandNode &&
      other.id == id &&
      other.name == name &&
      other.ownerServerId == ownerServerId &&
      other.command == command;

  @override
  int get hashCode => Object.hash(id, name, ownerServerId, command);

  @override
  String toString() => 'CommandNode($id)';
}

/// Native Cloudflare Access / Tunnel hop on this device (`sbm_cloudflare`, #2130).
///
/// [hostname] optionally overrides the carried SSH node's host when connecting
/// to Cloudflare's edge. [credentialId] names a [CloudflareCredential] (service
/// token); without one, browser-acquired device-local Access tokens (or
/// unauthenticated tunnel access) are used.
final class CloudflareNode extends Node {
  const CloudflareNode({
    required super.id,
    super.name,
    super.ownerServerId,
    this.hostname,
    this.credentialId,
  });

  final String? hostname;

  /// A [CloudflareCredential] (service token); null signs in in a browser.
  @override
  final String? credentialId;

  static const displayHost = 'cloudflare';

  /// The ProxyCommand Cloudflare discovery saved before this node kind
  /// existed: such a `CommandNode` reaches the same tunnel.
  /// TODO: remove once discovery no longer meets servers saved this way.
  static const legacyProxyCommand = 'cloudflared access ssh --hostname %h';

  /// Normalizes a hostname or URL to a lowercase bare host without port or
  /// trailing dot.
  static String normalizeHostname(String raw) {
    var text = raw.trim().toLowerCase();
    if (text.isEmpty) return '';
    if (text.contains('://')) {
      final parsed = Uri.tryParse(text);
      if (parsed != null && parsed.host.isNotEmpty) {
        text = parsed.host.toLowerCase();
      }
    } else {
      final slash = text.indexOf('/');
      if (slash >= 0) text = text.substring(0, slash);
      if (!text.startsWith('[')) {
        final colon = text.indexOf(':');
        if (colon >= 0) text = text.substring(0, colon);
      }
    }
    while (text.endsWith('.')) {
      text = text.substring(0, text.length - 1);
    }
    return text;
  }

  /// Resolves the target Cloudflare Tunnel hostname for a carried [fallbackHost].
  String effectiveHostname(String fallbackHost) {
    final override = hostname?.trim();
    if (override != null && override.isNotEmpty) return override;
    return fallbackHost.trim();
  }

  @override
  NodeKind get kind => NodeKind.cloudflare;

  @override
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  }) {
    final h = hostname?.trim();
    return (h != null && h.isNotEmpty) ? h : displayHost;
  }

  CloudflareNode copyWith({
    String? id,
    String? Function()? name,
    String? Function()? ownerServerId,
    String? Function()? hostname,
    String? Function()? credentialId,
  }) => CloudflareNode(
    id: id ?? this.id,
    name: name != null ? name() : this.name,
    ownerServerId: ownerServerId != null ? ownerServerId() : this.ownerServerId,
    hostname: hostname != null ? hostname() : this.hostname,
    credentialId: credentialId != null ? credentialId() : this.credentialId,
  );

  @override
  CloudflareNode withOwnership({
    required String? name,
    required String? ownerServerId,
  }) => copyWith(name: () => name, ownerServerId: () => ownerServerId);

  @override
  CloudflareNode withId(String id) => copyWith(id: id);

  factory CloudflareNode.fromJson(Map<String, dynamic> json) => CloudflareNode(
    id: json['id'] as String,
    name: json['name'] as String?,
    ownerServerId: json['ownerServerId'] as String?,
    hostname: json['hostname'] as String?,
    credentialId: json['credentialId'] as String?,
  );

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name != null) 'name': name,
    if (ownerServerId != null) 'ownerServerId': ownerServerId,
    if (hostname != null && hostname!.isNotEmpty) 'hostname': hostname,
    if (credentialId != null) 'credentialId': credentialId,
  };

  @override
  bool operator ==(Object other) =>
      other is CloudflareNode &&
      other.id == id &&
      other.name == name &&
      other.ownerServerId == ownerServerId &&
      other.hostname == hostname &&
      other.credentialId == credentialId;

  @override
  int get hashCode =>
      Object.hash(id, name, ownerServerId, hostname, credentialId);

  @override
  String toString() => 'CloudflareNode($id)';
}

/// Destination representing the local device itself.
final class LocalNode extends Node {
  const LocalNode({
    required super.id,
    super.name,
    super.ownerServerId,
  });

  @override
  NodeKind get kind => NodeKind.local;

  @override
  String derivedLabel({
    String? sshUser,
    String? tailscaleAccountName,
  }) => 'localhost';

  LocalNode copyWith({
    String? id,
    String? Function()? name,
    String? Function()? ownerServerId,
  }) => LocalNode(
    id: id ?? this.id,
    name: name != null ? name() : this.name,
    ownerServerId: ownerServerId != null ? ownerServerId() : this.ownerServerId,
  );

  @override
  LocalNode withOwnership({
    required String? name,
    required String? ownerServerId,
  }) => copyWith(name: () => name, ownerServerId: () => ownerServerId);

  @override
  LocalNode withId(String id) => copyWith(id: id);

  factory LocalNode.fromJson(Map<String, dynamic> json) => LocalNode(
    id: json['id'] as String,
    name: json['name'] as String?,
    ownerServerId: json['ownerServerId'] as String?,
  );

  @override
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name != null) 'name': name,
    if (ownerServerId != null) 'ownerServerId': ownerServerId,
  };

  @override
  bool operator ==(Object other) =>
      other is LocalNode &&
      other.id == id &&
      other.name == name &&
      other.ownerServerId == ownerServerId;

  @override
  int get hashCode => Object.hash(id, name, ownerServerId);

  @override
  String toString() => 'LocalNode($id)';
}

String _formatHostPort(String host, int port) {
  final trimmed = host.trim();
  final needsBrackets = trimmed.contains(':') && !trimmed.startsWith('[');
  return needsBrackets ? '[$trimmed]:$port' : '$trimmed:$port';
}
