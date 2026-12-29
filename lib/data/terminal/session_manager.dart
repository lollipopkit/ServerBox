import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/utils/coalesced.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/android_service_policy.dart';
import 'package:server_box/data/terminal/ios_live_activity_policy.dart';
import 'package:xterm_plus/core.dart' show ProgramState;

enum TermSessionStatus {
  connecting,
  connected,
  disconnected;

  @override
  String toString() {
    return name.capitalize;
  }
}

/// A running SSH terminal session shown in Android notifications and iOS Live
/// Activities.
class TermSessionInfo {
  final String id;
  final String title; // Usually the server name.
  final String subtitle; // Usually `user@host:port`.

  /// The server the session is on; null for this device. Sessions on one
  /// server are shown as one.
  final String? serverId;
  final int startTimeMs;
  final TermSessionStatus status;

  /// The most urgent thing the session's programs report (OSC 7501 and
  /// friends), and that in words. Null while they report nothing.
  final ProgramState? programState;
  final String? program;

  TermSessionInfo({
    required this.id,
    required this.title,
    required this.subtitle,
    this.serverId,
    required this.startTimeMs,
    required this.status,
    this.programState,
    this.program,
  });

  TermSessionInfo copyWith({
    TermSessionStatus? status,
    String? title,
    String? subtitle,
    (ProgramState?, String?)? program,
  }) => TermSessionInfo(
    id: id,
    title: title ?? this.title,
    subtitle: subtitle ?? this.subtitle,
    serverId: serverId,
    startTimeMs: startTimeMs,
    status: status ?? this.status,
    programState: program == null ? programState : program.$1,
    program: program == null ? this.program : program.$2,
  );

  Map<String, Object> toJson() => {
    'id': id,
    'title': title,
    'subtitle': subtitle,
    'startTimeMs': startTimeMs,
    'status': status.toString(),
    'program': ?program,
  };
}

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

/// The sessions [TermSessionManager] shows, and which one is on screen: the
/// state alone, with nothing of the platforms it is pushed to.
///
/// Each change answers whether anything changed, which is what decides that
/// the notification and the Live Activity are told.
final class TermSessionRegistry {
  final _entries = <String, TermSessionEntry>{};
  String? _activeId;

  /// Every session, by id, in the order they were added.
  Map<String, TermSessionEntry> get entries => UnmodifiableMapView(_entries);

  /// The session on screen, for the iOS Live Activity.
  String? get activeId => _activeId;

  void add(
    TermSessionInfo info,
    VoidCallback disconnect, {
    bool setAsActive = false,
    bool hasTerminal = true,
  }) {
    _entries[info.id] = TermSessionEntry(info, disconnect, hasTerminalUI: hasTerminal);
    if (setAsActive) _activeId = info.id;
  }

  /// [title] and [subtitle] follow an edit that kept the id.
  bool updateStatus(String id, TermSessionStatus status, {String? title, String? subtitle}) {
    final old = _entries[id];
    if (old == null) return false;
    final info = old.info;
    if (info.status == status &&
        (title == null || info.title == title) &&
        (subtitle == null || info.subtitle == subtitle)) {
      return false;
    }
    _entries[id] = TermSessionEntry(
      info.copyWith(status: status, title: title, subtitle: subtitle),
      old.disconnect,
      hasTerminalUI: old.hasTerminalUI,
    );
    return true;
  }

  bool updateProgram(String id, ProgramState? state, String? text) {
    final old = _entries[id];
    if (old == null) return false;
    if (old.info.programState == state && old.info.program == text) return false;
    _entries[id] = TermSessionEntry(
      old.info.copyWith(program: (state, text)),
      old.disconnect,
      hasTerminalUI: old.hasTerminalUI,
    );
    return true;
  }

  /// What the notification and the Live Activity list: one per server, its
  /// status connection and its terminals merged. Each session of this device
  /// is its own.
  List<TermSessionInfo> get shown {
    final byServer = <String, TermSessionInfo>{};
    for (final entry in _entries.values) {
      final info = entry.info;
      final key = info.serverId ?? info.id;
      final seen = byServer[key];
      byServer[key] = seen == null ? info : _merge(seen, info);
    }
    return byServer.values.toList();
  }

