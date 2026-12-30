import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart' hide Provider;
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/plugin/plugin_permissions.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/metrics.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/plugin_ui.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

/// How [PluginServerCard] frames a plugin's `ui.card` output.
enum PluginCardPresentation {
  /// Full standalone detail card with its own card container.
  standalone,

  /// Borderless inline row or sub-section blended inside a host detail card.
  inline,
}

/// Native server-detail card slot rendered for any enabled plugin exporting `ui.card`.
///
/// Mirrors the visual chrome of native detail cards ([ServerDetailInfoCard],
/// `DetailTopProcsTable`), automatically refreshes in place when the plugin
/// hot-reloads or gains newly approved permissions, and resets immediately when
/// switching servers.
class PluginServerCard extends ConsumerStatefulWidget {
  final ffi.PluginInfo plugin;
  final String serverId;
  final PluginCardPresentation presentation;

  const PluginServerCard({
    super.key,
    required this.plugin,
    required this.serverId,
    this.presentation = PluginCardPresentation.standalone,
  });

  @override
  ConsumerState<PluginServerCard> createState() => _PluginServerCardState();
}

/// Group of inline plugin slots embedded inside a native host detail card.
class PluginInlineSlotGroup extends StatelessWidget {
  final List<ffi.PluginInfo> plugins;
  final String serverId;

  const PluginInlineSlotGroup({
    super.key,
    required this.plugins,
    required this.serverId,
  });

  @override
  Widget build(BuildContext context) {
    if (plugins.isEmpty) return const SizedBox.shrink();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final plugin in plugins)
          PluginServerCard(
            key: ValueKey('plugin_inline_${plugin.id}'),
            plugin: plugin,
            serverId: serverId,
            presentation: PluginCardPresentation.inline,
          ),
      ],
    );
  }
}

final class _CardLoadGate {
  static const _maxConcurrent = 3;
  static int _active = 0;
  static final List<Completer<void>> _waiters = [];

  static Future<void> acquire() {
    if (_active < _maxConcurrent) {
      _active++;
      return Future<void>.value();
    }
    final c = Completer<void>();
    _waiters.add(c);
    return c.future;
  }

  static void release() {
    if (_waiters.isNotEmpty) {
      final next = _waiters.removeAt(0);
      next.complete();
    } else if (_active > 0) {
      _active--;
    }
  }
}

class _PluginServerCardState extends ConsumerState<PluginServerCard> {
  static final _cardCaches =
      Expando<
        Map<
          (String, String, String, BigInt, String, String),
          ({PluginUiNode node, DateTime fetchedAt, int revision})
        >
      >('plugin_card_cache');
  static const _kCardCacheLimit = 96;
  static const _kCacheFreshWindow = Duration(seconds: 15);

  static Map<
    (String, String, String, BigInt, String, String),
    ({PluginUiNode node, DateTime fetchedAt, int revision})
  >
  _cacheFor(PluginService svc) => _cardCaches[svc] ??= {};

  static ({PluginUiNode node, DateTime fetchedAt, int revision})?
  _readCachedCard(
    PluginService svc,
    (String, String, String, BigInt, String, String) key,
  ) {
    final cache = _cacheFor(svc);
    final hit = cache.remove(key);
    if (hit != null) cache[key] = hit;
    return hit;
  }

  static void _writeCachedCard(
    PluginService svc,
    (String, String, String, BigInt, String, String) key,
    PluginUiNode node, {
    required int revision,
  }) {
    final cache = _cacheFor(svc);
    cache.remove(key);
    cache[key] = (
      node: node,
      fetchedAt: DateTime.now(),
      revision: revision,
    );
    if (cache.length > _kCardCacheLimit) {
      cache.remove(cache.keys.first);
    }
  }

  int _seq = 0;
  int _activeLoadSeq = 0;
  PluginUiNode? _node;
  bool _nodeIsRich = false;
  _InlineSummary? _nodeSummary;
  DateTime? _cachedFetchedAt;
  String? _error;
  bool _loading = false;
  bool _inFlight = false;
  int _lastLoadedRevision = 0;
  bool _metricsRefreshPending = false;
  Timer? _metricsRefreshTimer;
  DateTime? _lastMetricsRefreshAt;
  bool _initialLoadScheduled = false;
  String _locale = 'en';
  Animation<double>? _deferredRouteAnim;
  (String, String, String, BigInt, String, String)? _cachedKey;
  (String, String, String, BigInt, List<String>, String)? _cachedKeyInputs;

