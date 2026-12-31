import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/server_capabilities.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/app/menu/server_func.dart';
import 'package:server_box/data/model/app/tab.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/capabilities.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/provider/snippet.dart';
import 'package:server_box/data/provider/tag_registry.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/container/container.dart';
import 'package:server_box/view/page/plugin/plugin_command.dart';
import 'package:server_box/view/page/plugin/run.dart';
import 'package:server_box/view/page/port_forward.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/page/server/widget/server_power.dart';
import 'package:server_box/view/page/ssh/snippet_run.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/plugin_picker_sheet.dart';

/// One entry of the function row, and whether this connection can serve it.
/// [reason] says why it is not [available], in the words a tap and a hover
/// show; null when it is.
typedef ServerFuncEntry = ({ServerFuncBtn btn, bool available, String? reason});

/// Maximum width of the floating bottom dock so standalone wide windows keep a
/// compact centered capsule instead of a full-width band.
const kFuncBarMaxWidth = 560.0;

/// Horizontal screen clearance on each side of the floating bottom dock.
const kFuncBarSideMargin = 14.0;

/// Single-row floating dock height: concentric 36pt pills inside a 46pt
/// frosted stadium capsule, slim enough to stay distinct from the bottom nav.
const kFuncBarHeight = 46.0;

/// Height of the pinned horizontal quick-action strip used below the wide
/// detail top bar.
const kTopFuncStripHeight = 46.0;

/// Actual rendered height of [ServerFuncBar] in either floating dock or
/// `topStrip` mode, scaled with the active text scale so scroll content and
/// touch targets never clip.
double funcBarHeightOf(BuildContext context) =>
    kFuncBarHeight +
    math.max(0.0, (MediaQuery.textScalerOf(context).scale(12) - 12) * 1.4);

/// Actual rendered height of [ServerFuncBar] when `topStrip` is true, scaled
/// with the active text scale so scroll content and progress indicators never
/// hide behind it.
double topFuncStripHeightOf(BuildContext context) =>
    kTopFuncStripHeight +
    math.max(0.0, (MediaQuery.textScalerOf(context).scale(12) - 12) * 1.4);

/// What a page keeps clear below its last card, so the bar is never over
/// something that cannot be scrolled out from under it.
const kFuncBarInset = kFuncBarHeight + 24;

/// Slides a floating bar off-screen without wrapping it in `Opacity`,
/// avoiding an extra full-size offscreen `saveLayer` around `BackdropFilter`
/// surfaces during scroll hide/show transitions.
class SlideHideBar extends StatefulWidget {
  const SlideHideBar({
    super.key,
    required this.controller,
    required this.child,
    this.duration = Durations.short4,
    this.curve = Curves.easeOutCubic,
  }) : visible = null;

  const SlideHideBar.driven({
    super.key,
    required ValueListenable<bool> this.visible,
    required this.child,
    this.duration = Durations.short4,
    this.curve = Curves.easeOutCubic,
  }) : controller = null;

  final ScrollController? controller;
  final ValueListenable<bool>? visible;
  final Widget child;
  final Duration duration;
  final Curve curve;

  @override
  State<SlideHideBar> createState() => _SlideHideBarState();
}

class _SlideHideBarState extends State<SlideHideBar> {
  bool _shown = true;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  @override
  void didUpdateWidget(covariant SlideHideBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        oldWidget.visible != widget.visible) {
      _detach(oldWidget);
      _attach();
    }
  }

  void _attach() {
    if (widget.visible case final v?) {
      _shown = v.value;
      v.addListener(_onVisibleChanged);
    } else if (widget.controller case final c?) {
      _shown = true;
      c.addListener(_onScroll);
    }
  }

  void _detach(SlideHideBar old) {
    old.visible?.removeListener(_onVisibleChanged);
    old.controller?.removeListener(_onScroll);
  }

  void _onVisibleChanged() {
    final next = widget.visible?.value ?? true;
    if (next == _shown) return;
    setState(() => _shown = next);
  }

  void _onScroll() {
    final c = widget.controller;
    if (c == null || !c.hasClients || c.positions.length != 1) return;
    final pos = c.position;
    final dir = pos.userScrollDirection;
    final next = switch (dir) {
      ScrollDirection.reverse => false,
      ScrollDirection.forward => true,
      ScrollDirection.idle => _shown,
    };
    final shown = next || pos.pixels <= pos.minScrollExtent;
    if (shown == _shown) return;
    setState(() => _shown = shown);
  }

  @override
  void dispose() {
    _detach(widget);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final duration = context.motion(widget.duration);
    return AnimatedSlide(
      offset: _shown ? Offset.zero : const Offset(0, 1.5),
      duration: duration,
      curve: widget.curve,
      child: IgnorePointer(ignoring: !_shown, child: widget.child),
    );
  }
}

/// The row of things that can be done to a server, either as a floating bottom
/// pill (narrow/standalone routes) or a pinned horizontal pill strip (wide
/// split detail).
///
/// Takes the entries rather than working them out, so that what is drawn is
/// the same list the page decided there was room for.
class ServerFuncBar extends StatelessWidget {
  const ServerFuncBar({
    super.key,
    required this.spi,
    required this.btns,
    this.topStrip = false,
    this.trailing,
    this.targetOs,
    this.hasShellAccess = true,
  });