  static TermSessionInfo _merge(TermSessionInfo a, TermSessionInfo b) {
    final (programState, program) = _moreUrgent(a, b)
        ? (a.programState, a.program)
        : (b.programState, b.program);
    return TermSessionInfo(
      id: a.id,
      title: a.title,
      subtitle: a.subtitle,
      serverId: a.serverId,
      startTimeMs: math.min(a.startTimeMs, b.startTimeMs),
      // Connected if any is: the server is reachable.
      status: _statusRank(a.status) <= _statusRank(b.status) ? a.status : b.status,
      programState: programState,
      program: program,
    );
  }

  static int _statusRank(TermSessionStatus status) => switch (status) {
    TermSessionStatus.connected => 0,
    TermSessionStatus.connecting => 1,
    TermSessionStatus.disconnected => 2,
  };

  /// Whether [a]'s program report is at least as urgent as [b]'s.
  static bool _moreUrgent(TermSessionInfo a, TermSessionInfo b) {
    final stateA = a.program == null ? null : a.programState;
    final stateB = b.program == null ? null : b.programState;
    if (stateB == null) return true;
    if (stateA == null) return false;
    return stateA.index <= stateB.index;
  }

  /// Of [shown], the one whose programs report the most urgent state, if any
  /// do.
  TermSessionInfo? get mostUrgentProgram {
    TermSessionInfo? best;
    for (final info in shown) {
      if (info.program == null) continue;
      if (best == null || !_moreUrgent(best, info)) best = info;
    }
    return best;
  }

  void remove(String id) {
    _entries.remove(id);
    if (_activeId == id) _activeId = _entries.keys.firstOrNull;
  }

  /// Marks [id] as the session on screen; answers whether it is a session.
  bool setActive(String id, {bool hasTerminal = true}) {
    _activeId = id;
    final old = _entries[id];
    if (old == null) return false;
    _entries[id] = TermSessionEntry(old.info, old.disconnect, hasTerminalUI: hasTerminal);
    return true;
  }

  /// Marks [id]'s terminal as hidden without making another one active.
  bool hideTerminal(String id) {
    final old = _entries[id];
    if (old == null) return false;
    _entries[id] = TermSessionEntry(old.info, old.disconnect, hasTerminalUI: false);
    if (_activeId == id) _activeId = null;
    return true;
  }

  /// Forgets every session.
  void clear() {
    _entries.clear();
    _activeId = null;
  }
}

/// Singleton to track active SSH sessions and sync to Android notifications.
abstract final class TermSessionManager {
  static var _registry = TermSessionRegistry();
  static final _portForwards = <String, PortForwardSessionInfo>{};

  @visibleForTesting
  static TermSessionRegistry get registry => _registry;

  @visibleForTesting
  static Map<String, PortForwardSessionInfo> get portForwards =>
      UnmodifiableMapView(_portForwards);

  static Map<String, TermSessionEntry> get _entries => _registry.entries;
  static String? get _activeId => _registry.activeId;
  static Timer? _updateTimer; // Timer for iOS Live Activity updates
  static var _syncs = Coalesced(() => _push());
  static ValueListenable<bool>? _bgRunListenable;
  static ValueListenable<bool>? _liveActivityListenable;
  static List<VoidCallback> Function()? _detachPortForwardStops;

  /// Registers a hook used by [stopAllConnections] to detach and collect
  /// managed port-forward stop/cancel callbacks before running teardowns.
  static void setPortForwardStopDetacher(
    List<VoidCallback> Function()? detacher,
  ) {
    _detachPortForwardStops = detacher;
  }

  /// What a drain pushes each time: the platforms, outside tests.
  static Future<void> Function() _push = _syncLatest;

  @visibleForTesting
  static set push(Future<void> Function() push) => _push = push;

