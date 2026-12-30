import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:server_box/core/plugin/plugin_http_fetch.dart';
import 'package:server_box/core/utils/blake3.dart';
import 'package:server_box/data/res/build_data.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Typed failures produced while fetching, parsing, or verifying a plugin
/// catalog or archive download.
sealed class PluginCatalogException implements Exception {
  const PluginCatalogException();
}

/// The catalog index payload was missing, malformed, or contained no valid entries.
final class PluginCatalogInvalidException extends PluginCatalogException {
  final String detail;

  const PluginCatalogInvalidException(this.detail);

  @override
  String toString() => detail;
}

/// Downloaded archive bytes did not match the catalog entry's integrity digest.
final class PluginCatalogDigestMismatchException
    extends PluginCatalogException {
  final String pluginId;
  final String algorithm;
  final String expected;
  final String actual;

  const PluginCatalogDigestMismatchException({
    required this.pluginId,
    required this.algorithm,
    required this.expected,
    required this.actual,
  });

  @override
  String toString() =>
      '$algorithm mismatch for $pluginId: expected $expected, got $actual';
}

/// A host's release as `minHostVersion` and `maxHostVersion` name it:
/// `major.minor.patch` in plain numbers and nothing else, as Rust reads it
/// (`sbm_app_runtime::package::HostVersion`).
final class PluginHostVersion implements Comparable<PluginHostVersion> {
  static final _exact = RegExp(r'^([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})$');

  final int major;
  final int minor;
  final int patch;

  const PluginHostVersion(this.major, this.minor, this.patch);

  static PluginHostVersion? tryParse(String text) {
    final match = _exact.firstMatch(text);
    if (match == null) return null;
    return PluginHostVersion(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
    );
  }

  @override
  int compareTo(PluginHostVersion other) {
    for (final (a, b) in [
      (major, other.major),
      (minor, other.minor),
      (patch, other.patch),
    ]) {
      if (a != b) return a.compareTo(b);
    }
    return 0;
  }
}

/// Single plugin entry offered by a static `.fsba` catalog JSON index.
final class PluginCatalogEntry {
  /// Matches `sbm_app_runtime::package::Manifest::validate` (`publisher.name`).
  static final _idPattern = RegExp(
    r'^[a-z][a-z0-9_]{1,23}\.[a-z][a-z0-9_]{0,23}$',
  );
  static final _hex64Pattern = RegExp(r'^[0-9a-fA-F]{64}$');
  static const _knownHosts = <String>{'app', 'monitor'};

  final String id;
  final String version;
  final String title;
  final String? description;
  final String downloadUrl;
  final String? blake3;
  // TODO(#2369): remove legacy sha256 once older App/Monitor releases are retired.
  final String? sha256;
  final String? signedBy;
  final String glyph;
  final String tone;
  final String? iconUrl;
  final String? iconBlake3;
  // TODO(#2369): remove legacy iconSha256 once older App/Monitor releases are retired.
  final String? iconSha256;
  final List<String> os;
  final List<String> hosts;
  final String kind;
  final int? size;
  final List<String> permissions;

  /// The oldest and newest ServerBox it runs on, both included.
  final PluginHostVersion? minAppVersion;
  final PluginHostVersion? maxAppVersion;
  final String sourceUrl;
  final bool isOfficial;

  const PluginCatalogEntry({
    required this.id,
    required this.version,
    required this.title,
    required this.downloadUrl,
    this.description,
    this.blake3,
    this.sha256,
    this.signedBy,
    this.glyph = 'extension',
    this.tone = 'sky',
    this.iconUrl,
    this.iconBlake3,
    this.iconSha256,
    this.os = const [],
    this.hosts = const [],
    this.kind = 'wasm',
    this.size,
    this.permissions = const [],
    this.minAppVersion,
    this.maxAppVersion,
    this.sourceUrl = '',
    this.isOfficial = false,
  });

  bool get hasIntegrityDigest =>
      (blake3?.trim().isNotEmpty ?? false) ||
      (sha256?.trim().isNotEmpty ?? false);

  /// Display host for attribution (e.g. `example.com`).
  String get sourceHost => Uri.tryParse(sourceUrl)?.host ?? sourceUrl;