  final Spi spi;
  final List<ServerFuncEntry> btns;
  final bool topStrip;
  final Widget? trailing;
  final String? targetOs;
  final bool hasShellAccess;

  @override
  Widget build(BuildContext context) {
    if (topStrip) {
      final scheme = Theme.of(context).colorScheme;
      return DecoratedBox(
        decoration: BoxDecoration(
          color: Theme.of(context).scaffoldBackgroundColor,
          border: Border(
            bottom: BorderSide(
              color: scheme.outlineVariant.withValues(alpha: 0.3),
              width: 0.8,
            ),
          ),
        ),
        child: SizedBox(
          height: topFuncStripHeightOf(context),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13),
            child: Row(
              children: [
                Expanded(
                  child: ServerFuncBtns(
                    spi: spi,
                    btns: btns,
                    topStrip: true,
                    targetOs: targetOs,
                    hasShellAccess: hasShellAccess,
                  ),
                ),
                if (trailing case final tail?) ...[
                  const SizedBox(width: 10),
                  tail,
                ],
              ],
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (_, cons) {
        final available = (cons.maxWidth - kFuncBarSideMargin * 2).clamp(
          0.0,
          kFuncBarMaxWidth,
        );
        return Center(
          child: Padding(
            padding: EdgeInsets.only(
              bottom: math.max(12.0, MediaQuery.paddingOf(context).bottom),
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: available),
              child: ServerFuncBtns(
                spi: spi,
                btns: btns,
                floatingDock: true,
                maxDockWidth: available,
                targetOs: targetOs,
                hasShellAccess: hasShellAccess,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// The row of buttons, as a list that is added to and taken from rather than
/// redrawn.
///
/// The row outlives the machine it acts on — the server tab floats one over
/// every machine it opens — so what changes when the machine does is the list,
/// not the widget. An entry the new machine cannot serve leaves its place and
/// takes one at the end; the entries between it and there close the gap by
/// sliding, because that is what happens to a list when something is removed
/// from the middle of it. Redrawn instead, the whole row said every button had
/// changed when one had.
class ServerFuncBtns extends StatefulWidget {
  const ServerFuncBtns({
    super.key,
    required this.spi,
    required this.btns,
    this.topStrip = false,
    this.floatingDock = false,
    this.maxDockWidth,
    this.targetOs,
    this.hasShellAccess = true,
  });

  final Spi spi;

  /// Every entry in the user's order, from [serverFuncBtnsFor], the ones this
  /// connection cannot serve last.
  ///
  /// Passed in rather than worked out here, because the page that hosts this
  /// row has to know whether there will be any of them before it lays out room
  /// for it. Answering that question twice is how the two answers came to
  /// disagree.
  final List<ServerFuncEntry> btns;

  /// Renders horizontal bordered pills (`[icon label]`) pinned below the wide
  /// detail top bar.
  final bool topStrip;

  /// Renders the mobile floating frosted stadium dock with a detached circular
  /// plugins trigger whenever at least one runnable plugin is available.
  final bool floatingDock;

  /// Precomputed outer width bound for the floating dock so [ServerFuncBar]
  /// avoids nesting a second `LayoutBuilder`.
  final double? maxDockWidth;

  /// Canonical target OS (`linux`, `macos`, `freebsd`, `windows`, `bsd`) used
  /// to filter OS-scoped plugin shortcuts. Null skips OS filtering.
  final String? targetOs;

  /// Whether this server connection can execute commands (`process`/`root`
  /// plugins are hidden when false).
  final bool hasShellAccess;

  @override
  State<ServerFuncBtns> createState() => _ServerFuncBtnsState();
}

/// How long one entry takes to open its place in the row, or to close it.
const _kSlotDuration = Durations.medium1;

/// One entry's place in the row, and how much of it there is.
///
/// Identified by the button, never by where it sits: the same entry at a
/// different index is one that moved, and the whole point of this is to tell
/// that apart from one that was replaced.
class _Slot {
  _Slot(this.btn, this.entry, this.ctrl, this.onGone) {
    curve = CurvedAnimation(
      parent: ctrl,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    ctrl.addStatusListener(_onStatus);
  }

  final ServerFuncBtn btn;
  ServerFuncEntry entry;
  final AnimationController ctrl;
  late final CurvedAnimation curve;

  /// Called once the place has finished closing, which is the only point at
  /// which this can be taken out of the row without anything jumping.
  final void Function(_Slot) onGone;

  /// Whether this is on its way out. An entry asked for again while it is
  /// closing turns around rather than being built afresh.
  bool leaving = false;

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && leaving) onGone(this);
  }

  void dispose() {
    ctrl.removeStatusListener(_onStatus);
    curve.dispose();
    ctrl.dispose();
  }
}

class _ServerFuncBtnsState extends State<ServerFuncBtns>
    with TickerProviderStateMixin {
  /// The row as drawn: what is wanted, in the order it is wanted, with what is
  /// on its way out left at the index it had.
  final _slots = <_Slot>[];

  /// [_kSlotDuration], or shorter with less motion asked for: a place opening
  /// pushes the rest of the row along.
  var _slotDuration = _kSlotDuration;

  @override
  void initState() {
    super.initState();
    // The first row is not an arrival. A bar that dealt its own buttons out
    // every time it appeared would do it once per machine opened.
    for (final e in widget.btns) {
      _slots.add(_Slot(e.btn, e, _controller(1), _remove));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _slotDuration = context.motion(_kSlotDuration);
    for (final slot in _slots) {
      slot.ctrl.duration = _slotDuration;
    }
  }

  @override
  void didUpdateWidget(ServerFuncBtns old) {
    super.didUpdateWidget(old);
    if (listEquals(old.btns, widget.btns)) return;
    setState(_sync);
  }

  @override
  void dispose() {
    for (final slot in _slots) {
      slot.dispose();
    }
    super.dispose();
  }

  AnimationController _controller(double value) =>
      AnimationController(vsync: this, duration: _slotDuration, value: value);

  void _remove(_Slot slot) {
    if (!mounted) return;
    setState(() {
      _slots.remove(slot);
      slot.dispose();
    });
  }

  void _sync() {
    final wanted = widget.btns;
    final wantedBtns = {for (final e in wanted) e.btn};

    // Anything no longer asked for closes its place where it stands, rather
    // than jumping to the end of the row first.
    final closing = <int, _Slot>{};
    for (final (at, slot) in _slots.indexed) {
      if (wantedBtns.contains(slot.btn)) continue;
      closing[at] = slot;
      if (slot.leaving) continue;
      slot.leaving = true;
      slot.ctrl.reverse();
    }

    final next = <_Slot>[];
    for (final e in wanted) {
      final live = _slots.firstWhereOrNull((s) => s.btn == e.btn);
      if (live == null) {
        next.add(_Slot(e.btn, e, _controller(0), _remove)..ctrl.forward());
        continue;
      }
      // Including one that was closing: asked for again, it opens back up from
      // wherever it had got to.
      live.entry = e;
      live.leaving = false;
      live.ctrl.forward();
      next.add(live);
    }

    // The ones still closing go back in at the index they held, so the gap
    // they leave is the gap that closes.
    for (final at in closing.keys.toList()..sort()) {
      next.insert(at.clamp(0, next.length), closing[at]!);
    }

    _slots
      ..clear()
      ..addAll(next);
  }

  @override
  Widget build(BuildContext context) {
    // It has to say how wide it is. A shrink-wrapping viewport
    // takes the width of what is in it and no more — and, once whatever holds
    // it runs out of room to give, scrolls instead of overflowing. One line
    // either way.
    //
    // Faded at whichever end it is scrolling past, the way the settings tabs
    // are: a button cut in half by the bar's edge reads as the last one, and
    // this row is the only way to reach half of what a server can do.
    final gap = widget.topStrip ? 7.0 : _kGap;

    return Consumer(
      builder: (context, ref, _) {
        final uiPlugins = ref.watch(
          pluginsProvider.select(
            (s) => s.asData?.value.runnableUi ?? const RunnableUiPlugins(),
          ),
        );
        final filteredPlugins = uiPlugins.forServer(
          targetOs: widget.targetOs,
          hasShellAccess: widget.hasShellAccess,
        );
        final serverCommands = ref.watch(
          pluginsProvider.select(
            (s) =>
                s.asData?.value.commandsIn(const {
                  ffi.PluginCommandContext.server,
                }) ??
                const <OfferedCommand>[],
          ),
        );
        ref.watch(pluginAllowedServersVersionProvider);
        final service = ref.read(pluginServiceProvider);
        final hasServerCommands = serverCommands.any(
          (offered) =>
              service.isServerAllowed(offered.plugin.id, widget.spi.id) &&
              offered.plugin.supportsServer(
                targetOs: widget.targetOs,
                hasShellAccess: widget.hasShellAccess,
              ),
        );
        final hasPluginEntries =
            filteredPlugins.isNotEmpty || hasServerCommands;
        if (_slots.isEmpty && !hasPluginEntries) {
          return UIs.placeholder;
        }
        final hasLiveSlots = _slots.any((s) => !s.leaving);
        final groupedPlugins =
            filteredPlugins.length > _kMaxDirectPluginBtns ||
            (filteredPlugins.isEmpty && hasServerCommands);
        final showGroupAlongside = !groupedPlugins && hasServerCommands;
        final barHeight = widget.floatingDock ? funcBarHeightOf(context) : 0.0;

        Widget buildList({required bool detachPluginTrigger}) {
          final inlinePlugins = !detachPluginTrigger && hasPluginEntries;
          final showPluginDivider =
              !widget.topStrip && hasLiveSlots && inlinePlugins;
          return EdgeFadeRow(
            // Each slot carries the gap after it, so the gap closes with the
            // slot rather than being left behind as a hole. That is one gap
            // too many at the end, taken back off the trailing inset.
            padding: widget.topStrip
                ? const EdgeInsets.symmetric(vertical: 7)
                : const EdgeInsetsDirectional.fromSTEB(
                    _kPad,
                    _kVPad,
                    _kPad - _kGap,
                    _kVPad,
                  ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final slot in _slots)
                  SizeTransition(
                    key: ValueKey(slot.btn),
                    axis: Axis.horizontal,
                    // From its leading edge: a place opening from its middle
                    // pushes the row both ways at once.
                    alignment: AlignmentDirectional.centerStart,
                    sizeFactor: slot.curve,
                    child: FadeTransition(
                      opacity: slot.curve,
                      child: Padding(
                        padding: EdgeInsetsDirectional.only(end: gap),
                        child: widget._buildItem(
                          context,
                          slot.entry,
                          ref,
                        ),
                      ),
                    ),
                  ),
                _AnimatedInlinePluginTrail(
                  visible: inlinePlugins,
                  showDivider: showPluginDivider,
                  grouped: groupedPlugins,
                  showGroupAlongside: showGroupAlongside,
                  gap: gap,
                  plugins: filteredPlugins,
                  buildPluginItem: widget._buildPluginItem,
                  buildPluginGroupItem: widget._buildPluginGroupItem,
                ),
              ],
            ),
          );
        }

        if (!widget.floatingDock) {
          return buildList(detachPluginTrigger: false);
        }

        final wantsDetached = hasLiveSlots && hasPluginEntries;
        Widget buildDock(double? maxWidth) {
          final bounded = maxWidth != null && maxWidth.isFinite;
          final fitsOrb = !bounded || maxWidth >= barHeight + 8;
          final canDetach =
              wantsDetached && (!bounded || maxWidth >= barHeight * 2 + 8);
          final mainCapsule = _FrostedDockSurface(
            height: barHeight,
            child: buildList(detachPluginTrigger: canDetach),
          );
          return BackdropGroup(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (bounded) Flexible(child: mainCapsule) else mainCapsule,
                if (fitsOrb)
                  _AnimatedDetachedPluginOrb(
                    visible: canDetach,
                    size: barHeight,
                    plugins: filteredPlugins,
                    hasEntries: hasPluginEntries,
                    buildButton: widget._buildDetachedPluginButton,
                  ),
              ],
            ),
          );
        }

        if (widget.maxDockWidth case final maxWidth?) {
          return buildDock(maxWidth);
        }
        return LayoutBuilder(builder: (_, cons) => buildDock(cons.maxWidth));
      },
    );
  }
}

/// Smoothly reveals or collapses the trailing inline plugin shortcuts inside
/// the horizontal action list using the same timing as [_Slot].
class _AnimatedInlinePluginTrail extends StatefulWidget {
  const _AnimatedInlinePluginTrail({
    required this.visible,
    required this.showDivider,
    required this.grouped,
    required this.showGroupAlongside,
    required this.gap,
    required this.plugins,
    required this.buildPluginItem,
    required this.buildPluginGroupItem,
  });

  final bool visible;
  final bool showDivider;
  final bool grouped;
  final bool showGroupAlongside;
  final double gap;
  final List<ffi.PluginInfo> plugins;
  final Widget Function(BuildContext context, ffi.PluginInfo plugin)
      buildPluginItem;
  final Widget Function(BuildContext context, List<ffi.PluginInfo> plugins)
      buildPluginGroupItem;

  @override
  State<_AnimatedInlinePluginTrail> createState() =>
      _AnimatedInlinePluginTrailState();
}

class _AnimatedInlinePluginTrailState extends State<_AnimatedInlinePluginTrail>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final CurvedAnimation _curve;
  List<ffi.PluginInfo> _lastPlugins = const [];
  bool _lastShowDivider = false;
  bool _lastGrouped = false;
  bool _lastShowGroupAlongside = false;
  bool _hadContent = false;

  @override
  void initState() {
    super.initState();
    _snapshotIfVisible();
    _ctrl = AnimationController(
      vsync: this,
      duration: _kSlotDuration,
      value: widget.visible ? 1.0 : 0.0,
    );
    _curve = CurvedAnimation(
      parent: _ctrl,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _ctrl.addStatusListener(_onStatus);
  }

  void _snapshotIfVisible() {
    if (!widget.visible) return;
    if (widget.plugins.isEmpty && !widget.grouped && !widget.showGroupAlongside) {
      return;
    }
    _lastPlugins = widget.plugins;
    _lastShowDivider = widget.showDivider;
    _lastGrouped = widget.grouped;
    _lastShowGroupAlongside = widget.showGroupAlongside;
    _hadContent = true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ctrl.duration = context.motion(_kSlotDuration);
  }

  @override
  void didUpdateWidget(covariant _AnimatedInlinePluginTrail oldWidget) {
    super.didUpdateWidget(oldWidget);
    _snapshotIfVisible();
    if (widget.visible != oldWidget.visible) {
      if (widget.visible) {
        _ctrl.forward();
      } else {
        _ctrl.reverse();
      }
    }
  }

  void _onStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.dismissed) {
      setState(() {
        _lastPlugins = const [];
        _hadContent = false;
      });
    } else if (status == AnimationStatus.completed) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _ctrl.removeStatusListener(_onStatus);
    _curve.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible && _ctrl.isDismissed) {
      return const SizedBox.shrink();
    }
    final active = widget.visible;
    final plugins = active ? widget.plugins : _lastPlugins;
    final showDivider = active ? widget.showDivider : _lastShowDivider;
    final grouped = active ? widget.grouped : _lastGrouped;
    final showGroupAlongside = active
        ? widget.showGroupAlongside
        : _lastShowGroupAlongside;
    if (plugins.isEmpty && !grouped && !showGroupAlongside && !_hadContent) {
      return const SizedBox.shrink();
    }
    final child = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showDivider)
          Padding(
            padding: EdgeInsetsDirectional.only(end: widget.gap),
            child: Center(
              child: SizedBox(
                width: Hairline.thickness,
                height: 18,
                child: ColoredBox(color: Hairline.color(context)),
              ),
            ),
          ),
        if (!grouped) ...[
          for (final plugin in plugins)
            Padding(
              key: active ? ValueKey('plugin_func_${plugin.id}') : null,
              padding: EdgeInsetsDirectional.only(end: widget.gap),
              child: widget.buildPluginItem(context, plugin),
            ),
          if (showGroupAlongside)
            Padding(
              key: active ? const ValueKey('plugin_func_group') : null,
              padding: EdgeInsetsDirectional.only(end: widget.gap),
              child: widget.buildPluginGroupItem(context, plugins),
            ),
        ] else
          Padding(
            key: active ? const ValueKey('plugin_func_group') : null,
            padding: EdgeInsetsDirectional.only(end: widget.gap),
            child: widget.buildPluginGroupItem(context, plugins),
          ),
      ],
    );
    final settled = active && _ctrl.isCompleted;
    return ExcludeSemantics(
      excluding: !active,
      child: IgnorePointer(
        ignoring: !active,
        child: AnimatedBuilder(
          animation: _curve,
          child: child,
          builder: (context, inner) {
            final t = settled ? 1.0 : _curve.value.clamp(0.0, 1.0);
            return Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: settled ? null : t,
              child: Opacity(opacity: t, child: inner),
            );
          },
        ),
      ),
    );
  }
}

