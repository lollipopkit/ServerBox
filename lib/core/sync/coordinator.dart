import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:server_box/core/lkc.dart';
import 'package:server_box/core/sync/file_log.dart';
import 'package:server_box/core/sync/lkc_log.dart';
import 'package:server_box/core/sync/lkc_prefs.dart';
import 'package:server_box/core/sync/remotes.dart';
import 'package:server_box/core/sync/sync.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/res/misc.dart';
import 'package:server_box/data/store/schema.dart';

/// Where the backup syncs automatically: one at a time.
enum SyncDestination {
  off,
  icloud,
  webdav,
  lkc;

  /// Destinations offered by this build, [off] first.
  static List<SyncDestination> get offered => [
    off,
    if (isICloudSupported) icloud,
    webdav,
    if (Lkc.enabled) lkc,
  ];

  /// The destination currently enabled.
  static SyncDestination get current {
    if (isICloudSupported && PrefProps.icloudSync.get()) return icloud;
    if (PrefProps.webdavSync.get()) return webdav;
    if (Lkc.enabled && LkcSyncPrefs.enabled.get()) return lkc;
    return off;
  }

  /// Preference that turns this destination on; null for [off].
  PrefPropDefault<bool>? get pref => switch (this) {
    off => null,
    icloud => PrefProps.icloudSync,
    webdav => PrefProps.webdavSync,
    lkc => LkcSyncPrefs.enabled,
  };

  /// Remote key id matching entries in [SyncKeyring.passwordMismatch].
  String? get remoteId => _remoteIdOf(this);

  /// Notifies whenever [current] or the signed-in LK Cloud account changes.
  static Listenable get changes => Listenable.merge([
    for (final d in offered)
      if (d.pref case final p?) p.listenable(),
    if (Lkc.enabled) Lkc.client.user,
  ]);
}

String? _remoteIdOf(SyncDestination dest) => switch (dest) {
  SyncDestination.off => null,
  SyncDestination.icloud => fileLog.storeIdOf(icloud),
  SyncDestination.webdav => fileLog.storeIdOf(SyncRemotes.webdav),
  SyncDestination.lkc => Lkc.client.user.value?.id,
};

/// Outcome of attempting the initial sync when enabling a [SyncDestination].
sealed class SyncEnableResult {
  const SyncEnableResult();
}

final class SyncEnableOk extends SyncEnableResult {
  const SyncEnableOk();
}

/// The backup password does not open the remote's sync key, or the key is
/// missing on the remote.
final class SyncEnablePasswordMismatch extends SyncEnableResult {
  const SyncEnablePasswordMismatch(this.error);

  final Object error;
}

/// The remote holds data written by a newer build than this one.
final class SyncEnableRemoteTooNew extends SyncEnableResult {
  const SyncEnableRemoteTooNew(this.error);

  final Object error;
}

/// The initial sync failed with another error (network, auth, server, etc.).
final class SyncEnableFailed extends SyncEnableResult {
  const SyncEnableFailed(this.error, [this.stackTrace]);

  final Object error;
  final StackTrace? stackTrace;
}

/// LK Cloud sync finished without error and without writing the backup file.
final class SyncEnableNotWritten extends SyncEnableResult {
  const SyncEnableNotWritten();
}

/// Aggregated sync status across [bakSync], [lkcLog], [fileLog], and
/// [SyncKeyring] for the active [SyncDestination].
sealed class SyncStatus {
  const SyncStatus({this.lastSyncAt});

  final int? lastSyncAt;
}

final class SyncStatusRunning extends SyncStatus {
  const SyncStatusRunning({super.lastSyncAt});
}

final class SyncStatusPasswordMismatch extends SyncStatus {
  const SyncStatusPasswordMismatch({super.lastSyncAt});
}

final class SyncStatusRemoteTooNew extends SyncStatus {
  const SyncStatusRemoteTooNew({super.lastSyncAt});
}

final class SyncStatusFailed extends SyncStatus {
  const SyncStatusFailed(this.error, {super.lastSyncAt});

  final Object error;
}

final class SyncStatusDone extends SyncStatus {
  const SyncStatusDone({required int super.lastSyncAt});
}

final class SyncStatusIdle extends SyncStatus {
  const SyncStatusIdle();
}

