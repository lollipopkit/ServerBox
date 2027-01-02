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
    this.terminalViewKey,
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

  /// Optional key of the wrapped [TerminalView] so auto-reveal can read
  /// `RenderTerminal.followOffset` and `lineHeight` during deferred resize
  /// animations (such as keyboard open/close).
  final GlobalKey<TerminalViewState>? terminalViewKey;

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
  bool _pendingFullAutoReveal = false;
  bool _wasBelowTop = false;
  bool _scrolledFromBelowThisGesture = false;
  int? _activePointer;
  Offset _pointerDownPos = Offset.zero;
  double _lastPointerY = 0;
  bool _draggingReveal = false;
  bool _axisLockedVertical = false;
  double _lastRevealDistance = 0;
  double _lastViewportHeight = 0;
  double? _revealTarget;
  bool _autoRevealSyncScheduled = false;
  double _pulledAtOffset = 0;

  double get _viewportHeight {
    if (widget.scrollController.hasClients) {
      final pos = widget.scrollController.position;
      if (pos.hasViewportDimension && pos.viewportDimension > 0) {
        return pos.viewportDimension;
      }
    }
    return _lastViewportHeight;
  }

  double get _rowHeight {
    final render = widget.terminalViewKey?.currentState?.laidOutRenderTerminal;
    final cellH = render?.lineHeight ?? 0;
    if (cellH > 0 && cellH.isFinite) return cellH;
    final viewH = widget.terminal.viewHeight;
    final vpH = _viewportHeight;
    if (vpH > 0 && viewH > 0) {
      return vpH / viewH;
    }
    return 16.0;
  }

  int get _insetRows {
    final inset = _lastRevealDistance;
    if (inset <= 0) return 3;
    return math.max(3, (inset / math.max(8.0, _rowHeight)).ceil());
  }

  int get _effectiveViewRows {
    final render = widget.terminalViewKey?.currentState?.laidOutRenderTerminal;
    final cellH = render?.lineHeight ?? 0;
    final vpH = _viewportHeight;
    if (cellH > 0 && cellH.isFinite && vpH > 0) {
      return math.max(1, (vpH / cellH).floor());
    }
    return widget.terminal.viewHeight;
  }

  bool get _atScrollTop {
    if (!widget.scrollController.hasClients) return true;
    return widget.scrollController.offset <= 0.5;
  }

  bool get _atLiveBottom {
    if (!widget.scrollController.hasClients) return true;
    final pos = widget.scrollController.position;
    if (!pos.hasContentDimensions) return true;
    final render = widget.terminalViewKey?.currentState?.laidOutRenderTerminal;
    if (render != null) {
      // `RenderTerminal` defers `Terminal.resize` until height animations
      // (such as keyboard open/close) settle. While shrinking, `maxScrollExtent`
      // temporarily includes un-trimmed blank rows below the cursor whereas
      // `followOffset` stays anchored at the live screen top.
      return pos.pixels >= render.followOffset - 0.5;
    }
    if (widget.terminal.buffer.scrollBack <= 0 && pos.pixels <= 0.5) {
      return true;
    }
    return pos.pixels >= pos.maxScrollExtent - 0.5;
  }

  bool get _shouldAutoReveal {
    if (widget.terminal.isUsingAltBuffer) return false;
    if (!_atLiveBottom) return false;
    final buf = widget.terminal.buffer;
    final viewH = _effectiveViewRows;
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
    var needsPostFrameSync = false;
    if (!identical(oldWidget.scrollController, widget.scrollController)) {
      oldWidget.scrollController.removeListener(_onScrollChanged);
      widget.scrollController.addListener(_onScrollChanged);
      _pulledAtOffset = 0;
      _wasBelowTop = false;
      _scrolledFromBelowThisGesture = false;
      needsPostFrameSync = true;
    }
    if (!identical(oldWidget.terminalViewKey, widget.terminalViewKey)) {
      needsPostFrameSync = true;
    }
    if (!identical(oldWidget.terminal, widget.terminal)) {
      oldWidget.terminal.removeListener(_onTerminalChanged);
      widget.terminal.addListener(_onTerminalChanged);
      _userDismissedAutoReveal = false;
      _userPulledReveal = false;
      _pendingFullAutoReveal = !widget.terminal.isUsingAltBuffer;
      _wasBelowTop = false;
      _scrolledFromBelowThisGesture = false;
      _draggingReveal = false;
      _axisLockedVertical = false;
      _activePointer = null;
      _revealTarget = null;
      _pulledAtOffset = 0;
      _inAltBuffer = widget.terminal.isUsingAltBuffer;
      // Avoid reading the previous TerminalView's RenderTerminal before the
      // child updates and lays out with the new terminal; re-sync post-frame.
      _revealCtrl.value = _inAltBuffer ? 0.0 : _revealCtrl.value;
      needsPostFrameSync = true;
    }
    if (needsPostFrameSync) {
      _scheduleAutoRevealSync();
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
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        _autoRevealSyncScheduled = false;
        if (!mounted) return;
        _syncAutoReveal();
      })
      ..ensureVisualUpdate();
  }

  void _onTerminalChanged() {
    if (!mounted) return;
    final nextAlt = widget.terminal.isUsingAltBuffer;
    if (nextAlt != _inAltBuffer) {
      setState(() => _inAltBuffer = nextAlt);
      if (nextAlt) {
        _userPulledReveal = false;
        _pendingFullAutoReveal = false;
        _wasBelowTop = false;
        _scrolledFromBelowThisGesture = false;
        _revealTarget = 0.0;
        _revealCtrl.value = 0.0;
      } else {
        // Defer reveal check until after `RenderTerminal.performLayout()`
        // updates `ScrollPosition.pixels` from alt-buffer 0 to main-buffer
        // `followOffset`.
        _pendingFullAutoReveal = true;
        _scheduleAutoRevealSync();
      }
      return;
    }
    // Retain a near-top clear-screen signal across coalesced notifications in
    // the same frame (e.g. `\x1b[2J\x1b[H` followed immediately by a multi-line
    // prompt) so `_syncAutoReveal` honors it if final safe-row checks still pass.
    if (!_inAltBuffer && widget.terminal.buffer.cursorY <= 1) {
      _pendingFullAutoReveal = true;
    }
    // Defer sync until post-frame so `RenderTerminal.performLayout()` has
    // already reconciled `pos.pixels` via `correctBy(followOffset - offset)`
    // before `_atLiveBottom` compares `pos.pixels` against `followOffset`.
    _scheduleAutoRevealSync();
  }

  void _syncAutoReveal() {
    final fullAutoReveal = _pendingFullAutoReveal;
    _pendingFullAutoReveal = false;
    if (_inAltBuffer || _draggingReveal) return;
    if (widget.scrollController.hasClients &&
        widget.scrollController.offset > 0.5) {
      _wasBelowTop = true;
    }
    // When output fills the viewport, smoothly release the initial/cleared
    // short-shell reveal so the terminal fills the full height behind the
    // glass island while keeping the bottom prompt unobstructed. Respect an
    // explicit user pull-down until the user scrolls away or pushes back up.
    if (_revealCtrl.value > 0 && !_shouldAutoReveal && !_userPulledReveal) {
      _animateRevealTo(0.0);
    } else if (_revealCtrl.value < 1 &&
        _shouldAutoReveal &&
        !_userDismissedAutoReveal &&
        (fullAutoReveal || widget.terminal.buffer.cursorY <= 1)) {
      // Fresh screen after `clear` / Ctrl+L, terminal switch, or returning from
      // an alt-screen TUI app: reveal prompt cleanly below the island, even if
      // scrollback history exists above.
      _animateRevealTo(1.0);
    }
  }

  void _onScrollChanged() {
    if (!mounted || _inAltBuffer || _draggingReveal) return;
    if (!widget.scrollController.hasClients) return;
    final pos = widget.scrollController.position;
    final offset = pos.pixels;
    if (offset > 0.5) {
      _wasBelowTop = true;
      _userDismissedAutoReveal = false;
      if (_revealCtrl.value > 0) {
        final movedFromPull =
            _userPulledReveal && (offset - _pulledAtOffset).abs() > 1.0;
        final anchoredAtClearedLive = _atLiveBottom && _shouldAutoReveal;
        if (movedFromPull || !anchoredAtClearedLive) {
          _userPulledReveal = false;
          _animateRevealTo(0.0);
        }
      }
      return;
    }
    // Reached the very top (`offset <= 0.5`) after scrolling up through
    // scrollback history via fling/programmatic scroll (when a touch drag is
    // still active, `_onPointerMove`/`_endRevealDrag` drives the reveal
    // directly with 1:1 tracking and completes it on release).
    if (_activePointer == null &&
        _wasBelowTop &&
        !_userDismissedAutoReveal &&
        !widget.hasTopBarAbove &&
        _lastRevealDistance > 0 &&
        !_hasSelection &&
        widget.terminal.buffer.scrollBack > 0 &&
        pos.hasContentDimensions &&
        pos.maxScrollExtent > 0.5) {
      _wasBelowTop = false;
      _userPulledReveal = true;
      _pulledAtOffset = offset;
      if (_revealCtrl.value < 1.0) {
        _animateRevealTo(1.0);
      }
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

  // Manual downward pull-to-reveal activates once the scrollable is clamped at
  // offset 0 (no scrollback or scrolled to top of history), so scrolling into
  // history and pulling past the top seamlessly chain in a single gesture.
  bool get _canPullDownToReveal => _atScrollTop;

  bool get _hasSelection => widget.controller?.selection != null;

  void _onPointerDown(PointerDownEvent e) {
    if (e.kind != PointerDeviceKind.touch) return;
    if (_activePointer != null) {
      // Multi-touch (e.g. pinch-to-zoom): cancel reveal drag cleanly without
      // committing pull-reveal or flipping `_userDismissedAutoReveal`.
      _endRevealDrag(cancelled: true);
      _activePointer = null;
      _axisLockedVertical = false;
      _scrolledFromBelowThisGesture = false;
      _wasBelowTop = false;
      return;
    }
    if (_hasSelection) return;
    _activePointer = e.pointer;
    _pointerDownPos = e.position;
    _lastPointerY = e.position.dy;
    _draggingReveal = false;
    _axisLockedVertical = false;
    final startedBelowTop =
        widget.scrollController.hasClients &&
        widget.scrollController.offset > 0.5;
    _scrolledFromBelowThisGesture = startedBelowTop;
    if (startedBelowTop) {
      _wasBelowTop = true;
    }
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (e.pointer != _activePointer) return;
    if (_hasSelection) {
      _activePointer = null;
      _axisLockedVertical = false;
      _scrolledFromBelowThisGesture = false;
      _endRevealDrag(cancelled: true);
      return;
    }
    final revealDist = _lastRevealDistance;
    if (revealDist <= 0 || _inAltBuffer || widget.hasTopBarAbove) {
      _lastPointerY = e.position.dy;
      return;
    }
    if (!_axisLockedVertical) {
      final totalDx = (e.position.dx - _pointerDownPos.dx).abs();
      final totalDy = (e.position.dy - _pointerDownPos.dy).abs();
      if (math.max(totalDx, totalDy) < kTouchSlop) return;
      if (totalDx >= totalDy) {
        _activePointer = null;
        _scrolledFromBelowThisGesture = false;
        return;
      }
      _axisLockedVertical = true;
      _lastPointerY = e.position.dy;
      return;
    }

    final dy = e.position.dy - _lastPointerY;
    _lastPointerY = e.position.dy;
    if (dy == 0) return;

    final canScrollDown =
        widget.scrollController.hasClients &&
        widget.scrollController.position.hasContentDimensions &&
        widget.scrollController.position.pixels <
            widget.scrollController.position.maxScrollExtent - 0.5;

    if (!_draggingReveal) {
      final canPullDown =
          dy > 0 && _canPullDownToReveal && _revealCtrl.value < 1.0;
      // When the viewport cannot scroll further down (short shell or cleared
      // shell sitting at live bottom), dragging up pushes the reveal back
      // behind the header directly. When downward scroll room exists (e.g. at
      // top of scrollback), let Scrollable scroll and `_onScrollChanged`
      // release reveal cleanly without double-moving the text.
      final canPushUp = dy < 0 && _revealCtrl.value > 0.0 && !canScrollDown;
      if (!canPullDown && !canPushUp) return;
      _draggingReveal = true;
      _revealTarget = null;
    }

    // If the user pulled past offset 0 and then reversed upward without
    // lifting, Scrollable has already started scrolling away from offset 0:
    // hand off immediately instead of double-moving text or stranding reveal
    // mid-scrollback.
    if (dy < 0 && canScrollDown && !_atScrollTop) {
      _draggingReveal = false;
      _userPulledReveal = false;
      _scrolledFromBelowThisGesture = false;
      _wasBelowTop = true;
      _animateRevealTo(0.0);
      return;
    }

    final next = (_revealCtrl.value + dy / revealDist).clamp(0.0, 1.0);
    _revealCtrl.value = next;
    if (dy < 0 && next <= 0.05) {
      _userDismissedAutoReveal = true;
      if (canScrollDown) {
        // User reversed direction back toward scrolling down: hand off cleanly
        // to Scrollable without waiting for pointer-up.
        _draggingReveal = false;
        _userPulledReveal = false;
        _scrolledFromBelowThisGesture = false;
        _revealCtrl.value = 0.0;
      }
    } else if (dy > 0 && next >= 0.5) {
      _userDismissedAutoReveal = false;
    }
  }

  void _onPointerEnd(int pointer, {bool cancelled = false}) {
    if (pointer != _activePointer) return;
    _activePointer = null;
    _axisLockedVertical = false;
    final reachedTopFromBelow =
        !cancelled &&
        _scrolledFromBelowThisGesture &&
        !_inAltBuffer &&
        !widget.hasTopBarAbove &&
        _lastRevealDistance > 0 &&
        _atScrollTop &&
        widget.terminal.buffer.scrollBack > 0;
    _scrolledFromBelowThisGesture = false;
    if (cancelled) {
      _wasBelowTop = false;
    }
    if (_draggingReveal) {
      _endRevealDrag(
        reachedTopFromBelow: reachedTopFromBelow,
        cancelled: cancelled,
      );
    } else if (reachedTopFromBelow && !_userDismissedAutoReveal) {
      // Single drag reached offset 0 right as the finger lifted: finish
      // revealing line 1 below the floating header without a second swipe.
      _wasBelowTop = false;
      _userPulledReveal = true;
      _pulledAtOffset = widget.scrollController.hasClients
          ? widget.scrollController.offset
          : 0;
      if (_revealCtrl.value < 1.0) {
        _animateRevealTo(1.0);
      }
    }
  }

  void _endRevealDrag({
    bool reachedTopFromBelow = false,
    bool cancelled = false,
  }) {
    if (!_draggingReveal) return;
    _draggingReveal = false;
    final canAnchorReveal =
        _atScrollTop || (_atLiveBottom && _shouldAutoReveal);
    if (cancelled) {
      final restTarget =
          (!_inAltBuffer &&
                  canAnchorReveal &&
                  (_userPulledReveal ||
                      (_shouldAutoReveal && !_userDismissedAutoReveal)))
              ? 1.0
              : 0.0;
      _animateRevealTo(restTarget);
      return;
    }
    final target =
        canAnchorReveal && (reachedTopFromBelow || _revealCtrl.value >= 0.35)
            ? 1.0
            : 0.0;
    _userPulledReveal = target == 1.0;
    if (_userPulledReveal) {
      _wasBelowTop = false;
      if (widget.scrollController.hasClients) {
        _pulledAtOffset = widget.scrollController.offset;
      }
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
          onPointerCancel: (e) => _onPointerEnd(e.pointer, cancelled: true),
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