  static const _metricsRefreshCooldown = Duration(seconds: 3);

  (String, String, String, BigInt, String, String) get _cacheKey {
    final prev = _cachedKeyInputs;
    final perms = widget.plugin.approvedPermissions;
    if (_cachedKey != null &&
        prev != null &&
        prev.$1 == widget.serverId &&
        prev.$2 == widget.plugin.id &&
        prev.$3 == widget.plugin.wasmDigest &&
        prev.$4 == widget.plugin.generation &&
        prev.$6 == _locale &&
        listEquals(prev.$5, perms)) {
      return _cachedKey!;
    }
    final key = (
      widget.serverId,
      widget.plugin.id,
      widget.plugin.wasmDigest,
      widget.plugin.generation,
      perms.join(','),
      _locale,
    );
    _cachedKeyInputs = (
      widget.serverId,
      widget.plugin.id,
      widget.plugin.wasmDigest,
      widget.plugin.generation,
      List.of(perms),
      _locale,
    );
    _cachedKey = key;
    return key;
  }

  void _setNode(PluginUiNode? node) {
    _node = node;
    if (node == null) {
      _nodeIsRich = false;
      _nodeSummary = null;
      return;
    }
    final rich = _hasRichInlineNodes(node);
    _nodeIsRich = rich;
    _nodeSummary = rich ? null : _extractInlineSummary(node);
  }

  @override
  void initState() {
    super.initState();
  }

  bool _isCacheFresh() {
    final fetchedAt = _cachedFetchedAt;
    if (_node == null || fetchedAt == null) return false;
    if (DateTime.now().difference(fetchedAt) >= _kCacheFreshWindow) {
      return false;
    }
    if (_listensToMetrics) {
      final currentRev = ref.read(_revisionProvider);
      if (currentRev > _lastLoadedRevision) return false;
    }
    return true;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextLocale = Localizations.localeOf(context).toLanguageTag();
    final localeChanged = _initialLoadScheduled && nextLocale != _locale;
    _locale = nextLocale;
    if (!_initialLoadScheduled) {
      _initialLoadScheduled = true;
      final hit = _readCachedCard(ref.read(pluginServiceProvider), _cacheKey);
      if (hit != null) {
        _setNode(hit.node);
        _cachedFetchedAt = hit.fetchedAt;
        _lastLoadedRevision = hit.revision;
      }
      _loading = _node == null;
      if (!_isCacheFresh()) {
        _startLoadAfterTransition();
      }
    } else if (localeChanged) {
      _seq++;
      _activeLoadSeq++;
      _inFlight = false;
      _detachRouteAnim();
      _metricsRefreshTimer?.cancel();
      _metricsRefreshTimer = null;
      _metricsRefreshPending = false;
      final hit = _readCachedCard(ref.read(pluginServiceProvider), _cacheKey);
      _setNode(hit?.node);
      _cachedFetchedAt = hit?.fetchedAt;
      _lastLoadedRevision = hit?.revision ?? 0;
      _error = null;
      _loading = _node == null;
      if (!_isCacheFresh()) {
        unawaited(_loadCard(notifyStart: false));
      }
    }
  }

  void _detachRouteAnim() {
    _deferredRouteAnim?.removeStatusListener(_onRouteStatus);
    _deferredRouteAnim = null;
  }