  /// Back to how the process starts: no sessions, no flags, nothing pending.
  @visibleForTesting
  static void reset() {
    _bgRunListenable?.removeListener(_pushKeepAlive);
    _bgRunListenable = null;
    _liveActivityListenable?.removeListener(syncLiveActivity);
    _liveActivityListenable = null;
    _detachPortForwardStops = null;
    _registry = TermSessionRegistry();
    _portForwards.clear();
    _updateTimer?.cancel();
    _updateTimer = null;
    _syncs.cancelPending();
    _syncs = Coalesced(() => _push());
    _push = _syncLatest;
    _stoodDown = false;
    _backgrounded = false;
    _transferring = false;
    _hasServers = false;
    _lastAndroidPayload = '';
    _lastLiveActivity = null;
  }
  /// How often the timer looks at the Live Activity.
  static const _updateInterval = Duration(seconds: 5);

  static LiveActivitySent? _lastLiveActivity;

  static Future<void> init({VoidCallback? onPortForwardBgCancelled}) async {
    if (isAndroid || isIOS) {
      MethodChans.registerHandler(
        onStopAll: isAndroid ? stopAllConnections : null,
        // The first attempt to start the service raised the permission prompt
        // and was refused by the same call, because asking is asynchronous.
        // This is the answer arriving, and syncing is what asks again.
        onNotificationPermissionGranted: isAndroid
            ? () {
                _lastAndroidPayload = '';
                _sync();
              }
            : null,
        onBackgrounded: isAndroid ? setBackgrounded : null,
        onPortForwardBgCancelled: isIOS ? onPortForwardBgCancelled : null,
      );
    }
    if (isAndroid) {
      _pushKeepAlive();
      _bgRunListenable?.removeListener(_pushKeepAlive);
      final bgRun = Stores.setting.bgRun.listenable();
      _bgRunListenable = bgRun;
      bgRun.addListener(_pushKeepAlive);
    }
    if (isIOS) {
      // Turning the switch off has to take the activity off the lock screen
      // now, not at the next five-second tick — it is a switch about what is
      // readable without unlocking the phone.
      //
      // Listened to here rather than acted on in the settings page, because
      // `StoreSwitch` runs its `callback` *before* writing the new value:
      // anything reading the setting from there reads the old one. A store
      // listener fires on the write.
      _liveActivityListenable?.removeListener(syncLiveActivity);
      final liveActivity = Stores.setting.liveActivity.listenable();
      _liveActivityListenable = liveActivity;
      liveActivity.addListener(syncLiveActivity);
      // A Live Activity can outlive a killed process. Queue cleanup through
      // `_syncs()` so an orphan from the previous run is stopped when no
      // sessions are open, without racing a new session that connected first.
      await _syncs();
    }
  }

  /// Called when Android notification "Stop All" button is pressed
  static void stopAllConnections() {
    _lastAndroidPayload = '';
    // Snapshot all callbacks and clear global state + stand down BEFORE
    // invoking teardowns so re-entrant remove/removePortForward calls cannot
    // observe half-cleared state and try to restart ForegroundService.
    final disconnects = [for (final e in _entries.values) e.disconnect];
    _registry.clear();
    final directForwards = Map<String, VoidCallback>.fromEntries(
      _portForwards.entries.map((e) => MapEntry(e.key, e.value.stop)),
    );
    _portForwards.clear();
    final managedStops =
        _detachPortForwardStops?.call() ?? const <VoidCallback>[];
    // Stand down before running callbacks so re-entrant syncs never restart
    // keep-alive while backgrounded.
    _stoodDown = _backgrounded;
    _pushKeepAlive();

    for (final disconnect in disconnects) {
      try {
        disconnect();
      } catch (e, s) {
        Loggers.app.warning('Failed to disconnect session on Stop All', e, s);
      }
    }
    final stoppedCallbacks = Set<VoidCallback>.identity();
    for (final stop in [...managedStops, ...directForwards.values]) {
      if (!stoppedCallbacks.add(stop)) continue;
      try {
        stop();
      } catch (e, s) {
        Loggers.app.warning('Failed to stop port forward on Stop All', e, s);
      }
    }
    _sync();
  }