/// Injectable environment for [SyncCoordinator] and [SyncStatusListenable]
/// unit tests. Production calls use the live singletons directly.
@visibleForTesting
final class SyncCoordinatorEnv {
  const SyncCoordinatorEnv({
    required this.currentDestination,
    required this.remoteIdOf,
    required this.destinationChanges,
    required this.bakRunning,
    required this.bakLastFailure,
    required this.bakRemoteTooNew,
    required this.bakCheckpointAt,
    required this.lkcRunning,
    required this.lkcLastFailure,
    required this.lkcTooNew,
    required this.lkcLastSyncAt,
    required this.fileRunning,
    required this.fileLastFailure,
    required this.fileTooNew,
    required this.fileLastSyncAt,
    required this.passwordMismatch,
    required this.readsAhead,
    required this.releaseKeyring,
    required this.recheckKeyring,
    required this.forgetCheckpoint,
    required this.syncDestinationSnapshot,
    required this.syncAllNow,
    required this.lkcWrittenTag,
  });

  final SyncDestination Function() currentDestination;
  final String? Function(SyncDestination dest) remoteIdOf;
  final Listenable Function() destinationChanges;
  final ValueNotifier<bool> bakRunning;
  final ValueNotifier<Object?> bakLastFailure;
  final ValueNotifier<SchemaTooNewException?> bakRemoteTooNew;
  final int? Function() bakCheckpointAt;
  final ValueNotifier<bool> lkcRunning;
  final ValueNotifier<Object?> lkcLastFailure;
  final ValueNotifier<bool> lkcTooNew;
  final ValueNotifier<DateTime?> lkcLastSyncAt;
  final ValueNotifier<bool> fileRunning;
  final ValueNotifier<Object?> fileLastFailure;
  final ValueNotifier<bool> fileTooNew;
  final ValueNotifier<DateTime?> fileLastSyncAt;
  final ValueListenable<Set<String>> passwordMismatch;
  final bool Function() readsAhead;
  final void Function(String remoteId) releaseKeyring;
  final Future<void> Function() recheckKeyring;
  final Future<void> Function() forgetCheckpoint;
  final Future<void> Function(SyncDestination dest) syncDestinationSnapshot;
  final Future<void> Function() syncAllNow;
  final String? Function() lkcWrittenTag;
}

/// Coordinates destination enabling, manual sync, and aggregated status so UI
/// code never mutates sync internals directly.
abstract final class SyncCoordinator {
  /// Last failure returned by [enableDestination] before rolling back shared
  /// sync state, exposed for tests verifying error classification.
  @visibleForTesting
  static Object? lastEnableFailure;

  /// Optional test environment overriding the production sync singletons.
  @visibleForTesting
  static SyncCoordinatorEnv? envForTest;

  /// Restores production singletons and clears test state.
  @visibleForTesting
  static void resetForTest() {
    envForTest = null;
    lastEnableFailure = null;
  }

  static final SyncCoordinatorEnv _prodEnv = _productionEnv();

  static SyncCoordinatorEnv get _env => envForTest ?? _prodEnv;

  static SyncCoordinatorEnv _productionEnv() => SyncCoordinatorEnv(
    currentDestination: () => SyncDestination.current,
    remoteIdOf: (dest) => dest.remoteId,
    destinationChanges: () => SyncDestination.changes,
    bakRunning: bakSync.running,
    bakLastFailure: bakSync.lastFailure,
    bakRemoteTooNew: BakSyncer.remoteTooNew,
    bakCheckpointAt: () => bakSync.syncCheckpoint?.$3,
    lkcRunning: lkcLog.running,
    lkcLastFailure: lkcLog.lastFailure,
    lkcTooNew: lkcLog.tooNew,
    lkcLastSyncAt: lkcLog.lastSyncAt,
    fileRunning: fileLog.running,
    fileLastFailure: fileLog.lastFailure,
    fileTooNew: fileLog.tooNew,
    fileLastSyncAt: fileLog.lastSyncAt,
    passwordMismatch: SyncKeyring.passwordMismatch,
    readsAhead: () => SchemaVersion.readsAhead,
    releaseKeyring: SyncKeyring.release,
    recheckKeyring: SyncKeyring.recheck,
    forgetCheckpoint: BakSyncer.forgetCheckpoint,
    syncDestinationSnapshot: (dest) => switch (dest) {
      SyncDestination.off => Future<void>.value(),
      SyncDestination.icloud => bakSync.sync(rs: icloud, throttleMilli: 0),
      SyncDestination.webdav =>
        bakSync.sync(rs: SyncRemotes.webdav, throttleMilli: 0),
      SyncDestination.lkc =>
        bakSync.sync(rs: LkcSyncPrefs.storage, throttleMilli: 0),
    },
    syncAllNow: () async {
      await bakSync.sync(throttleMilli: 0);
      await Future.wait([lkcLog.sync(), fileLog.sync()]);
    },
    lkcWrittenTag: () => LkcSyncPrefs.storage.writtenTag(Miscs.bakFileName),
  );

