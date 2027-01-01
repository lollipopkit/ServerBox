import 'dart:convert';
import 'dart:io';

import 'package:server_box/core/utils/secure_endpoint.dart';
import 'package:server_box/data/model/route/credential.dart';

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

  Node withVia(String? via);

  Node withRemappedVia(Map<String, String> remap) {
    final current = via;
    if (current == null) return this;
    final mapped = remap[current];
    return mapped == null ? this : withVia(mapped);
  }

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

  @override
  SshNode withVia(String? via) => copyWith(via: () => via);

  factory SshNode.fromJson(Map<String, dynamic> json) => SshNode(
    id: _reqStr(json, 'id', 'SshNode'),
    name: _optStr(json, 'name', 'SshNode'),
    ownerServerId: _optStr(json, 'ownerServerId', 'SshNode'),
    host: _reqStr(json, 'host', 'SshNode'),
    port: _optInt(json, 'port', 'SshNode') ?? 22,
    credentialId: _reqStr(json, 'credentialId', 'SshNode'),
    via: _optStr(json, 'via', 'SshNode'),
    legacyAlgorithms: _optBool(json, 'legacyAlgorithms', 'SshNode'),
    controlPath: _optStr(json, 'controlPath', 'SshNode'),
    alias: normalizeAlias(_optStr(json, 'alias', 'SshNode')),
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
  bool get needsInsecureOptIn =>
      !allowInsecure &&
      !isSecureRemoteEndpoint(url) &&
      isSecureRemoteEndpoint(url, allowInsecure: true);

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

  @override
  MonitorNode withVia(String? via) => copyWith(via: () => via);

  factory MonitorNode.fromJson(Map<String, dynamic> json) => MonitorNode(
    id: _reqStr(json, 'id', 'MonitorNode'),
    name: _optStr(json, 'name', 'MonitorNode'),
    ownerServerId: _optStr(json, 'ownerServerId', 'MonitorNode'),
    url: Uri.parse(_reqStr(json, 'url', 'MonitorNode')),
    credentialId: _reqStr(json, 'credentialId', 'MonitorNode'),
    certSha256: _optStr(json, 'certSha256', 'MonitorNode'),
    allowInsecure: _optBool(json, 'allowInsecure', 'MonitorNode'),
    via: _optStr(json, 'via', 'MonitorNode'),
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

  @override
  ProxyNode withVia(String? via) => copyWith(via: () => via);

  factory ProxyNode.fromJson(Map<String, dynamic> json) => ProxyNode(
    id: _reqStr(json, 'id', 'ProxyNode'),
    name: _optStr(json, 'name', 'ProxyNode'),
    ownerServerId: _optStr(json, 'ownerServerId', 'ProxyNode'),
    type: ProxyType.fromName(json['type']),
    host: _reqStr(json, 'host', 'ProxyNode'),
    port: _reqInt(json, 'port', 'ProxyNode'),
    credentialId: _optStr(json, 'credentialId', 'ProxyNode'),
    via: _optStr(json, 'via', 'ProxyNode'),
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

  @override
  TailscaleNode withVia(String? via) => this;

  factory TailscaleNode.fromJson(Map<String, dynamic> json) => TailscaleNode(
    id: _reqStr(json, 'id', 'TailscaleNode'),
    name: _optStr(json, 'name', 'TailscaleNode'),
    ownerServerId: _optStr(json, 'ownerServerId', 'TailscaleNode'),
    accountId: _reqStr(json, 'accountId', 'TailscaleNode'),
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

  @override
  TailcatNode withVia(String? via) => this;

  factory TailcatNode.fromJson(Map<String, dynamic> json) => TailcatNode(
    id: _reqStr(json, 'id', 'TailcatNode'),
    name: _optStr(json, 'name', 'TailcatNode'),
    ownerServerId: _optStr(json, 'ownerServerId', 'TailcatNode'),
    address: _reqStr(json, 'address', 'TailcatNode'),
    derpMapUrl: _optStr(json, 'derpMapUrl', 'TailcatNode'),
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

  @override
  CommandNode withVia(String? via) => this;

  factory CommandNode.fromJson(Map<String, dynamic> json) => CommandNode(
    id: _reqStr(json, 'id', 'CommandNode'),
    name: _optStr(json, 'name', 'CommandNode'),
    ownerServerId: _optStr(json, 'ownerServerId', 'CommandNode'),
    command: _reqStr(json, 'command', 'CommandNode'),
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

  @override
  CloudflareNode withVia(String? via) => this;

  factory CloudflareNode.fromJson(Map<String, dynamic> json) => CloudflareNode(
    id: _reqStr(json, 'id', 'CloudflareNode'),
    name: _optStr(json, 'name', 'CloudflareNode'),
    ownerServerId: _optStr(json, 'ownerServerId', 'CloudflareNode'),
    hostname: _optStr(json, 'hostname', 'CloudflareNode'),
    credentialId: _optStr(json, 'credentialId', 'CloudflareNode'),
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

  @override
  LocalNode withVia(String? via) => this;

  factory LocalNode.fromJson(Map<String, dynamic> json) => LocalNode(
    id: _reqStr(json, 'id', 'LocalNode'),
    name: _optStr(json, 'name', 'LocalNode'),
    ownerServerId: _optStr(json, 'ownerServerId', 'LocalNode'),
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

/// Checks whether a host literal or IP address falls in Tailscale's address
/// space (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, or `*.ts.net`).
bool isTailnetHost(String rawHost) {
  var host = ProxyNode.stripBrackets(rawHost).toLowerCase();
  if (host.endsWith('.')) host = host.substring(0, host.length - 1);
  if (host.isEmpty) return false;
  if (host == 'ts.net' || host.endsWith('.ts.net')) return true;
  final addr = InternetAddress.tryParse(host.split('%').first);
  if (addr == null) return false;
  final bytes = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4 && bytes.length == 4) {
    // 100.64.0.0/10 -> first octet 100, top 2 bits of second octet == 01 (64..127)
    return bytes[0] == 100 && (bytes[1] & 0xC0) == 64;
  }
  if (addr.type == InternetAddressType.IPv6 && bytes.length == 16) {
    // fd7a:115c:a1e0::/48
    return bytes[0] == 0xfd &&
        bytes[1] == 0x7a &&
        bytes[2] == 0x11 &&
        bytes[3] == 0x5c &&
        bytes[4] == 0xa1 &&
        bytes[5] == 0xe0;
  }
  return false;
}

String _reqStr(Map<String, dynamic> json, String key, String type) =>
    switch (json[key]) {
      final String s => s,
      _ => throw FormatException('$type.$key must be a String'),
    };

String? _optStr(Map<String, dynamic> json, String key, String type) =>
    switch (json[key]) {
      null => null,
      final String s => s,
      _ => throw FormatException('$type.$key must be a String'),
    };

int _reqInt(Map<String, dynamic> json, String key, String type) =>
    switch (json[key]) {
      final num n when n.isFinite => n.toInt(),
      _ => throw FormatException('$type.$key must be a finite num'),
    };

int? _optInt(Map<String, dynamic> json, String key, String type) =>
    switch (json[key]) {
      null => null,
      final num n when n.isFinite => n.toInt(),
      _ => throw FormatException('$type.$key must be a finite num'),
    };

bool _optBool(Map<String, dynamic> json, String key, String type) =>
    switch (json[key]) {
      null => false,
      final bool b => b,
      _ => throw FormatException('$type.$key must be a bool'),
    };
