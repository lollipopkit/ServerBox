import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/store/tables.dart';

/// Auto-lock timeout policy for Mode 1A (passphrase-protected local vault).
enum VaultAutoLock {
  onLaunchOnly('launch', null),
  idle15m('15m', Duration(minutes: 15)),
  idle60m('60m', Duration(minutes: 60));

  const VaultAutoLock(this.wire, this.idleDuration);

  final String wire;
  final Duration? idleDuration;

  static VaultAutoLock fromWire(String? raw) => values.firstWhere(
    (e) => e.wire == raw,
    orElse: () => VaultAutoLock.onLaunchOnly,
  );
}

/// Coordinates [LocalVault] mode transitions with ServerBox's encrypted SQLite
/// database and Drift table wrapper across all native platforms.
abstract final class LocalVaultService {
  static const _autoLockPref = PrefPropDefault<String>(
    'local_vault_auto_lock',
    'launch',
    updateLastUpdateTsOnSetProp: false,
  );

  static final ValueNotifier<VaultAutoLock> autoLock = ValueNotifier(
    _readAutoLock(),
  );

  /// Mirrors [SqliteDb.isEphemeral] reactively so banners and guards detect
  /// split-brain states (e.g., vault backend switched to 1A/1B/system while
  /// DB promotion still needs to complete).
  static final ValueNotifier<bool> dbEphemeral = ValueNotifier(
    SqliteDb.isEphemeral,
  );

  static final ValueNotifier<int> _userActivity = ValueNotifier(0);

  /// Fires when non-pointer user input (e.g. soft-keyboard typing inside a
  /// terminal session) occurs, so [LocalVaultLockGate] resets its idle timer.
  static Listenable get userActivity => _userActivity;

  static void recordUserActivity() {
    if (!LocalVault.isLocked) {
      _userActivity.value++;
    }
  }

  /// Registered by `main.dart` to run deferred legacy secret adoptions once an
  /// ephemeral session promotes to persistent disk storage.
  static Future<void> Function()? onPromotedFromEphemeral;
  static Future<void>? _promotionHookInFlight;

  /// Human-readable name of the current operating system's built-in keystore.
  static String get systemKeystoreName {
    if (isLinux) return 'org.freedesktop.secrets';
    if (isMacOS || isIOS) return 'Apple Keychain';
    if (isAndroid) return 'Android Keystore';
    if (isWindows) return 'Windows Credential Manager';
    return 'System Keystore';
  }

  static void syncDbEphemeral() {
    final v = SqliteDb.isEphemeral;
    if (dbEphemeral.value != v) dbEphemeral.value = v;
  }

  /// Resolves immediately when unlocked, or completes once Mode 1A unlocks.
  static Future<void> waitUntilUnlocked() {
    if (!LocalVault.isLocked) return Future<void>.value();
    final done = Completer<void>();
    void listener() {
      if (!LocalVault.isLocked && !done.isCompleted) {
        LocalVault.status.removeListener(listener);
        done.complete();
      }
    }
    LocalVault.status.addListener(listener);
    if (!LocalVault.isLocked && !done.isCompleted) {
      LocalVault.status.removeListener(listener);
      done.complete();
    }
    return done.future;
  }

  static VaultAutoLock _readAutoLock() {
    try {
      return VaultAutoLock.fromWire(_autoLockPref.get());
    } catch (_) {
      return VaultAutoLock.onLaunchOnly;
    }
  }

  /// Syncs [autoLock] from [PrefStore] after preferences initialize.
  static void loadPrefs() {
    autoLock.value = _readAutoLock();
    syncDbEphemeral();
  }

  static Future<void>? _autoLockWrite;

  static Future<void> setAutoLock(VaultAutoLock next) {
    final prev = _autoLockWrite;
    final gate = Completer<void>();
    final tail = gate.future;
    _autoLockWrite = tail;

    Future<void> run() async {
      try {
        await _autoLockPref.set(next.wire);
        autoLock.value = next;
      } finally {
        if (identical(_autoLockWrite, tail)) _autoLockWrite = null;
        gate.complete();
      }
    }

    return prev == null ? run() : prev.then((_) => run());
  }

