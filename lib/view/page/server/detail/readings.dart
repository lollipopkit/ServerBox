part of 'view.dart';

// --- The devices a metric is the sum of ---

extension on _ServerDetailPageState {
  /// The devices drawn for [kind], in [MetricDevices.names] order so a device
  /// keeps its colour as the busiest one changes.
  List<String> _plottedDevices(ServerMetricKind kind, MetricDevices devices) {
    final picked = _devicePick[kind];
    if (picked == null) return devices.defaults;
    final selected = [
      for (final name in devices.names)
        if (picked.contains(name)) name,
    ];
    return selected.isEmpty ? devices.defaults : selected;
  }

  /// One line per device, or null where the aggregate is what there is: a
  /// single device, or a window/metric that carries only totals.
  List<HistorySeries>? _deviceSeries(
    ServerState srv,
    MetricWindow window,
    ServerMetricKind kind,
  ) {
    final devices = MetricDevices.of(srv, kind, window: window);
    if (devices == null) return null;
    final plotted = _plottedDevices(kind, devices);
    final series = [
      if (plotted case [final name] when devices.alone != null)
        ...devices.alone!(name)
      else
        for (final (i, name) in plotted.indexed)
          HistorySeries(
            devices.legend?.call(name) ?? name,
            ChartPalette.lines[i % kMaxDeviceLines],
            devices.byDevice[name] ?? const <double?>[],
          ),
    ];
    return series.any((s) => s.hasSpots) ? series : null;
  }
}

// --- The CPU's threads ---

const _kCpuCoresFullKey = 'cpu_cores';

extension on _ServerDetailPageState {
  /// Each thread's share, or null where there is nothing to tell apart: one
  /// thread, or Windows, whose WMI reports one load per processor and hands
  /// every thread of it the same.
  List<({String id, double? used})>? _cpuCores(ServerStatus ss) {
    final cpu = ss.cpu;
    if (cpu.coresCount < 2 || ss.system == SystemType.windows) return null;
    return [
      for (var i = 1; i <= cpu.coresCount; i++)
        (id: cpu.now[i].id, used: cpu.usedPercent(coreIdx: i)),
    ];
  }
}

// --- Full-width telemetry sections ---

extension on _ServerDetailPageState {
  Widget _buildMetrics(
    ServerState srv, {
    required bool wide,
    MetricWindow? precomputedWindow,
    List<DetailMetric>? precomputedViews,
  }) {
    final window = precomputedWindow ?? _window(srv);
    final views =
        precomputedViews ??
        serverDetailMetrics(
          srv,
          window,
          deviceSeries: (kind) => _deviceSeries(srv, window, kind),
        );
    if (views.isEmpty) return UIs.placeholder;
    final canMatrix = detailCanMatrix(views);
    final serverId = srv.spi.id;

    return Consumer(
      builder: (_, innerRef, _) {
        final chosen = innerRef.watch(detailFocusProvider(serverId));
        final rawMode = innerRef.watch(detailChartModeProvider(serverId));
        final mode = canMatrix ? rawMode : DetailChartMode.focus;
        final focus =
            views.firstWhereOrNull((e) => e.kind == chosen) ?? views.first;

        return _buildTelemetry(
          srv,
          views,
          window,
          focus: focus,
          mode: mode,
          canMatrix: canMatrix,
          wide: wide,
        );
      },
    );
  }

