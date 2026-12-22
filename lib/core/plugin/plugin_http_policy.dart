import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

sealed class _AllowRule {
  const _AllowRule();
}

final class _AllowPublic extends _AllowRule {
  const _AllowPublic();
}

final class _AllowLoopback extends _AllowRule {
  const _AllowLoopback();
}

final class _AllowPrivate extends _AllowRule {
  const _AllowPrivate();
}

final class _AllowHost extends _AllowRule {
  final String host;
  final int? port;
  const _AllowHost(this.host, this.port);
}

final class _AllowWildcardDomain extends _AllowRule {
  final String suffix;
  final int? port;
  const _AllowWildcardDomain(this.suffix, this.port);
}

final class _AllowIp extends _AllowRule {
  final InternetAddress ip;
  final int? port;
  const _AllowIp(this.ip, this.port);
}

/// Dart mirror of `crates/sbm_app_runtime/src/net.rs::HttpPolicy`.
///
/// Enforces SSRF IP boundaries and manifest `httpAllow` rules across plugin
/// image loading and Dart-side HTTP helpers. An empty `httpAllow` permits
/// public routable hosts only; a non-empty list acts as an explicit allowlist.
final class PluginHttpPolicy {
  final List<_AllowRule> _rules;
  final bool _hasAllowlist;

  PluginHttpPolicy([List<String> httpAllow = const []])
    : _hasAllowlist = httpAllow.isNotEmpty,
      _rules = [for (final entry in httpAllow) ?_parseRule(entry)];

  /// Deterministic cache-key suffix for [httpAllow] so plugins with different
  /// allowlists never share cached responses (including redirected targets).
  static String cacheFingerprint(List<String> httpAllow) {
    if (httpAllow.isEmpty) return '';
    final normalized = {
      for (final raw in httpAllow)
        if (raw.trim().isNotEmpty) raw.trim().toLowerCase(),
    }.toList()..sort();
    return normalized.isEmpty ? '<invalid>' : normalized.join(',');
  }

  /// Validates URI syntax, scheme, absence of `userInfo`, valid port, and
  /// pre-DNS host / literal-IP rules.
  bool checkUri(Uri uri, {bool httpsOnly = false}) {
    if (httpsOnly) {
      if (uri.scheme != 'https') return false;
    } else if (uri.scheme != 'http' && uri.scheme != 'https') {
      return false;
    }
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
    final port = effectivePort(uri);
    if (port == null) return false;

    final bareHost = _stripBrackets(uri.host);
    final literal = InternetAddress.tryParse(bareHost);
    if (literal != null) {
      return checkResolvedIp(bareHost, port, literal);
    }

    final norm = bareHost.replaceAll(RegExp(r'\.+$'), '').toLowerCase();
    if (norm.isEmpty) return false;
    if (_isLocalhostName(norm) && !_allowsLoopbackTarget(norm, port)) {
      return false;
    }
    if (_hasAllowlist && !_domainCouldMatchRules(norm, port)) {
      return false;
    }
    return true;
  }

  /// Validates a resolved [addr] against the SSRF IP boundary and `httpAllow`.
  ///
  /// Domain and wildcard allowlist entries only admit publicly routable IPs so
  /// DNS rebinding to loopback/private addresses is always blocked unless
  /// `loopback`, `private`, or that literal IP is explicitly allowed.
  bool checkResolvedIp(String host, int port, InternetAddress addr) {
    final canon = _canonicalIp(addr);
    if (isAlwaysBlockedIp(canon)) return false;

    final normHost = _stripBrackets(host)
        .replaceAll(RegExp(r'\.+$'), '')
        .toLowerCase();

    if (_isLoopbackIp(canon)) {
      return _rules.any((r) => r is _AllowLoopback) ||
          _ipExplicitlyMatches(port, canon) ||
          _localhostHostExplicitlyMatches(normHost, port);
    }

    if (_isPrivateIp(canon)) {
      return _rules.any((r) => r is _AllowPrivate) ||
          _ipExplicitlyMatches(port, canon);
    }

    if (!_hasAllowlist) return true;
    return _rules.any((r) => r is _AllowPublic) ||
        _hostExplicitlyMatches(normHost, port, canon);
  }