  /// Whether the user has asked, from the notification, to be left alone.
  ///
  /// Cleared on the next resume, not on the next connection: it is an answer
  /// about this trip to the background, and coming back to the app is what
  /// ends that.
  static var _stoodDown = false;

  /// The id of [serverId]'s status connection, whichever transport it uses.
  static String statusSessionId(String serverId) => 'server_$serverId';

  /// Whether session [id] is registered.
  static bool contains(String id) => _entries.containsKey(id);

  /// Add a session record and push update to Android.
  static void add({
    required String id,
    required String title,
    String? serverId,

    /// What the title is not enough to tell apart — `user@ip:port` for a
    /// server. Empty where there is nothing to add, which is what a terminal
    /// on this device has.
    String subtitle = '',
    required int startTimeMs,
    required VoidCallback disconnect,
    TermSessionStatus status = TermSessionStatus.connecting,
    bool setAsActive = false,
    bool hasTerminal = true,
  }) {
    final info = TermSessionInfo(
      id: id,
      title: title,
      subtitle: subtitle,
      serverId: serverId,
      startTimeMs: startTimeMs,
      status: status,
    );
    _registry.add(info, disconnect, setAsActive: setAsActive, hasTerminal: hasTerminal);
    _sync();
  }

  static void updateStatus(String id, TermSessionStatus status, {String? title, String? subtitle}) {
    if (_registry.updateStatus(id, status, title: title, subtitle: subtitle)) _sync();
  }

  /// What session [id]'s programs report, for the notification and the Live
  /// Activity: a program waiting is worth reading off the lock screen.
  static void updateProgram(String id, ProgramState? state, String? text) {
    if (_registry.updateProgram(id, state, text)) _sync();
  }

  static void remove(String id) {
    _registry.remove(id);
    _sync();
  }

  static void _sync() {
    unawaited(_syncs());
  }

  /// Re-decides whether a Live Activity should be up, after the setting that
  /// says so has changed.
  ///
  /// The sessions themselves are untouched, so nothing else here notices the
  /// switch moving — and the wrong half of that is the one that matters:
  /// turning it off with a terminal open would otherwise leave the activity on
  /// the lock screen until the session ended.
  ///
  /// Also when the app comes to the front: iOS refuses to raise an activity
  /// for an app behind another, and does not say so, so what was sent then
  /// does not count.
  static void syncLiveActivity() {
    if (!isIOS) return;
    _lastLiveActivity = null;
    _sync();
  }

  /// Whether the activity is paused, from its native `onPause`/`onResume`.
  ///
  /// `onPause` is the last moment Android 12+ lets an app *start* a foreground
  /// service; Flutter's `paused` comes later, from `onStop`. Flutter's
  /// `inactive` and `resumed` are not used: they also follow window focus, so
  /// a pulled-down notification shade would read as leaving.
  static var _backgrounded = false;

  static void setBackgrounded(bool value) {
    if (_backgrounded == value) return;
    _backgrounded = value;
    // Coming back to the app ends a stand-down: it was an answer about being
    // in the background, and the user is not there any more.
    if (!value) _stoodDown = false;
    _sync();
  }

  /// Registers or updates an active port forward for Android's foreground
  /// service notification and keep-alive policy.
  static void setPortForward(PortForwardSessionInfo info) {
    _portForwards[info.key] = info;
    if (isAndroid || _push != _syncLatest) {
      _pushKeepAlive();
      _sync();
    }
  }

  /// Removes an active port forward from Android's foreground service state.
  static void removePortForward(String key) {
    if (_portForwards.remove(key) == null) return;
    if (isAndroid || _push != _syncLatest) {
      _pushKeepAlive();
      _sync();
    }
  }

