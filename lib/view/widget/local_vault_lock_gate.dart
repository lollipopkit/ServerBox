import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/store/local_vault_service.dart';

/// Enforces Mode 1A (passphrase vault) lock overlay and idle auto-lock across
/// the whole app tree on all native platforms.
class LocalVaultLockGate extends StatefulWidget {
  const LocalVaultLockGate({
    super.key,
    required this.unlockBuilder,
    required this.child,
  });

  /// Builds the full-screen unlock view displayed whenever Mode 1A is locked.
  final WidgetBuilder unlockBuilder;
  final Widget child;

  @override
  State<LocalVaultLockGate> createState() => _LocalVaultLockGateState();
}

class _LocalVaultLockGateState extends State<LocalVaultLockGate>
    with WidgetsBindingObserver {
  Timer? _idleTimer;
  DateTime? _lastActivityAt;
  bool _wasLocked = false;
  bool _focusSyncScheduled = false;
  TextEditingController? _trackedController;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_onKeyEvent);
    FocusManager.instance.addListener(_syncFocusedController);
    LocalVaultService.userActivity.addListener(_onExternalActivity);
    LocalVault.status.addListener(_onVaultStatusChanged);
    LocalVaultService.autoLock.addListener(_syncTimer);
    _wasLocked = _isMode1ALocked(LocalVault.status.value);
    _scheduleFocusSync();
    _syncTimer();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onKeyEvent);
    FocusManager.instance.removeListener(_syncFocusedController);
    LocalVaultService.userActivity.removeListener(_onExternalActivity);
    _detachController();
    LocalVault.status.removeListener(_onVaultStatusChanged);
    LocalVaultService.autoLock.removeListener(_syncTimer);
    _idleTimer?.cancel();
    super.dispose();
  }

  void _scheduleFocusSync() {
    if (_focusSyncScheduled) return;
    _focusSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusSyncScheduled = false;
      if (mounted) _syncFocusedController();
    });
  }

  void _syncFocusedController() {
    // During a frame build (e.g. swapping a keyed MaterialApp on locale
    // change), the previous primaryFocus context may be deactivated until
    // `finalizeTree()` finishes; defer lookup until post-frame.
    if (WidgetsBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      _scheduleFocusSync();
      return;
    }
    final ctx = FocusManager.instance.primaryFocus?.context;
    EditableTextState? editable;
    if (ctx != null && ctx.mounted) {
      if (ctx is StatefulElement && ctx.state is EditableTextState) {
        editable = ctx.state as EditableTextState;
      } else {
        editable = ctx.findAncestorStateOfType<EditableTextState>();
      }
    }
    final next = (editable != null && editable.mounted)
        ? editable.widget.controller
        : null;
    if (identical(_trackedController, next)) return;
    _detachController();
    if (next == null) return;
    _trackedController = next;
    next.addListener(_onTextEdited);
  }

  void _detachController() {
    final controller = _trackedController;
    _trackedController = null;
    // `ChangeNotifier.removeListener` is explicitly safe even after `dispose()`.
    controller?.removeListener(_onTextEdited);
  }

  void _onTextEdited() {
    if (mounted && !LocalVault.isLocked) _onUserActivity();
  }

  void _onExternalActivity() {
    if (!LocalVault.isLocked) _onUserActivity();
  }

  bool _isMode1ALocked(LocalVaultStatus st) =>
      st.mode == LocalVaultMode.passphrase && st.locked;

  void _onVaultStatusChanged() {
    final nowLocked = _isMode1ALocked(LocalVault.status.value);
    if (nowLocked && !_wasLocked) {
      FocusManager.instance.primaryFocus?.unfocus();
    }
    _wasLocked = nowLocked;
    _syncTimer();
  }

  void _syncTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
    final st = LocalVault.status.value;
    if (st.mode != LocalVaultMode.passphrase || st.locked) {
      _lastActivityAt = null;
      return;
    }
    final duration = LocalVaultService.autoLock.value.idleDuration;
    if (duration == null) {
      _lastActivityAt = null;
      return;
    }
    _lastActivityAt = DateTime.now();
    _idleTimer = Timer(duration, _lockIfIdle);
  }

  void _lockIfIdle() {
    if (LocalVault.mode == LocalVaultMode.passphrase && !LocalVault.isLocked) {
      unawaited(LocalVaultService.lockNow());
    }
  }

  void _onUserActivity() {
    if (_idleTimer == null) return;
    _syncTimer();
  }

  bool _onKeyEvent(KeyEvent event) {
    if (event is KeyDownEvent && !LocalVault.isLocked) {
      _onUserActivity();
    }
    return false;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final st = LocalVault.status.value;
    if (st.mode != LocalVaultMode.passphrase || st.locked) return;
    final duration = LocalVaultService.autoLock.value.idleDuration;
    final last = _lastActivityAt;
    if (duration != null &&
        last != null &&
        DateTime.now().difference(last) >= duration) {
      _lockIfIdle();
    }
  }

  @override
  Widget build(BuildContext context) {
    return LocalVault.status.listenVal((status) {
      final locked = _isMode1ALocked(status);
      return Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _onUserActivity(),
        onPointerSignal: (_) => _onUserActivity(),
        child: Stack(
          fit: StackFit.expand,
          children: [
            FocusScope(
              canRequestFocus: !locked,
              child: ExcludeSemantics(
                excluding: locked,
                child: AbsorbPointer(absorbing: locked, child: widget.child),
              ),
            ),
            // System back buttons & Android 14+ predictive back gestures are
            // intercepted ahead of [MaterialApp] in [_MyAppState].
            if (locked)
              Positioned.fill(
                child: FocusScope(
                  autofocus: true,
                  child: Overlay.wrap(
                    child: Material(
                      color: Theme.of(context).colorScheme.surface,
                      child: Builder(builder: widget.unlockBuilder),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    });
  }
}
