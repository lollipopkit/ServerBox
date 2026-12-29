import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/service/in_flight_work.dart';
import 'package:server_box/data/terminal/session_manager.dart';

/// Metadata for a single active port forward shared with mobile platform
/// background keep-alive surfaces (Android `ForegroundService` notification and
/// iOS 26 `BGContinuedProcessingTask` progress UI).
final class PortForwardSessionInfo {
  const PortForwardSessionInfo({
    required this.key,
    required this.serverId,
    required this.serverName,
    required this.name,
    required this.displayAddr,
    required this.startTimeMs,
    required this.stop,
  });

  final String key;
  final String serverId;
  final String serverName;
  final String name;
  final String displayAddr;
  final int startTimeMs;
  final VoidCallback stop;

  String get notificationTitle {
    final trimmedServer = serverName.trim();
    final trimmedName = name.trim();
    if (trimmedServer.isEmpty) {
      return trimmedName.isEmpty ? libL10n.portForward : trimmedName;
    }
    if (trimmedName.isEmpty || trimmedName == trimmedServer) {
      return trimmedServer;
    }
    return '$trimmedServer · $trimmedName';
  }

  Map<String, Object> toAndroidSessionJson() => {
    'id': 'pf:$key',
    'title': notificationTitle,
    'subtitle': '',
    'startTimeMs': startTimeMs,
    'status': TermSessionStatus.connected.toString(),
    'program': displayAddr,
  };
}

typedef PortForwardBgTaskSync =
    Future<void> Function({
      required bool active,
      required String title,
      required String subtitle,
      required int transferredBytes,
    });

/// Coordinates mobile background keep-alive across all active port forwards:
///
/// - **Android**: Registers active forwards with [TermSessionManager] so
///   `ForegroundService` keeps the process out of the Android App Freezer even
///   when `bgRun` is off and no terminal session is open, surfaces active
///   forwards in the ongoing notification, and stops them cleanly on
///   "Disconnect All".
/// - **iOS**: Holds [InFlightWork] (`beginBackgroundTask`) on every iOS version
///   for brief background transitions, and on iOS 26+ syncs a
///   `BGContinuedProcessingTask` with monotonic transferred-byte progress and
///   system-UI cancellation via [MethodChans.syncPortForwardBgTask].
abstract final class PortForwardKeepAlive {
  static final _entries = <String, ({Object token, PortForwardSessionInfo info})>{};
  static final _pendingCancels = <Object, VoidCallback>{};
  static VoidCallback? _inFlightRelease;
  static int _transferredBytes = 0;
  static Timer? _bytesTimer;
  static DateTime? _lastProgressSyncAt;
  static DateTime Function() _clock = DateTime.now;
  static PortForwardBgTaskSync _iosBgSync = MethodChans.syncPortForwardBgTask;
  static bool _iosBgSyncOverridden = false;

  /// Caps iOS `BGContinuedProcessingTask` progress IPC updates during sustained
  /// traffic so high-throughput tunnels never flood the platform channel.
  static const iosProgressThrottle = Duration(seconds: 1);

  /// Whether at least one port forward is currently active.
  static bool get hasActive => _entries.isNotEmpty;

  /// Returns a byte recorder only when iOS background-task progress tracking
  /// is active (iOS runtime or test override), avoiding per-chunk overhead on
  /// Android and desktop tunnels.
  static void Function(int bytes)? get byteRecorder =>
      (isIOS || _iosBgSyncOverridden) ? recordBytes : null;

  @visibleForTesting
  static int get activeCount => _entries.length;

  @visibleForTesting
  static int get transferredBytes => _transferredBytes;

  @visibleForTesting
  static set iosBgTaskSync(PortForwardBgTaskSync fn) {
    _iosBgSync = fn;
    _iosBgSyncOverridden = true;
  }

  @visibleForTesting
  static set clock(DateTime Function() fn) => _clock = fn;

  /// Tracks an in-flight port-forward start without activating background
  /// keep-alive yet, so [stopAll] / Android "Stop All" cancels pending
  /// connection attempts before they can bind or register afterward.
  static VoidCallback registerPending(VoidCallback cancel) {
    final token = Object();
    _pendingCancels[token] = cancel;
    var released = false;
    return () {
      if (released) return;
      released = true;
      _pendingCancels.remove(token);
    };
  }

  /// Registers an active port forward and returns an idempotent release handle.
  ///
  /// The returned handle is scoped to this specific activation token, so
  /// releasing a superseded activation after a restart can never accidentally
  /// unregister the newer forward.
  static VoidCallback register({
    required String key,
    required String serverId,
    required String serverName,
    required String name,
    required String displayAddr,
    required VoidCallback stop,
  }) {
    final token = Object();
    final info = PortForwardSessionInfo(
      key: key,
      serverId: serverId,
      serverName: serverName,
      name: name,
      displayAddr: displayAddr,
      startTimeMs: _clock().millisecondsSinceEpoch,
      stop: stop,
    );
    final wasEmpty = _entries.isEmpty;
    _entries[key] = (token: token, info: info);
    if (wasEmpty) {
      _transferredBytes = 0;
      _lastProgressSyncAt = null;
      _inFlightRelease ??= InFlightWork.hold();
    }
    TermSessionManager.setPortForward(info);
    _syncIosBgTask();

    var released = false;
    return () {
      if (released) return;
      released = true;
      final current = _entries[key];
      if (current == null || !identical(current.token, token)) return;
      _entries.remove(key);
      TermSessionManager.removePortForward(key);
      if (_entries.isEmpty) {
        _releaseWhenEmpty();
      }
      _syncIosBgTask();
    };
  }