  /// Clears all port forwards tracked by Android's foreground service state.
  static void clearPortForwards() {
    if (_portForwards.isEmpty) return;
    _portForwards.clear();
    if (isAndroid || _push != _syncLatest) {
      _pushKeepAlive();
      _sync();
    }
  }

  /// Whether the process must stay out of the freezer right now.
  ///
  /// Four reasons, any of which is enough: an active terminal/status session,
  /// an active port forward, a file transfer in progress, or the app being
  /// backgrounded with [SettingStore.bgRun] enabled and a server configured.
  @visibleForTesting
  static bool get serviceWantedForTesting => _serviceWanted;

  @visibleForTesting
  static bool get keepAliveWantedForTesting => _keepAliveWanted;

  static bool get _serviceWanted =>
      _entries.isNotEmpty ||
      _portForwards.isNotEmpty ||
      _transferring ||
      (_backgrounded && !_stoodDown && _keepAliveWanted);

  static var _transferring = false;

  /// Whether any file transfer is running, as `AndroidSystemSync` sees them.
  static void setTransferring(bool value) {
    if (_transferring == value) return;
    _transferring = value;
    _sync();
  }

  static var _hasServers = false;

  /// Whether any server is configured, as `AndroidSystemSync` sees them.
  static void setHasServers(bool value) {
    if (_hasServers == value) return;
    _hasServers = value;
    _pushKeepAlive();
    _sync();
  }

  static bool get _bgRunEnabled =>
      getIt.isRegistered<SettingStore>() && Stores.setting.bgRun.fetch();

  /// Keeping the process alive in the background is for the servers (when
  /// `bgRun` is on) and for any active port forwards so `MainActivity.onPause`
  /// promotes `ForegroundService` even if the initial Dart IPC is still in
  /// flight.
  static bool get _keepAliveWanted =>
      (_hasServers && _bgRunEnabled) || _portForwards.isNotEmpty;

  /// Encodes the Android `ForegroundService` payload for current sessions and
  /// active port forwards.
  @visibleForTesting
  static String buildAndroidPayload() => jsonEncode({
    'sessions': [
      for (final e in _registry.shown) e.toJson(),
      for (final pf in _portForwards.values) pf.toAndroidSessionJson(),
    ],
    // Tells the service that an empty list is not the same as "nothing to do"
    // while background execution is wanted.
    'keepAlive': _serviceWanted,
  });

  /// The native side starts the keep-alive on `onPause` from this: the
  /// `activityPaused` round trip can land after the app is background.
  static void _pushKeepAlive() {
    if (!isAndroid) return;
    unawaited(MethodChans.setKeepAliveInBackground(_keepAliveWanted));
  }

  static var _lastAndroidPayload = '';

  static Future<void> _syncLatest() async {
    // Android: update foreground service notifications
    if (isAndroid) {
      final initialWanted = _serviceWanted;
      final initialKeepInBackground = _hasServers && _bgRunEnabled;
      // No query is needed for an update; when `bgRun` is off and all active
      // sessions/forwards/transfers have ended, allow stopping even while
      // backgrounded so no dead notification lingers.
      final mayStop = !_backgrounded || _stoodDown || !initialKeepInBackground;
      final running = !initialWanted && mayStop
          ? await MethodChans.isServiceRunning()
          : false;
      // Re-read live flags after awaiting the platform query so a transfer,
      // session, or port forward started in flight cannot be cancelled by a
      // stale `stopService()` decision.
      final wanted = _serviceWanted;
      final keepInBackground = _hasServers && _bgRunEnabled;
      switch (decideAndroidSessionServiceAction(
        wanted: wanted,
        running: running,
        backgrounded: _backgrounded,
        stoodDown: _stoodDown,
        keepInBackground: keepInBackground,
      )) {
        case AndroidSessionServiceAction.update:
          final payload = buildAndroidPayload();
          // Skip redundant IPC when payload matches AND service is still alive
          // so external stops (timeout, notification stop) always recover.
          final shouldSend =
              payload != _lastAndroidPayload ||
              !(await MethodChans.isServiceRunning());
          if (shouldSend) {
            final ok = await MethodChans.updateSessions(payload);
            if (ok) {
              _lastAndroidPayload = payload;
            } else {
              _lastAndroidPayload = '';
            }
          }
        case AndroidSessionServiceAction.stop:
          _lastAndroidPayload = '';
          // Serialized through the service itself, so a pending foreground
          // start is promoted before the stop command is handled.
          await MethodChans.stopService();
        case AndroidSessionServiceAction.none:
          break;
      }
    }

    // iOS: manage Live Activity timer
    if (isIOS) {
      switch (decideIosLiveActivityAction(
        hasSessions: _entries.isNotEmpty,
        enabled: Stores.setting.liveActivity.fetch(),
      )) {
        case IosLiveActivityAction.stop:
          _updateTimer?.cancel();
          _updateTimer = null;
          _lastLiveActivity = null;
          await MethodChans.stopLiveActivity();
        case IosLiveActivityAction.update:
          // Start timer if not already running
          _updateTimer ??= Timer.periodic(_updateInterval, (_) => _sync());
          // Immediately update for immediate feedback
          await _updateLiveActivity();
      }
    }
  }

