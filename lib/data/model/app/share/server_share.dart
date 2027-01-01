import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:server_box/data/model/bmc/bmc_cfg.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/ssh_proxy.dart';

part 'server_share.freezed.dart';
part 'server_share.g.dart';

/// What [ServerShare.of] could not carry across to another device.
///
/// Surfaced rather than dropped quietly: each of these is something the sender
/// configured and the receiver will not have, and the difference between a
/// server that works and one that fails at connect time is exactly this list.
enum ServerShareOmission {
  /// [SshCredential.jumpId] / `jumpIds` name *other servers* by id. Carrying
  /// them would hand the receiver a reference to a record they do not have.
  jumpServer,

  /// `keyPath` and `identityFiles` are paths on the sender's filesystem. Only
  /// `~/.ssh/config` import writes them, so this is a desktop-only case.
  localKeyPath,

  /// `BmcCfg.credId` names a row in `bmc_credential`, which this payload does
  /// not carry. The address survives, the account does not.
  bmcCredential,

  /// The server names a key id that is not in this device's store. Nothing to
  /// pack, so the reference goes too — a dangling one would look like key
  /// auth and behave like nothing.
  missingKey,

  /// The server names a proxy id that is not in this device's store.
  missingProxy,

  /// A Cloudflare hop's service token has not synced to this device yet.
  missingCloudflareToken,

  /// The server uses a userspace Tailscale account, which shares omit so
  /// device-local tailnet identities and credentials never leave this device.
  tailscale,

  /// The route invokes a local shell `ProxyCommand` ([CommandNode]), which is
  /// never carried across devices to prevent arbitrary command execution on
  /// import.
  proxyCommand,

  /// The route points to this device itself ([LocalNode]), which cannot be
  /// shared with another device.
  localDevice,
}

/// Raised when a share payload carries a device-local node (such as
/// [CommandNode], [LocalNode], [TailscaleNode], or a legacy `proxyCommand` /
/// `local` flag) that must never be imported from a share.
class ServerShareUnsafeException implements Exception {
  const ServerShareUnsafeException(this.reason);

  final String reason;

  @override
  String toString() => 'ServerShareUnsafeException($reason)';
}

/// Raised when a payload was written by a build that knows more than this one.
///
/// Refused rather than decoded on a best-effort basis: an unknown version is a
/// shape, and reading it with this version's expectations produces a server
/// that looks complete and is not.
class ServerShareTooNewException implements Exception {
  const ServerShareTooNewException(this.version);

  final int version;

  @override
  String toString() =>
      'ServerShareTooNewException($version > ${ServerShare.formatVer})';
}

Map<String, dynamic> _asStringKeyMap(Object? raw, String label) {
  if (raw is! Map) {
    throw FormatException('$label must be a JSON object');
  }
  final out = <String, dynamic>{};
  for (final entry in raw.entries) {
    if (entry.key is! String) {
      throw FormatException('$label keys must be Strings');
    }
    out[entry.key as String] = entry.value;
  }
  return out;
}

List<Credential> _credentialsFromJson(List<dynamic>? raw) => raw == null
    ? const <Credential>[]
    : [
        for (final item in raw)
          Credential.fromJson(_asStringKeyMap(item, 'ServerShare.credentials')),
      ];

List<Map<String, dynamic>> _credentialsToJson(List<Credential> items) => [
  for (final item in items) item.toJson(),
];

List<Node> _nodesFromJson(List<dynamic>? raw) => raw == null
    ? const <Node>[]
    : [
        for (final item in raw)
          Node.fromJson(_asStringKeyMap(item, 'ServerShare.nodes')),
      ];

List<Map<String, dynamic>> _nodesToJson(List<Node> items) => [
  for (final item in items) item.toJson(),
];

/// One server, packed to be handed to another device.
///
/// Distinct from `BackupV2` on purpose. A backup is the whole state and is
/// merged, where an absent key means a deletion; this is a fragment and is
/// *added*, so it can never remove anything the receiver has. The two have no
/// reader in common for that reason.
@freezed
abstract class ServerShare with _$ServerShare {
  const ServerShare._();

