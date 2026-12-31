import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:server_box/data/file/backend/local.dart';
import 'package:server_box/data/file/transfer.dart';
import 'package:server_box/data/file/transfer_status.dart';
import 'package:server_box/data/model/file/file_backend.dart';
import 'package:server_box/data/model/file/file_ref.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

part 'file_transfer.freezed.dart';
part 'file_transfer.g.dart';

@freezed
abstract class FileTransferState with _$FileTransferState {
  const factory FileTransferState({
    @Default(<FileTransferStatus>[]) List<FileTransferStatus> transfers,
    @Default(0) int revision,
  }) = _FileTransferState;
}

/// Every transfer this app has been asked to run, wherever its two ends are.
@Riverpod(keepAlive: true)
class FileTransferNotifier extends _$FileTransferNotifier {
  /// Caps concurrent transfer workers/streams so bulk transfers do not spawn
  /// dozens of Isolates, RustLib runtimes, and SSH sessions simultaneously.
  static const maxConcurrent = 4;

  List<FileTransferStatus> _transfers = const [];
  final List<FileTransferStatus> _queue = [];
  final Set<FileTransferStatus> _active = {};

  @override
  FileTransferState build() {
    ref.onDispose(_disposeTrackedTransfers);
    return const FileTransferState();
  }

  FileTransferStatus? get(int id) {
    try {
      return state.transfers.singleWhere((element) => element.id == id);
    } catch (e) {
      return null;
    }
  }

  /// [completer] is answered when the transfer ends, with whether it finished.
  /// A cancellation removes the row, so a caller that read [get] alone could
  /// not tell one from a success.
  int add(
    FileTransfer job, {
    Completer<bool>? completer,
    @visibleForTesting FileBackend Function(FileRef ref)? backendFactory,
  }) {
    final status = FileTransferStatus(
      notifyListeners: _notifyUpdated,
      completer: completer,
      job: job,
      autoStart: false,
      backendFactory: backendFactory,
    );
    _setTransfers([...state.transfers, status]);
    _queue.add(status);
    _drainQueue();
    return status.id;
  }

  void _drainQueue() {
    while (_active.length < maxConcurrent && _queue.isNotEmpty) {
      final next = _queue.removeAt(0);
      if (!state.transfers.contains(next)) continue;
      _active.add(next);
      next.start();
      unawaited(
        next.settled.whenComplete(() {
          _active.remove(next);
          if (!ref.mounted) return;
          _notifyLocalProvider(next);
          _tellPlugins(next);
          _drainQueue();
        }),
      );
    }
  }

  void _notifyLocalProvider(FileTransferStatus ended) {
    final onMutated = LocalFileBackend.onMutated;
    // Notify on finished transfers, committed destinations cancelled before
    // emitting `finished`, and errors (e.g. MoveConflictException or
    // ReplacedAsideException) where local disk state may have changed; skip
    // transfers cancelled before committing anything.
    if (onMutated == null ||
        (ended.status != FileTransferStage.finished &&
            ended.error == null &&
            !ended.committedToDestination)) {
      return;
    }
    String targetDir(LocalFileRef ref) =>
        LocalFileBackend.nativePath(ended.job.isDir ? ref.path : ref.parentPath);
    if (ended.job.to case final LocalFileRef to) {
      onMutated(targetDir(to));
    }
    if (ended.job.move) {
      if (ended.job.from case final LocalFileRef from) {
        onMutated(targetDir(from));
      }
    }
  }

  /// A transfer someone cancelled ended with neither.
  void _tellPlugins(FileTransferStatus ended) {
    final ok = ended.status == FileTransferStage.finished;
    if (!ok && ended.error == null) return;
    unawaited(
      ref.read(pluginHookDispatcherProvider).tell(
        container: ref.container,
        event: ffi.PluginHookEvent.transferFinished(
          fromServer: _transferServerId(ended.job.from),
          toServer: _transferServerId(ended.job.to),
          directory: ended.job.isDir,
          ok: ok,
        ),
      ),
    );
  }

  /// Local device endpoints report `null` (empty `server-id`) in transfer hooks,
  /// even when [LocalFileRef.guardServerId] is set for `file-delete` guards.
  String? _transferServerId(FileRef ref) =>
      ref is LocalFileRef ? null : ref.serverId;

  Set<FileTransferStatus> _trackedTransfers() => {
    ..._transfers,
    ..._queue,
    ..._active,
  };

  void _disposeTrackedTransfers() {
    final tracked = _trackedTransfers();
    _transfers = const [];
    _queue.clear();
    _active.clear();
    for (final item in tracked) {
      item.dispose();
    }
  }

  void dispose() {
    _disposeTrackedTransfers();
    if (ref.mounted) _setTransfers([]);
  }

  void cancel(int id) {
    final idx = state.transfers.indexWhere((e) => e.id == id);
    if (idx < 0 || idx >= state.transfers.length) {
      Loggers.app.fine('FileTransferNotifier.cancel: id $id not found');
      return;
    }
    final item = state.transfers[idx];
    // A transfer swapping in a replaced tree finishes or fails on its own;
    // its row stays so that end, and any error naming where the old tree is,
    // is still shown.
    if (!item.cancel()) return;
    _queue.remove(item);
    // Keep active inline transfers accounted for until `item.settled` fires
    // (after their backends close), so concurrency slots are not reused early.
    if (item.isSettled) {
      _active.remove(item);
    }
    final next = List<FileTransferStatus>.from(state.transfers)..removeAt(idx);
    _setTransfers(next);
    _drainQueue();
  }