  void _selectMetric(ServerMetricKind kind) {
    final serverId = widget.args.spi.id;
    ref.read(detailFocusProvider(serverId).notifier).select(kind);
    final modeCtrl = ref.read(detailChartModeProvider(serverId).notifier);
    final wasMatrix =
        ref.read(detailChartModeProvider(serverId)) == DetailChartMode.matrix;
    if (wasMatrix) {
      modeCtrl.setMode(DetailChartMode.focus);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _revealFocus();
      });
    } else {
      _revealFocus();
    }
  }

  /// Telemetry cockpit:
  /// - Focus mode: 4-up KPI strip + 2-column Hero (Focus chart card on
  ///   left, persistent CPU Cores heatmap or Resource Breakdown card on right).
  ///   When high-core threads are expanded on wide viewports, the CPU Cores card
  ///   promotes to a full-width strip below the Hero with animated sizing so the
  ///   focus chart never leaves dead space beside a tall grid.
  /// - 2×2 mode: 2×2 synchronized chart grid + full-width Cores/Breakdown card.
  Widget _buildTelemetry(
    ServerState srv,
    List<DetailMetric> views,
    MetricWindow window, {
    required DetailMetric focus,
    required DetailChartMode mode,
    required bool canMatrix,
    required bool wide,
  }) {
    final loading =
        _customBusy || (_custom == null && _rangeBusy.contains(_range));
    final cores = _cpuCores(srv.status);
    final hasBreakdown = DetailBreakdownSection.hasData(srv.status);
    final coresExpanded = _cardsFull.contains(_kCpuCoresFullKey);

    Widget? companionCard({
      required bool inHeroSide,
      bool promotedFullWidth = false,
    }) {
      if (cores == null && !hasBreakdown) {
        return null;
      }
      final freqMhz = srv.status.cpuFreqMhz;
      final rightMeta = freqMhz != null && freqMhz.isFinite && freqMhz > 0
          ? (freqMhz >= 1000
                ? '${(freqMhz / 1000).toStringAsFixed(2)} GHz'
                : '${freqMhz.round()} MHz')
          : srv.status.cpu.brandLabel;
      final card = CardX(
        radius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 13),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (cores != null) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text.rich(
                          TextSpan(
                            children: [
                              TextSpan(
                                text: l10n.cpuCores,
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              TextSpan(
                                text: '  (${cores.length}t)',
                                style: UIs.text11Grey.copyWith(
                                  fontFeatures: kTabularFigures,
                                ),
                              ),
                            ],
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (rightMeta != null) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            rightMeta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.right,
                            style: UIs.text11Grey.copyWith(
                              fontFeatures: kTabularFigures,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 11),
                  ServerCpuCoreBars(
                    key: ValueKey(
                      '${srv.spi.id}:${inHeroSide ? 'side' : 'full'}',
                    ),
                    cores: cores,
                    // The hero side slot always stays folded so retiring it
                    // during promotion never expands the Hero Row vertically.
                    expanded: inHeroSide ? false : coresExpanded,
                    collapsedRows: inHeroSide
                        ? 5
                        : ServerCpuCoreBars.defaultVisibleRows,
                    alwaysShowFoldWhenExpanded: promotedFullWidth,
                    onToggleExpand: _toggleCpuCores,
                  ),
                  if (inHeroSide && cores.length <= 12 && views.length > 1) ...[
                    const SizedBox(height: 12),
                    DetailHeroResourceTable(
                      metrics: views,
                      selected: focus.kind,
                      onSelect: _selectMetric,
                    ),
                  ],
                ],
                if (cores == null && hasBreakdown)
                  DetailBreakdownSection(
                    status: srv.status,
                    embedded: true,
                  ),
              ],
            ),
          ),
        );
      if (!inHeroSide && cores != null) {
        return KeyedSubtree(key: _coresCardKey, child: card);
      }
      return card;
    }

    if (mode == DetailChartMode.matrix) {
      final sideCard = companionCard(inHeroSide: false);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildMatrixHeader(srv),
          DetailMatrixCharts(
            metrics: views,
            window: window,
            axisOf: (m) => _chartWindow(srv, m, window),
            loading: loading,
            neverSampled: serverNeverSampled(srv),
            isLiveRange: _custom == null && _range == HistoryRange.live,
            rangeLabel: _rangeLabel(wide: true),
            onFocus: _selectMetric,
          ),
          ?sideCard,
        ],
      );
    }

    final focusCard = _buildFocusCard(
      srv,
      focus,
      views,
      window,
      wide: wide,
      canMatrix: canMatrix,
    );
    final hasCompanion = cores != null || hasBreakdown;
    final promoteCoresFullWidth = wide && cores != null && coresExpanded;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DetailKpiStrip(
          metrics: views,
          selected: focus.kind,
          status: srv.status,
          staleAt: serverStaleSince(srv),
          onSelect: _selectMetric,
        ),
        if (wide && hasCompanion)
          LayoutBuilder(
            builder: (context, cons) {
              final minHeroH = widget.barHostsControls ? 292.0 : 324.0;
              final sideWidth = math.max(0.0, cons.maxWidth * 10 / 26);
              final duration = context.motion(Durations.medium2);
              Widget? sideCompanion;
              Widget? fullCompanion;
              return TweenAnimationBuilder<double>(
                tween: Tween<double>(end: promoteCoresFullWidth ? 1.0 : 0.0),
                duration: duration,
                curve: Curves.easeInOutCubic,
                builder: (_, progress, _) {
                  final sideFactor = (1.0 - progress).clamp(0.0, 1.0);
                  final fullFactor = progress.clamp(0.0, 1.0);
                  if (sideFactor > 0 && sideCompanion == null) {
                    final built = companionCard(inHeroSide: true);
                    if (built != null) {
                      sideCompanion = RepaintBoundary(child: built);
                    }
                  }
                  if (fullFactor > 0 && fullCompanion == null) {
                    final built = companionCard(
                      inHeroSide: false,
                      promotedFullWidth: true,
                    );
                    if (built != null) {
                      fullCompanion = RepaintBoundary(child: built);
                    }
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: ConstrainedBox(
                              constraints: BoxConstraints(minHeight: minHeroH),
                              child: focusCard,
                            ),
                          ),
                          if (sideFactor > 0)
                            ClipRect(
                              child: Align(
                                alignment: AlignmentDirectional.topStart,
                                widthFactor: sideFactor,
                                child: IgnorePointer(
                                  ignoring: promoteCoresFullWidth,
                                  child: Opacity(
                                    opacity: sideFactor,
                                    child: SizedBox(
                                      width: sideWidth,
                                      child: ConstrainedBox(
                                        constraints: BoxConstraints(
                                          minHeight: minHeroH,
                                        ),
                                        child: sideCompanion,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (fullFactor > 0)
                        ClipRect(
                          child: Align(
                            alignment: Alignment.topCenter,
                            heightFactor: fullFactor,
                            child: IgnorePointer(
                              ignoring: !promoteCoresFullWidth,
                              child: Opacity(
                                opacity: fullFactor,
                                child: fullCompanion,
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              );
            },
          )
        else ...[
          focusCard,
          ?companionCard(inHeroSide: false),
        ],
      ],
    );
  }

  Widget _topProcsTable(
    ServerState srv, {
    bool standalone = false,
    String? meta,
  }) => DetailTopProcsTable(
    procs: srv.status.topProcs,
    standalone: standalone,
    meta: meta,
    onOpen: ServerCapabilities.ofSpi(srv.spi, granted: srv.agentAccess).shell
        ? () => unawaited(
            PluginRunPage.route.go(
              context,
              args: PluginRunArgs('serverbox.process', initialServerId: srv.spi.id),
            ),
          )
        : null,
  );

  Widget? _buildTopProcsCard(
    ServerState srv, {
    List<ffi.PluginInfo> inlinePlugins = const [],
  }) {
    if (srv.status.topProcs.isEmpty) return null;
    final hasShell = ServerCapabilities.ofSpi(
      srv.spi,
      granted: srv.agentAccess,
    ).shell;
    final hasProcessInline = inlinePlugins.any((p) => p.id == 'serverbox.process');
    // When `serverbox.process` is placed inline on a host with shell access, the
    // native Process header already displays its MetricStore summary and taps
    // directly into `serverbox.process` — omit the duplicate inline row consistently
    // across cold start and non-Linux hosts while keeping other compute-slot
    // plugins visible.
    final remainingInline = hasShell
        ? inlinePlugins.where((p) => p.id != 'serverbox.process').toList()
        : inlinePlugins;
    return CardX(
      radius: BorderRadius.circular(14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              14,
              16,
              remainingInline.isNotEmpty ? 10 : 13,
            ),
            child: hasProcessInline
                ? Consumer(
                    builder: (ctx, procRef, _) => _topProcsTable(
                      srv,
                      standalone: true,
                      meta: readProcessSummary(
                        procRef,
                        srv.spi.id,
                      )?.badgeText(ctx.l10n),
                    ),
                  )
                : _topProcsTable(srv, standalone: true),
          ),
          if (remainingInline.isNotEmpty)
            PluginInlineSlotGroup(
              plugins: remainingInline,
              serverId: srv.spi.id,
            ),
        ],
      ),
    );
  }

  Widget _buildMatrixHeader(ServerState srv) {
    if (widget.barHostsControls) {
      return UIs.placeholder;
    }
    return LayoutBuilder(
      builder: (context, cons) {
        final wideChips = cons.maxWidth >= 460;
        final row = Row(
          children: [
            const Expanded(
              child: Text(
                '2×2',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              flex: 4,
              child: EdgeFadeRow(
                reverse: true,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DetailChartModeToggle(
                      mode: DetailChartMode.matrix,
                      onChanged: (m) => ref
                          .read(detailChartModeProvider(srv.spi.id).notifier)
                          .setMode(m),
                    ),
                    const SizedBox(width: 7),
                    _buildRangeChips(srv, wide: wideChips),
                  ],
                ),
              ),
            ),
          ],
        );
        return CardX(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
            child: row,
          ),
        );
      },
    );
  }

  Widget _buildFocusCard(
    ServerState srv,
    DetailMetric m,
    List<DetailMetric> allMetrics,
    MetricWindow w, {
    required bool wide,
    required bool canMatrix,
  }) {
    final axis = _chartWindow(srv, m, w);
    final chart = ServerChartHero(
      id: srv.spi.id,
      enabled: !widget.bare,
      child: _buildFocusChart(
        srv,
        m,
        w,
        axis,
        wide: wide,
        heightOverride: wide ? 184.0 : null,
      ),
    );
    final stats = _focusStats(m, w, axis, wide: wide);
    final device = _buildDeviceControl(srv, m, w);
    final note = _historyNote(srv, wide: wide);
    final scheme = Theme.of(context).colorScheme;

    final value = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 168),
      child: Text(
        m.value,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: UIs.text27.copyWith(
          fontWeight: FontWeight.w700,
          fontFeatures: kTabularFigures,
        ),
      ),
    );

    return KeyedSubtree(
      key: _focusCardKey,
      child: CardX(
        radius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
            child: LayoutBuilder(
              builder: (_, box) {
                final wideChips = wide && box.maxWidth >= 460;
                final fullToggle = box.maxWidth >= 440;
                final showNote = wide && note != null && box.maxWidth >= 560;
                final rangeTag = _rangeLabel(wide: false).toUpperCase();
                final controlsInTopBar = widget.barHostsControls;
                final inTop4Kpi = DetailKpiStrip.pickTop4(
                  allMetrics,
                ).any((e) => e.kind == m.kind);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (controlsInTopBar)
                      ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: ServerCardSizes.openHead,
                        ),
                        child: Row(
                          children: [
                            Flexible(
                              flex: 0,
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(
                                      text: m.label,
                                      style: const TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    if (!inTop4Kpi && m.value.isNotEmpty)
                                      TextSpan(
                                        text: '  ${m.value}',
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w700,
                                          color: m.error != null
                                              ? scheme.error
                                              : scheme.primary,
                                          fontFeatures: kTabularFigures,
                                        ),
                                      ),
                                    TextSpan(
                                      text: ' · $rangeTag',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: 0.4,
                                        color: scheme.outline,
                                        fontFeatures: kTabularFigures,
                                      ),
                                    ),
                                  ],
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (showNote) ...[
                              const SizedBox(width: 8),
                              Flexible(
                                flex: 1,
                                child: Text(
                                  note,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: UIs.text11Grey,
                                ),
                              ),
                            ],
                            if (device != null) ...[
                              const SizedBox(width: 8),
                              device,
                            ],
                            const SizedBox(width: 10),
                            Expanded(
                              flex: 2,
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: DetailMetricPills(
                                  metrics: allMetrics,
                                  selected: m.kind,
                                  showValues: false,
                                  onSelect: _selectMetric,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    else ...[
                      ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: ServerCardSizes.openHead,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                              flex: 2,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text.rich(
                                      TextSpan(
                                        children: [
                                          TextSpan(
                                            text: m.label,
                                            style: const TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          TextSpan(
                                            text: ' · $rangeTag',
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              letterSpacing: 0.4,
                                              color: scheme.outline,
                                              fontFeatures: kTabularFigures,
                                            ),
                                          ),
                                        ],
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  if (wide && device != null) ...[
                                    const SizedBox(width: 8),
                                    Flexible(child: device),
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              flex: 3,
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: EdgeFadeRow(
                                  reverse: true,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (showNote) ...[
                                        Text(
                                          note,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: UIs.text11Grey,
                                        ),
                                        const SizedBox(width: 8),
                                      ],
                                      if (canMatrix) ...[
                                        _buildCompactModeBtn(
                                          full: fullToggle,
                                        ),
                                        const SizedBox(width: 6),
                                      ],
                                      _buildRangeChips(
                                        srv,
                                        wide: wideChips,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      DetailMetricPills(
                        metrics: allMetrics,
                        selected: m.kind,
                        onSelect: _selectMetric,
                      ),
                    ],
                    if (!wide) ...[
                      const SizedBox(height: 10),
                      ServerDetailEased(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                value,
                                const SizedBox(width: 9),
                                Expanded(
                                  child: ServerDetailFacts(
                                    note: m.bigNote,
                                    stats: stats,
                                  ),
                                ),
                              ],
                            ),
                            if (note != null || device != null) ...[
                              UIs.height7,
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      note ?? '',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: UIs.text11Grey,
                                    ),
                                  ),
                                  ?device,
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ] else
                      const SizedBox(height: 8),
                    ServerDetailEased(child: chart),
                    if (wide)
                      DetailFocusBreakdownBar(
                        status: srv.status,
                        focus: m,
                        stats: stats,
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      );
  }

  Widget _buildCompactModeBtn({
    required bool full,
  }) {
    final serverId = widget.args.spi.id;
    final mode = ref.read(detailChartModeProvider(serverId));
    void setMode(DetailChartMode next) =>
        ref.read(detailChartModeProvider(serverId).notifier).setMode(next);

    if (full) {
      return DetailChartModeToggle(
        mode: mode,
        onChanged: setMode,
      );
    }
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: false,
      label: '2×2',
      child: Tooltip(
        message: '2×2',
        child: Material(
          color: scheme.surfaceContainerHighest,
          shape: const StadiumBorder(),
          child: InkWell(
            borderRadius: BorderRadius.circular(30),
            onTap: () => setMode(DetailChartMode.matrix),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              child: Icon(
                Icons.grid_view_rounded,
                size: 15,
                color: UIs.textGrey.color,
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<MetricStat> _focusStats(
    DetailMetric m,
    MetricWindow w,
    ({({int from, int to})? window, List<ChartBand> bands}) axis, {
    required bool wide,
  }) => [
    ...m.stats,
    if (_custom case final window? when wide)
      (k: l10n.window, v: window.to.difference(window.from).toAgoStr),
    if (axis.bands.isNotEmpty &&
        (_custom != null || _range != HistoryRange.live) &&
        w.times.isNotEmpty)
      (
        k: l10n.stored,
        v: Duration(milliseconds: w.times.last - w.times.first).toAgoStr,
      ),
    if (_custom != null && w.times.isNotEmpty)
      (k: l10n.samples, v: '${w.times.length}'),
  ];

  /// The chart, or the one line that says why there isn't one.
  Widget _buildFocusChart(
    ServerState srv,
    DetailMetric m,
    MetricWindow w,
    ({({int from, int to})? window, List<ChartBand> bands}) axis, {
    required bool wide,
    double? heightOverride,
  }) {
    final height =
        heightOverride ??
        (wide ? ServerCardSizes.openChart : ServerCardSizes.openChartNarrow);
    if (m.error case final err?) {
      return ServerDetailReadingFailed(label: m.label, error: err, wide: wide);
    }
    if (_customBusy || (_custom == null && _rangeBusy.contains(_range))) {
      return ServerDetailChartNotice(
        height: height,
        text: l10n.loadingRangeFmt(_rangeLabel(wide: true)),
        waiting: true,
      );
    }
    if (!m.hasChart) {
      if (serverNeverSampled(srv)) {
        return ServerDetailChartNotice(
          height: height,
          text: l10n.waitingFirstSample,
          waiting: true,
        );
      }
      return ServerDetailChartNotice(
        height: height,
        text: _custom == null && _range == HistoryRange.live
            ? l10n.noHistoryYet
            : l10n.noStoredHistoryFor(m.label),
      );
    }
    return FlightAnchor(
      binding: widget.chartAnchor,
      child: Visibility(
        maintainSize: true,
        maintainAnimation: true,
        maintainState: true,
        visible: !widget.hideChart,
        child: RepaintBoundary(
          child: MetricChart(
            MetricChartSpec(
              series: m.series,
              format: m.format,
              times: w.times,
              window: axis.window,
              bands: axis.bands,
              binaryScale: m.binary,
              height: height,
              fill: true,
              singleLegendExcept: {m.label, libL10n.total},
            ),
          ),
        ),
      ),
    );
  }

  /// Device picker or filesystem dialog button in the chart header.
  Widget? _buildDeviceControl(
    ServerState srv,
    DetailMetric m,
    MetricWindow window,
  ) {
    final ss = srv.status;
    if (m.kind == ServerMetricKind.cpu) return null;
    if (m.kind == ServerMetricKind.mem) {
      final hw = ss.memHw;
      if (hw == null || !hw.hasData) return null;
      final label = switch (hw.effectiveTotalSlots) {
        final total? => l10n.memSlotsFmt(hw.populatedSlots, total),
        null => l10n.devicesFmt(hw.populatedSlots),
      };
      return ServerDetailDeviceButton(
        label: label,
        onTap: _showMemoryHardwareSheet,
      );
    }
    if (m.kind == ServerMetricKind.disk) {
      final blocks = ss.blockDevices;
      if (ss.disk.length < 2 && blocks.isEmpty) return null;
      final disks = [...ss.disk]
        ..sort((a, b) => b.usedPercent.compareTo(a.usedPercent));
      Widget header(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(17, 11, 17, 3),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(text, style: UIs.text13Bold),
        ),
      );
      return ServerDetailDeviceButton(
        label: l10n.devicesFmt(disks.length),
        onTap: () => _showClosableDetailDialog(
          title: libL10n.device,
          child: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (blocks.isNotEmpty) header(l10n.filesystems),
                  for (final disk in disks)
                    ServerDetailDiskItem(disk: disk, status: ss),
                  if (blocks.isNotEmpty) ...[
                    header(l10n.blockDevices),
                    for (final device in blocks)
                      ServerDetailBlockDeviceItem(device: device),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    final hasSeries = _deviceSeries(srv, window, m.kind) != null;
    final devices = MetricDevices.of(
      srv,
      m.kind,
      window: window,
      computeSeries: false,
    );
    if (devices == null) {
      // A single swap area has no separate line to toggle against the total,
      // but still exposes its path, type, usage, and priority in the sheet.
      if (m.kind == ServerMetricKind.swap && ss.swapAreas.length == 1) {
        return ServerDetailDeviceButton(
          label: l10n.devicesFmt(1),
          onTap: () => _showDevicePicker(m.kind),
        );
      }
      return null;
    }
    final label = hasSeries
        ? l10n.devicesPlottedFmt(
            _plottedDevices(m.kind, devices).length,
            devices.names.length,
          )
        : l10n.devicesFmt(devices.names.length);
    return ServerDetailDeviceButton(
      label: label,
      onTap: () => _showDevicePicker(m.kind),
    );
  }

  Future<void> _showMemoryHardwareSheet() async {
    final initialHw = ref.read(serverProvider(widget.args.spi.id)).status.memHw;
    final title = switch (initialHw?.effectiveTotalSlots) {
      final total? => l10n.memSlotsFmt(initialHw!.populatedSlots, total),
      null => libL10n.memory,
    };
    await showRowsSheet<void>(
      context,
      title: title,
      rows: (_) => [
        Consumer(
          builder: (_, sheetRef, _) {
            final hw = sheetRef
                .watch(serverProvider(widget.args.spi.id))
                .status
                .memHw;
            if (hw == null || !hw.hasData) return UIs.placeholder;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final module in hw.modules)
                  ListTile(
                    title: Text(module.displayTitle),
                    subtitle: module.displaySubtitle.isEmpty
                        ? null
                        : Text(module.displaySubtitle, style: UIs.text12Grey),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }

  Future<void> _showDevicePicker(ServerMetricKind kind) async {
    final scheme = Theme.of(context).colorScheme;
    // Pin row order for the lifetime of the sheet so live polls updating
    // throughput/temperature rankings do not reshuffle rows under the user's tap.
    List<String>? pinnedOrder;
    await showRowsSheet<void>(
      context,
      rows: (_) => [
        Consumer(
          builder: (_, sheetRef, _) {
            sheetRef.watch(_detailViewProvider(_viewKey));
            final currentSrv = sheetRef.watch(
              serverProvider(widget.args.spi.id),
            );
            final devices = MetricDevices.of(
              currentSrv,
              kind,
              window: _window(currentSrv),
              computeSeries: false,
            );
            if (devices == null) {
              pinnedOrder = null;
              if (kind == ServerMetricKind.swap &&
                  currentSrv.status.swapAreas.isNotEmpty) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final area in currentSrv.status.swapAreas)
                      ListTile(
                        title: Text(area.path),
                        subtitle: Text(
                          swapAreaSubtitle(area),
                          style: UIs.text12Grey,
                        ),
                      ),
                  ],
                );
              }
              return UIs.placeholder;
            }
            final currentNames = devices.names.toSet();
            if (pinnedOrder == null) {
              pinnedOrder = [...devices.names];
            } else {
              pinnedOrder = [
                for (final n in pinnedOrder!)
                  if (currentNames.contains(n)) n,
                for (final n in devices.names)
                  if (!pinnedOrder!.contains(n)) n,
              ];
            }
            final plotted = _plottedDevices(kind, devices).toSet();

            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final name in pinnedOrder!)
                  ListTile(
                    selected: plotted.contains(name),
                    title: Text(name),
                    subtitle: Text(
                      devices.subtitle(name),
                      style: UIs.text12Grey,
                    ),
                    trailing: plotted.contains(name)
                        ? Icon(Icons.check, color: scheme.primary)
                        : null,
                    onTap: () => _toggleDevice(kind, name, plotted),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }

  void _toggleDevice(ServerMetricKind kind, String name, Set<String> plotted) {
    if (plotted.contains(name) && plotted.length == 1) {
      Toast.show(l10n.oneDeviceAtLeast);
      return;
    }
    _rebuild(() {
      final next = {...plotted};
      if (!next.remove(name)) next.add(name);
      _devicePick[kind] = next;
    });
  }

  /// Toggles full CPU core expansion and scrolls the viewport to align with
  /// the expanded cores card (or back to the focus chart when folding).
  void _toggleCpuCores() {
    final expanding = !_cardsFull.contains(_kCpuCoresFullKey);
    _rebuild(() => _toggleFull(_kCpuCoresFullKey));
    _coreScrollTimer?.cancel();
    _coreScrollTimer = null;
    final targetKey = expanding ? _coresCardKey : _focusCardKey;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _scrollKeyToTop(targetKey);
      if (context.reduceMotion) return;
      _coreScrollTimer = Timer(Durations.medium2 + const Duration(milliseconds: 20), () {
        _coreScrollTimer = null;
        if (!mounted) return;
        if (_cardsFull.contains(_kCpuCoresFullKey) == expanding) {
          _scrollKeyToTop(targetKey);
        }
      });
    });
  }

  /// Aligns [key]'s top edge flush with the viewport's usable top inset.
  void _scrollKeyToTop(GlobalKey key) {
    final ctx = key.currentContext;
    if (ctx == null || !_scrollCtrl.hasClients) return;
    final target = ctx.findRenderObject();
    if (target == null) return;
    final viewport = RenderAbstractViewport.maybeOf(target);
    if (viewport == null) return;

    final position = _scrollCtrl.position;
    final topInset = widget.hostTopFuncStrip
        ? topFuncStripHeightOf(context) + 10.0
        : 10.0;
    final raw = viewport.getOffsetToReveal(target, 0).offset - topInset;
    final to = raw.clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((to - position.pixels).abs() < 1) return;
    if (context.reduceMotion) {
      _scrollCtrl.jumpTo(to);
      return;
    }
    _scrollCtrl.animateTo(
      to,
      duration: Durations.medium2,
      curve: Curves.easeOutCubic,
    );
  }

  /// Brings the chart back on screen, if tapping a metric promoted it while
  /// scrolled down.
  void _revealFocus() {
    final ctx = _focusCardKey.currentContext;
    if (ctx == null || !_scrollCtrl.hasClients) return;
    final target = ctx.findRenderObject();
    if (target == null) return;
    final viewport = RenderAbstractViewport.maybeOf(target);
    if (viewport == null) return;

    final toTop = viewport.getOffsetToReveal(target, 0).offset;
    final toBottom = viewport.getOffsetToReveal(target, 1).offset;
    final position = _scrollCtrl.position;
    final current = position.pixels;
    if (current <= toTop && current >= toBottom) return;

    final to = current > toTop
        ? toTop.clamp(position.minScrollExtent, position.maxScrollExtent)
        : toBottom.clamp(position.minScrollExtent, position.maxScrollExtent);
    if (context.reduceMotion) {
      _scrollCtrl.jumpTo(to);
      return;
    }
    _scrollCtrl.animateTo(
      to,
      duration: Durations.medium2,
      curve: Curves.easeOutCubic,
    );
  }
}