  bool supportsHost(String host) {
    if (hosts.isNotEmpty) return hosts.contains(host);
    return switch (host) {
      'monitor' => true,
      'app' => kind == 'wasm',
      _ => false,
    };
  }

  /// Whether ServerBox [version] is within what the package runs on. The
  /// package's own manifest is what decides once it is downloaded.
  bool runsOnApp([String version = PluginCatalog.hostVersion]) {
    final host = PluginHostVersion.tryParse(version);
    if (host == null) return false;
    final (min, max) = (minAppVersion, maxAppVersion);
    return (min == null || host.compareTo(min) >= 0) &&
        (max == null || host.compareTo(max) <= 0);
  }

  /// Whether it is a later version than [installed] that runs on this app.
  bool updates(
    String installed, {
    String appVersion = PluginCatalog.hostVersion,
  }) =>
      PluginCatalog.isUpdateAvailable(version, installed) &&
      runsOnApp(appVersion);

  bool get hasTrustedFirstPartyClaim =>
      signedBy != null && PluginCatalog.trustedFirstPartyKeys.contains(signedBy);

  /// Parses an entry from a static catalog JSON index, rejecting invalid IDs,
  /// malformed SHA-256 digests, and HTTPS->HTTP download URL downgrades.
  static PluginCatalogEntry? tryParse(
    Map<String, Object?> raw,
    Uri baseUri, {
    String locale = 'en',
    String? sourceUrl,
    bool isOfficial = false,
    bool allowFirstPartyIds = false,
  }) {
    final id = raw['id'];
    final version = raw['version'];
    if (id is! String || !_idPattern.hasMatch(id)) return null;
    if (!isOfficial && !allowFirstPartyIds && id.startsWith('serverbox.')) {
      return null;
    }
    if (version is! String || version.trim().isEmpty) return null;

    final rawBlake3 = raw['blake3'];
    String? normalizedBlake3;
    if (rawBlake3 != null) {
      if (rawBlake3 is! String || !_hex64Pattern.hasMatch(rawBlake3.trim())) {
        return null;
      }
      normalizedBlake3 = rawBlake3.trim().toLowerCase();
    }

    final rawSha = raw['sha256'];
    String? normalizedSha;
    if (rawSha != null) {
      if (rawSha is! String || !_hex64Pattern.hasMatch(rawSha.trim())) {
        return null;
      }
      normalizedSha = rawSha.trim().toLowerCase();
    }

    final manifest = raw['manifest'] is Map
        ? (raw['manifest'] as Map).cast<String, Object?>()
        : const <String, Object?>{};

    final title =
        _localized(raw['title'], locale) ??
        _localized(manifest['title'], locale) ??
        id;
    final description =
        _localized(raw['description'], locale) ??
        _localized(manifest['description'], locale);

    final rawUrl = raw['url'] ?? raw['downloadUrl'];
    final Uri resolvedUrl;
    try {
      resolvedUrl = rawUrl is String && rawUrl.trim().isNotEmpty
          ? baseUri.resolve(rawUrl.trim())
          : baseUri.resolve('$id.fsba');
    } on FormatException {
      return null;
    }
    if ((resolvedUrl.scheme != 'http' && resolvedUrl.scheme != 'https') ||
        resolvedUrl.host.isEmpty ||
        resolvedUrl.userInfo.isNotEmpty) {
      return null;
    }
    if (baseUri.scheme == 'https' && resolvedUrl.scheme != 'https') {
      return null;
    }

    final rawPerms = raw['permissions'] ?? manifest['permissions'];
    final perms = rawPerms is List
        ? [for (final p in rawPerms) if (p is String) p]
        : const <String>[];

    final rawSigner = raw['signedBy'] ?? raw['signed_by'];
    final signedBy = rawSigner is String && rawSigner.trim().isNotEmpty
        ? rawSigner.trim()
        : null;

    final rawGlyph = raw['glyph'] ?? manifest['glyph'];
    final glyph = rawGlyph is String && rawGlyph.trim().isNotEmpty
        ? rawGlyph.trim()
        : 'extension';

    final rawTone = raw['tone'] ?? manifest['tone'];
    final tone = rawTone is String && rawTone.trim().isNotEmpty
        ? rawTone.trim()
        : 'sky';

    String? iconUrl;
    final rawIconUrl = raw['iconUrl'];
    if (rawIconUrl is String && rawIconUrl.trim().isNotEmpty) {
      try {
        final resolvedIcon = baseUri.resolve(rawIconUrl.trim());
        if (resolvedIcon.scheme == 'https' &&
            resolvedIcon.host.isNotEmpty &&
            resolvedIcon.userInfo.isEmpty) {
          iconUrl = resolvedIcon.toString();
        }
      } on FormatException {
        iconUrl = null;
      }
    }
    String? iconBlake3;
    final rawIconBlake3 = raw['iconBlake3'];
    if (rawIconBlake3 is String && _hex64Pattern.hasMatch(rawIconBlake3.trim())) {
      iconBlake3 = rawIconBlake3.trim().toLowerCase();
    }
    String? iconSha256;
    final rawIconSha = raw['iconSha256'];
    if (rawIconSha is String && _hex64Pattern.hasMatch(rawIconSha.trim())) {
      iconSha256 = rawIconSha.trim().toLowerCase();
    }

    final rawOs = raw['os'] ?? manifest['os'];
    final os = rawOs is List
        ? [for (final o in rawOs) if (o is String && o.isNotEmpty) o]
        : const <String>[];

    final rawKind = raw['kind'] ?? manifest['kind'];
    final kind = rawKind is String && rawKind.trim().isNotEmpty
        ? rawKind.trim()
        : 'wasm';

    final rawHosts = raw['hosts'] ?? manifest['hosts'];
    final hosts = <String>[];
    if (rawHosts != null) {
      if (rawHosts is! List) return null;
      final seenHosts = <String>{};
      for (final h in rawHosts) {
        if (h is! String || !_knownHosts.contains(h) || !seenHosts.add(h)) {
          return null;
        }
        hosts.add(h);
      }
    }

    // As `validate_host_versions` does: an entry whose range is not one is
    // refused, rather than offered as running anywhere.
    Map<String, PluginHostVersion>? hostVersions(String field) {
      final versions = raw[field] ?? manifest[field];
      if (versions == null) return const {};
      if (versions is! Map) return null;
      final out = <String, PluginHostVersion>{};
      for (final MapEntry(key: host, :value) in versions.entries) {
        final version = value is String
            ? PluginHostVersion.tryParse(value)
            : null;
        if (host is! String || !_knownHosts.contains(host) || version == null) {
          return null;
        }
        out[host] = version;
      }
      return out;
    }

    final minHost = hostVersions('minHostVersion');
    final maxHost = hostVersions('maxHostVersion');
    if (minHost == null || maxHost == null) return null;
    for (final MapEntry(key: host, value: min) in minHost.entries) {
      if (maxHost[host] case final max? when min.compareTo(max) > 0) {
        return null;
      }
    }

    final rawSize = raw['size'];
    final size = rawSize is int && rawSize > 0 ? rawSize : null;

    return PluginCatalogEntry(
      id: id,
      version: version.trim(),
      title: title,
      description: description,
      downloadUrl: resolvedUrl.toString(),
      blake3: normalizedBlake3,
      sha256: normalizedSha,
      signedBy: signedBy,
      glyph: glyph,
      tone: tone,
      iconUrl: iconUrl,
      iconBlake3: iconBlake3,
      iconSha256: iconSha256,
      os: os,
      hosts: hosts,
      kind: kind,
      size: size,
      permissions: perms,
      minAppVersion: minHost['app'],
      maxAppVersion: maxHost['app'],
      sourceUrl: sourceUrl ?? baseUri.toString(),
      isOfficial: isOfficial,
    );
  }

