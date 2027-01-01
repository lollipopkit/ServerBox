import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/sync/coordinator.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/store/schema.dart';

final class _FakeSyncEnv {
  SyncDestination currentDest = SyncDestination.off;
  final Map<SyncDestination, String?> remoteIds = {
    SyncDestination.off: null,
    SyncDestination.icloud: 'icloud:test',
    SyncDestination.webdav: 'webdav:test',
    SyncDestination.lkc: 'lkc:user-1',
  };
  final destChanges = ChangeNotifier();
  final bakRunning = ValueNotifier(false);
  final bakLastFailure = ValueNotifier<Object?>(null);
  final bakRemoteTooNew = ValueNotifier<SchemaTooNewException?>(null);
  int? bakCheckpointAt;
  final lkcRunning = ValueNotifier(false);
  final lkcLastFailure = ValueNotifier<Object?>(null);
  final lkcTooNew = ValueNotifier(false);
  final lkcLastSyncAt = ValueNotifier<DateTime?>(null);
  final fileRunning = ValueNotifier(false);
  final fileLastFailure = ValueNotifier<Object?>(null);
  final fileTooNew = ValueNotifier(false);
  final fileLastSyncAt = ValueNotifier<DateTime?>(null);
  final passwordMismatch = ValueNotifier<Set<String>>(const {});
  bool readsAhead = false;
  final releasedKeyrings = <String>[];
  var recheckCalls = 0;
  var forgetCheckpointCalls = 0;
  String? lkcTag;
  Future<void> Function(SyncDestination dest)? onSyncDest;
  Future<void> Function()? onSyncAllNow;

  SyncCoordinatorEnv build() => SyncCoordinatorEnv(
    currentDestination: () => currentDest,
    remoteIdOf: (d) => remoteIds[d],
    destinationChanges: () => destChanges,
    bakRunning: bakRunning,
    bakLastFailure: bakLastFailure,
    bakRemoteTooNew: bakRemoteTooNew,
    bakCheckpointAt: () => bakCheckpointAt,
    lkcRunning: lkcRunning,
    lkcLastFailure: lkcLastFailure,
    lkcTooNew: lkcTooNew,
    lkcLastSyncAt: lkcLastSyncAt,
    fileRunning: fileRunning,
    fileLastFailure: fileLastFailure,
    fileTooNew: fileTooNew,
    fileLastSyncAt: fileLastSyncAt,
    passwordMismatch: passwordMismatch,
    readsAhead: () => readsAhead,
    releaseKeyring: releasedKeyrings.add,
    recheckKeyring: () async => recheckCalls++,
    forgetCheckpoint: () async => forgetCheckpointCalls++,
    syncDestinationSnapshot: (dest) async {
      if (onSyncDest != null) await onSyncDest!(dest);
    },
    syncAllNow: () async {
      if (onSyncAllNow != null) await onSyncAllNow!();
    },
    lkcWrittenTag: () => lkcTag,
  );

  void dispose() {
    destChanges.dispose();
    bakRunning.dispose();
    bakLastFailure.dispose();
    bakRemoteTooNew.dispose();
    lkcRunning.dispose();
    lkcLastFailure.dispose();
    lkcTooNew.dispose();
    lkcLastSyncAt.dispose();
    fileRunning.dispose();
    fileLastFailure.dispose();
    fileTooNew.dispose();
    fileLastSyncAt.dispose();
    passwordMismatch.dispose();
  }
}

