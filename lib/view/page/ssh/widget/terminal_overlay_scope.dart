import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xterm_plus/core.dart';
import 'package:xterm_plus/ui.dart';

/// Coordinates same-route transient overlays (such as the narrow overflow menu)
/// with `SSHPage`'s Android Back `PopScope`, so Back dismisses the open menu
/// without also sending an ESC key to the remote terminal.
abstract final class TerminalTransientOverlay {
  static final List<VoidCallback> _dismissers = [];
  static bool _consumedThisTick = false;

  static void register(VoidCallback dismiss) {
    if (!_dismissers.contains(dismiss)) _dismissers.add(dismiss);
  }

  static void unregister(VoidCallback dismiss) {
    _dismissers.remove(dismiss);
  }

  /// Dismisses the topmost transient overlay if any and returns `true` for the
  /// entire synchronous pop tick so sibling `PopScope` handlers skip their own
  /// fallback action (e.g. sending ESC to SSH).
  static bool consumeBack() {
    if (_consumedThisTick) return true;
    if (_dismissers.isEmpty) return false;
    _consumedThisTick = true;
    scheduleMicrotask(() => _consumedThisTick = false);
    _dismissers.last();
    return true;
  }
}

/// Describes the floating top-island overlay geometry on narrow phone layouts.
///
/// When [active] is `true`, the terminal canvas extends behind both the
/// transparent system status bar and the floating header islands:
/// - In normal shell mode (`!terminal.isUsingAltBuffer`), [TerminalOverlayViewport]
///   fills the entire screen height from `y = 0` so scrollback glides behind
///   both the status bar and frosted-glass islands, while supporting a smooth
///   pull-down reveal gesture to pull the top lines cleanly below [totalInset].
/// - In fullscreen TUI apps (`terminal.isUsingAltBuffer`, e.g. `htop`, `vim`,
///   `less`), [TerminalOverlayViewport] shrinks the real terminal viewport below
///   [totalInset] (`statusBarInset + islandHeight`) so the PTY row count matches
///   the unobstructed area with zero occlusion.
final class TerminalTopOverlayScope extends InheritedWidget {
  const TerminalTopOverlayScope({
    super.key,
    required this.statusBarInset,
    required this.islandHeight,
    required super.child,
  });

  final double statusBarInset;
  final double islandHeight;

  bool get active => islandHeight > 0;
  double get totalInset => statusBarInset + islandHeight;

  static TerminalTopOverlayScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TerminalTopOverlayScope>();

  @override
  bool updateShouldNotify(covariant TerminalTopOverlayScope oldWidget) =>
      statusBarInset != oldWidget.statusBarInset ||
      islandHeight != oldWidget.islandHeight;
}

/// Adaptive viewport wrapper around a terminal canvas that coordinates with
/// [TerminalTopOverlayScope].
///
/// Keeps a constant widget-tree shape across normal, alt-screen, and non-overlay
/// states so [TerminalView] is never unmounted or reparented.
final class TerminalOverlayViewport extends StatefulWidget {
  const TerminalOverlayViewport({
    super.key,
    required this.terminal,
    required this.scrollController,
    required this.hasTopBarAbove,
    this.controller,
    required this.child,
  });

  final Terminal terminal;
  final ScrollController scrollController;

  /// When `true` (e.g. a visible `TmuxWindowBar` sits above this viewport), the
  /// top safe area is already reserved above us, so no extra top padding or
  /// overlay reveal is applied here.
  final bool hasTopBarAbove;

  /// Optional selection controller used to keep pull-to-reveal out of the way
  /// while a text selection or selection handle drag is active.
  final TerminalController? controller;

  final Widget child;

  @override
  State<TerminalOverlayViewport> createState() =>
      _TerminalOverlayViewportState();
}