  static String? _localized(Object? field, String locale) {
    if (field is String && field.isNotEmpty) return field;
    if (field is Map) {
      final norm = locale.trim().replaceAll('_', '-').toLowerCase();
      if (norm.isNotEmpty) {
        for (final entry in field.entries) {
          final k = entry.key;
          final v = entry.value;
          if (k is String &&
              v is String &&
              v.isNotEmpty &&
              k.replaceAll('_', '-').toLowerCase() == norm) {
            return v;
          }
        }
        if (norm == 'zh-hk' || norm == 'zh-mo' || norm.startsWith('zh-hant')) {
          for (final entry in field.entries) {
            final k = entry.key;
            final v = entry.value;
            if (k is String &&
                v is String &&
                v.isNotEmpty &&
                k.replaceAll('_', '-').toLowerCase() == 'zh-tw') {
              return v;
            }
          }
        }
        if (norm == 'zh' ||
            norm == 'zh-cn' ||
            norm == 'zh-sg' ||
            norm == 'zh-my' ||
            norm.startsWith('zh-hans')) {
          for (final target in const ['zh', 'zh-cn']) {
            for (final entry in field.entries) {
              final k = entry.key;
              final v = entry.value;
              if (k is String &&
                  v is String &&
                  v.isNotEmpty &&
                  k.replaceAll('_', '-').toLowerCase() == target) {
                return v;
              }
            }
          }
        }
        final lang = norm.split('-').first;
        for (final entry in field.entries) {
          final k = entry.key;
          final v = entry.value;
          if (k is String &&
              v is String &&
              v.isNotEmpty &&
              k.toLowerCase() == lang) {
            return v;
          }
        }
      }
      final en = field['en'];
      if (en is String && en.isNotEmpty) return en;
      for (final v in field.values) {
        if (v is String && v.isNotEmpty) return v;
      }
    }
    return null;
  }
}