void main() {
  late _FakeSyncEnv fake;

  setUp(() {
    fake = _FakeSyncEnv();
    SyncCoordinator.envForTest = fake.build();
  });

  tearDown(() {
    SyncCoordinator.resetForTest();
    fake.dispose();
  });

  group('SyncCoordinator.enableDestination', () {
    test('returns ok immediately for SyncDestination.off', () async {
      final res = await SyncCoordinator.enableDestination(SyncDestination.off);
      expect(res, isA<SyncEnableOk>());
      expect(fake.forgetCheckpointCalls, 0);
    });

    test('clears stale fileLog markers on webdav/icloud enable success', () async {
      fake.fileLastFailure.value = StateError('old file log failure');
      fake.fileTooNew.value = true;
      fake.lkcLastFailure.value = StateError('unrelated lkc failure');

      final res = await SyncCoordinator.enableDestination(
        SyncDestination.webdav,
      );
      expect(res, isA<SyncEnableOk>());
      expect(fake.forgetCheckpointCalls, 1);
      expect(fake.fileLastFailure.value, isNull);
      expect(fake.fileTooNew.value, isFalse);
      // Unrelated channel stays untouched.
      expect(fake.lkcLastFailure.value, isNotNull);
    });

    test('rolls back snapshot failure/tooNew and releases keyring on failure when dest != current', () async {
      final prevErr = Exception('previous failure');
      const prevTooNew = SchemaTooNewException(stored: 99, supported: 50);
      fake.currentDest = SyncDestination.icloud;
      fake.bakLastFailure.value = prevErr;
      fake.bakRemoteTooNew.value = prevTooNew;
      fake.fileLastFailure.value = Exception('existing log err');

      const newErr = WrongPasswordException();
      fake.onSyncDest = (_) async {
        fake.bakLastFailure.value = newErr;
        fake.bakRemoteTooNew.value = null;
      };

      final res = await SyncCoordinator.enableDestination(
        SyncDestination.webdav,
      );
      expect(
        res,
        isA<SyncEnablePasswordMismatch>().having(
          (r) => r.error,
          'error',
          same(newErr),
        ),
      );
      expect(SyncCoordinator.lastEnableFailure, same(newErr));
      expect(fake.releasedKeyrings, ['webdav:test']);
      expect(fake.bakLastFailure.value, same(prevErr));
      expect(fake.bakRemoteTooNew.value, same(prevTooNew));
      // Log channel is never rolled back on enable failure.
      expect(fake.fileLastFailure.value, isNotNull);
    });

    test('does not roll back when current == dest', () async {
      fake.currentDest = SyncDestination.webdav;
      const err = SyncLogTooNew('99');
      fake.onSyncDest = (_) async {
        fake.bakLastFailure.value = err;
      };

      final res = await SyncCoordinator.enableDestination(
        SyncDestination.webdav,
      );
      expect(res, isA<SyncEnableRemoteTooNew>());
      expect(fake.releasedKeyrings, isEmpty);
      expect(fake.bakLastFailure.value, same(err));
    });

    test('rolls back on thrown exception from sync', () async {
      final prevErr = Exception('prev');
      fake.bakLastFailure.value = prevErr;
      fake.onSyncDest = (_) async {
        fake.bakLastFailure.value = Exception('mid-flight');
        throw const RemoteBackupPasswordMissing();
      };

      final res = await SyncCoordinator.enableDestination(
        SyncDestination.icloud,
      );
      expect(res, isA<SyncEnablePasswordMismatch>());
      expect(fake.releasedKeyrings, ['icloud:test']);
      expect(fake.bakLastFailure.value, same(prevErr));
    });

    test('LK Cloud detects SyncEnableNotWritten vs classified error vs ok clearing lkcLog markers', () async {
      // Unchanged writtenTag with null lastFailure -> SyncEnableNotWritten.
      fake.lkcTag = 'tag-1';
      final notWritten = await SyncCoordinator.enableDestination(
        SyncDestination.lkc,
      );
      expect(notWritten, isA<SyncEnableNotWritten>());
      expect(fake.releasedKeyrings, ['lkc:user-1']);

      // Unchanged writtenTag with non-null lastFailure -> classified failure.
      fake.releasedKeyrings.clear();
      const err = SyncPasswordMismatch('lkc:user-1');
      fake.onSyncDest = (_) async {
        fake.bakLastFailure.value = err;
      };
      final classified = await SyncCoordinator.enableDestination(
        SyncDestination.lkc,
      );
      expect(classified, isA<SyncEnablePasswordMismatch>());
      expect(fake.releasedKeyrings, ['lkc:user-1']);

      // Advancing writtenTag -> SyncEnableOk and clears stale lkcLog markers.
      fake.releasedKeyrings.clear();
      fake.bakLastFailure.value = null;
      fake.lkcLastFailure.value = Exception('stale lkc');
      fake.lkcTooNew.value = true;
      fake.onSyncDest = (_) async {
        fake.lkcTag = 'tag-2';
      };
      final ok = await SyncCoordinator.enableDestination(SyncDestination.lkc);
      expect(ok, isA<SyncEnableOk>());
      expect(fake.releasedKeyrings, isEmpty);
      expect(fake.lkcLastFailure.value, isNull);
      expect(fake.lkcTooNew.value, isFalse);
    });
  });

  group('SyncCoordinator.classifyForTest', () {
    test('classifies full error matrix and records lastEnableFailure', () {
      for (final err in const <Object>[
        SyncPasswordMismatch('id'),
        SyncKeyNotHere('id'),
        WrongPasswordException(),
        SyncPasswordMissing(),
        RemoteBackupPasswordMissing(),
      ]) {
        expect(
          SyncCoordinator.classifyForTest(err),
          isA<SyncEnablePasswordMismatch>(),
        );
        expect(SyncCoordinator.lastEnableFailure, same(err));
      }

      for (final err in const <Object>[
        SchemaTooNewException(stored: 99, supported: 50),
        SyncLogTooNew('99'),
      ]) {
        expect(
          SyncCoordinator.classifyForTest(err),
          isA<SyncEnableRemoteTooNew>(),
        );
        expect(SyncCoordinator.lastEnableFailure, same(err));
      }

      final other = StateError('boom');
      final trace = StackTrace.current;
      final res = SyncCoordinator.classifyForTest(other, trace);
      expect(
        res,
        isA<SyncEnableFailed>()
            .having((r) => r.error, 'error', same(other))
            .having((r) => r.stackTrace, 'stackTrace', same(trace)),
      );
      expect(SyncCoordinator.lastEnableFailure, same(other));
    });
  });

  test('SyncCoordinator.clearFailures clears snapshot and both log channels', () {
    fake.bakLastFailure.value = Exception('bak');
    fake.bakRemoteTooNew.value = const SchemaTooNewException(
      stored: 99,
      supported: 50,
    );
    fake.lkcLastFailure.value = Exception('lkc');
    fake.lkcTooNew.value = true;
    fake.fileLastFailure.value = Exception('file');
    fake.fileTooNew.value = true;

    SyncCoordinator.clearFailures();

    expect(fake.bakLastFailure.value, isNull);
    expect(fake.bakRemoteTooNew.value, isNull);
    expect(fake.lkcLastFailure.value, isNull);
    expect(fake.lkcTooNew.value, isFalse);
    expect(fake.fileLastFailure.value, isNull);
    expect(fake.fileTooNew.value, isFalse);
  });

  group('SyncCoordinator.statusFor', () {
    test('merges max lastSyncAt across snapshot and active log engine', () {
      fake.bakCheckpointAt = 1000;
      fake.lkcLastSyncAt.value = DateTime.fromMillisecondsSinceEpoch(2500);
      fake.fileLastSyncAt.value = DateTime.fromMillisecondsSinceEpoch(500);

      expect(
        SyncCoordinator.statusFor(SyncDestination.lkc),
        isA<SyncStatusDone>().having((s) => s.lastSyncAt, 'lastSyncAt', 2500),
      );
      expect(
        SyncCoordinator.statusFor(SyncDestination.webdav),
        isA<SyncStatusDone>().having((s) => s.lastSyncAt, 'lastSyncAt', 1000),
      );

      fake.bakCheckpointAt = null;
      expect(
        SyncCoordinator.statusFor(SyncDestination.icloud),
        isA<SyncStatusDone>().having((s) => s.lastSyncAt, 'lastSyncAt', 500),
      );
      expect(
        SyncCoordinator.statusFor(SyncDestination.off),
        isA<SyncStatusIdle>(),
      );
    });

    test('enforces precedence: Running > PasswordMismatch > RemoteTooNew > Failed > Done > Idle', () {
      fake.bakCheckpointAt = 1000;
      fake.fileLastFailure.value = Exception('file err');
      fake.fileTooNew.value = true;
      fake.passwordMismatch.value = const {'webdav:test'};
      fake.fileRunning.value = true;

      // Running beats everything (including via log engine running notifier).
      expect(
        SyncCoordinator.statusFor(SyncDestination.webdav),
        isA<SyncStatusRunning>().having((s) => s.lastSyncAt, 'lastSyncAt', 1000),
      );

      fake.fileRunning.value = false;
      expect(
        SyncCoordinator.statusFor(SyncDestination.webdav),
        isA<SyncStatusPasswordMismatch>(),
      );

      fake.passwordMismatch.value = const {};
      expect(
        SyncCoordinator.statusFor(SyncDestination.webdav),
        isA<SyncStatusRemoteTooNew>(),
      );

      fake.fileTooNew.value = false;
      expect(
        SyncCoordinator.statusFor(SyncDestination.webdav),
        isA<SyncStatusFailed>(),
      );

      // Stale SyncPasswordMismatch in lastFailure is ignored when keyring has no mismatch.
      fake.fileLastFailure.value = const SyncPasswordMismatch('webdav:test');
      expect(
        SyncCoordinator.statusFor(SyncDestination.webdav),
        isA<SyncStatusDone>(),
      );

      // SchemaVersion.readsAhead triggers RemoteTooNew even without channel flags.
      fake.readsAhead = true;
      expect(
        SyncCoordinator.statusFor(SyncDestination.webdav),
        isA<SyncStatusRemoteTooNew>(),
      );
    });
  });

  test('SyncStatusListenable notifies on log running and lastSyncAt updates', () {
    fake.currentDest = SyncDestination.lkc;
    final listenable = SyncStatusListenable();
    addTearDown(listenable.dispose);

    var notifications = 0;
    listenable.addListener(() => notifications++);

    expect(listenable.value, isA<SyncStatusIdle>());

    fake.lkcRunning.value = true;
    expect(notifications, 1);
    expect(listenable.value, isA<SyncStatusRunning>());

    fake.lkcRunning.value = false;
    fake.lkcLastSyncAt.value = DateTime.fromMillisecondsSinceEpoch(4200);
    expect(notifications, 3);
    expect(
      listenable.value,
      isA<SyncStatusDone>().having((s) => s.lastSyncAt, 'lastSyncAt', 4200),
    );

    fake.currentDest = SyncDestination.icloud;
    fake.fileRunning.value = true;
    expect(notifications, 4);
    expect(listenable.value, isA<SyncStatusRunning>());

    fake.fileRunning.value = false;
    fake.fileLastSyncAt.value = DateTime.fromMillisecondsSinceEpoch(9900);
    expect(notifications, 6);
    expect(
      listenable.value,
      isA<SyncStatusDone>().having((s) => s.lastSyncAt, 'lastSyncAt', 9900),
    );
  });
}