  void _onRouteStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _detachRouteAnim();
      if (mounted) unawaited(_loadCard(notifyStart: false));
    } else if (status == AnimationStatus.dismissed) {
      _detachRouteAnim();
    }
  }

  void _startLoadAfterTransition() {
    final anim = ModalRoute.of(context)?.animation;
    if (anim == null || anim.isCompleted) {
      unawaited(_loadCard(notifyStart: false));
      return;
    }
    _detachRouteAnim();
    _deferredRouteAnim = anim;
    anim.addStatusListener(_onRouteStatus);
  }

  @override
  void dispose() {
    _detachRouteAnim();
    _metricsRefreshTimer?.cancel();
    super.dispose();
  }

  bool get _listensToPluginMetrics =>
      widget.plugin.hasProbes ||
      widget.plugin.approvedPermissions.contains(PluginPermissions.metrics);

  // Plugins carrying shell execution permissions (`process`, `exec-argv`,
  // `root`) may execute remote commands inside `card()`. Avoid auto-re-invoking
  // them on every 3s `core.*` host polling tick; they still refresh on their
  // own plugin metrics/probes and explicit actions.
  bool get _listensToCoreStatus =>
      widget.plugin.approvedPermissions.contains(PluginPermissions.status) &&
      !PluginPermissions.requiresShellExec(widget.plugin.approvedPermissions);

  bool get _listensToMetrics => _listensToPluginMetrics || _listensToCoreStatus;

  Provider<int> get _revisionProvider => _listensToCoreStatus
      ? pluginMetricsRevisionProvider(widget.serverId)
      : widget.plugin.approvedPermissions.contains(PluginPermissions.status)
      ? pluginOnlyMetricsRevisionProvider(widget.serverId)
      : pluginCardMetricsRevisionProvider((
          targetId: widget.serverId,
          pluginId: widget.plugin.id,
        ));

  void _scheduleMetricsRefresh() {
    if (!mounted || !_listensToMetrics) return;
    if (_loading || _inFlight) {
      _metricsRefreshPending = true;
      return;
    }
    final now = DateTime.now();
    final last = _lastMetricsRefreshAt;
    if (last != null && now.difference(last) < _metricsRefreshCooldown) {
      _metricsRefreshTimer ??= Timer(
        _metricsRefreshCooldown - now.difference(last),
        () {
          _metricsRefreshTimer = null;
          if (!mounted) return;
          if (_loading || _inFlight) {
            _metricsRefreshPending = true;
            return;
          }
          _lastMetricsRefreshAt = DateTime.now();
          unawaited(_loadCard(notifyStart: false));
        },
      );
      return;
    }
    _lastMetricsRefreshAt = now;
    unawaited(_loadCard(notifyStart: false));
  }

  @override
  void didUpdateWidget(covariant PluginServerCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final identityChanged =
        widget.serverId != oldWidget.serverId ||
        widget.plugin.id != oldWidget.plugin.id;
    final versionOrGrantChanged =
        widget.plugin.generation != oldWidget.plugin.generation ||
        widget.plugin.wasmDigest != oldWidget.plugin.wasmDigest ||
        !listEquals(
          widget.plugin.approvedPermissions,
          oldWidget.plugin.approvedPermissions,
        );
    if (identityChanged) {
      _seq++;
      _activeLoadSeq++;
      _inFlight = false;
      _detachRouteAnim();
      _metricsRefreshTimer?.cancel();
      _metricsRefreshTimer = null;
      _lastMetricsRefreshAt = null;
      _metricsRefreshPending = false;
      final hit = _readCachedCard(ref.read(pluginServiceProvider), _cacheKey);
      _setNode(hit?.node);
      _cachedFetchedAt = hit?.fetchedAt;
      _lastLoadedRevision = hit?.revision ?? 0;
      _error = null;
      _loading = _node == null;
      if (!_isCacheFresh()) {
        unawaited(_loadCard(notifyStart: false));
      }
    } else if (versionOrGrantChanged) {
      _detachRouteAnim();
      _metricsRefreshTimer?.cancel();
      _metricsRefreshTimer = null;
      _metricsRefreshPending = false;
      _error = null;
      _loading = true;
      unawaited(_loadCard(notifyStart: false));
    }
  }

  ffi.PluginMethodInfo? _findUiMethod(String name) {
    for (final m in widget.plugin.methods) {
      if (m.kind == ffi.PluginExportKind.ui && m.name == name) return m;
    }
    return null;
  }

  Map<String, Object?> _filteredArgs(
    ffi.PluginMethodInfo? method,
    Map<String, Object?> candidates,
  ) {
    if (method == null || method.params.isEmpty) return const {};
    return {
      for (final p in method.params)
        if (candidates.containsKey(p)) p: candidates[p],
    };
  }

  Future<void> _loadCard({bool notifyStart = true}) async {
    final reqSeq = ++_seq;
    final loadSeq = ++_activeLoadSeq;
    final method = _findUiMethod('card');
    final cacheKey = _cacheKey;
    _inFlight = true;
    if (notifyStart && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    await _CardLoadGate.acquire();
    try {
      if (!mounted || reqSeq != _seq) return;
      final svc = ref.read(pluginServiceProvider);
      final node = await svc.invokeUi(
        container: ProviderScope.containerOf(context, listen: false),
        pluginId: widget.plugin.id,
        method: 'card',
        args: _filteredArgs(method, {'serverId': widget.serverId}),
        serverId: widget.serverId,
        locale: _locale,
      );
      if (!mounted || reqSeq != _seq) return;
      final loadedRev = _listensToMetrics ? ref.read(_revisionProvider) : 0;
      _lastLoadedRevision = loadedRev;
      _cachedFetchedAt = DateTime.now();
      _writeCachedCard(svc, cacheKey, node, revision: loadedRev);
      setState(() {
        _setNode(node);
        _error = null;
        _loading = false;
      });
    } on ffi.PluginBridgeError catch (e) {
      if (!mounted || reqSeq != _seq) return;
      setState(() {
        _error = formatPluginBridgeError(e);
        _loading = false;
      });
    } catch (e) {
      if (!mounted || reqSeq != _seq) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    } finally {
      _CardLoadGate.release();
      if (loadSeq == _activeLoadSeq) {
        _inFlight = false;
        if (mounted) {
          if (reqSeq == _seq && _loading) {
            setState(() => _loading = false);
          }
          if (_metricsRefreshPending) {
            _metricsRefreshPending = false;
            _scheduleMetricsRefresh();
          }
        }
      }
    }
  }

  Future<void> _onAction(String actionId, Map<String, Object?> payload) async {
    if (_loading) return;
    final actionMethod = _findUiMethod('action');
    if (actionMethod == null) return;
    final reqSeq = ++_seq;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final svc = ref.read(pluginServiceProvider);
      await svc.invokeUiAction(
        container: ProviderScope.containerOf(context, listen: false),
        pluginId: widget.plugin.id,
        args: _filteredArgs(actionMethod, {
          'actionId': actionId,
          'payload': jsonEncode(payload),
          'serverId': widget.serverId,
        }),
        serverId: widget.serverId,
        locale: _locale,
        sudoPrompt: (sid, label) => mounted
            ? SudoPassword.ask(context, sid, label: label)
            : Future.value(null),
      );
      if (!mounted || reqSeq != _seq) return;
      await _loadCard();
    } on ffi.PluginBridgeError catch (e) {
      if (!mounted || reqSeq != _seq) return;
      setState(() {
        _error = formatPluginBridgeError(e);
        _loading = false;
      });
    } catch (e) {
      if (!mounted || reqSeq != _seq) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _openPlugin() => AppRoutes.openPluginRun(
    context,
    PluginRunArgs(widget.plugin.id, initialServerId: widget.serverId),
  );

  @override
  Widget build(BuildContext context) {
    if (_listensToMetrics) {
      ref.listen<int>(_revisionProvider, (prev, next) {
        if (prev != null && next != prev && next > _lastLoadedRevision) {
          _scheduleMetricsRefresh();
        }
      });
    }
    if (_node is PluginUiHidden && _error == null) {
      return const SizedBox.shrink();
    }
    if (widget.presentation == PluginCardPresentation.inline) {
      return _buildInlineSlot(context);
    }
    final scheme = Theme.of(context).colorScheme;

    final inner = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 8,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                widget.plugin.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (widget.plugin.isDev) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  'gen ${widget.plugin.generation}',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 10.5,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 6),
            ],
            if (_loading && _node != null)
              const Padding(
                padding: EdgeInsets.only(right: 4),
                child: LoadingRing(size: 14, padding: 0),
              ),
            Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ),
        if (_loading && _node == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Center(child: LoadingRing.small),
          ),
        if (_error case final err?)
          Text(
            err,
            style: TextStyle(fontSize: 12, color: scheme.error),
          ),
        if (_node case final node?)
          PluginUiView(
            root: node,
            busy: _loading,
            serverId: widget.serverId,
            pluginId: widget.plugin.id,
            pluginGeneration: widget.plugin.generation,
            allowNetwork: widget.plugin.approvedPermissions.contains(
              PluginPermissions.network,
            ),
            httpAllow: widget.plugin.httpAllow,
            onAction: _onAction,
          ),
      ],
    );

    return CardX(
      radius: kSurfaceCardRadius,
      child: InkWell(
        onTap: _openPlugin,
        borderRadius: kSurfaceCardRadius,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
          child: inner,
        ),
      ),
    );
  }

  Widget _buildInlineSlot(BuildContext context) {
    // Keep inline slots silent during initial cold load so empty/hidden plugins
    // never flash skeleton boxes inside native cards.
    if (_node == null && _error == null) {
      return const SizedBox.shrink();
    }
    final scheme = Theme.of(context).colorScheme;
    final hairline = scheme.outlineVariant.withValues(alpha: 0.24);
    const hPad = 16.0;
    final node = _node;
    final rich = node != null && _nodeIsRich;
    final summary = node != null && !rich ? _nodeSummary : null;

    final err = _error;
    final errBanner = (err != null && node != null)
        ? Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              err,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: scheme.error),
            ),
          )
        : null;

    Widget content;
    if (rich) {
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildInlineHeaderRow(context),
          if (errBanner != null) ...[
            const SizedBox(height: 4),
            errBanner,
          ],
          const SizedBox(height: 6),
          PluginUiView(
            root: node,
            busy: _loading,
            serverId: widget.serverId,
            pluginId: widget.plugin.id,
            pluginGeneration: widget.plugin.generation,
            allowNetwork: widget.plugin.approvedPermissions.contains(
              PluginPermissions.network,
            ),
            httpAllow: widget.plugin.httpAllow,
            onAction: _onAction,
          ),
        ],
      );
    } else if (summary != null && !summary.isEmpty) {
      final hasBadge = summary.badgeText != null;
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildInlineHeaderRow(
            context,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (hasBadge)
                  Flexible(
                    child: StatusChip(
                      text: summary.badgeText!,
                      color:
                          resolvePluginUiAccent(context, summary.badgeTone) ??
                          scheme.onSurfaceVariant,
                      monospace: true,
                      compact: true,
                      bordered: false,
                      borderRadius: 7,
                    ),
                  ),
                if (summary.detailText case final detail?
                    when detail.isNotEmpty) ...[
                  if (hasBadge) const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      detail,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontFamily: summary.detailMono ? 'monospace' : null,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (errBanner != null) ...[
            const SizedBox(height: 4),
            errBanner,
          ],
          for (final banner in summary.banners) ...[
            const SizedBox(height: 6),
            PluginUiView(
              root: banner,
              busy: _loading,
              serverId: widget.serverId,
              pluginId: widget.plugin.id,
              pluginGeneration: widget.plugin.generation,
              allowNetwork: widget.plugin.approvedPermissions.contains(
              PluginPermissions.network,
            ),
              httpAllow: widget.plugin.httpAllow,
              onAction: _onAction,
            ),
          ],
        ],
      );
    } else if (err != null) {
      content = _buildInlineHeaderRow(
        context,
        trailing: Text(
          err,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.end,
          style: TextStyle(fontSize: 11.5, color: scheme.error),
        ),
      );
    } else {
      return const SizedBox.shrink();
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.symmetric(horizontal: hPad),
          child: Divider(height: 1, thickness: 0.7, color: hairline),
        ),
        Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: _openPlugin,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 9),
              child: content,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInlineHeaderRow(BuildContext context, {Widget? trailing}) {
    final scheme = Theme.of(context).colorScheme;
    final title = Text(
      widget.plugin.title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w500,
        color: scheme.onSurface,
      ),
    );
    return Row(
      children: [
        PluginGlyphBadge.fromInfo(widget.plugin, size: 24),
        const SizedBox(width: 9),
        if (trailing != null) ...[
          Expanded(
            child: _CappedLeadingRow(
              gap: 8,
              leadingMaxFraction: 0.36,
              leadingMaxWidth: 140,
              leading: title,
              trailing: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: trailing,
              ),
            ),
          ),
        ] else
          Expanded(child: title),
        if (_loading && _node != null)
          const Padding(
            padding: EdgeInsetsDirectional.only(start: 6),
            child: LoadingRing(size: 12, padding: 0),
          ),
        const SizedBox(width: 4),
        Icon(
          Icons.chevron_right_rounded,
          size: 16,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
        ),
      ],
    );
  }

  static bool _hasRichInlineNodes(PluginUiNode node) => switch (node) {
    PluginUiProgress() ||
    PluginUiSparkline() ||
    PluginUiTimeSeriesChart() ||
    PluginUiHeatGrid() ||
    PluginUiTable() ||
    PluginUiDataTable() ||
    PluginUiTabs() ||
    PluginUiItemList() ||
    PluginUiButton() ||
    PluginUiInput() ||
    PluginUiSwitch() ||
    PluginUiSelect() ||
    PluginUiSort() ||
    PluginUiChipGroup() ||
    PluginUiSearchBar() ||
    PluginUiLogView() ||
    PluginUiMarkdown() ||
    PluginUiImage() ||
    PluginUiCond() => true,
    PluginUiListTile(:final action, :final actionId, :final leadingImage) =>
      action != null || actionId != null || leadingImage != null,
    PluginUiColumn(:final children) ||
    PluginUiRow(:final children) ||
    PluginUiGrid(:final children) ||
    PluginUiCard(:final children) ||
    PluginUiSettingsGroup(:final children) ||
    PluginUiExpand(:final children) => children.any(_hasRichInlineNodes),
    _ => false,
  };

  static _InlineSummary _extractInlineSummary(PluginUiNode root) {
    String? badgeText;
    PluginUiTone? badgeTone;
    final statParts = <String>[];
    final textParts = <String>[];
    var detailMono = false;
    final banners = <PluginUiBanner>[];

    void walk(PluginUiNode n) {
      switch (n) {
        case PluginUiBadge(:final text, :final tone):
          final cleaned = text.trim();
          if (cleaned.isEmpty) return;
          if (badgeText == null) {
            badgeText = cleaned;
            badgeTone = tone;
          } else {
            textParts.add(cleaned);
          }
        case PluginUiStat(:final label, :final value, :final tone):
          final v = value.trim();
          final l = label.trim();
          if (v.isEmpty) return;
          final part = l.isEmpty ? v : '$v ${l.toLowerCase()}';
          // Promote non-neutral warning/danger stats (e.g. failed services)
          // into the lead badge so alerts stand out immediately.
          if (badgeText == null &&
              (tone == PluginUiTone.danger || tone == PluginUiTone.warning) &&
              v != '0') {
            badgeText = part;
            badgeTone = tone;
          } else {
            statParts.add(part);
          }
        case PluginUiText(:final text, :final monospace):
          final cleaned = text.trim();
          if (cleaned.isEmpty) return;
          if (textParts.isEmpty) detailMono = monospace;
          textParts.add(cleaned);
        case PluginUiKvRow(:final label, :final value, :final monospace):
          final v = value.trim();
          if (v.isEmpty) return;
          if (textParts.isEmpty) detailMono = monospace;
          textParts.add(label.trim().isEmpty ? v : '${label.trim()} $v');
        case PluginUiListTile(:final title, :final subtitle, :final trailingText):
          final parts = [
            title.trim(),
            if (subtitle != null && subtitle.trim().isNotEmpty) subtitle.trim(),
            if (trailingText != null && trailingText.trim().isNotEmpty)
              trailingText.trim(),
          ];
          if (parts.isNotEmpty) textParts.add(parts.join(' · '));
        case PluginUiBanner():
          final hasAlertTone =
              n.tone == PluginUiTone.danger || n.tone == PluginUiTone.warning;
          if (hasAlertTone) {
            banners.add(n);
          } else {
            final parts = [
              if (n.label.trim().isNotEmpty) n.label.trim(),
              if (n.trailing != null && n.trailing!.trim().isNotEmpty)
                n.trailing!.trim()
              else if (n.title.trim().isNotEmpty)
                n.title.trim(),
            ];
            if (parts.isNotEmpty) textParts.add(parts.join(' · '));
          }
        case PluginUiEmpty(:final title):
          if (title.trim().isNotEmpty) textParts.add(title.trim());
        case PluginUiColumn(:final children) ||
            PluginUiRow(:final children) ||
            PluginUiGrid(:final children) ||
            PluginUiCard(:final children) ||
            PluginUiSettingsGroup(:final children) ||
            PluginUiExpand(:final children):
          for (final c in children) {
            walk(c);
          }
        default:
          break;
      }
    }

    walk(root);

    String? detail;
    if (statParts.isNotEmpty) {
      if (badgeText == null) {
        badgeText = statParts.first;
        badgeTone = PluginUiTone.neutral;
        final parts = [
          ...statParts.skip(1).take(2),
          if (textParts.isNotEmpty) textParts.first,
        ];
        detail = parts.isEmpty ? null : parts.join(' · ');
      } else {
        final parts = [
          ...statParts.take(2),
          if (textParts.isNotEmpty) textParts.first,
        ];
        detail = parts.join(' · ');
      }
      detailMono = true;
    } else if (textParts.isNotEmpty) {
      detail = textParts.take(2).join(' · ');
    }

    return _InlineSummary(
      badgeText: badgeText,
      badgeTone: badgeTone,
      detailText: detail,
      detailMono: detailMono,
      banners: banners,
    );
  }
}