final class _Semver implements Comparable<_Semver> {
  static final _digits = RegExp(r'^[0-9]+$');

  final List<int> core;
  final List<({int? number, String raw})> prerelease;

  const _Semver(this.core, this.prerelease);

  static _Semver? tryParse(String raw) {
    final trimmed = raw.trim().replaceFirst(RegExp(r'^[vV]'), '');
    if (trimmed.isEmpty) return null;
    // Strip optional +build metadata per SemVer 2.0.0.
    final withoutBuild = trimmed.split('+').first;
    final dashIdx = withoutBuild.indexOf('-');
    final coreStr = dashIdx == -1
        ? withoutBuild
        : withoutBuild.substring(0, dashIdx);
    final preStr = dashIdx == -1 ? '' : withoutBuild.substring(dashIdx + 1);

    final parts = coreStr.split('.');
    if (parts.isEmpty || parts.length > 3) return null;
    final nums = <int>[0, 0, 0];
    for (var i = 0; i < parts.length; i++) {
      final parsed = _parseNumericPart(parts[i]);
      if (parsed == null) return null;
      nums[i] = parsed;
    }
    final rawPre = preStr.isEmpty ? const <String>[] : preStr.split('.');
    final pre = <({int? number, String raw})>[];
    for (final p in rawPre) {
      if (p.isEmpty) return null;
      if (_digits.hasMatch(p)) {
        final parsed = _parseNumericPart(p);
        if (parsed == null) return null;
        pre.add((number: parsed, raw: p));
      } else {
        pre.add((number: null, raw: p));
      }
    }
    return _Semver(nums, pre);
  }

  static int? _parseNumericPart(String raw) {
    if (!_digits.hasMatch(raw)) return null;
    // SemVer 2.0.0 forbids leading zeros in numeric identifiers.
    if (raw.length > 1 && raw.startsWith('0')) return null;
    return int.tryParse(raw);
  }

  @override
  int compareTo(_Semver other) {
    for (var i = 0; i < 3; i++) {
      if (core[i] != other.core[i]) return core[i].compareTo(other.core[i]);
    }
    if (prerelease.isEmpty && other.prerelease.isEmpty) return 0;
    if (prerelease.isEmpty) return 1; // release > pre-release
    if (other.prerelease.isEmpty) return -1;
    final len = prerelease.length < other.prerelease.length
        ? prerelease.length
        : other.prerelease.length;
    for (var i = 0; i < len; i++) {
      final a = prerelease[i];
      final b = other.prerelease[i];
      if (a.raw == b.raw) continue;
      final aNum = a.number;
      final bNum = b.number;
      if (aNum != null && bNum != null) return aNum.compareTo(bNum);
      if ((aNum != null) != (bNum != null)) {
        return aNum != null ? -1 : 1; // numeric < non-numeric
      }
      return a.raw.compareTo(b.raw);
    }
    return prerelease.length.compareTo(other.prerelease.length);
  }
}

/// Aggregated result of fetching the official catalog mirrors alongside any
/// user-configured third-party catalog sources.
final class PluginCatalogFetchResult {
  final List<PluginCatalogEntry> entries;
  final String activeOfficialUrl;
  final Map<String, String> sourceErrors;

