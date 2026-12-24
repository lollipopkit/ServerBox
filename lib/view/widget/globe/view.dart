import 'dart:async';
import 'dart:ui' as ui;

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/diag.dart';
import 'package:server_box/data/model/server/geo.dart';
import 'package:server_box/view/widget/globe/controller.dart';
import 'package:server_box/view/widget/globe/land.dart';
import 'package:server_box/view/widget/globe/layout.dart';
import 'package:server_box/view/widget/globe/overlay.dart';
import 'package:server_box/view/widget/globe/painter.dart';
import 'package:server_box/view/widget/globe/projection.dart';

export 'package:server_box/view/widget/globe/overlay.dart' show GlobeItem;

/// The globe, with servers floating over it on leader lines.
///
/// Everything about how it is drawn is in `painter.dart`; everything about
/// where things go is in `projection.dart` and `layout.dart`, both pure.
/// Camera orientation, coasting and idle rotation live in `controller.dart`.
class GlobeView extends StatefulWidget {
  const GlobeView({
    super.key,
    required this.items,
    required this.cardSize,
    this.onTapItem,
    this.initialCoord,
    this.labelLimit,
    this.unplaced = const [],
    this.unplacedLabel,
    this.unplacedAction,
    this.action,
  }) : assert(labelLimit == null || labelLimit >= 0);

  final List<GlobeItem> items;

  /// Servers nothing could place, along the bottom.
  ///
  /// They have to be somewhere. A server that is simply absent from the globe
  /// reads as the globe having lost it, and the honest answer — "this one has
  /// no coordinate, and here is where to give it one" — is not something a
  /// missing dot can say.
  ///
  /// A row rather than a second globe or a dialog, because for most people it
  /// is empty and for the rest it is one or two: a machine behind NAT, or one
  /// on a range the city data has never heard of. It is the whole list, though,
  /// on an install that has not downloaded that data — nothing places anything
  /// then except a coordinate typed by hand.
  final List<Widget> unplaced;

  /// What the caption over [unplaced] says, or null for no caption at all.
  ///
  /// The caller supplies it because the caller is what knows *why* — this
  /// widget is given rectangles.
  ///
  /// Null used to fall back to "Unknown", which named nothing: next to
  /// [unplacedAction] it read as a button called "Unknown Download". A caption
  /// is either an answer or absent.
  final String? unplacedLabel;

  /// Something to do about the whole strip, on the caption's line.
  ///
  /// One thing rather than one per chip, because when it applies it applies to
  /// all of them: the case it exists for is the city data not being downloaded,
  /// which is why *every* server is down here and not why any particular one
  /// is. The chips each open a server editor; this does not belong among them.
  ///
  /// Beside the caption rather than under it, so the strip keeps the height it
  /// had — see [GlobeUnplacedStrip] for why that matters.
  final Widget? unplacedAction;

  /// A control pinned to the top right, over the globe.
  ///
  /// The globe is sometimes the whole page — the server tab hides the bar over
  /// it and the navigation under it to give it the window — and then this is
  /// the only way out.
  ///
  /// Handed to this widget rather than stacked over it by the caller because
  /// the card layout has to know it is there: a card goes wherever there is
  /// room, and the top right corner is room. See [placeGlobeItems].
  final Widget? action;

  /// How big a card is, fixed rather than measured.
  ///
  /// The layout has to know the sizes *before* the cards are built, since it
  /// decides where to build them — and measuring first would mean a layout
  /// pass per frame of a drag. Fixed also means the arrangement does not
  /// reshuffle when a reading changes from 9% to 10%.
  final Size cardSize;

  final void Function(String id)? onTapItem;

  /// Where the globe faces when it opens. Null starts on the first server, so
  /// the thing the user came to look at is the thing in the middle.
  final GeoCoord? initialCoord;

  /// Maximum number of cards shown simultaneously on the near hemisphere.
  ///
  /// When null, [globeLabelCapacity] chooses a cap from the available viewport
  /// and [cardSize]. Extra visible servers remain as dots rather than clearing
  /// all cards; tapping an unlabelled dot reveals its card, and a second tap
  /// (or tapping the card) opens it. Set to 0 to keep all cards hidden until
  /// tapped.
  final int? labelLimit;