  const factory ServerShare({
    required int version,

    /// Already made portable by [ServerShare.of] — see [ServerShareOmission]
    /// for what that means.
    required Spi spi,

    /// The private keys [spi] refers to, by value. Normally zero or one; a
    /// list because the field is what makes the payload self-contained and a
    /// server growing a second key reference should not need a format change.
    @Default(<PrivateKeyInfo>[]) List<PrivateKeyInfo> keys,

    /// [spi]'s PVE configuration, which is a table of its own rather than
    /// part of [Spi].
    PveConfig? pve,

    /// [spi]'s linked BMC endpoint, stripped of its device-local credential id.
    BmcCfg? bmc,

    /// [spi]'s SSH proxy, carried by value in legacy v3/v4 payloads.
    SshProxy? proxy,

    /// Self-contained route credentials (v5+ payloads).
    @Default(<Credential>[])
    @JsonKey(fromJson: _credentialsFromJson, toJson: _credentialsToJson)
    List<Credential> credentials,

    /// Self-contained route nodes (v5+ payloads).
    @Default(<Node>[])
    @JsonKey(fromJson: _nodesFromJson, toJson: _nodesToJson)
    List<Node> nodes,

    /// Decoded legacy v1–v4 server payload carried for backward-compatible
    /// import after [Spi] dropped its legacy connection fields (#2107).
    @JsonKey(includeFromJson: false, includeToJson: false)
    LegacySpiData? legacySpi,

    /// Unix milliseconds, or null for a payload with no deadline.
    ///
    /// Set for the QR flavour and not for the file one, which is the whole
    /// difference between them: a QR is shown on a screen in a room, and the
    /// realistic way it leaks is a photograph. A deadline does not make the
    /// six-digit code longer, it bounds how long guessing it is worth doing.
    /// A file the user deliberately saved has no such moment to expire from.
    int? expiresAt,
  }) = _ServerShare;

  /// Must stay a single expression: `Freezed.needsJsonSerializable` only emits
  /// `@JsonSerializable()` when this factory's body `is ExpressionFunctionBody`
  /// — with a block body the `.g.dart` silently stops carrying `toJson`. Same
  /// trap as `BackupV2.fromJson`.
  factory ServerShare.fromJson(Map<String, dynamic> json) =>
      _attachLegacySpi(_$ServerShareFromJson(json), json);

  static ServerShare _attachLegacySpi(
    ServerShare share,
    Map<String, dynamic> json,
  ) {
    if (share.version < formatVer &&
        share.nodes.isEmpty &&
        json['spi'] is Map) {
      final legacy = LegacySpiData.fromJson(
        _asStringKeyMap(json['spi'], 'ServerShare.spi'),
      );
      if (legacy.hasLegacyConnectionFields) {
        return share.copyWith(spi: legacy.base, legacySpi: legacy);
      }
    }
    return share;
  }

  /// Bumped when the shape changes in a way an older reader would get wrong.
  ///
  /// v1: single SSH key (`pubKeyId`/`keyId`).
  /// v2: ordered multi-key SSH auth (`keyIds`); still emits v1 when zero or one
  /// key is carried so older builds can import single-key shares.
  /// v3: bundled SSH proxy (`proxy`); still emits v1/v2 when no proxy is
  /// carried so older builds keep importing shares without proxies.
  /// v4: Tailcat SSH transport (`tailcatAddress`/`tailcatDerpMapUrl`); still
  /// emits v1/v2/v3 when no Tailcat route is used.
  /// v5: route-based payload carrying inlined owned `credentials` and `nodes`
  /// (#2107).
  static const formatVer = 5;

  /// Whether a password, token or key goes along by value.
  bool get carriesSecret {
    if (keys.isNotEmpty) return true;
    for (final c in credentials) {
      final secret = switch (c) {
        SshCredential(:final pwd) => pwd,
        MonitorCredential(:final pwd) => pwd,
        ProxyCredential(:final pwd) => pwd,
        CloudflareCredential(:final clientSecret) => clientSecret,
      };
      if (secret != null && secret.isNotEmpty) return true;
    }
    for (final n in nodes) {
      if (n is TailcatNode && n.address.isNotEmpty) return true;
    }
    return [
      legacySpi?.ssh?.pwd,
      legacySpi?.ssh?.tailcatAddress,
      legacySpi?.monitorHttp?.pwd,
      spi.wolCfg?.pwd,
      pve?.pwd,
      pve?.tokenSecret,
      proxy?.pwd,
    ].any((it) => it != null && it.isNotEmpty);
  }

  /// Whether this payload's deadline has passed.
  ///
  /// A payload with no deadline never expires. [now] is injectable so the test
  /// for the boundary does not have to sleep.
  bool isExpired([DateTime? now]) {
    final at = expiresAt;
    if (at == null) return false;
    return (now ?? DateTime.now()).millisecondsSinceEpoch > at;
  }

  /// Refuses a payload this build cannot read correctly or that carries
  /// device-local nodes unsafe to import from another device.
  void validate() {
    if (version > formatVer) throw ServerShareTooNewException(version);
    for (final node in nodes) {
      if (node is CommandNode) {
        throw const ServerShareUnsafeException('commandNode');
      }
      if (node is LocalNode) {
        throw const ServerShareUnsafeException('localNode');
      }
      if (node is TailscaleNode) {
        throw const ServerShareUnsafeException('tailscaleNode');
      }
    }
    final legacy = legacySpi;
    if (legacy != null) {
      if (legacy.local) {
        throw const ServerShareUnsafeException('local');
      }
      final cmd = legacy.ssh?.proxyCommand?.trim();
      if (cmd != null && cmd.isNotEmpty) {
        throw const ServerShareUnsafeException('proxyCommand');
      }
    }
  }
}