  const PluginCatalogFetchResult({
    required this.entries,
    required this.activeOfficialUrl,
    this.sourceErrors = const {},
  });
}

/// Parses static `.fsba` catalog JSON indices, verifies downloaded packages
/// against declared digests, and compares SemVer 2.0.0 versions for updates.
final class PluginCatalog {
  static const maxCatalogBytes = 2 * 1024 * 1024;
  static const maxEntries = 200;
  static const maxCustomSources = 20;

  /// First-party ML-DSA-87 (FIPS 204) key IDs trusted for official catalog
  /// entries (must stay aligned with `crates/sbm_app_runtime/src/sign.rs`).
  static const trustedFirstPartyKeys = <String>{
    'serverbox-plugin-mldsa87-2026',
  };

  /// Retired first-party signing key IDs kept solely so pre-#2259 installations
  /// can migrate one-way to [trustedFirstPartyKeys] (must stay aligned with
  /// `RETIRED_FIRST_PARTY_KEY_IDS` in `crates/sbm_app_runtime/src/sign.rs`).
  ///
  /// TODO(#2371): remove once pre-#2259 installations have migrated to ML-DSA-87.
  static const retiredFirstPartyKeys = <String>{
    'serverbox-2026',
  };

  /// Whether [signer] was issued as a first-party key (active or retired),
  /// for reading already-installed plugin records prior to migration.
  static bool isInstalledFirstPartyKey(String? signer) =>
      signer != null &&
      (trustedFirstPartyKeys.contains(signer) ||
          retiredFirstPartyKeys.contains(signer));

  /// Whether [replacementSigner] may replace an installed package signed by
  /// [installedSigner] (mirrors `sbm_app_runtime::sign::replaces`).
  static bool canReplaceSigner(
    String? installedSigner,
    String? replacementSigner,
  ) {
    if (replacementSigner != null &&
        retiredFirstPartyKeys.contains(replacementSigner)) {
      return false;
    }
    if (installedSigner == null) return true;
    if (replacementSigner == installedSigner) return true;
    return isInstalledFirstPartyKey(installedSigner) &&
        replacementSigner != null &&
        trustedFirstPartyKeys.contains(replacementSigner);
  }

  /// Whether replacing [installedSigner] with [replacementSigner] is a one-way
  /// trust upgrade (unsigned -> signed, or retired first-party -> active first-party).
  static bool isTrustUpgrade(
    String? installedSigner,
    String? replacementSigner,
  ) {
    if (replacementSigner == null) return false;
    if (installedSigner == null) return true;
    return retiredFirstPartyKeys.contains(installedSigner) &&
        trustedFirstPartyKeys.contains(replacementSigner);
  }

  /// Chooses the base URI for resolving relative `.fsba` links in a catalog
  /// index. Same-origin redirects (e.g. canonical directory or HTTP->HTTPS)
  /// advance the base URI, while cross-origin redirects to signed object
  /// storage (e.g. GitHub Releases -> `release-assets.githubusercontent.com`)
  /// keep [initialUri] so relative filenames resolve back through the release
  /// endpoint instead of dropping SAS query parameters.
  static Uri resolveBaseUri(Uri initialUri, Uri finalUri) {
    final initScheme = initialUri.scheme.toLowerCase();
    final finalScheme = finalUri.scheme.toLowerCase();
    final isHttpToHttps = initScheme == 'http' && finalScheme == 'https';
    final schemeOk = finalScheme == initScheme || isHttpToHttps;
    final portOk =
        finalUri.port == initialUri.port ||
        (isHttpToHttps && initialUri.port == 80 && finalUri.port == 443);
    final sameHost =
        finalUri.host.toLowerCase() == initialUri.host.toLowerCase() && portOk;
    if (sameHost && schemeOk && !finalUri.hasQuery) {
      return finalUri;
    }
    return initialUri;
  }