  /// Returns all Tailscale account IDs referenced by currently active transfers.
  Set<String> activeTailscaleAccountIds() {
    final ids = <String>{};
    void collect(FileRef ref) {
      switch (ref) {
        case LocalFileRef():
          break;
        case MonitorFileRef():
          ids.addAll(ref.tailscaleAccountIds);
        case SshFileRef(:final creds):
          ids.addAll(creds.tailscaleAccountIds);
      }
    }

    for (final item in _trackedTransfers()) {
      collect(item.job.from);
      collect(item.job.to);
      collect(item.activeJob.from);
      collect(item.activeJob.to);
    }
    return ids;
  }

  /// Cancels any active transfer whose SSH or Monitor endpoint references
  /// [accountId] so background workers stop using a deleted Tailscale account.
  ///
  /// Returns a [Future] that completes once any committing transfer (currently
  /// swapping in a replaced tree) has finished or failed, so node teardown does
  /// not cut off an in-progress tree swap. When [account] (or an embedded
  /// transfer snapshot) is available, committing transfers receive a route
  /// token scoped exclusively to that transfer until it settles.
  Future<void> cancelUsingTailscaleAccount(
    String accountId, {
    TailscaleAccount? account,
  }) {
    final targetId = accountId.trim();
    if (targetId.isEmpty) return Future<void>.value();
    TailscaleAccount? embeddedAccount(FileRef ref) => switch (ref) {
      LocalFileRef() => null,
      MonitorFileRef(:final routeGraph, :final tailscale) =>
        routeGraph.tailscaleAccounts[accountId] ??
            routeGraph.tailscaleAccounts.values
                .where((a) => a.id.trim() == targetId)
                .firstOrNull ??
            (tailscale?.account.id.trim() == targetId
                ? tailscale!.account
                : null),
      SshFileRef(:final creds) =>
        creds.routeGraph.tailscaleAccounts[accountId] ??
            creds.routeGraph.tailscaleAccounts.values
                .where((a) => a.id.trim() == targetId)
                .firstOrNull,
    };
    bool usesAccount(FileRef ref) => switch (ref) {
      LocalFileRef() => false,
      MonitorFileRef() => ref.tailscaleAccountIds.contains(targetId),
      SshFileRef(:final creds) => creds.tailscaleAccountIds.contains(targetId),
    };
    final matching = [
      for (final item in _trackedTransfers())
        if (usesAccount(item.job.from) ||
            usesAccount(item.job.to) ||
            usesAccount(item.activeJob.from) ||
            usesAccount(item.activeJob.to))
          item,
    ];
    final pendingCommitting = <Future<void>>[];
    final cancelledIds = <int>{};
    for (final item in matching) {
      final stoppedNow = item.cancel();
      if (stoppedNow) {
        cancelledIds.add(item.id);
      }
      if (!stoppedNow || !item.isSettled) {
        final routeAccount =
            account ??
            embeddedAccount(item.activeJob.from) ??
            embeddedAccount(item.activeJob.to) ??
            embeddedAccount(item.job.from) ??
            embeddedAccount(item.job.to);
        if (routeAccount != null) {
          item.retainTailscaleRoute(routeAccount);
        }
        pendingCommitting.add(item.settled);
      }
    }
    if (cancelledIds.isNotEmpty) {
      _queue.removeWhere((item) => cancelledIds.contains(item.id));
      _active.removeWhere(
        (item) => cancelledIds.contains(item.id) && item.isSettled,
      );
      final remaining = state.transfers
          .where((item) => !cancelledIds.contains(item.id))
          .toList();
      _setTransfers(remaining);
      _drainQueue();
    }
    return pendingCommitting.isEmpty
        ? Future<void>.value()
        : Future.wait(pendingCommitting).then((_) {});
  }

  /// Removes all transfers that are no longer running (finished or failed).
  void clearFinished() {
    final remaining = <FileTransferStatus>[];
    var changed = false;
    for (final item in state.transfers) {
      final isRunning =
          item.status != FileTransferStage.finished && item.error == null;
      if (isRunning) {
        remaining.add(item);
      } else {
        item.dispose();
        changed = true;
      }
    }
    if (changed) _setTransfers(remaining);
  }

  void refreshTransferSpeeds([DateTime? now]) {
    final sampleTime = now ?? DateTime.now();
    var changed = false;
    for (final item in state.transfers) {
      changed = item.refreshSpeed(sampleTime) || changed;
    }
    if (changed) _notifyUpdated();
  }

  void _setTransfers(List<FileTransferStatus> transfers) {
    _transfers = transfers;
    state = state.copyWith(transfers: transfers, revision: state.revision + 1);
  }

  void _notifyUpdated() {
    if (!ref.mounted) return;
    // FileTransferStatus is mutable, so bump revision to make updates
    // observable.
    state = state.copyWith(
      transfers: List<FileTransferStatus>.from(state.transfers),
      revision: state.revision + 1,
    );
  }
}
