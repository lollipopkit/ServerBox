/// Command rules for `run_command` on the Monitor MCP server, used both in the
/// global MCP policy and on individual API tokens (#1681).
class MonitorMcpCommandPolicy {
  const MonitorMcpCommandPolicy({
    this.mode = modeAllowAll,
    this.allow = const [],
    this.deny = const [],
  });

  static const modeAllowAll = 'allow_all';
  static const modeAllowlist = 'allowlist';

  final String mode;
  final List<String> allow;
  final List<String> deny;

  Map<String, dynamic> toJson() => {
    'mode': mode,
    'allow': allow,
    'deny': deny,
  };

  static MonitorMcpCommandPolicy fromJson(Object? raw) {
    if (raw is! Map) return const MonitorMcpCommandPolicy();
    final mode = raw['mode'];
    final allow = raw['allow'];
    final deny = raw['deny'];
    return MonitorMcpCommandPolicy(
      mode: mode is String ? mode : modeAllowAll,
      allow: allow is List ? allow.whereType<String>().toList() : const [],
      deny: deny is List ? deny.whereType<String>().toList() : const [],
    );
  }
}

/// Global MCP permission ceiling (`GET/PUT /api/v1/api-tokens/policy`).
class MonitorMcpPolicy {
  const MonitorMcpPolicy({
    required this.scopes,
    required this.commands,
    this.configScopes = MonitorApiToken.allScopes,
  });

  final List<String> scopes;
  final MonitorMcpCommandPolicy commands;
  final List<String> configScopes;

  static MonitorMcpPolicy fromJson(Map<String, dynamic> json) {
    final scopes = json['scopes'];
    final configScopes = json['config_scopes'];
    return MonitorMcpPolicy(
      scopes: scopes is List
          ? scopes.whereType<String>().toList()
          : MonitorApiToken.allScopes,
      commands: MonitorMcpCommandPolicy.fromJson(json['commands']),
      configScopes: configScopes is List
          ? configScopes.whereType<String>().toList()
          : MonitorApiToken.allScopes,
    );
  }
}

/// An API token an MCP client signs in to a Monitor with
/// (`GET /api/v1/api-tokens`, #1681). The Monitor keeps only a BLAKE3 digest:
/// only a token just minted carries a secret value, and only once.
class MonitorApiToken {
  const MonitorApiToken({
    required this.id,
    required this.name,
    required this.scopes,
    required this.commands,
    required this.createdAt,
    required this.expiresAt,
    this.expired = false,
    this.lastUsedAt,
    this.lastUsedIp,
  });

  final int id;
  final String name;
  final List<String> scopes;
  final MonitorMcpCommandPolicy commands;
  final String createdAt;
  final String expiresAt;
  final bool expired;
  final String? lastUsedAt;
  final String? lastUsedIp;

  static const scopeRead = 'read';
  static const scopeFsRead = 'fs_read';
  static const scopeFsWrite = 'fs_write';
  static const scopeExec = 'exec';
  static const scopeContainer = 'container';
  static const scopeVirt = 'virt';
  static const scopeStacks = 'stacks';
  static const scopePower = 'power';

  static const allScopes = [
    scopeRead,
    scopeFsRead,
    scopeFsWrite,
    scopeExec,
    scopeContainer,
    scopeVirt,
    scopeStacks,
    scopePower,
  ];

  static MonitorApiToken fromJson(Map<String, dynamic> json) {
    final rawId = json['id'];
    if (rawId is! int) {
      throw FormatException('Invalid MonitorApiToken id: $rawId');
    }
    final name = json['name'];
    final scopes = json['scopes'];
    final createdAt = json['created_at'];
    final expiresAt = json['expires_at'];
    final expired = json['expired'];
    final lastUsedAt = json['last_used_at'];
    final lastUsedIp = json['last_used_ip'];
    return MonitorApiToken(
      id: rawId,
      name: name is String ? name : '',
      scopes: scopes is List ? scopes.whereType<String>().toList() : const [],
      commands: MonitorMcpCommandPolicy.fromJson(json['commands']),
      createdAt: createdAt is String ? createdAt : '',
      expiresAt: expiresAt is String ? expiresAt : '',
      expired: expired is bool && expired,
      lastUsedAt: lastUsedAt is String ? lastUsedAt : null,
      lastUsedIp: lastUsedIp is String ? lastUsedIp : null,
    );
  }

  static List<MonitorApiToken> listFrom(Object? data) {
    if (data is! List) return const [];
    final out = <MonitorApiToken>[];
    for (final row in data) {
      if (row is! Map) continue;
      final normalized = <String, dynamic>{
        for (final entry in row.entries)
          if (entry.key case final String k) k: entry.value,
      };
      if (normalized['id'] is! int) continue;
      out.add(MonitorApiToken.fromJson(normalized));
    }
    return out;
  }
}