  /// Promotes an open in-memory ephemeral database to an encrypted on-disk
  /// `store.db` once a persistent vault backend (1A, 1B, or system) is active,
  /// and runs any pending post-promotion legacy secret adoption hook.
  static Future<void> promoteEphemeralIfNeeded() async {
    syncDbEphemeral();
    if (SqliteDb.isEphemeral) {
      final dir = await Paths.storeDir;
      await SqliteDb.persistEphemeralToDisk(
        dir,
        prepareSchema: prepareTablesOn,
      );
      await createTables(SqliteDb.instance);
      _dropEntityCaches();
      syncDbEphemeral();
    }
    final onPromoted = onPromotedFromEphemeral;
    if (onPromoted != null) {
      final inFlight = _promotionHookInFlight;
      if (inFlight != null) {
        await inFlight;
        return;
      }
      final run = () async {
        try {
          await onPromoted();
          if (identical(onPromotedFromEphemeral, onPromoted)) {
            onPromotedFromEphemeral = null;
          }
        } finally {
          _promotionHookInFlight = null;
        }
      }();
      _promotionHookInFlight = run;
      await run;
    }
  }

  /// Enables or switches to Mode 1A (master passphrase) and promotes any open
  /// ephemeral session to encrypted disk storage.
  static Future<void> enablePassphrase(String passphrase) async {
    await LocalVault.enablePassphrase(passphrase, dir: await Paths.storeDir);
    await promoteEphemeralIfNeeded();
  }

  /// Enables or switches to Mode 1B (local keyfile) and promotes any open
  /// ephemeral session to encrypted disk storage.
  ///
  /// When leaving Mode 1A (`passphrase`), [currentPassphrase] is required.
  static Future<void> enableKeyfile({String? currentPassphrase}) async {
    await LocalVault.enableKeyfile(
      dir: await Paths.storeDir,
      currentPassphrase: currentPassphrase,
    );
    await promoteEphemeralIfNeeded();
  }

  /// Migrates the active local vault back into the OS keystore and promotes
  /// any open ephemeral session to encrypted disk storage.
  ///
  /// When leaving Mode 1A (`passphrase`), [currentPassphrase] is required.
  static Future<void> migrateToSystem({String? currentPassphrase}) async {
    await LocalVault.migrateToSystem(currentPassphrase: currentPassphrase);
    await promoteEphemeralIfNeeded();
  }

  /// Explicitly clears a broken OS keystore (e.g. Android Keystore after
  /// TrickyStore/root tampering) without touching active local vault files,
  /// then re-probes OS keystore availability.
  static Future<bool> resetSystemKeystore() =>
      LocalVault.resetSystemKeystore();

  static Future<void> changePassphrase({
    required String currentPassphrase,
    required String newPassphrase,
  }) => LocalVault.changePassphrase(
    currentPassphrase: currentPassphrase,
    newPassphrase: newPassphrase,
  );

  static Future<bool> recheckKeystore() => LocalVault.recheckKeystore();

  static Future<void> lockNow() => LocalVault.lock();

  /// Closes active stores and archives `store.db` plus local vault files aside
  /// before resetting to a clean state.
  static Future<String> archiveAndReset() async {
    await closeTables();
    await SqliteDb.close();
    syncDbEphemeral();
    await Hive.close();
    await getIt.reset();
    return LocalVault.archiveAndReset(await Paths.storeDir);
  }

  static void _dropEntityCaches() {
    if (!Stores.isRegistered) return;
    Stores.server.dropCache();
    Stores.serverDist.dropCache();
    Stores.node.dropCache();
    Stores.credential.dropCache();
    Stores.key.dropCache();
    Stores.tailscaleAccount.dropCache();
    Stores.bmcCredential.dropCache();
    Stores.bmcTarget.dropCache();
    Stores.snippet.dropCache();
    Stores.portForward.dropCache();
    Stores.remoteDesktop.dropCache();
  }
}