  /// Downloads and parses a remote catalog index using [PluginDownloadClient]'s
  /// bounded streaming HTTP client.
  ///
  /// When [isOfficial] is true, [onRevocations] is required so official
  /// revocation lists can never be silently ignored.
  static Future<List<PluginCatalogEntry>> fetch(
    PluginDownloadClient fetcher,
    String catalogUrl, {
    String locale = 'en',
    bool requireOfficialSignature = false,
    bool isOfficial = false,
    Duration timeout = const Duration(seconds: 30),
    Future<void> Function(String revocationsJson)? onRevocations,
  }) async {
    if (isOfficial && onRevocations == null) {
      throw ArgumentError.notNull('onRevocations');
    }
    final initialUri = Uri.parse(catalogUrl.trim());
    final res = await fetcher.downloadBoundedWithUri(
      catalogUrl,
      maxBytes: maxCatalogBytes,
      timeout: timeout,
    );
    final baseUri = resolveBaseUri(initialUri, res.finalUri);
    if (isOfficial) {
      if (revocationsIn(res.bytes) case final raw?) {
        await onRevocations!(raw);
      }
    }
    return parseBytes(
      res.bytes,
      baseUri,
      locale: locale,
      requireOfficialSignature: requireOfficialSignature,
      sourceUrl: catalogUrl.trim(),
      isOfficial: isOfficial,
    );
  }

  /// Tries each catalog URL in order (e.g. primary CDN then GitHub Release
  /// fallback) and returns the first set of entries that parses cleanly.
  static Future<({String sourceUrl, List<PluginCatalogEntry> entries})>
  fetchWithFallback(
    PluginDownloadClient fetcher,
    List<String> catalogUrls, {
    String locale = 'en',
    bool requireOfficialSignature = false,
    bool isOfficial = false,
    Future<void> Function(String revocationsJson)? onRevocations,
  }) async {
    if (isOfficial && onRevocations == null) {
      throw ArgumentError.notNull('onRevocations');
    }
    if (catalogUrls.isEmpty) {
      throw const PluginCatalogInvalidException('No catalog URLs provided');
    }
    final perMirrorTimeout = catalogUrls.length > 1
        ? const Duration(seconds: 12)
        : const Duration(seconds: 30);
    Object? lastError;
    StackTrace? lastTrace;
    for (final url in catalogUrls) {
      try {
        final entries = await fetch(
          fetcher,
          url,
          locale: locale,
          requireOfficialSignature: requireOfficialSignature,
          isOfficial: isOfficial,
          timeout: perMirrorTimeout,
          onRevocations: onRevocations,
        );
        return (sourceUrl: url, entries: entries);
      } catch (e, st) {
        lastError = e;
        lastTrace = st;
      }
    }
    Error.throwWithStackTrace(lastError!, lastTrace!);
  }

  /// Fetches the official catalog mirror chain and all configured third-party
  /// sources independently. Official entries take precedence so third-party
  /// sources can never shadow official IDs, and one failing source never blocks
  /// the others.
  static Future<PluginCatalogFetchResult> fetchAll(
    PluginDownloadClient fetcher, {
    required List<String> officialUrls,
    List<String> customUrls = const [],
    String locale = 'en',
    Future<void> Function(String revocationsJson)? onRevocations,
  }) async {
    if (officialUrls.isNotEmpty && onRevocations == null) {
      throw ArgumentError.notNull('onRevocations');
    }
    final errors = <String, String>{};
    final officialKey = officialUrls.isNotEmpty ? officialUrls.first : '';
    var activeOfficialUrl = officialKey;
    List<PluginCatalogEntry> officialEntries = const [];

    final officialFuture = officialUrls.isEmpty
        ? Future<void>.value()
        : fetchWithFallback(
            fetcher,
            officialUrls,
            locale: locale,
            requireOfficialSignature: true,
            isOfficial: true,
            onRevocations: onRevocations,
          ).then<void>(
            (res) {
              activeOfficialUrl = res.sourceUrl;
              officialEntries = res.entries;
            },
            onError: (Object e) {
              errors[officialKey] = e.toString();
            },
          );

    final customResults = List<List<PluginCatalogEntry>?>.filled(
      customUrls.length,
      null,
    );
    final customFutures = [
      for (var i = 0; i < customUrls.length; i++)
        fetch(
          fetcher,
          customUrls[i],
          locale: locale,
          requireOfficialSignature: false,
          isOfficial: false,
          timeout: const Duration(seconds: 12),
        ).then<void>(
          (entries) => customResults[i] = entries,
          onError: (Object e) => errors[customUrls[i]] = e.toString(),
        ),
    ];

    await Future.wait([officialFuture, ...customFutures]);

    final merged = <PluginCatalogEntry>[];
    final seen = <String>{};
    for (final e in officialEntries) {
      if (seen.add(e.id)) merged.add(e);
    }
    for (final list in customResults) {
      if (list == null) continue;
      for (final e in list) {
        if (seen.add(e.id)) merged.add(e);
      }
    }
    return PluginCatalogFetchResult(
      entries: merged,
      activeOfficialUrl: activeOfficialUrl,
      sourceErrors: errors,
    );
  }