  bool _allowsLoopbackTarget(String normHost, int port) {
    return _rules.any((r) {
      return switch (r) {
        _AllowLoopback() => true,
        _AllowHost(:final host, port: final rulePort) =>
          host == normHost && (rulePort == null || rulePort == port),
        _AllowIp(:final ip, port: final rulePort) =>
          _isLoopbackIp(ip) &&
          (rulePort == null || rulePort == port) &&
          (_isLocalhostName(normHost) ||
              _sameIp(InternetAddress.tryParse(normHost), ip)),
        _ => false,
      };
    });
  }

  bool _domainCouldMatchRules(String normDomain, int port) {
    return _rules.any((r) {
      return switch (r) {
        _AllowPublic() || _AllowPrivate() || _AllowLoopback() => true,
        _AllowHost(:final host, port: final p) =>
          host == normDomain && (p == null || p == port),
        _AllowWildcardDomain(:final suffix, port: final p) =>
          normDomain.length > suffix.length + 1 &&
          normDomain.endsWith(suffix) &&
          normDomain.codeUnitAt(normDomain.length - suffix.length - 1) ==
              0x2e &&
          (p == null || p == port),
        _AllowIp(port: final p) => p == null || p == port,
      };
    });
  }

  bool _ipExplicitlyMatches(int port, InternetAddress canon) {
    return _rules.any((r) {
      return switch (r) {
        _AllowIp(:final ip, port: final p) =>
          _sameIp(ip, canon) && (port == 0 || p == null || p == port),
        _ => false,
      };
    });
  }

  bool _localhostHostExplicitlyMatches(String normHost, int port) {
    if (!_isLocalhostName(normHost)) return false;
    return _rules.any((r) {
      return switch (r) {
        _AllowHost(:final host, port: final p) =>
          host == normHost && (port == 0 || p == null || p == port),
        _ => false,
      };
    });
  }

  bool _hostExplicitlyMatches(
    String normHost,
    int port,
    InternetAddress canon,
  ) {
    return _rules.any((r) {
      return switch (r) {
        _AllowHost(:final host, port: final p) =>
          host == normHost && (port == 0 || p == null || p == port),
        _AllowWildcardDomain(:final suffix, port: final p) =>
          normHost.length > suffix.length + 1 &&
          normHost.endsWith(suffix) &&
          normHost.codeUnitAt(normHost.length - suffix.length - 1) == 0x2e &&
          (port == 0 || p == null || p == port),
        _AllowIp(:final ip, port: final p) =>
          _sameIp(ip, canon) && (port == 0 || p == null || p == port),
        _ => false,
      };
    });
  }

