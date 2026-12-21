import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:server_box/core/plugin/plugin_catalog.dart';

/// Metadata for a first-party `.fsba` plugin bundled in Flutter assets.
final class BundledPluginDef {
  final String id;
  final String version;
  final String assetPath;

  const BundledPluginDef({
    required this.id,
    required this.version,
    required this.assetPath,
  });
}

/// First-party plugins shipped with the App binary.
///
/// `.fsba` bundles are gitignored build artifacts generated into
/// `assets/plugins/` via `python3 scripts/plugin-dev.py build-bundled --docker`
/// prior to building release/profile binaries (missing bundles are skipped
/// cleanly on fresh checkouts). Committed `plugins/*/SIGNATURE` files verify
/// every `serverbox.*` bundle against `crates/sbm_app_runtime/src/sign.rs`.
///
/// Installed on first launch with their declared first-party permissions
/// granted once (root operations still require sudo/confirmation), never
/// overwriting a locally mounted dev directory, respecting explicit user
/// removal via [BundledPluginTracker], and never re-granting permissions after
/// the user explicitly revokes them.
const kBundledPlugins = <BundledPluginDef>[
  BundledPluginDef(
    id: 'serverbox.cron',
    version: '0.2.3',
    assetPath: 'assets/plugins/serverbox.cron.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.users',
    version: '0.2.2',
    assetPath: 'assets/plugins/serverbox.users.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.services',
    version: '0.2.3',
    assetPath: 'assets/plugins/serverbox.services.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.firewall',
    version: '0.2.2',
    assetPath: 'assets/plugins/serverbox.firewall.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.storage',
    version: '0.2.2',
    assetPath: 'assets/plugins/serverbox.storage.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.sensors',
    version: '0.2.3',
    assetPath: 'assets/plugins/serverbox.sensors.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.gpu',
    version: '0.2.2',
    assetPath: 'assets/plugins/serverbox.gpu.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.battery',
    version: '0.2.2',
    assetPath: 'assets/plugins/serverbox.battery.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.shares',
    version: '0.2.2',
    assetPath: 'assets/plugins/serverbox.shares.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.iperf',
    version: '0.2.3',
    assetPath: 'assets/plugins/serverbox.iperf.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.process',
    version: '0.2.2',
    assetPath: 'assets/plugins/serverbox.process.fsba',
  ),
  BundledPluginDef(
    id: 'serverbox.benchmark',
    version: '0.2.1',
    assetPath: 'assets/plugins/serverbox.benchmark.fsba',
  ),
];

/// Asset loader hook overridable in unit tests.
typedef BundledAssetLoader = Future<Uint8List?> Function(String assetPath);

Future<Uint8List?> defaultBundledAssetLoader(String assetPath) async {
  try {
    final data = await rootBundle.load(assetPath);
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } catch (_) {
    return null;
  }
}

/// Persists the set of bundled plugin IDs the user explicitly uninstalled
/// (so subsequent app launches do not reinstall them automatically) and the
/// set whose initial first-party permissions were auto-granted (so explicit
/// user revocations are never overwritten on later launches).
final class BundledPluginTracker {
  final File _file;
  final File _autoGrantedFile;
  final String _rootDir;
  static final Map<String, Future<void>> _serialByRoot = {};
  static int _tmpSeq = 0;

  BundledPluginTracker(String pluginRootDir)
    : _rootDir = pluginRootDir,
      _file = File(p.join(pluginRootDir, 'bundled_dismissed.json')),
      _autoGrantedFile = File(
        p.join(pluginRootDir, 'bundled_auto_granted.json'),
      );

  /// Resolves symlinks via the nearest existing parent directory so paths like
  /// `/var/.../plugins` and `/private/var/.../plugins` share the same key even
  /// before the directory exists.
  static String canonicalizeDirSync(String rawPath) {
    var current = p.normalize(p.absolute(rawPath));
    final tail = <String>[];
    while (true) {
      try {
        final resolved = Directory(current).resolveSymbolicLinksSync();
        return tail.isEmpty
            ? resolved
            : p.joinAll([resolved, ...tail.reversed]);
      } on FileSystemException {
        final parent = p.dirname(current);
        if (parent == current) return p.canonicalize(rawPath);
        tail.add(p.basename(current));
        current = parent;
      }
    }
  }