  /// Downloads [entry.downloadUrl] and verifies its BLAKE3 (and legacy SHA-256)
  /// digest when declared in the catalog entry.
  static Future<Uint8List> downloadAndVerify(
    PluginDownloadClient fetcher,
    PluginCatalogEntry entry,
  ) async {
    final bytes = await fetcher.downloadFsba(entry.downloadUrl);
    final expectedBlake3 = entry.blake3?.trim().toLowerCase();
    if (expectedBlake3 != null && expectedBlake3.isNotEmpty) {
      final actual = blake3HexDart(bytes).toLowerCase();
      if (actual != expectedBlake3) {
        throw PluginCatalogDigestMismatchException(
          pluginId: entry.id,
          algorithm: 'BLAKE3',
          expected: expectedBlake3,
          actual: actual,
        );
      }
    }
    // TODO(#2369): remove legacy sha256 verification once older catalogs drop sha256.
    final expectedSha = entry.sha256?.trim().toLowerCase();
    if (expectedSha != null && expectedSha.isNotEmpty) {
      final actual = crypto.sha256.convert(bytes).toString().toLowerCase();
      if (actual != expectedSha) {
        throw PluginCatalogDigestMismatchException(
          pluginId: entry.id,
          algorithm: 'SHA-256',
          expected: expectedSha,
          actual: actual,
        );
      }
    }
    return bytes;
  }