final class _InlineSummary {
  final String? badgeText;
  final PluginUiTone? badgeTone;
  final String? detailText;
  final bool detailMono;
  final List<PluginUiBanner> banners;

  const _InlineSummary({
    required this.badgeText,
    required this.badgeTone,
    required this.detailText,
    required this.detailMono,
    required this.banners,
  });

  bool get isEmpty =>
      badgeText == null &&
      (detailText == null || detailText!.isEmpty) &&
      banners.isEmpty;
}

/// Lays out [leading] capped at a fraction of the available width (shrinking
/// cleanly on narrow viewports so fixed siblings never overflow) and gives all
/// remaining width to [trailing] without an extra `LayoutBuilder` build pass.
class _CappedLeadingRow extends MultiChildRenderObjectWidget {
  _CappedLeadingRow({
    required this.gap,
    required this.leadingMaxFraction,
    required this.leadingMaxWidth,
    required Widget leading,
    required Widget trailing,
  }) : super(children: [leading, trailing]);

  final double gap;
  final double leadingMaxFraction;
  final double leadingMaxWidth;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCappedLeadingRow(
        gap,
        leadingMaxFraction,
        leadingMaxWidth,
        Directionality.of(context),
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCappedLeadingRow renderObject,
  ) {
    renderObject
      ..gap = gap
      ..leadingMaxFraction = leadingMaxFraction
      ..leadingMaxWidth = leadingMaxWidth
      ..textDirection = Directionality.of(context);
  }
}