  @override
  State<GlobeView> createState() => _GlobeViewState();
}

class _GlobeViewState extends State<GlobeView> with TickerProviderStateMixin {
  late final GlobeController _controller;

  /// Which server is labelled when there are too many to label them all.
  String? _selected;

  /// Previous-frame layout memory used to keep card positions and Top-K
  /// membership continuous across drag frames without teleporting.
  Size? _lastViewportSize;
  Size? _lastCardSize;
  Map<String, Offset> _lastCenters = const {};
  Map<String, Offset> _lastAnchors = const {};
  Set<String> _lastLabelledIds = const {};

  /// Cached layout inputs & result so unrelated rebuilds (shader/land load,
  /// theme change, status colour updates) reuse the settled placements instead
  /// of re-running warm-start relaxation on a stationary globe.
  ({
    GlobeCamera camera,
    Size size,
    Size cardSize,
    double unplacedHeight,
    Size actionSize,
    int maxLabels,
    String? selectedId,
    List<({String id, GeoCoord coord})> itemCoords,
  })? _lastLayoutKey;
  List<GlobePlacement> _lastPlacements = const [];

  bool _sameItemCoords(
    List<({String id, GeoCoord coord})> a,
    List<GlobeItem> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id || a[i].coord != b[i].coord) return false;
    }
    return true;
  }

  late final AnimationController _entrance = AnimationController(
    vsync: this,
    duration: Durations.medium4,
  )..forward();

  ui.FragmentShader? _shader;
  GlobeLand? _land;

  /// How tall the unplaced strip is, once it has been laid out.
  ///
  /// Cards are kept out of it — see [placeGlobeItems]. It cannot be a
  /// constant: the strip is a caption over chips the *caller* builds, so its
  /// height is whatever those come to. Measured and fed back on the next
  /// frame, which is safe because the strip fades in with the entrance: the
  /// one frame in which a card could overlap is a frame the strip is
  /// transparent for.
  double _unplacedHeight = 0;
  final _unplacedKey = GlobalKey();

  void _scheduleUnplacedMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box =
          _unplacedKey.currentContext?.findRenderObject() as RenderBox?;
      final height = box?.hasSize == true ? box!.size.height : 0.0;
      // Sub-pixel changes are not worth a rebuild, and comparing exactly would
      // make this loop on a fractional layout.
      if ((height - _unplacedHeight).abs() < 0.5) return;
      setState(() => _unplacedHeight = height);
    });
  }

  /// How big [GlobeView.action] turned out to be, or zero when there is none.
  ///
  /// Measured for the same reason the strip's height is: the caller builds it,
  /// so its size is whatever it comes to — and unlike the strip it is a
  /// rectangle rather than a band, since it takes one corner and cards may
  /// still use the rest of that row.
  Size _actionSize = Size.zero;
  final _actionKey = GlobalKey();

  void _scheduleActionMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final box = _actionKey.currentContext?.findRenderObject() as RenderBox?;
      final size = box?.hasSize == true ? box!.size : Size.zero;
      if ((size.width - _actionSize.width).abs() < 0.5 &&
          (size.height - _actionSize.height).abs() < 0.5) {
        return;
      }
      setState(() => _actionSize = size);
    });
  }

  @override
  void initState() {
    super.initState();
    _controller = GlobeController(
      vsync: this,
      coords: () => widget.items.map((item) => item.coord),
      initialCoord: widget.initialCoord ?? widget.items.firstOrNull?.coord,
    )..addListener(_onControllerChanged);
    if (widget.unplaced.isNotEmpty) _scheduleUnplacedMeasure();
    if (widget.action != null) _scheduleActionMeasure();
    unawaited(_loadShader());
    unawaited(_loadLand());
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  /// Also where the idle rotation is first considered, since whether it may
  /// run at all depends on [GlobeController.reduceMotion] and that needs a
  /// context.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _controller.setReduceMotion(context.reduceMotion);
  }

  /// Faces the first server, once there is one to face.
  ///
  /// The coordinate arrives *after* the first build. Nothing is placed until
  /// the lookups finish, so `initState` sees an empty list, starts at a
  /// default, and the globe opens over the Atlantic however many servers are
  /// about to appear on it — which is what it did, because nothing looked
  /// again.
  ///
  /// Only until something has been faced or the user has turned it. A globe
  /// that re-aimed itself every time a lookup came back would snatch the view
  /// away mid-drag.
  @override
  void didUpdateWidget(GlobeView old) {
    super.didUpdateWidget(old);
    // Before the early return below: the servers this is given change while
    // the lookups come back, and whether any of them is hidden changes with
    // them — including from "none" to "some" long after the globe was faced.
    _controller.syncAutoRotation();
    // Here rather than in `build`: the strip only changes when the caller
    // rebuilds, and `build` runs on every frame of a drag.
    if (old.unplaced.length != widget.unplaced.length ||
        (old.unplacedAction == null) != (widget.unplacedAction == null) ||
        old.unplacedLabel != widget.unplacedLabel) {
      _scheduleUnplacedMeasure();
    }
    if ((old.action == null) != (widget.action == null)) {
      _scheduleActionMeasure();
    }
    if (_selected != null && !widget.items.any((i) => i.id == _selected)) {
      _selected = null;
    }
    final start = widget.initialCoord ?? widget.items.firstOrNull?.coord;
    if (_controller.faceIfUnfaced(start)) {
      _controller.syncAutoRotation();
    }
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_onControllerChanged)
      ..dispose();
    _entrance.dispose();
    // The program owns GPU memory and is not collected with the widget.
    _shader?.dispose();
    super.dispose();
  }

  Future<void> _loadShader() async {
    try {
      final program = await ui.FragmentProgram.fromAsset(
        'assets/shaders/globe.frag',
      );
      if (!mounted) return;
      setState(() => _shader = program.fragmentShader());
    } catch (e, s) {
      // Not fatal and not worth a dialog: the painter draws a plain gradient
      // sphere instead. Logged because a driver that will not take this is
      // worth knowing about from a report — and reported, because the fallback
      // is silent by design, so nobody would think to send one. How many
      // devices land on it is the only thing that says whether the shader is
      // worth keeping.
      Diag.crumb(
        SbDiag.globe,
        'shader unavailable',
        level: DiagLevel.warning,
        data: {'error': Redact.error(e)},
      );
      Loggers.app.warning('Globe shader unavailable', e, s);
    }
  }

  Future<void> _loadLand() async {
    final land = await BundledLand.shared.load();
    if (!mounted || land == null) return;
    setState(() => _land = land);
  }

  void _onTapUp(
    TapUpDetails details,
    GlobeProjection projection,
    Set<String> labelledIds,
    Map<String, GlobeItem> byId,
  ) {
    // Here as well as in `onScaleStart`, because a tap that never moves does
    // not start a scale gesture at all — the tap recognizer takes the arena.
    // Without this the globe kept turning the tapped server out of view,
    // which is the app taking back what the tap had just done.
    _controller.stopAutoRotation();
    final cluster = _controller.hitTestCluster(
      details.localPosition,
      projection.camera.radius,
      projection.camera.center,
      widget.items,
    );
    if (cluster.isEmpty) {
      if (_selected != null) setState(() => _selected = null);
      return;
    }
    if (cluster.length == 1) {
      final hit = cluster.single;
      if (labelledIds.contains(hit)) {
        if (_selected == hit) setState(() => _selected = null);
        widget.onTapItem?.call(hit);
      } else {
        setState(() => _selected = hit);
      }
      return;
    }

    // Multiple overlapping dots share this tap target: cycle through any
    // unlabelled server in the cluster so co-located hosts stay reachable.
    final unlabelled = <String>{
      for (final id in cluster)
        if (!labelledIds.contains(id)) id,
    };
    if (unlabelled.isEmpty) {
      var target = cluster.first;
      if (_selected != null && cluster.contains(_selected)) {
        final selectedItem = byId[_selected!];
        final firstItem = byId[cluster.first];
        if (selectedItem != null && firstItem != null) {
          final delta =
              projection.project(selectedItem.coord).offset -
              projection.project(firstItem.coord).offset;
          // Only prefer `_selected` when it is genuinely co-located with the
          // tapped dot; otherwise honour a direct tap on a nearby neighbour.
          if (delta.distance <= 2.0) target = _selected!;
        }
      }
      if (_selected == target) setState(() => _selected = null);
      widget.onTapItem?.call(target);
      return;
    }

    // First tap on a cluster picks the closest unlabelled dot; subsequent taps
    // while already cycling step in a tap-independent id order so finger jitter
    // between nearby dots can never oscillate and skip a third member.
    String next = unlabelled.first;
    if (_selected != null && cluster.contains(_selected)) {
      final canonical = [...cluster]..sort();
      final currentIdx = canonical.indexOf(_selected!);
      for (var step = 1; step <= canonical.length; step++) {
        final candidate = canonical[(currentIdx + step) % canonical.length];
        if (unlabelled.contains(candidate)) {
          next = candidate;
          break;
        }
      }
    }
    setState(() => _selected = next);
  }

  @override
  Widget build(BuildContext context) {
    final palette = GlobePalette.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        final center = Offset(size.width / 2, size.height / 2);
        // A disc sized to leave comfortable breathing room around the perimeter
        // while still giving clusters on the face space to spread clearly.
        final radius =
            size.shortestSide / 2 * kGlobeBaseRadiusFraction * _controller.zoom;
        final camera = _controller.cameraFor(radius, center);
        final projection = GlobeProjection(camera);

        final maxLabels =
            widget.labelLimit ??
            globeLabelCapacity(
              size: size,
              cardSize: widget.cardSize,
              unplacedHeight: _unplacedHeight,
            );
        final prevKey = _lastLayoutKey;
        final inputsUnchanged =
            prevKey != null &&
            prevKey.camera == camera &&
            prevKey.size == size &&
            prevKey.cardSize == widget.cardSize &&
            prevKey.unplacedHeight == _unplacedHeight &&
            prevKey.actionSize == _actionSize &&
            prevKey.maxLabels == maxLabels &&
            prevKey.selectedId == _selected &&
            _sameItemCoords(prevKey.itemCoords, widget.items);

        final List<GlobePlacement> placements;
        if (inputsUnchanged) {
          placements = _lastPlacements;
        } else {
          final sameViewport =
              _lastViewportSize == size && _lastCardSize == widget.cardSize;
          placements = placeGlobeItems(
            items: widget.items,
            projection: projection,
            size: size,
            center: center,
            cardSize: widget.cardSize,
            unplacedHeight: _unplacedHeight,
            actionSize: _actionSize,
            maxLabels: maxLabels,
            selectedId: _selected,
            stickyIds: sameViewport ? _lastLabelledIds : const {},
            previousCenters: sameViewport ? _lastCenters : null,
            previousAnchors: sameViewport ? _lastAnchors : null,
          );
          _lastViewportSize = size;
          _lastCardSize = widget.cardSize;
          _lastLabelledIds = {for (final p in placements) p.id};
          _lastCenters = {for (final p in placements) p.id: p.rect.center};
          _lastAnchors = {for (final p in placements) p.id: p.anchor};
          _lastPlacements = placements;
          _lastLayoutKey = (
            camera: camera,
            size: size,
            cardSize: widget.cardSize,
            unplacedHeight: _unplacedHeight,
            actionSize: _actionSize,
            maxLabels: maxLabels,
            selectedId: _selected,
            itemCoords: [
              for (final item in widget.items)
                (id: item.id, coord: item.coord),
            ],
          );
        }
        final labelledIds = _lastLabelledIds;
        final selectedLeaderIdx = _selected == null
            ? -1
            : placements.indexWhere((p) => p.id == _selected);
        final byId = {for (final item in widget.items) item.id: item};

        return AnimatedBuilder(
          animation: _entrance,
          builder: (context, _) {
            final t = Curves.easeOutCubic.transform(_entrance.value);
            return Listener(
              // Outside the `GestureDetector` rather than inside: a signal is
              // not routed through the gesture arena at all, so there is no
              // competition to lose and nothing to disambiguate.
              onPointerSignal: _controller.onPointerSignal,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onScaleStart: _controller.onScaleStart,
                onScaleUpdate: (d) => _controller.onScaleUpdate(d, radius),
                onScaleEnd: (d) => _controller.onScaleEnd(d, radius),
                onTapUp: (d) => _onTapUp(d, projection, labelledIds, byId),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned.fill(
                      // Clipped, and only this layer is. The `Stack` above is
                      // `Clip.none` so a card near the rim is not cut off — but
                      // the sphere is wider than the box past about 1.6x zoom,
                      // and unclipped it paints over whatever is beside the
                      // globe: the actions row above it, the pane next to it.
                      child: RepaintBoundary(
                        child: ClipRect(
                          // Scaled about the middle, so the globe opens out of the
                          // page rather than sliding in from an edge.
                          child: Transform.scale(
                            scale: _controller.reduceMotion
                                ? 1
                                : 0.86 + 0.14 * t,
                            child: CustomPaint(
                              painter: GlobePainter(
                                projection: projection,
                                land: _land,
                                markers: [
                                  for (final item in widget.items)
                                    (
                                      id: item.id,
                                      coord: item.coord,
                                      color: item.color,
                                    ),
                                ],
                                leaders: [
                                  for (final p in placements)
                                    (
                                      card: p.rect,
                                      anchor: p.anchor,
                                      fade: horizonFadeAt(p.depth),
                                    ),
                                ],
                                palette: palette,
                                shader: _shader,
                                opacity: t,
                                labelledIds: labelledIds,
                                selectedId: _selected,
                                selectedLeaderIndex: selectedLeaderIdx >= 0
                                    ? selectedLeaderIdx
                                    : null,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    // Reversed so the selected and frontmost cards paint on top
                    // and win taps if a crowded viewport forces slight overlap.
                    for (final placement in placements.reversed)
                      Positioned(
                        // Keyed, and it is not decoration: the placements are
                        // sorted front to back, so two servers swapping depth
                        // mid-rotation swaps their position in this list. With
                        // no key Flutter matches children by index and hands one
                        // card's element the other card's widget — ink splashes
                        // and any per-card state jump between cards as the globe
                        // turns.
                        key: ValueKey(placement.id),
                        left: placement.rect.left,
                        top: placement.rect.top,
                        width: placement.rect.width,
                        height: placement.rect.height,
                        child: Opacity(
                          // The entrance and the horizon, multiplied: a card
                          // near the limb during the opening animation is dim
                          // for both reasons and should not be full strength
                          // for either.
                          opacity: t * horizonFadeAt(placement.depth),
                          // By map rather than `firstWhere`, which is a linear
                          // scan per card inside a build that runs every frame.
                          child: byId[placement.id]?.card ?? const SizedBox(),
                        ),
                      ),
                    if (widget.unplaced.isNotEmpty)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: Opacity(
                          opacity: t,
                          child: KeyedSubtree(
                            key: _unplacedKey,
                            child: GlobeUnplacedStrip(
                              unplaced: widget.unplaced,
                              label: widget.unplacedLabel,
                              action: widget.unplacedAction,
                            ),
                          ),
                        ),
                      ),
                    // Last, so it is above every card. It is the way off this
                    // screen where there is one, and a card that happened to be
                    // laid out over it would take the taps.
                    if (widget.action case final action?)
                      Positioned(
                        top: kGlobeActionInset,
                        right: kGlobeActionInset,
                        child: Opacity(
                          opacity: t,
                          child: KeyedSubtree(key: _actionKey, child: action),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}