  /// The `revocations` of a catalog, as the JSON Rust reads
  /// (`sbm_app_runtime::revocation`).
  static String? revocationsIn(List<int> bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      final revocations = decoded is Map ? decoded['revocations'] : null;
      return revocations is Map ? jsonEncode(revocations) : null;
    } on FormatException {
      return null;
    }
  }

  /// The plugins of a catalog index that this app ([appVersion]) can run.
  static List<PluginCatalogEntry> parseBytes(
    List<int> bytes,
    Uri baseUri, {
    String appVersion = hostVersion,
    String locale = 'en',
    bool requireOfficialSignature = false,
    String? sourceUrl,
    bool isOfficial = false,
  }) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException catch (e) {
      throw PluginCatalogInvalidException(e.message);
    }
    final rawList = switch (decoded) {
      {'apps': final List<Object?> items} => items,
      {'plugins': final List<Object?> items} => items,
      final List<Object?> items => items,
      _ => throw const PluginCatalogInvalidException(
        'Invalid catalog JSON shape',
      ),
    };
    final out = <PluginCatalogEntry>[];
    final seen = <String>{};
    var validSeen = 0;
    for (final item in rawList) {
      if (out.length >= maxEntries) break;
      if (item is! Map) continue;
      final entry = PluginCatalogEntry.tryParse(
        item.cast<String, Object?>(),
        baseUri,
        locale: locale,
        sourceUrl: sourceUrl,
        isOfficial: isOfficial,
        allowFirstPartyIds: isOfficial || requireOfficialSignature,
      );
      if (entry == null) continue;
      if (requireOfficialSignature &&
          (!entry.hasIntegrityDigest || !entry.hasTrustedFirstPartyClaim)) {
        continue;
      }
      validSeen += 1;
      if (!entry.supportsHost('app') || !entry.runsOnApp(appVersion)) continue;
      if (seen.add(entry.id)) {
        out.add(entry);
      }
    }
    if (rawList.isNotEmpty && validSeen == 0) {
      throw const PluginCatalogInvalidException(
        'Catalog contains no valid plugin entries',
      );
    }
    return out;
  }

  /// Returns `true` when [remote] is strictly newer than [installed] under
  /// SemVer 2.0.0 (`major[.minor[.patch]][-prerelease][+build]`). Unparseable
  /// versions return `false`.
  static bool isUpdateAvailable(String remote, String installed) {
    final r = _Semver.tryParse(remote);
    final l = _Semver.tryParse(installed);
    if (r == null || l == null) return false;
    return r.compareTo(l) > 0;
  }

  /// This app, as `minHostVersion` and `maxHostVersion` compare it: the
  /// `version` in `pubspec.yaml` without its build.
  static const hostVersion = '1.0.${BuildData.build}';

  /// Returns catalog entries with strictly newer SemVer versions for eligible
  /// installed plugins (non-dev, and either approved or withdrawn so a
  /// withdrawn plugin with pending permissions can still be replaced) that run
  /// on this app.
  static Map<String, PluginCatalogEntry> computeAvailableUpdates(
    List<ffi.PluginInfo> installed,
    List<PluginCatalogEntry> catalog, {
    String appVersion = hostVersion,
    bool includeSameVersionTrustUpgrades = false,
  }) {
    if (installed.isEmpty || catalog.isEmpty) return const {};
    final catalogById = <String, PluginCatalogEntry>{};
    for (final e in catalog) {
      catalogById.putIfAbsent(e.id, () => e);
    }
    final out = <String, PluginCatalogEntry>{};
    for (final p in installed) {
      if (p.isDev || (p.pendingPermissions.isNotEmpty && p.revoked == null)) {
        continue;
      }
      final entry = catalogById[p.id];
      if (entry == null) continue;
      final sameVersionTrustUpgrade =
          includeSameVersionTrustUpgrades &&
          isTrustUpgrade(p.signer, entry.signedBy) &&
          entry.version == p.version &&
          entry.runsOnApp(appVersion);
      if (entry.updates(p.version, appVersion: appVersion) ||
          sameVersionTrustUpgrade) {
        out[p.id] = entry;
      }
    }
    return out;
  }

  /// Pre-download eligibility check for silent first-party auto-updates.
  static bool canAutoUpdate(
    ffi.PluginInfo installed,
    PluginCatalogEntry entry,
  ) {
    if (!entry.isOfficial ||
        !entry.hasIntegrityDigest ||
        !entry.hasTrustedFirstPartyClaim) {
      return false;
    }
    if (installed.isDev ||
        installed.pendingPermissions.isNotEmpty ||
        !isInstalledFirstPartyKey(installed.signer)) {
      return false;
    }
    if (installed.id != entry.id) return false;
    // Someone went back from it: offered, not installed unasked.
    if (installed.rolledBackFrom == entry.version) return false;
    return entry.updates(installed.version) ||
        (isTrustUpgrade(installed.signer, entry.signedBy) &&
            entry.version == installed.version &&
            entry.runsOnApp());
  }

  /// Post-download check ensuring the inspected archive preserves a trusted
  /// first-party signer (or migrates one-way from a retired first-party key)
  /// and requests no widened permissions or `execAllow` entries.
  static bool canAutoUpdatePreview(
    ffi.PluginInfo installed,
    ffi.PluginPreview preview,
  ) {
    if (installed.isDev ||
        installed.pendingPermissions.isNotEmpty ||
        !isInstalledFirstPartyKey(installed.signer)) {
      return false;
    }
    if (preview.id != installed.id ||
        preview.signer == null ||
        !trustedFirstPartyKeys.contains(preview.signer)) {
      return false;
    }
    final trustUpgrade = isTrustUpgrade(installed.signer, preview.signer);
    if (!isUpdateAvailable(preview.version, installed.version) &&
        !(trustUpgrade && preview.version == installed.version)) {
      return false;
    }
    if (installed.rolledBackFrom == preview.version) {
      return false;
    }
    final approvedPerms = installed.approvedPermissions.toSet();
    if (!approvedPerms.containsAll(preview.permissions)) {
      return false;
    }
    final existingExecAllow = installed.execAllow.toSet();
    if (!existingExecAllow.containsAll(preview.execAllow)) {
      return false;
    }
    final existingHttpAllow = {
      for (final e in installed.httpAllow) e.trim().toLowerCase(),
    };
    final nextHttpAllow = {
      for (final e in preview.httpAllow) e.trim().toLowerCase(),
    };
    // Empty `httpAllow` means unrestricted public hosts; widening from an
    // explicit allowlist to empty (or adding any new entry) requires re-review.
    if (nextHttpAllow.isEmpty && existingHttpAllow.isNotEmpty) {
      return false;
    }
    if (!existingHttpAllow.containsAll(nextHttpAllow)) {
      return false;
    }
    return true;
  }
}