  /// Updates the displayed server name on any active port forwards belonging to
  /// [serverId] after the user edits that server's name.
  static void updateServerName(String serverId, String serverName) {
    var changed = false;
    for (final key in _entries.keys.toList()) {
      final entry = _entries[key]!;
      if (entry.info.serverId != serverId ||
          entry.info.serverName == serverName) {
        continue;
      }
      final updated = PortForwardSessionInfo(
        key: entry.info.key,
        serverId: entry.info.serverId,
        serverName: serverName,
        name: entry.info.name,
        displayAddr: entry.info.displayAddr,
        startTimeMs: entry.info.startTimeMs,
        stop: entry.info.stop,
      );
      _entries[key] = (token: entry.token, info: updated);
      TermSessionManager.setPortForward(updated);
      changed = true;
    }
    if (changed) _syncIosBgTask();
  }

  /// Records bytes forwarded in either direction to drive iOS 26
  /// `BGContinuedProcessingTask` progress updates (throttled to at most once
  /// per [iosProgressThrottle]).
  static void recordBytes(int bytes) {
    if (bytes <= 0 || _entries.isEmpty) return;
    _transferredBytes += bytes;
    if (!isIOS && !_iosBgSyncOverridden) return;
    if (_bytesTimer?.isActive ?? false) return;
    final now = _clock();
    final last = _lastProgressSyncAt;
    if (last == null) {
      _syncIosBgTask();
      return;
    }
    final elapsed = now.difference(last);
    if (elapsed.isNegative || elapsed >= iosProgressThrottle) {
      _syncIosBgTask();
      return;
    }
    final remaining = iosProgressThrottle - elapsed;
    _bytesTimer = Timer(remaining, () {
      _bytesTimer = null;
      if (_entries.isNotEmpty) _syncIosBgTask();
    });
  }

  /// Clears all keep-alive entries and pending starts, returning their stop/
  /// cancel callbacks without invoking them yet, so callers like
  /// `TermSessionManager.stopAllConnections` can finish updating global state
  /// before running re-entrant teardowns.
  static List<VoidCallback> detachAllStops() {
    final stops = [
      for (final e in _entries.values) e.info.stop,
      ..._pendingCancels.values,
    ];
    _entries.clear();
    _pendingCancels.clear();
    _releaseWhenEmpty();
    _syncIosBgTask();
    return stops;
  }

  /// Stops every active port forward (triggered by iOS 26's system task cancel
  /// button or Android's notification "Disconnect All" action).
  static void stopAll({bool syncSessionManager = true}) {
    final stops = detachAllStops();
    if (syncSessionManager) {
      TermSessionManager.clearPortForwards();
    }
    for (final stop in stops) {
      try {
        stop();
      } catch (e, s) {
        Loggers.app.warning('Failed to stop port forward', e, s);
      }
    }
  }

  static void _releaseWhenEmpty() {
    _bytesTimer?.cancel();
    _bytesTimer = null;
    _transferredBytes = 0;
    _lastProgressSyncAt = null;
    final release = _inFlightRelease;
    _inFlightRelease = null;
    release?.call();
  }

  static void _syncIosBgTask() {
    if (!isIOS && !_iosBgSyncOverridden) return;
    if (_entries.isEmpty) {
      unawaited(
        _iosBgSync(active: false, title: '', subtitle: '', transferredBytes: 0),
      );
      return;
    }
    _lastProgressSyncAt = _clock();
    final (title, subtitle) = _formatIosTaskCopy();
    unawaited(
      _iosBgSync(
        active: true,
        title: title,
        subtitle: subtitle,
        transferredBytes: _transferredBytes,
      ),
    );
  }

  static (String title, String subtitle) _formatIosTaskCopy() {
    final count = _entries.length;
    final bytesSuffix =
        _transferredBytes > 0 ? ' · ${_transferredBytes.bytes2Str}' : '';
    if (count == 1) {
      final info = _entries.values.first.info;
      final title = info.name.trim().isEmpty
          ? libL10n.portForward
          : '${libL10n.portForward} · ${info.name.trim()}';
      return (title, '${info.displayAddr}$bytesSuffix');
    }
    final titles = _entries.values
        .map((e) => e.info.notificationTitle)
        .toSet()
        .join(' · ');
    return ('${libL10n.portForward} ($count)', '$titles$bytesSuffix');
  }

  @visibleForTesting
  static void reset() {
    _entries.clear();
    _pendingCancels.clear();
    _releaseWhenEmpty();
    _clock = DateTime.now;
    _iosBgSync = MethodChans.syncPortForwardBgTask;
    _iosBgSyncOverridden = false;
  }
}