  Future<T> _serialized<T>(Future<T> Function() fn) {
    final key = canonicalizeDirSync(_rootDir);
    final prev = _serialByRoot[key] ?? Future<void>.value();
    final next = prev.then((_) => fn());
    final tail = next.then((_) {}, onError: (_) {});
    _serialByRoot[key] = tail;
    tail.whenComplete(() {
      if (identical(_serialByRoot[key], tail)) {
        _serialByRoot.remove(key);
      }
    });
    return next;
  }

  Future<Set<String>> loadDismissed() =>
      _serialized(() => _loadSetUnlocked(_file));

  Future<Set<String>> loadAutoGranted() =>
      _serialized(() => _loadSetUnlocked(_autoGrantedFile));

  Future<Set<String>> _loadSetUnlocked(File target) async {
    try {
      final raw = await target.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return {for (final e in decoded) if (e is String) e};
      }
      return {};
    } on PathNotFoundException {
      return {};
    } catch (_) {
      return {};
    }
  }

  Future<bool> markDismissed(String pluginId) => _serialized(() async {
    final set = await _loadSetUnlocked(_file);
    if (!set.add(pluginId)) return false;
    await _saveSetUnlocked(_file, set);
    return true;
  });

  Future<void> clearDismissed(String pluginId) => _serialized(() async {
    final set = await _loadSetUnlocked(_file);
    if (!set.remove(pluginId)) return;
    await _saveSetUnlocked(_file, set);
  });

  Future<void> markAutoGranted(String pluginId) => _serialized(() async {
    final set = await _loadSetUnlocked(_autoGrantedFile);
    if (!set.add(pluginId)) return;
    await _saveSetUnlocked(_autoGrantedFile, set);
  });

  Future<void> replaceDismissed(Set<String> pluginIds) => _serialized(() async {
    await _saveSetUnlocked(_file, pluginIds);
  });

  Future<void> _saveSetUnlocked(File target, Set<String> set) async {
    await target.parent.create(recursive: true);
    final tmp = File('${target.path}.tmp.$pid.${++_tmpSeq}');
    final sorted = set.toList()..sort();
    await tmp.writeAsString(jsonEncode(sorted));
    await tmp.rename(target.path);
  }

  /// Whether an installed package at the same version as [def] may need
  /// inspection because it is unsigned or signed by a retired first-party key.
  static bool canUpgradeTrustAtSameVersion({
    required BundledPluginDef def,
    required Set<String> dismissed,
    required String? installedVersion,
    required bool installedIsDev,
    required String? installedSigner,
  }) {
    if (dismissed.contains(def.id) || installedIsDev) return false;
    if (installedVersion != def.version) return false;
    return installedSigner == null ||
        PluginCatalog.legacyFirstPartyKeys.contains(installedSigner);
  }

  /// Returns whether a bundled [def] should be installed/upgraded over
  /// [installedVersion] (null if not installed). Never overwrites dev mounts,
  /// and never tries to replace a signed install with an unsigned or
  /// differently-signed bundled asset.
  static bool shouldSeed({
    required BundledPluginDef def,
    required Set<String> dismissed,
    required String? installedVersion,
    required bool installedIsDev,
    String? installedSigner,
    String? bundledSigner,
  }) {
    if (dismissed.contains(def.id)) return false;
    if (installedIsDev) return false;
    final isLegacyRotation =
        PluginCatalog.legacyFirstPartyKeys.contains(installedSigner) &&
        PluginCatalog.trustedFirstPartyKeys.contains(bundledSigner);
    if (installedSigner != null &&
        installedSigner != bundledSigner &&
        !isLegacyRotation) {
      return false;
    }
    if (installedVersion == null) return true;
    if (((installedSigner == null && bundledSigner != null) ||
            isLegacyRotation) &&
        installedVersion == def.version) {
      return true;
    }
    return PluginCatalog.isUpdateAvailable(def.version, installedVersion);
  }
}