  /// Creates an [HttpClient] with ambient system proxies disabled and DNS
  /// resolution pinned against [policy] so redirects and DNS rebinding cannot
  /// bypass the SSRF or `httpAllow` boundary.
  ///
  /// Because Dart's `HttpClient` skips its built-in TLS upgrade whenever
  /// `connectionFactory` is set, `https://` requests are explicitly upgraded
  /// via [SecureSocket.secure] using the original hostname for SNI and
  /// certificate verification while keeping the TCP socket pinned to the
  /// validated IP address.
  static HttpClient createPinnedHttpClient(
    PluginHttpPolicy policy, {
    Duration? connectionTimeout,
  }) {
    final client = HttpClient();
    if (connectionTimeout != null) {
      client.connectionTimeout = connectionTimeout;
    }
    client.findProxy = (_) => 'DIRECT';
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      final targetHost = _stripBrackets(uri.host);
      final targetPort = effectivePort(uri);
      if (targetHost.isEmpty || targetPort == null) {
        throw SocketException('Invalid target URI: ${uri.host}');
      }
      final isHttps = uri.scheme == 'https';
      var cancelled = false;
      ConnectionTask<Socket>? activeTcp;

      void cancelAttempt() {
        cancelled = true;
        final t = activeTcp;
        activeTcp = null;
        if (t != null) {
          t.cancel();
          unawaited(t.socket.then((s) => s.destroy(), onError: (_) {}));
        }
      }

      final connectFuture = () async {
        final literal = InternetAddress.tryParse(targetHost);
        final addrs = literal != null
            ? <InternetAddress>[literal]
            : await InternetAddress.lookup(targetHost);
        if (cancelled) {
          throw const SocketException('Connection cancelled');
        }
        if (addrs.isEmpty) {
          throw SocketException('No address resolved for $targetHost');
        }
        for (final addr in addrs) {
          if (!policy.checkResolvedIp(targetHost, targetPort, addr)) {
            throw SocketException(
              'Blocked address ${addr.address} by SSRF/httpAllow policy',
            );
          }
        }
        final perAttemptTimeout =
            connectionTimeout ?? const Duration(seconds: 10);
        final stepTimeout = addrs.length > 1 &&
                perAttemptTimeout > const Duration(seconds: 5)
            ? const Duration(seconds: 5)
            : perAttemptTimeout;
        Object? lastError;
        for (final addr in addrs) {
          if (cancelled) {
            throw const SocketException('Connection cancelled');
          }
          ConnectionTask<Socket>? tcpTask;
          Socket? plain;
          try {
            tcpTask = await Socket.startConnect(addr, targetPort);
            activeTcp = tcpTask;
            if (cancelled) {
              cancelAttempt();
              throw const SocketException('Connection cancelled');
            }
            plain = await tcpTask.socket.timeout(stepTimeout);
            activeTcp = null;
            if (cancelled) {
              plain.destroy();
              throw const SocketException('Connection cancelled');
            }
            if (!isHttps) {
              return plain;
            }
            final secure = await SecureSocket.secure(
              plain,
              host: targetHost,
            ).timeout(stepTimeout);
            if (cancelled) {
              secure.destroy();
              throw const SocketException('Connection cancelled');
            }
            return secure;
          } on HandshakeException {
            plain?.destroy();
            rethrow;
          } on TlsException {
            plain?.destroy();
            rethrow;
          } catch (e) {
            if (identical(activeTcp, tcpTask)) {
              activeTcp = null;
            }
            if (tcpTask != null && plain == null) {
              tcpTask.cancel();
              unawaited(
                tcpTask.socket.then((s) => s.destroy(), onError: (_) {}),
              );
            } else {
              plain?.destroy();
            }
            if (cancelled) {
              throw const SocketException('Connection cancelled');
            }
            lastError = e;
          }
        }
        throw lastError ?? SocketException('Failed to connect to $targetHost');
      }();

      return ConnectionTask.fromSocket<Socket>(connectFuture, cancelAttempt);
    };
    return client;
  }

  static int? effectivePort(Uri uri) {
    if (uri.hasPort) {
      return (uri.port >= 1 && uri.port <= 65535) ? uri.port : null;
    }
    return switch (uri.scheme) {
      'https' => 443,
      'http' => 80,
      _ => null,
    };
  }

  /// Returns true for unconditionally blocked egress IPs (cloud IMDS /
  /// link-local, unspecified, multicast, broadcast, tunnel/transition ranges)
  /// including IPv4-mapped, NAT64 (`64:ff9b::/96`), SIIT (`::ffff:0:0/96`),
  /// and deprecated IPv4-compatible IPv6 addresses.
  static bool isAlwaysBlockedIp(InternetAddress addr) {
    final canon = _canonicalIp(addr);
    final raw = canon.rawAddress;
    if (canon.type == InternetAddressType.IPv4 && raw.length == 4) {
      final a = raw[0];
      final b = raw[1];
      final c = raw[2];
      final d = raw[3];
      if (a == 0) return true; // 0.0.0.0/8
      if (a == 169 && b == 254) return true; // 169.254.0.0/16 IMDS / link-local
      if (a == 100 && b == 100 && c == 100 && d == 200) {
        return true; // Alibaba Cloud IMDS
      }
      if (a == 192 && b == 0 && (c == 0 || c == 2)) return true;
      if (a == 192 && b == 88 && c == 99) return true; // 6to4 relay
      if (a == 198 && (b == 18 || b == 19)) return true;
      if (a == 198 && b == 51 && c == 100) return true;
      if (a == 203 && b == 0 && c == 113) return true;
      if (a >= 224) return true; // multicast + reserved/broadcast
      return false;
    }
    if (canon.type == InternetAddressType.IPv6 && raw.length == 16) {
      final allZero = raw.every((byte) => byte == 0);
      if (allZero) return true; // ::
      if (raw[0] == 0xff) return true; // multicast ff00::/8
      if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0x80) return true; // fe80::/10
      if (raw[0] == 0xfe && (raw[1] & 0xc0) == 0xc0) return true; // fec0::/10
      // 64:ff9b:1::/48 NAT64 local-use
      if (raw[0] == 0x00 &&
          raw[1] == 0x64 &&
          raw[2] == 0xff &&
          raw[3] == 0x9b &&
          raw[4] == 0x00 &&
          raw[5] == 0x01) {
        return true;
      }
      // 2002::/16 6to4
      if (raw[0] == 0x20 && raw[1] == 0x02) return true;
      // 2001:0000::/32 Teredo & 2001:0db8::/32 documentation
      if (raw[0] == 0x20 &&
          raw[1] == 0x01 &&
          ((raw[2] == 0x00 && raw[3] == 0x00) ||
              (raw[2] == 0x0d && raw[3] == 0xb8))) {
        return true;
      }
      // 100::/64 discard
      if (raw[0] == 0x01 &&
          raw[1] == 0x00 &&
          raw[2] == 0 &&
          raw[3] == 0 &&
          raw[4] == 0 &&
          raw[5] == 0 &&
          raw[6] == 0 &&
          raw[7] == 0) {
        return true;
      }
      // AWS EC2 IPv6 IMDS fd00:ec2::254
      if (raw[0] == 0xfd &&
          raw[1] == 0x00 &&
          raw[2] == 0x0e &&
          raw[3] == 0xc2 &&
          raw[4] == 0 &&
          raw[5] == 0 &&
          raw[6] == 0 &&
          raw[7] == 0 &&
          raw[8] == 0 &&
          raw[9] == 0 &&
          raw[10] == 0 &&
          raw[11] == 0 &&
          raw[12] == 0 &&
          raw[13] == 0 &&
          raw[14] == 0x02 &&
          raw[15] == 0x54) {
        return true;
      }
      return false;
    }
    return true;
  }

  static InternetAddress _canonicalIp(InternetAddress addr) {
    final raw = addr.rawAddress;
    if (addr.type != InternetAddressType.IPv6 || raw.length != 16) return addr;
    final isV4Mapped =
        raw[0] == 0 &&
        raw[1] == 0 &&
        raw[2] == 0 &&
        raw[3] == 0 &&
        raw[4] == 0 &&
        raw[5] == 0 &&
        raw[6] == 0 &&
        raw[7] == 0 &&
        raw[8] == 0 &&
        raw[9] == 0 &&
        raw[10] == 0xff &&
        raw[11] == 0xff;
    final isNat64WellKnown =
        raw[0] == 0x00 &&
        raw[1] == 0x64 &&
        raw[2] == 0xff &&
        raw[3] == 0x9b &&
        raw[4] == 0 &&
        raw[5] == 0 &&
        raw[6] == 0 &&
        raw[7] == 0 &&
        raw[8] == 0 &&
        raw[9] == 0 &&
        raw[10] == 0 &&
        raw[11] == 0;
    final isSiit =
        raw[0] == 0 &&
        raw[1] == 0 &&
        raw[2] == 0 &&
        raw[3] == 0 &&
        raw[4] == 0 &&
        raw[5] == 0 &&
        raw[6] == 0 &&
        raw[7] == 0 &&
        raw[8] == 0xff &&
        raw[9] == 0xff &&
        raw[10] == 0 &&
        raw[11] == 0;
    final allZero = raw.every((byte) => byte == 0);
    final isLoopbackV6 =
        raw.sublist(0, 15).every((byte) => byte == 0) && raw[15] == 1;
    final isV4Compat =
        !allZero &&
        !isLoopbackV6 &&
        raw.sublist(0, 12).every((byte) => byte == 0);
    if (isV4Mapped || isNat64WellKnown || isSiit || isV4Compat) {
      return InternetAddress.fromRawAddress(
        Uint8List.sublistView(raw, 12, 16),
      );
    }
    return addr;
  }

  static bool _isLoopbackIp(InternetAddress addr) {
    final canon = _canonicalIp(addr);
    final raw = canon.rawAddress;
    if (canon.type == InternetAddressType.IPv4 && raw.length == 4) {
      return raw[0] == 127;
    }
    if (canon.type == InternetAddressType.IPv6 && raw.length == 16) {
      return raw.sublist(0, 15).every((b) => b == 0) && raw[15] == 1;
    }
    return false;
  }

  static bool _isPrivateIp(InternetAddress addr) {
    final canon = _canonicalIp(addr);
    if (isAlwaysBlockedIp(canon)) return false;
    final raw = canon.rawAddress;
    if (canon.type == InternetAddressType.IPv4 && raw.length == 4) {
      final a = raw[0];
      final b = raw[1];
      return a == 10 ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 168) ||
          (a == 100 && b >= 64 && b <= 127); // CGNAT (excluding Alibaba IMDS)
    }
    if (canon.type == InternetAddressType.IPv6 && raw.length == 16) {
      return (raw[0] & 0xfe) == 0xfc; // fc00::/7 ULA (excluding AWS IMDS)
    }
    return false;
  }

  static bool _isLocalhostName(String normHost) =>
      normHost == 'localhost' || normHost.endsWith('.localhost');

  static String _stripBrackets(String host) {
    if (host.startsWith('[') && host.endsWith(']') && host.length > 2) {
      return host.substring(1, host.length - 1);
    }
    return host;
  }

  static bool _sameIp(InternetAddress? a, InternetAddress? b) {
    if (a == null || b == null) return false;
    final ca = _canonicalIp(a).rawAddress;
    final cb = _canonicalIp(b).rawAddress;
    if (ca.length != cb.length) return false;
    for (var i = 0; i < ca.length; i++) {
      if (ca[i] != cb[i]) return false;
    }
    return true;
  }

  static _AllowRule? _parseRule(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.length > 255 ||
        trimmed.codeUnits.any((c) => c <= 0x20 || c >= 0x7f) ||
        trimmed.contains('://') ||
        trimmed.contains('/') ||
        trimmed.contains('?') ||
        trimmed.contains('#') ||
        trimmed.contains('@')) {
      return null;
    }
    final lower = trimmed.toLowerCase();
    switch (lower) {
      case 'public':
        return const _AllowPublic();
      case 'loopback':
        return const _AllowLoopback();
      case 'private':
        return const _AllowPrivate();
    }

    String hostPart;
    int? port;
    if (lower.startsWith('[')) {
      final close = lower.indexOf(']');
      if (close <= 1) return null;
      hostPart = lower.substring(1, close);
      final rest = lower.substring(close + 1);
      if (rest.isNotEmpty) {
        if (!rest.startsWith(':')) return null;
        port = _parsePort(rest.substring(1));
        if (port == null) return null;
      }
      final ip = InternetAddress.tryParse(hostPart);
      if (ip == null || ip.type != InternetAddressType.IPv6) return null;
      final canon = _canonicalIp(ip);
      if (isAlwaysBlockedIp(canon)) return null;
      return _AllowIp(canon, port);
    }

    final colon = lower.lastIndexOf(':');
    if (colon != -1 && !lower.substring(0, colon).contains(':')) {
      hostPart = lower.substring(0, colon);
      port = _parsePort(lower.substring(colon + 1));
      if (port == null) return null;
    } else {
      hostPart = lower;
    }

    final literalIp = InternetAddress.tryParse(hostPart);
    if (literalIp != null) {
      final canon = _canonicalIp(literalIp);
      if (isAlwaysBlockedIp(canon)) return null;
      return _AllowIp(canon, port);
    }

    if (hostPart.startsWith('*.')) {
      final suffix = hostPart.substring(2).replaceAll(RegExp(r'\.+$'), '');
      if (!_isValidDomain(suffix) || !suffix.contains('.')) return null;
      return _AllowWildcardDomain(suffix, port);
    }

    final normHost = hostPart.replaceAll(RegExp(r'\.+$'), '');
    if (!_isValidDomain(normHost)) return null;
    return _AllowHost(normHost, port);
  }

  static int? _parsePort(String raw) {
    final p = int.tryParse(raw);
    if (p == null || p < 1 || p > 65535) return null;
    return p;
  }

  static bool _isValidDomain(String domain) {
    if (domain.isEmpty || domain.length > 253) return false;
    final labels = domain.split('.');
    for (final label in labels) {
      if (label.isEmpty ||
          label.length > 63 ||
          label.startsWith('-') ||
          label.endsWith('-')) {
        return false;
      }
      for (final c in label.codeUnits) {
        final ok =
            (c >= 0x61 && c <= 0x7a) ||
            (c >= 0x30 && c <= 0x39) ||
            c == 0x2d;
        if (!ok) return false;
      }
    }
    return true;
  }
}