  /// Whether any sync channel currently reports a password mismatch.
  static bool get hasPasswordMismatch {
    final env = _env;
    return env.passwordMismatch.value.isNotEmpty ||
        env.bakLastFailure.value is SyncPasswordMismatch ||
        env.lkcLastFailure.value is SyncPasswordMismatch ||
        env.fileLastFailure.value is SyncPasswordMismatch;
  }

  /// Clears transient failure markers across snapshot and log sync channels.
  static void clearFailures() {
    final env = _env;
    env.bakLastFailure.value = null;
    env.bakRemoteTooNew.value = null;
    env.lkcLastFailure.value = null;
    env.lkcTooNew.value = false;
    env.fileLastFailure.value = null;
    env.fileTooNew.value = false;
  }

  /// Runs a full backup + log sync now, rechecking the keyring first if any
  /// channel reported a password mismatch.
  static Future<void> syncNow() async {
    final env = _env;
    if (hasPasswordMismatch) {
      await env.recheckKeyring();
    }
    await env.syncAllNow();
  }

  /// Attempts the initial sync for [dest], encapsulating checkpoint reset,
  /// written-tag verification (LK Cloud), and rollback of failure/keyring state
  /// if enabling does not succeed.
  static Future<SyncEnableResult> enableDestination(SyncDestination dest) async {
    final env = _env;
    lastEnableFailure = null;
    if (dest == SyncDestination.off) return const SyncEnableOk();

    final prevFailure = env.bakLastFailure.value;
    final prevTooNew = env.bakRemoteTooNew.value;
    final remoteId = env.remoteIdOf(dest);

    void rollback() {
      if (env.currentDestination() == dest) return;
      if (remoteId != null) env.releaseKeyring(remoteId);
      env.bakLastFailure.value = prevFailure;
      env.bakRemoteTooNew.value = prevTooNew;
    }

    void clearLogMarkers() {
      switch (dest) {
        case SyncDestination.lkc:
          env.lkcLastFailure.value = null;
          env.lkcTooNew.value = false;
        case SyncDestination.icloud || SyncDestination.webdav:
          env.fileLastFailure.value = null;
          env.fileTooNew.value = false;
        case SyncDestination.off:
          break;
      }
    }

    try {
      // What was learnt of the remote in use until now: its checkpoint would
      // skip the first write to this one, and its being too new forbid it.
      await env.forgetCheckpoint();
      switch (dest) {
        case SyncDestination.off:
          return const SyncEnableOk();
        case SyncDestination.icloud || SyncDestination.webdav:
          await env.syncDestinationSnapshot(dest);
          final err = env.bakLastFailure.value;
          if (err == null) {
            clearLogMarkers();
            return const SyncEnableOk();
          }
          rollback();
          return _classify(err);
        case SyncDestination.lkc:
          final before = env.lkcWrittenTag();
          await env.syncDestinationSnapshot(dest);
          final after = env.lkcWrittenTag();
          if (after == null || after == before) {
            final err = env.bakLastFailure.value;
            rollback();
            if (err == null) return const SyncEnableNotWritten();
            return _classify(err);
          }
          clearLogMarkers();
          return const SyncEnableOk();
      }
    } catch (e, s) {
      rollback();
      return _classify(e, s);
    }
  }

  @visibleForTesting
  static SyncEnableResult classifyForTest(
    Object error, [
    StackTrace? stackTrace,
  ]) => _classify(error, stackTrace);