class _CappedLeadingParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderCappedLeadingRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CappedLeadingParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CappedLeadingParentData> {
  _RenderCappedLeadingRow(
    this._gap,
    this._leadingMaxFraction,
    this._leadingMaxWidth,
    this._textDirection,
  );

  double _gap;
  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  double _leadingMaxFraction;
  set leadingMaxFraction(double value) {
    if (_leadingMaxFraction == value) return;
    _leadingMaxFraction = value;
    markNeedsLayout();
  }

  double _leadingMaxWidth;
  set leadingMaxWidth(double value) {
    if (_leadingMaxWidth == value) return;
    _leadingMaxWidth = value;
    markNeedsLayout();
  }

  TextDirection _textDirection;
  set textDirection(TextDirection value) {
    if (_textDirection == value) return;
    _textDirection = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CappedLeadingParentData) {
      child.parentData = _CappedLeadingParentData();
    }
  }

  double _maxLeadingFor(double avail) {
    if (!avail.isFinite) return _leadingMaxWidth;
    final usable = math.max(0.0, avail - _gap);
    final fractional = (avail * _leadingMaxFraction).clamp(
      0.0,
      _leadingMaxWidth,
    );
    return math.min(usable, fractional);
  }

  @override
  void performLayout() {
    final leading = firstChild!;
    final trailing = (leading.parentData! as _CappedLeadingParentData).nextSibling!;
    final maxW = constraints.maxWidth;
    final maxLeadingW = _maxLeadingFor(maxW);
    leading.layout(
      BoxConstraints(maxWidth: maxLeadingW, maxHeight: constraints.maxHeight),
      parentUsesSize: true,
    );
    final maxTrailingW = maxW.isFinite
        ? math.max(0.0, maxW - leading.size.width - _gap)
        : double.infinity;
    trailing.layout(
      BoxConstraints(maxWidth: maxTrailingW, maxHeight: constraints.maxHeight),
      parentUsesSize: true,
    );
    final width = maxW.isFinite
        ? maxW
        : leading.size.width + _gap + trailing.size.width;
    final height = math.max(leading.size.height, trailing.size.height);
    final resolved = constraints.constrain(Size(width, height));
    final leadingPd = leading.parentData! as _CappedLeadingParentData;
    final trailingPd = trailing.parentData! as _CappedLeadingParentData;
    final leadingY = (resolved.height - leading.size.height) / 2;
    final trailingY = (resolved.height - trailing.size.height) / 2;
    final effectiveGap = maxW.isFinite
        ? math.min(
            _gap,
            math.max(0.0, resolved.width - leading.size.width - trailing.size.width),
          )
        : _gap;
    if (_textDirection == TextDirection.rtl) {
      leadingPd.offset = Offset(resolved.width - leading.size.width, leadingY);
      trailingPd.offset = Offset(
        resolved.width - leading.size.width - effectiveGap - trailing.size.width,
        trailingY,
      );
    } else {
      leadingPd.offset = Offset(0, leadingY);
      trailingPd.offset = Offset(leading.size.width + effectiveGap, trailingY);
    }
    size = resolved;
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final leading = firstChild!;
    final trailing = (leading.parentData! as _CappedLeadingParentData).nextSibling!;
    final maxW = constraints.maxWidth;
    final leadingSize = leading.getDryLayout(
      BoxConstraints(
        maxWidth: _maxLeadingFor(maxW),
        maxHeight: constraints.maxHeight,
      ),
    );
    final maxTrailingW = maxW.isFinite
        ? math.max(0.0, maxW - leadingSize.width - _gap)
        : double.infinity;
    final trailingSize = trailing.getDryLayout(
      BoxConstraints(maxWidth: maxTrailingW, maxHeight: constraints.maxHeight),
    );
    final width = maxW.isFinite
        ? maxW
        : leadingSize.width + _gap + trailingSize.width;
    return constraints.constrain(
      Size(width, math.max(leadingSize.height, trailingSize.height)),
    );
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final leading = firstChild!;
    final trailing =
        (leading.parentData! as _CappedLeadingParentData).nextSibling!;
    return math.min(
          leading.getMinIntrinsicWidth(height),
          _leadingMaxWidth,
        ) +
        _gap +
        trailing.getMinIntrinsicWidth(height);
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final leading = firstChild!;
    final trailing =
        (leading.parentData! as _CappedLeadingParentData).nextSibling!;
    return math.min(
          leading.getMaxIntrinsicWidth(height),
          _leadingMaxWidth,
        ) +
        _gap +
        trailing.getMaxIntrinsicWidth(height);
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final leading = firstChild!;
    final trailing =
        (leading.parentData! as _CappedLeadingParentData).nextSibling!;
    final maxL = _maxLeadingFor(width);
    final maxT = width.isFinite ? math.max(0.0, width - maxL - _gap) : width;
    return math.max(
      leading.getMinIntrinsicHeight(maxL),
      trailing.getMinIntrinsicHeight(maxT),
    );
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    final leading = firstChild!;
    final trailing =
        (leading.parentData! as _CappedLeadingParentData).nextSibling!;
    final maxL = _maxLeadingFor(width);
    final maxT = width.isFinite ? math.max(0.0, width - maxL - _gap) : width;
    return math.max(
      leading.getMaxIntrinsicHeight(maxL),
      trailing.getMaxIntrinsicHeight(maxT),
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