final class _TerminalOverlayViewportState extends State<TerminalOverlayViewport>
    with SingleTickerProviderStateMixin {
  late bool _inAltBuffer = widget.terminal.isUsingAltBuffer;

  /// Normalized reveal progress in `[0.0, 1.0]`:
  /// - `0.0`: terminal lines extend behind the floating frosted-glass islands.
  /// - `1.0`: top lines are pulled down cleanly below the islands.
  late final AnimationController _revealCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
    value: _shouldAutoReveal ? 1.0 : 0.0,
  );

  bool _userDismissedAutoReveal = false;
  bool _userPulledReveal = false;
  int? _activePointer;
  Offset _pointerDownPos = Offset.zero;
  double _lastPointerY = 0;
  bool _draggingReveal = false;
  double _lastRevealDistance = 0;
  double _lastViewportHeight = 0;
  double? _revealTarget;
  bool _autoRevealSyncScheduled = false;
  double _pulledAtOffset = 0;

  int get _insetRows {
    final inset = _lastRevealDistance;
    if (inset <= 0) return 3;
    final viewH = widget.terminal.viewHeight;
    final rowHeight = (_lastViewportHeight > 0 && viewH > 0)
        ? (_lastViewportHeight / viewH)
        : 16.0;
    return math.max(3, (inset / math.max(8.0, rowHeight)).ceil());
  }

  bool get _atScrollTop {
    if (!widget.scrollController.hasClients) return true;
    return widget.scrollController.offset <= 0.5;
  }

  bool get _atLiveBottom {
    if (!widget.scrollController.hasClients) return true;
    final pos = widget.scrollController.position;
    return pos.pixels >= pos.maxScrollExtent - 0.5;
  }

  bool get _shouldAutoReveal {
    if (widget.terminal.isUsingAltBuffer) return false;
    if (!_atLiveBottom) return false;
    final buf = widget.terminal.buffer;
    final viewH = widget.terminal.viewHeight;
    if (viewH <= 0) return true;
    // Keep a freshly opened or cleared short shell (`clear` / Ctrl+L, even
    // when scrollback history exists above) cleanly below the top island until
    // shifting down by `_lastRevealDistance` would push the active prompt out
    // of the bottom edge of the viewport.
    final safeRows = viewH - _insetRows - 1;
    if (safeRows <= 0) return false;
    return buf.cursorY < safeRows;
  }

  @override
  void initState() {
    super.initState();
    widget.terminal.addListener(_onTerminalChanged);
    widget.scrollController.addListener(_onScrollChanged);
  }

  @override
  void didUpdateWidget(covariant TerminalOverlayViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.terminal, widget.terminal)) {
      oldWidget.terminal.removeListener(_onTerminalChanged);
      widget.terminal.addListener(_onTerminalChanged);
      _userDismissedAutoReveal = false;
      _userPulledReveal = false;
      _draggingReveal = false;
      _activePointer = null;
      _revealTarget = null;
      _pulledAtOffset = 0;
      _inAltBuffer = widget.terminal.isUsingAltBuffer;
      _revealCtrl.value = _shouldAutoReveal ? 1.0 : 0.0;
    }
    if (!identical(oldWidget.scrollController, widget.scrollController)) {
      oldWidget.scrollController.removeListener(_onScrollChanged);
      widget.scrollController.addListener(_onScrollChanged);
    }
  }

  @override
  void dispose() {
    widget.terminal.removeListener(_onTerminalChanged);
    widget.scrollController.removeListener(_onScrollChanged);
    _revealCtrl.dispose();
    super.dispose();
  }

  void _scheduleAutoRevealSync() {
    if (_autoRevealSyncScheduled) return;
    _autoRevealSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoRevealSyncScheduled = false;
      if (!mounted) return;
      _syncAutoReveal();
    });
  }

  void _onTerminalChanged() {
    if (!mounted) return;
    final nextAlt = widget.terminal.isUsingAltBuffer;
    if (nextAlt != _inAltBuffer) {
      setState(() => _inAltBuffer = nextAlt);
      if (nextAlt) {
        _userPulledReveal = false;
        _revealTarget = 0.0;
        _revealCtrl.value = 0.0;
      } else if (_shouldAutoReveal && !_userDismissedAutoReveal) {
        _animateRevealTo(1.0);
      }
      return;
    }
    _syncAutoReveal();
  }

  void _syncAutoReveal() {
    if (_inAltBuffer || _draggingReveal) return;
    // When output fills the viewport, smoothly release the initial/cleared
    // short-shell reveal so the terminal fills the full height behind the
    // glass island while keeping the bottom prompt unobstructed. Respect an
    // explicit user pull-down until the user scrolls away or pushes back up.
    if (_revealCtrl.value > 0 && !_shouldAutoReveal && !_userPulledReveal) {
      _animateRevealTo(0.0);
    } else if (_revealCtrl.value == 0 &&
        _shouldAutoReveal &&
        !_userDismissedAutoReveal &&
        widget.terminal.buffer.cursorY <= 1) {
      // Fresh screen after `clear` / Ctrl+L: reveal prompt cleanly below the
      // island, even if scrollback history exists above.
      _animateRevealTo(1.0);
    }
  }

  void _onScrollChanged() {
    if (!mounted || _inAltBuffer || _draggingReveal) return;
    if (!widget.scrollController.hasClients) return;
    if (_revealCtrl.value <= 0) return;
    final offset = widget.scrollController.offset;
    final movedFromPull =
        _userPulledReveal && (offset - _pulledAtOffset).abs() > 1.0;
    final anchoredAtTop = _atScrollTop;
    final anchoredAtClearedLive = _atLiveBottom && _shouldAutoReveal;
    if (movedFromPull || (!anchoredAtTop && !anchoredAtClearedLive)) {
      _userPulledReveal = false;
      _animateRevealTo(0.0);
    }
  }

  void _animateRevealTo(double target) {
    if (_revealTarget == target &&
        (_revealCtrl.isAnimating || _revealCtrl.value == target)) {
      return;
    }
    _revealTarget = target;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (reduceMotion) {
      _revealCtrl.value = target;
    } else {
      _revealCtrl.animateTo(target, curve: Curves.easeOutCubic);
    }
  }

  // Manual downward pull-to-reveal only starts when the scrollable is already
  // clamped at offset 0 (no scrollback or scrolled to top of history), so
  // dragging down at live bottom with retained scrollback smoothly scrolls into
  // history without moving both scroll offset and reveal translation at once.
  bool get _canPullDownToReveal => _atScrollTop;

  bool get _hasSelection => widget.controller?.selection != null;

  void _onPointerDown(PointerDownEvent e) {
    if (e.kind != PointerDeviceKind.touch) return;
    if (_activePointer != null) {
      // Multi-touch (e.g. pinch-to-zoom): abort reveal drag cleanly.
      _endRevealDrag();
      _activePointer = null;
      return;
    }
    if (_hasSelection) return;
    _activePointer = e.pointer;
    _pointerDownPos = e.position;
    _lastPointerY = e.position.dy;
    _draggingReveal = false;
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (e.pointer != _activePointer) return;
    if (_hasSelection) {
      _activePointer = null;
      _endRevealDrag();
      return;
    }
    final revealDist = _lastRevealDistance;
    if (revealDist <= 0 || _inAltBuffer || widget.hasTopBarAbove) {
      _lastPointerY = e.position.dy;
      return;
    }
    if (!_draggingReveal) {
      final totalDx = (e.position.dx - _pointerDownPos.dx).abs();
      final totalDy = (e.position.dy - _pointerDownPos.dy).abs();
      if (math.max(totalDx, totalDy) < kTouchSlop) return;
      if (totalDx >= totalDy) {
        _activePointer = null;
        return;
      }
      final initialDy = e.position.dy - _pointerDownPos.dy;
      final canPullDown =
          initialDy > 0 && _canPullDownToReveal && _revealCtrl.value < 1.0;
      final canPushUp = initialDy < 0 && _revealCtrl.value > 0.0;
      if (!canPullDown && !canPushUp) {
        _activePointer = null;
        return;
      }
      _draggingReveal = true;
      _revealTarget = null;
      _lastPointerY = e.position.dy;
      return;
    }

    final dy = e.position.dy - _lastPointerY;
    _lastPointerY = e.position.dy;
    if (dy == 0) return;

    final next = (_revealCtrl.value + dy / revealDist).clamp(0.0, 1.0);
    _revealCtrl.value = next;
    if (dy < 0 && next <= 0.05) {
      _userDismissedAutoReveal = true;
    } else if (dy > 0 && next >= 0.5) {
      _userDismissedAutoReveal = false;
    }
  }

  void _onPointerEnd(int pointer) {
    if (pointer != _activePointer) return;
    _activePointer = null;
    _endRevealDrag();
  }

  void _endRevealDrag() {
    if (!_draggingReveal) return;
    _draggingReveal = false;
    final target = _revealCtrl.value >= 0.35 ? 1.0 : 0.0;
    _userPulledReveal = target == 1.0;
    if (_userPulledReveal && widget.scrollController.hasClients) {
      _pulledAtOffset = widget.scrollController.offset;
    }
    _userDismissedAutoReveal = target == 0.0;
    _animateRevealTo(target);
  }

  @override
  Widget build(BuildContext context) {
    final overlay = TerminalTopOverlayScope.maybeOf(context);
    final overlayActive = overlay != null && overlay.active;
    final active = overlayActive && !widget.hasTopBarAbove;
    final totalInset = active ? overlay.totalInset : 0.0;
    if (totalInset != _lastRevealDistance) {
      _lastRevealDistance = totalInset;
      _scheduleAutoRevealSync();
    }

    // In fullscreen TUI apps (`isUsingAltBuffer == true`), shrink the real
    // terminal layout height below the status bar + floating island so the PTY
    // resizes to the exact unobstructed row count. In normal shell mode, fill
    // the full screen height from `y = 0` so scrollback glides behind both the
    // transparent status bar and the frosted-glass islands.
    final layoutTopPadding = active && _inAltBuffer ? totalInset : 0.0;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);

    return LayoutBuilder(
      builder: (context, cons) {
        if (cons.maxHeight.isFinite && cons.maxHeight != _lastViewportHeight) {
          _lastViewportHeight = cons.maxHeight;
          _scheduleAutoRevealSync();
        }
        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _onPointerDown,
          onPointerMove: _onPointerMove,
          onPointerUp: (e) => _onPointerEnd(e.pointer),
          onPointerCancel: (e) => _onPointerEnd(e.pointer),
          child: AnimatedPadding(
            duration: duration,
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.only(top: layoutTopPadding),
            child: ClipRect(
              clipBehavior:
                  active && !_inAltBuffer ? Clip.hardEdge : Clip.none,
              child: AnimatedBuilder(
                animation: _revealCtrl,
                builder: (context, child) {
                  final shiftY = (active && !_inAltBuffer)
                      ? _revealCtrl.value * totalInset
                      : 0.0;
                  return Transform.translate(
                    key: const ValueKey('terminal-overlay-shift'),
                    offset: Offset(0, shiftY),
                    child: child,
                  );
                },
                // `xterm_plus`'s `TerminalView` forwards `MediaQuery.padding`
                // into `RenderTerminal._padding`, which clips lines above
                // `padding.top`. Strip top padding whenever the overlay owns
                // top insets (including when `TmuxWindowBar` already reserved
                // `totalInset` above us) so normal-shell lines genuinely paint
                // behind the transparent status bar and `AltBuffer`/tmux never
                // double-count `statusBarInset`.
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: overlayActive,
                  child: widget.child,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Rebuilds [builder] only when [terminal]'s `isUsingAltBuffer` flag flips,
/// avoiding per-frame rebuilds during heavy terminal output.
final class TerminalAltScreenBuilder extends StatefulWidget {
  const TerminalAltScreenBuilder({
    super.key,
    required this.terminal,
    required this.builder,
  });

  final Terminal? terminal;
  final Widget Function(BuildContext context, bool inAltScreen) builder;

  @override
  State<TerminalAltScreenBuilder> createState() =>
      _TerminalAltScreenBuilderState();
}

final class _TerminalAltScreenBuilderState
    extends State<TerminalAltScreenBuilder> {
  late bool _inAlt = widget.terminal?.isUsingAltBuffer ?? false;

  @override
  void initState() {
    super.initState();
    widget.terminal?.addListener(_sync);
  }

  @override
  void didUpdateWidget(covariant TerminalAltScreenBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.terminal, widget.terminal)) {
      oldWidget.terminal?.removeListener(_sync);
      widget.terminal?.addListener(_sync);
      _inAlt = widget.terminal?.isUsingAltBuffer ?? false;
    }
  }

  @override
  void dispose() {
    widget.terminal?.removeListener(_sync);
    super.dispose();
  }

  void _sync() {
    final next = widget.terminal?.isUsingAltBuffer ?? false;
    if (next != _inAlt && mounted) {
      setState(() => _inAlt = next);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _inAlt);
}