  static SyncEnableResult _classify(Object error, [StackTrace? stackTrace]) {
    lastEnableFailure = error;
    return switch (error) {
      SyncPasswordMismatch() ||
      SyncKeyNotHere() ||
      WrongPasswordException() ||
      SyncPasswordMissing() ||
      RemoteBackupPasswordMissing() => SyncEnablePasswordMismatch(error),
      SchemaTooNewException() ||
      SyncLogTooNew() => SyncEnableRemoteTooNew(error),
      _ => SyncEnableFailed(error, stackTrace),
    };
  }

  /// Computes the current [SyncStatus] for [dest].
  static SyncStatus statusFor(SyncDestination dest, {bool running = false}) {
    final env = _env;
    final bakAt = env.bakCheckpointAt();
    final logAt = switch (dest) {
      SyncDestination.lkc => env.lkcLastSyncAt.value?.millisecondsSinceEpoch,
      SyncDestination.icloud || SyncDestination.webdav =>
        env.fileLastSyncAt.value?.millisecondsSinceEpoch,
      SyncDestination.off => null,
    };
    final at = switch ((bakAt, logAt)) {
      (final a?, final b?) => a >= b ? a : b,
      (final a?, null) => a,
      (null, final b?) => b,
      (null, null) => null,
    };

    final logRunning = switch (dest) {
      SyncDestination.lkc => env.lkcRunning.value,
      SyncDestination.icloud || SyncDestination.webdav => env.fileRunning.value,
      SyncDestination.off => false,
    };
    if (running || env.bakRunning.value || logRunning) {
      return SyncStatusRunning(lastSyncAt: at);
    }

    final mismatches = env.passwordMismatch.value;
    final hasMismatch =
        mismatches.isNotEmpty &&
        switch (env.remoteIdOf(dest)) {
          final id? => mismatches.contains(id),
          null => false,
        };
    if (hasMismatch) {
      return SyncStatusPasswordMismatch(lastSyncAt: at);
    }

    final isTooNew =
        env.readsAhead() ||
        env.bakRemoteTooNew.value != null ||
        switch (dest) {
          SyncDestination.lkc => env.lkcTooNew.value,
          SyncDestination.icloud || SyncDestination.webdav =>
            env.fileTooNew.value,
          SyncDestination.off => false,
        };
    if (isTooNew) {
      return SyncStatusRemoteTooNew(lastSyncAt: at);
    }

    Object? activeFailure(Object? e) =>
        e is SyncPasswordMismatch && !hasMismatch ? null : e;
    final logFailure = switch (dest) {
      SyncDestination.lkc => env.lkcLastFailure.value,
      SyncDestination.icloud || SyncDestination.webdav =>
        env.fileLastFailure.value,
      SyncDestination.off => null,
    };
    final failure =
        activeFailure(env.bakLastFailure.value) ?? activeFailure(logFailure);
    if (failure != null) {
      return SyncStatusFailed(failure, lastSyncAt: at);
    }
    if (at != null) {
      return SyncStatusDone(lastSyncAt: at);
    }
    return const SyncStatusIdle();
  }
}

/// Derived [ValueListenable] aggregating sync state across [bakSync],
/// [lkcLog], [fileLog], [SyncKeyring], and [SyncDestination].
final class SyncStatusListenable extends ChangeNotifier
    implements ValueListenable<SyncStatus> {
  SyncStatusListenable({this._extraRunning}) {
    final env = SyncCoordinator._env;
    _merged = Listenable.merge([
      if (_extraRunning != null) _extraRunning,
      env.bakRunning,
      env.lkcRunning,
      env.fileRunning,
      env.bakLastFailure,
      env.lkcLastFailure,
      env.fileLastFailure,
      env.passwordMismatch,
      env.bakRemoteTooNew,
      env.lkcTooNew,
      env.fileTooNew,
      env.lkcLastSyncAt,
      env.fileLastSyncAt,
      env.destinationChanges(),
    ]);
    _merged.addListener(notifyListeners);
  }

  final ValueListenable<bool>? _extraRunning;
  late final Listenable _merged;

  @override
  SyncStatus get value => SyncCoordinator.statusFor(
    SyncCoordinator._env.currentDestination(),
    running: _extraRunning?.value ?? false,
  );

  @override
  void dispose() {
    _merged.removeListener(notifyListeners);
    super.dispose();
  }
}
