import 'dart:async';

/// Startup-registered runtime hooks called from `lib/data/store/` after
/// commits, key invalidations, and synced file updates.
///
/// Installed at launch (`installStoreHooks`) so `lib/data/store/` remains free
/// of runtime imports into `lib/core/` and `lib/data/res/`.
abstract final class StoreHooks {
  /// Queues SSH host-key fingerprint removal for a removed/replaced node.
  static Future<void> Function(
    String nodeId, {
    required bool stamp,
    bool Function()? onlyIf,
  })?
  forgetHostKeyFingerprints;

  /// Synchronously rehomes SSH host-key entries inside a store transaction.
  static void Function(
    Map<String, List<String>> homes, {
    required Map<String, List<String>> copyOnly,
    required bool stamp,
  })?
  rehomeHostKeys;

  /// Drops stored Monitor login devices for a removed or retargeted node.
  static Future<void> Function(
    String nodeId, {
    String? keepEndpoint,
    String? oldEndpoint,
  })?
  dropMonitorDevicesForNode;

  /// Clears buffered route dial traces for a deleted or renamed server.
  static void Function(String serverId)? removeDialTraceServer;

  /// Clears cached unlocked/parsed SSH keys and forgotten passphrases after
  /// key-store invalidation.
  static void Function({
    Iterable<String>? keysBefore,
    Iterable<String>? keysAfter,
  })?
  onKeysInvalidated;

  /// Reloads the terminal font after a synced `terminalFont` file is installed.
  static FutureOr<void> Function(String path)? loadTerminalFont;
}