/// Smoothly expands, fades, and scales the detached circular plugins trigger
/// beside the main floating capsule without remounting the capsule or clipping
/// the orb's drop shadow once settled.
class _AnimatedDetachedPluginOrb extends StatefulWidget {
  const _AnimatedDetachedPluginOrb({
    required this.visible,
    required this.size,
    required this.plugins,
    required this.hasEntries,
    required this.buildButton,
  });

  final bool visible;
  final double size;
  final List<ffi.PluginInfo> plugins;
  final bool hasEntries;
  final Widget Function(BuildContext context, List<ffi.PluginInfo> plugins)
      buildButton;

  @override
  State<_AnimatedDetachedPluginOrb> createState() =>
      _AnimatedDetachedPluginOrbState();
}

class _AnimatedDetachedPluginOrbState extends State<_AnimatedDetachedPluginOrb>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final CurvedAnimation _curve;
  List<ffi.PluginInfo> _lastPlugins = const [];
  bool _hadEntries = false;

  @override
  void initState() {
    super.initState();
    _lastPlugins = widget.plugins;
    _hadEntries = widget.hasEntries;
    _ctrl = AnimationController(
      vsync: this,
      duration: _kSlotDuration,
      value: widget.visible ? 1.0 : 0.0,
    );
    _curve = CurvedAnimation(
      parent: _ctrl,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _ctrl.addStatusListener(_onStatus);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ctrl.duration = context.motion(_kSlotDuration);
  }

  @override
  void didUpdateWidget(covariant _AnimatedDetachedPluginOrb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.hasEntries) {
      _lastPlugins = widget.plugins;
      _hadEntries = true;
    }
    if (widget.visible != oldWidget.visible) {
      if (widget.visible) {
        _ctrl.forward();
      } else {
        _ctrl.reverse();
      }
    }
  }

  void _onStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.dismissed) {
      setState(() {
        _lastPlugins = const [];
        _hadEntries = false;
      });
    } else if (status == AnimationStatus.completed) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _ctrl.removeStatusListener(_onStatus);
    _curve.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible && _ctrl.isDismissed) {
      return const SizedBox.shrink();
    }
    final active = widget.visible;
    final plugins = active ? widget.plugins : _lastPlugins;
    if (!active && !_hadEntries) return const SizedBox.shrink();
    if (active && !widget.hasEntries) return const SizedBox.shrink();
    final orb = Padding(
      padding: const EdgeInsetsDirectional.only(start: 8),
      child: _FrostedDockSurface(
        key: active ? const ValueKey('plugin_func_group') : null,
        height: widget.size,
        width: widget.size,
        child: widget.buildButton(context, plugins),
      ),
    );
    final settled = active && _ctrl.isCompleted;
    if (settled) return orb;
    return ExcludeSemantics(
      excluding: !active,
      child: IgnorePointer(
        ignoring: !active,
        child: AnimatedBuilder(
          animation: _curve,
          child: orb,
          builder: (context, child) {
            final t = _curve.value.clamp(0.0, 1.0);
            return Align(
              alignment: AlignmentDirectional.centerStart,
              widthFactor: t,
              child: Opacity(
                opacity: t,
                child: Transform.scale(scale: 0.78 + 0.22 * t, child: child),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Translucent frosted capsule/circle container used by the mobile floating
/// server action dock.
class _FrostedDockSurface extends StatelessWidget {
  const _FrostedDockSurface({
    super.key,
    required this.height,
    this.width,
    required this.child,
  });

  final double height;
  final double? width;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = context.isDark;
    final tint = dark
        ? scheme.surfaceContainerHigh.withValues(alpha: 0.80)
        : scheme.surfaceContainerLowest.withValues(alpha: 0.88);
    final border = BorderSide(
      color: scheme.outlineVariant.withValues(alpha: dark ? 0.36 : 0.45),
      width: 0.8,
    );
    final radius = BorderRadius.circular(height / 2);
    final shadow = BoxShadow(
      color: Colors.black.withValues(alpha: dark ? 0.32 : 0.11),
      blurRadius: dark ? 14 : 10,
      offset: Offset(0, dark ? 5 : 3),
    );
    return DecoratedBox(
      decoration: BoxDecoration(borderRadius: radius, boxShadow: [shadow]),
      child: SizedBox(
        height: height,
        width: width,
        child: ClipRRect(
          borderRadius: radius,
          child: BackdropFilter.grouped(
            filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                borderRadius: radius,
                border: Border.fromBorderSide(border),
              ),
              child: Material(color: tint, child: child),
            ),
          ),
        ),
      ),
    );
  }
}

/// Above this count, runnable plugins fold into a single Plugins sheet trigger
/// so the floating bar and top strip stay scannable.
const _kMaxDirectPluginBtns = 2;

/// Between two buttons in the floating dock.
const _kGap = 4.0;

/// Concentric inset inside the 46pt floating stadium capsule (`5pt` around
/// `36pt` inner pills).
const _kPad = 5.0;
const _kVPad = 5.0;

extension ServerFuncBtnsBuild on ServerFuncBtns {
  Widget _buildButtonTile(
    BuildContext context, {
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool available = true,
    String? reason,
  }) {
    final scheme = Theme.of(context).colorScheme;
    if (topStrip) {
      final radius = BorderRadius.circular(8);
      final bg = context.isDark
          ? scheme.onSurface.withValues(alpha: 0.04)
          : scheme.surface;
      final border = scheme.outlineVariant.withValues(
        alpha: available ? 0.45 : 0.18,
      );
      final fg = available
          ? scheme.onSurface
          : scheme.onSurface.withValues(alpha: 0.4);

      final pill = Center(
        child: Material(
          color: bg,
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: border, width: 0.9),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            borderRadius: radius,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 9.5,
                vertical: 4.5,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 14, color: fg),
                  const SizedBox(width: 5.5),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: fg,
                    ),
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.fade,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      return reason == null ? pill : Tooltip(message: reason, child: pill);
    }

    final fg = available
        ? scheme.onSurface
        : scheme.onSurface.withValues(alpha: 0.38);
    final iconColor = available
        ? scheme.onSurface.withValues(alpha: 0.84)
        : scheme.onSurface.withValues(alpha: 0.32);

    final item = Material(
      color: Colors.transparent,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 15.5, color: iconColor),
                const SizedBox(width: 5.5),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.15,
                    fontWeight: FontWeight.w500,
                    color: fg,
                  ),
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.fade,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return reason == null ? item : Tooltip(message: reason, child: item);
  }

  Widget _buildDetachedPluginButton(
    BuildContext context,
    List<ffi.PluginInfo> plugins,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: l10n.plugins,
      child: Semantics(
        button: true,
        label: l10n.plugins,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: () => unawaited(_showPluginsSheet(context, plugins)),
          child: Center(
            child: Icon(
              Icons.extension_outlined,
              size: 19,
              color: scheme.onSurface.withValues(alpha: 0.9),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildItem(
    BuildContext context,
    ServerFuncEntry entry,
    WidgetRef ref,
  ) {
    final e = entry.btn;
    // An entry this connection cannot serve stays on the row, dimmed and at
    // the end of it, and says so when tapped. Dropped, it left a row whose
    // length changed with the server and no answer to "where did the terminal
    // go" — which is the agent's doing, not this app's, and is worth one
    // sentence.
    final available = entry.available;
    // What would make it available, where the agent's operator can: the same
    // words on hover and on a tap.
    final reason = available
        ? null
        : entry.reason ?? l10n.funcUnavailableFmt(e.toStr);
    return _buildButtonTile(
      context,
      icon: e.icon,
      label: e.toStr,
      available: available,
      reason: reason,
      onTap: reason == null
          ? () => runServerFunc(e, spi, context, ref)
          : () => Toast.show(reason),
    );
  }

  Widget _buildPluginItem(BuildContext context, ffi.PluginInfo plugin) {
    return _buildButtonTile(
      context,
      icon: PluginGlyphBadge.resolveGlyph(plugin.glyph),
      label: plugin.title,
      onTap: () => PluginRunPage.route.go(
        context,
        args: PluginRunArgs(plugin.id, initialServerId: spi.id),
      ),
    );
  }

  Widget _buildPluginGroupItem(
    BuildContext context,
    List<ffi.PluginInfo> plugins,
  ) {
    return _buildButtonTile(
      context,
      icon: Icons.extension_outlined,
      label: l10n.plugins,
      onTap: () => unawaited(_showPluginsSheet(context, plugins)),
    );
  }

  Future<void> _showPluginsSheet(
    BuildContext context,
    List<ffi.PluginInfo> plugins,
  ) async {
    final picked = await showPluginPickerSheet(
      context,
      plugins: plugins,
      commands: [
        for (final offered in pluginCommandsOn(
          context,
          spi.id,
          ffi.PluginCommandContext.server,
        ))
          if (offered.plugin.supportsServer(
            targetOs: targetOs,
            hasShellAccess: hasShellAccess,
          ))
            offered,
      ],
    );
    if (picked == null || !context.mounted) return;
    switch (picked) {
      case PickedPlugin(:final plugin):
        await PluginRunPage.route.go(
          context,
          args: PluginRunArgs(plugin.id, initialServerId: spi.id),
        );
      case PickedCommand(:final offered):
        await runPluginCommand(
          context,
          offered,
          serverId: spi.id,
          target: const ffi.PluginCommandTarget.server(),
        );
    }
  }
}

/// Whether [serverId] has any plugin entry (runnable native UI or `server`
/// context command) reachable in [ServerFuncBar]. Shared by host layouts
/// (`ServerDetailPage`, `ServerTabFuncBar`) so command-only plugins stay
/// reachable even when a server exposes no built-in action buttons.
bool watchHasServerPluginEntries(
  WidgetRef ref, {
  required String serverId,
  required String? targetOs,
  required bool hasShellAccess,
}) {
  final hasUi = ref.watch(
    pluginsProvider.select(
      (s) =>
          s.asData?.value.runnableUi
              .forServer(targetOs: targetOs, hasShellAccess: hasShellAccess)
              .isNotEmpty ??
          false,
    ),
  );
  if (hasUi) return true;
  final commands = ref.watch(
    pluginsProvider.select(
      (s) =>
          s.asData?.value.commandsIn(const {
            ffi.PluginCommandContext.server,
          }) ??
          const <OfferedCommand>[],
    ),
  );
  if (commands.isEmpty) return false;
  ref.watch(pluginAllowedServersVersionProvider);
  final service = ref.read(pluginServiceProvider);
  return commands.any(
    (offered) =>
        service.isServerAllowed(offered.plugin.id, serverId) &&
        offered.plugin.supportsServer(
          targetOs: targetOs,
          hasShellAccess: hasShellAccess,
        ),
  );
}

/// Which entries a connection can actually serve, in the order the user
/// arranged them.
///
/// A function rather than a method on the row, because the page that hosts the
/// row needs the same answer before it builds one.
List<ServerFuncEntry> serverFuncBtnsFor(
  Spi spi,
  MonitorAccess? granted,
) {
  final ordered = () {
    try {
      final vals = <ServerFuncBtn>[];
      final list = Stores.setting.serverFuncBtns.fetch();
      for (final stored in list) {
        final btn = ServerFuncBtn.byStored(stored);
        if (btn != null) vals.add(btn);
      }
      return vals;
    } catch (e) {
      return ServerFuncBtn.values;
    }
  }();

  // An entry the connection cannot serve would open a page that can never
  // load, so it is dimmed and moved to the end of the row rather than opened
  // or dropped: nothing the user could do here would make it work — it is the
  // agent's decision, or the transport's — but a row that silently gets
  // shorter leaves no way to ask what happened to it.
  //
  // The row is one line at every width and scrolls, so the entries that follow
  // cost nothing but the scroll they are past.
  final available = <ServerFuncEntry>[];
  final rest = <ServerFuncEntry>[];
  for (final btn in ordered) {
    final ok = btn.availableOn(spi, granted);
    final entry = (
      btn: btn,
      available: ok,
      reason: ok ? null : btn.unavailableReason(spi, granted),
    );
    (entry.available ? available : rest).add(entry);
  }
  return [...available, ...rest];
}

/// Does what one entry of the function row does.
///
/// A function rather than a method on the row, because the row is not the only
/// place a server's functions are reached from: the list offers the same set
/// behind a long press, and two copies of "what Terminal does" is how the two
/// come to do different things.
void runServerFunc(
  ServerFuncBtn value,
  Spi spi,
  BuildContext context,
  WidgetRef ref, {
  bool untrusted = false,
}) async {
    switch (value) {
      case ServerFuncBtn.files:
        // Only a pure-SSH server connects up front. A server carrying Monitor
        // (whether leading or as a fallback) resolves and fails over inside
        // [ServerFilePage] so an unreachable SSH primary does not block opening
        // the agent's file API. Nor does this device, whose files are read in
        // place.
        final hasOtherWayIn =
            SpiRouteQuery.isLocalServer(spi) ||
            !SpiRouteQuery.hasEnabledKind(spi, NodeKind.ssh) ||
            SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor);
        if (!hasOtherWayIn && !await _ensureSshClient(context, spi.id, ref)) {
          return;
        }
        if (!context.mounted) return;
        // Into the file tab rather than over whatever is on screen, so two
        // servers can be open at once and neither is lost by opening the other.
        ref.read(fileBrowserRequestsProvider.notifier).add(spi);
        ref.read(homeTabRequestProvider.notifier).go(AppTab.file);
        break;
      case ServerFuncBtn.snippet:
        final snippetState = ref.read(snippetProvider);
        if (snippetState.snippets.isEmpty) {
          Toast.show(libL10n.empty);
          return;
        }
        final snippetRegistry = ref.read(tagRegistryProvider(TagScope.snippet));
        final visibleTags = <String>{
          for (final t in snippetRegistry.enabledNames)
            if (snippetState.tags.contains(t)) t,
          for (final t in snippetState.tags)
            if (snippetRegistry.isEnabled(t)) t,
        };
        final session = await showSnippetFlowSheet(
          context,
          spi: spi,
          snippets: snippetState.snippets,
          tags: visibleTags,
          untrusted: untrusted,
        );
        _handOverSnippetSession(context, ref, spi, session);
        break;
      case ServerFuncBtn.container:
        if (!await _ensureExec(context, spi.id, ref)) return;
        if (!context.mounted) return;
        final args = SpiRequiredArgs(spi);
        unawaited(ContainerPage.route.go(context, args));
        break;
      case ServerFuncBtn.terminal:
        _gotoSSH(spi, ref);
        break;
      case ServerFuncBtn.power:
        if (!await _ensureExec(context, spi.id, ref)) return;
        if (!context.mounted) return;
        // One button for three commands: three entries of their own would be
        // three of the few this row has space for, spent on the same thing.
        await ServerPower.pick(context, ref, spi);
        break;
      case ServerFuncBtn.portForward:
        // No connection first: a forward is dialled over SSH or the agent's
        // relay when it starts, and says there why it could not.
        final args = SpiRequiredArgs(spi);
        unawaited(PortForwardPage.route.go(context, args));
        break;
      case ServerFuncBtn.remoteDesktop:
        // A monitor-backed server has nothing to connect here: the agent dials
        // the target when the session opens, and the profile page works without
        // it. Asking for an SSH client whenever SSH happens to be configured
        // would refuse the transport this button was just made available on —
        // a server carrying both can fall through to the agent, and only
        // `_openTunnel` knows which one the session will end up using.
        final hasOtherWayIn =
            !SpiRouteQuery.hasEnabledKind(spi, NodeKind.ssh) ||
            SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor);
        if (!hasOtherWayIn && !await _ensureSshClient(context, spi.id, ref)) {
          return;
        }
        if (!context.mounted) return;
        // Into the tab, on this server, rather than a page of its own over the
        // detail page: sessions live in the tab, and a pushed copy of its list
        // had nowhere to go back to.
        ref.read(remoteDesktopServerRequestProvider.notifier).go(spi.id);
        ref.read(homeTabRequestProvider.notifier).go(AppTab.remoteDesktop);
        break;
  }
}

/// Opens a terminal on [spi] in the SSH tab.
///
/// One way in. A terminal opened from here used to be a page pushed over
/// whatever was on screen, unknown to the SSH tab and its sessions, so the
/// same server opened twice gave two shells that could not see each other and
/// only one of which survived a relaunch.
void _gotoSSH(Spi spi, WidgetRef ref) {
  ref.read(terminalRequestsProvider.notifier).add(spi);
  ref.read(homeTabRequestProvider.notifier).go(AppTab.ssh);
}

/// Opens whatever connection running a command needs, before opening a page
/// that runs one.
///
/// Which transport that turns out to be is [ServerNotifier.ensureExec]'s
/// business — over SSH it connects a client, through a monitor agent there is
/// nothing to connect, so for that transport this only reports what the page
/// would have reported anyway. It is not a permission check: an agent that
/// refuses the link answers 403 to the first command, inside the page. Connecting here rather than only reporting a missing connection: the
/// SSH path builds its client during the status fetch, so a server the user
/// has not looked at yet has none, and "wait for the connection" would be
/// advice that never comes true.
Future<bool> _ensureExec(BuildContext context, String id, WidgetRef ref) {
  return _ensure(context, id, ref, (n) => n.ensureExec());
}

/// Makes sure an SSH connection exists before opening a page that needs the
/// byte streams only it can carry — SFTP and port forwarding.
///
/// Only ever called for a server whose [ServerCapabilities.byteStream] is
/// true: port forwarding is hidden without it, and the file entry asks before
/// calling this, since it is also offered where the files arrive over the
/// agent's own API and there is no stream to open.
Future<bool> _ensureSshClient(BuildContext context, String id, WidgetRef ref) {
  return _ensure(context, id, ref, (n) => n.ensureShellClient());
}

/// Returns false — after telling the user why — when [connect] could not.
/// Callers must re-check `context.mounted` before navigating, since this can
/// await a real connection attempt.
Future<bool> _ensure(
  BuildContext context,
  String id,
  WidgetRef ref,
  Future<void> Function(ServerNotifier) connect,
) async {
  final notifier = ref.read(serverProvider(id).notifier);

  // Said only when there is going to be a connection — a transport with no
  // persistent session never waits for one, so announcing it there put "wait
  // for the connection" on screen at the same moment the page it was about
  // opened.
  if (ref.read(serverProvider(id)).execWillConnect && context.mounted) {
    Toast.show(l10n.waitConnection);
  }
  try {
    await connect(notifier);
    return true;
  } catch (e, s) {
    Loggers.app.warning('Connect $id for a server function', e, s);
    if (context.mounted) {
      Toast.error(
        e is Err ? (e.message ?? e.type.name) : e.toString(),
      );
    }
    return false;
  }
}

/// Shows [snippet] as it will run on [spi], and runs it only once the user
/// confirms — behind a countdown when [untrusted] is true (e.g. a
/// `serverbox://` link that can come from anywhere).
Future<void> confirmAndRunSnippet(
  BuildContext context,
  WidgetRef ref,
  Spi spi,
  Snippet snippet, {
  bool untrusted = false,
}) async {
  final session = await showSnippetFlowSheet(
    context,
    spi: spi,
    snippets: [snippet],
    tags: const {},
    initialSnippet: snippet,
    untrusted: untrusted,
  );
  _handOverSnippetSession(context, ref, spi, session);
}

void _handOverSnippetSession(
  BuildContext context,
  WidgetRef ref,
  Spi spi,
  TerminalSession? session,
) {
  if (session == null) return;
  if (!context.mounted) {
    session.close();
    return;
  }
  ref.read(terminalRequestsProvider.notifier).add(spi, session: session);
  ref.read(homeTabRequestProvider.notifier).go(AppTab.ssh);
}