  static Future<void> _updateLiveActivity() async {
    if (!isIOS || _entries.isEmpty) return;

    final shown = _registry.shown;
    final connectionCount = shown.length;
    // The one on screen, for whether a terminal is.
    final entry = _entries[_activeId] ?? _entries.values.first;

    if (connectionCount == 1) {
      // Single connection: show hostname
      final info = shown.single;
      final program = info.program;
      final payload = jsonEncode({
        ...info.toJson(),
        // In place of the address: what the session is doing is the more
        // useful line on a lock screen, and the widget has one.
        'subtitle': ?program,
        'hasTerminal': entry.hasTerminalUI,
        'connectionCount': connectionCount,
      });
      await _sendLiveActivity(payload);
    } else {
      // Several at once: the count in the title, and which ones under it.
      //
      // The subtitle used to be a fixed "Multiple SSH sessions active", which
      // said SSH about whatever was open — two shells inside the Linux
      // userland on this device included, where nothing is connected to
      // anything. Their names say what they are without having to classify
      // them, and the widget holds them to one line.
      //
      // The title here is ignored: `LiveActivityManager` localizes it, so that
      // it follows the language the widget renders in rather than the one the
      // app was in when this ran.
      final payload = jsonEncode({
        'id': 'multi_connections',
        'title': '$connectionCount',
        'subtitle': switch (_registry.mostUrgentProgram) {
          final urgent? => '${urgent.title}: ${urgent.program}',
          null => shown.map((e) => e.title).join(' · '),
        },
        'startTimeMs': shown.map((e) => e.startTimeMs).reduce(math.min),
        'status': TermSessionStatus.connected.toString(),
        'hasTerminal': entry.hasTerminalUI,
        'connectionCount': connectionCount,
      });
      await _sendLiveActivity(payload);
    }
  }

  static Future<void> _sendLiveActivity(String payload) async {
    final now = DateTime.now();
    if (!sendsLiveActivity(payload, last: _lastLiveActivity, now: now)) return;
    _lastLiveActivity = (payload: payload, at: now);
    await MethodChans.updateLiveActivity(payload);
  }

  /// Mark which session is actively displayed in UI (for iOS Live Activity).
  static void setActive(String id, {bool hasTerminal = true}) {
    if (_registry.setActive(id, hasTerminal: hasTerminal)) _sync();
  }

  /// Mark a session's terminal UI as hidden without promoting it to active.
  static void hideTerminal(String id) {
    if (_registry.hideTerminal(id)) _sync();
  }
}

/// One session as [TermSessionRegistry] holds it.
class TermSessionEntry {
  final TermSessionInfo info;
  final VoidCallback disconnect;
  final bool hasTerminalUI;
  TermSessionEntry(this.info, this.disconnect, {this.hasTerminalUI = true});
}
