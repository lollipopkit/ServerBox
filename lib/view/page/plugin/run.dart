import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/plugin/deps.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/widget/actions_sink.dart';
import 'package:server_box/view/widget/plugin_deps_sheet.dart';
import 'package:server_box/view/widget/plugin_diagnostics_sheet.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/plugin_job_sheet.dart';
import 'package:server_box/view/widget/plugin_permission_sheet.dart';
import 'package:server_box/view/widget/plugin_reactive_view.dart';
import 'package:server_box/view/widget/plugin_ui.dart';
import 'package:server_box/view/widget/server_picker.dart';
import 'package:server_box/view/widget/surface_widgets.dart';
import 'package:url_launcher/url_launcher.dart';

final class PluginRunArgs {
  final String pluginId;
  final String? initialServerId;

  const PluginRunArgs(this.pluginId, {this.initialServerId});
}

class PluginRunPage extends ConsumerStatefulWidget {
  final PluginRunArgs? args;

  /// Where the bar's buttons go when a host draws the bar (e.g. a workspace
  /// pane). Null draws the page's own [CustomAppBar].
  final ActionsSink? actionsSink;

  const PluginRunPage({super.key, this.args, this.actionsSink});

  static const route = AppRoute<void, PluginRunArgs>(
    page: PluginRunPage.new,
    path: '/plugins/run',
  );

  @override
  ConsumerState<PluginRunPage> createState() => _PluginRunPageState();
}

class _PluginRunPageState extends ConsumerState<PluginRunPage> {
  late String _pluginId;
  String? _serverId;

  // Declarative / reactive native UI state
  static int _sessionSeq = 0;
  late String _reactiveSessionBase;
  final PluginReactiveController _reactiveController =
      PluginReactiveController();
  (String, BigInt, String?, String, String)? _attemptedRenderKey;
  int _uiRequestSeq = 0;
  PluginUiSpec? _uiSpec;
  String? _uiTreeServerId;
  String? _uiTreePluginId;
  String? _uiTreeWasmDigest;
  BigInt? _uiTreeGeneration;
  String? _uiError;
  bool _loadingUi = false;

  // Host-mediated dependency probe state (keyed by plugin, digest, generation,
  // serverId, live destination topology identity, and locale).
  (String, String, BigInt, String?, String?, String)? _attemptedDepsKey;
  int _depsRequestSeq = 0;
  PluginDepCheckReport? _depsReport;
  (String, String, BigInt, String?, String?, String)? _depsReportKey;
  bool _openingDepsSheet = false;

  // Cached reactive `PluginUiSpec`s scoped per `PluginService` (only specs with
  // `initAction != null` so non-reactive specs embedding live data directly in
  // `spec()` are never stale).
  static final _specCaches =
      Expando<
        Map<(String, String, BigInt, String, String?, String), PluginUiSpec>
      >('plugin_spec_cache');
  static const _kSpecCacheLimit = 24;

  static Map<(String, String, BigInt, String, String?, String), PluginUiSpec>
  _specCacheFor(PluginService svc) => _specCaches[svc] ??= {};

  static PluginUiSpec? _readCachedSpec(
    PluginService svc,
    (String, String, BigInt, String, String?, String) key,
  ) {
    final cache = _specCacheFor(svc);
    final hit = cache.remove(key);
    if (hit != null) cache[key] = hit;
    return hit;
  }

  static void _writeCachedSpec(
    PluginService svc,
    (String, String, BigInt, String, String?, String) key,
    PluginUiSpec spec,
  ) {
    final cache = _specCacheFor(svc);
    cache.remove(key);
    cache[key] = spec;
    if (cache.length > _kSpecCacheLimit) {
      cache.remove(cache.keys.first);
    }
  }

  // Latest embedded-bar action inputs so busyListenable updates republish to actionsSink.
  List<PluginUiHeaderAction> _sinkHeaderActions = const [];
  bool _sinkHasRefresh = false;
  bool _sinkHasPlugin = false;
  PluginUiFabSpec? _sinkPrimaryAction;
  Object? _lastSinkSignature;
  /// Actions last written into the sink, cleared on dispose if still shown.
  List<BarAction>? _appliedActions;

  // API console state notified directly to an open developer sheet.
  final ValueNotifier<int> _apiRevision = ValueNotifier<int>(0);
  int _apiRequestSeq = 0;
  int? _callingApiSeq;
  String? _lastCallOutput;
  String? _lastCallError;
  bool _calling = false;
  bool _openingWebUi = false;
  bool _openingPermissionSheet = false;
  bool _rollingBack = false;
  String? _usageRecordedPluginId;

  @override
  void initState() {
    super.initState();
    _pluginId = widget.args?.pluginId ?? '';
    _serverId = widget.args?.initialServerId;
    _reactiveSessionBase = 'plugin_run_${++_sessionSeq}_$_pluginId';
    _reactiveController.busyListenable.addListener(_onReactiveBusyChanged);
  }

  @override
  void didUpdateWidget(covariant PluginRunPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextPluginId = widget.args?.pluginId ?? '';
    final nextServerId = widget.args?.initialServerId;
    if (oldWidget.actionsSink != widget.actionsSink) {
      final oldSink = oldWidget.actionsSink;
      final last = _appliedActions;
      _appliedActions = null;
      _lastSinkSignature = null;
      if (oldSink != null && last != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          try {
            if (identical(oldSink.value, last)) {
              oldSink.value = const [];
            }
          } catch (_) {
            // Ignore if the host already disposed the old sink.
          }
        });
      }
    }
    if (nextPluginId != _pluginId ||
        (oldWidget.args?.initialServerId != nextServerId &&
            (nextServerId != null || widget.actionsSink != null)) ||
        (widget.actionsSink != null &&
            nextServerId != null &&
            nextServerId != _serverId)) {
      _pluginId = nextPluginId;
      _serverId = nextServerId;
      _reactiveSessionBase = 'plugin_run_${++_sessionSeq}_$_pluginId';
      _uiRequestSeq++;
      _attemptedRenderKey = null;
      _uiSpec = null;
      _uiTreeServerId = null;
      _uiTreePluginId = null;
      _uiTreeWasmDigest = null;
      _uiTreeGeneration = null;
      _uiError = null;
      _loadingUi = false;
      _attemptedDepsKey = null;
      _depsRequestSeq++;
      _depsReport = null;
      _depsReportKey = null;
      _sinkHeaderActions = const [];
      _sinkHasRefresh = false;
      _sinkHasPlugin = false;
      _sinkPrimaryAction = null;
      _apiRequestSeq++;
      _callingApiSeq = null;
      _calling = false;
      _lastCallOutput = null;
      _lastCallError = null;
      WidgetsBinding.instance.addPostFrameCallback((_) => _notifyApiSheet());
    }
  }

  void _onReactiveBusyChanged() {
    if (!mounted || widget.actionsSink == null) return;
    _publishActionsSink();
  }

  void _publishActionsSink() {
    final sink = widget.actionsSink;
    if (sink == null) return;
    final busy = _reactiveController.busyListenable.value;
    final menuTooltip = _sinkHasPlugin
        ? MaterialLocalizations.of(context).showMenuTooltip
        : null;
    final sig = (
      identityHashCode(_uiSpec),
      busy,
      _sinkHasPlugin,
      menuTooltip,
      _sinkHasRefresh,
      _sinkHasRefresh ? libL10n.refresh : null,
      _sinkPrimaryAction?.icon,
      _sinkPrimaryAction?.label,
      _sinkPrimaryAction?.action,
      Object.hashAll([
        for (final ha in _sinkHeaderActions) (ha.icon, ha.label, ha.action),
      ]),
    );
    if (_lastSinkSignature == sig) return;
    _lastSinkSignature = sig;
    final actions = <BarAction>[
      for (final ha in _sinkHeaderActions)
        BarAction(
          icon: resolvePluginUiIcon(ha.icon),
          label: ha.label,
          onTap: busy ? null : () => _reactiveController.dispatch(ha.action),
        ),
      if (_sinkPrimaryAction case final fab?)
        BarAction(
          icon: resolvePluginUiIcon(fab.icon),
          label: fab.label,
          onTap: busy ? null : () => _reactiveController.dispatch(fab.action),
        ),
      if (_sinkHasRefresh)
        BarAction(
          icon: Icons.refresh,
          label: libL10n.refresh,
          loading: busy,
          onTap: busy
              ? null
              : () {
                  final latest = ref
                      .read(pluginsProvider)
                      .asData
                      ?.value
                      .byId(_pluginId);
                  if (latest != null) {
                    unawaited(_handleRefreshWithDeps(latest));
                  } else {
                    unawaited(_reactiveController.refresh());
                  }
                },
        ),
      if (_sinkHasPlugin)
        BarAction(
          icon: Icons.more_vert,
          label: menuTooltip ?? '',
          onTap: () {
            if (!mounted) return;
            final latest = ref
                .read(pluginsProvider)
                .asData
                ?.value
                .byId(_pluginId);
            if (latest != null) {
              _showPluginActionsSheet(latest);
            }
          },
        ),
    ];
    // Deferred like `ActionsSinkX.publish`, but records what actually landed
    // so [dispose] can retract it even if a later publish never applied.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(widget.actionsSink, sink)) return;
      sink.value = actions;
      _appliedActions = actions;
    });
  }

  Future<String?> _sudoPrompt(String serverId, String? label) {
    if (!mounted) return Future.value(null);
    return SudoPassword.ask(context, serverId, label: label);
  }

  @override
  void dispose() {
    final sink = widget.actionsSink;
    final last = _appliedActions;
    _appliedActions = null;
    if (sink != null && last != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        try {
          if (identical(sink.value, last)) {
            sink.value = const [];
          }
        } catch (_) {
          // Ignore if the host already disposed the sink.
        }
      });
    }
    _reactiveController.busyListenable.removeListener(_onReactiveBusyChanged);
    _reactiveController.dispose();
    _apiRevision.dispose();
    super.dispose();
  }

  bool get _offersLocalDevice =>
      GetIt.I.isRegistered<SettingStore>() && LocalDevice.isOffered;

  List<(String id, String label)> _targetChoices(ServersState servers) {
    final list = <(String, String)>[];
    if (_offersLocalDevice) {
      list.add((LocalDevice.id, libL10n.local));
    }
    final seen = <String>{};
    for (final id in servers.serverOrder) {
      final spi = servers.servers[id];
      if (spi != null && seen.add(id)) {
        list.add((spi.id, spi.name));
      }
    }
    for (final spi in servers.servers.values) {
      if (seen.add(spi.id)) {
        list.add((spi.id, spi.name));
      }
    }
    return list;
  }

  void _ensureTargetSelected(List<(String id, String label)> choices) {
    // Embedded panes (workspace tabs) stay pinned to their tab's server and
    // must never silently redirect to a different host.
    if (widget.actionsSink != null && widget.args?.initialServerId != null) {
      _serverId = widget.args!.initialServerId;
      return;
    }
    if (choices.isEmpty) {
      _serverId = null;
      return;
    }
    if (_serverId == null || !choices.any((e) => e.$1 == _serverId)) {
      _serverId = choices.first.$1;
    }
  }

  static (String, BigInt, String?, String, String) _renderKeyFor(
    ffi.PluginInfo plugin,
    String? serverId,
    String locale,
  ) => (
    plugin.wasmDigest,
    plugin.generation,
    serverId,
    plugin.approvedPermissions.join(','),
    locale,
  );

  ffi.PluginMethodInfo? _findUiMethod(ffi.PluginInfo plugin, String name) {
    for (final m in plugin.methods) {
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

  String? _currentTargetIdentity(String? serverId) =>
      PluginService.targetIdentityForState(ref.read(serversProvider), serverId);

  (String, String, BigInt, String?, String?, String) _depsIdentityKey(
    ffi.PluginInfo plugin,
    String? serverId,
    String? targetIdentity,
    String locale,
  ) => (
    plugin.id,
    plugin.wasmDigest,
    plugin.generation,
    serverId,
    targetIdentity,
    locale,
  );

  PluginDepCheckReport? _matchingDepsReport(
    ffi.PluginInfo plugin,
    String? serverId,
    String? targetIdentity,
    String locale,
  ) {
    final key = _depsIdentityKey(plugin, serverId, targetIdentity, locale);
    return _depsReportKey == key ? _depsReport : null;
  }

  Future<void> _loadDeps(
    ffi.PluginInfo plugin, {
    bool forceRefresh = false,
  }) async {
    if (!plugin.enabled || !plugin.hasDependencies) return;
    final targetServerId = _serverId;
    if (targetServerId == null || targetServerId.isEmpty) return;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final targetIdentity = _currentTargetIdentity(targetServerId);
    final key = _depsIdentityKey(
      plugin,
      targetServerId,
      targetIdentity,
      locale,
    );
    _attemptedDepsKey = key;
    final reqSeq = ++_depsRequestSeq;
    try {
      final report = await ref
          .read(pluginServiceProvider)
          .checkDependencies(
            container: ProviderScope.containerOf(context, listen: false),
            pluginId: plugin.id,
            serverId: targetServerId,
            locale: locale,
            forceRefresh: forceRefresh,
          );
      if (!mounted ||
          reqSeq != _depsRequestSeq ||
          _pluginId != plugin.id ||
          _serverId != targetServerId ||
          _currentTargetIdentity(targetServerId) != targetIdentity) {
        return;
      }
      final live = ref.read(pluginsProvider).asData?.value.byId(plugin.id);
      if (live == null ||
          live.wasmDigest != plugin.wasmDigest ||
          live.generation != plugin.generation) {
        return;
      }
      setState(() {
        _depsReport = report;
        _depsReportKey = key;
      });
    } catch (_) {
      // Non-fatal: dependency probing never blocks rendering the plugin UI.
    }
  }

  Future<void> _openDepsSheet(
    ffi.PluginInfo plugin, {
    List<String> preselectTools = const [],
  }) async {
    if (_openingDepsSheet || !mounted) return;
    final targetServerId = _serverId;
    if (targetServerId == null || targetServerId.isEmpty) {
      Toast.error(l10n.pluginServerUnavailable);
      return;
    }
    _openingDepsSheet = true;
    try {
      final locale = Localizations.localeOf(context).toLanguageTag();
      final targetIdentity = _currentTargetIdentity(targetServerId);
      final key = _depsIdentityKey(
        plugin,
        targetServerId,
        targetIdentity,
        locale,
      );
      PluginDepCheckReport? report = _matchingDepsReport(
        plugin,
        targetServerId,
        targetIdentity,
        locale,
      );
      if (report == null) {
        final reqSeq = ++_depsRequestSeq;
        try {
          report = await ref
              .read(pluginServiceProvider)
              .checkDependencies(
                container: ProviderScope.containerOf(context, listen: false),
                pluginId: plugin.id,
                serverId: targetServerId,
                locale: locale,
                forceRefresh: true,
                throwOnError: true,
              );
        } on ffi.PluginBridgeError catch (e) {
          if (mounted) Toast.error(formatPluginBridgeError(e));
          return;
        } catch (e) {
          if (mounted) Toast.error(e.toString());
          return;
        }
        if (!mounted ||
            reqSeq != _depsRequestSeq ||
            _pluginId != plugin.id ||
            _serverId != targetServerId ||
            _currentTargetIdentity(targetServerId) != targetIdentity) {
          return;
        }
        final live = ref.read(pluginsProvider).asData?.value.byId(plugin.id);
        if (live == null ||
            live.wasmDigest != plugin.wasmDigest ||
            live.generation != plugin.generation) {
          return;
        }
        if (report != null) {
          setState(() {
            _depsReport = report;
            _depsReportKey = key;
          });
        }
      }
      if (!mounted ||
          _pluginId != plugin.id ||
          _serverId != targetServerId ||
          _currentTargetIdentity(targetServerId) != targetIdentity) {
        return;
      }
      if (report == null) {
        Toast.show(l10n.pluginDepsAllInstalled);
        return;
      }
      var refreshedAfterInstall = false;
      void handleInstalled() {
        if (refreshedAfterInstall || !mounted) return;
        if (_pluginId != plugin.id || _serverId != targetServerId) return;
        final live = ref.read(pluginsProvider).asData?.value.byId(plugin.id);
        if (live == null || !live.enabled) return;
        refreshedAfterInstall = true;
        unawaited(_loadDeps(live, forceRefresh: true));
        unawaited(_reactiveController.refresh());
      }

      void handleExecutionFinished() {
        if (refreshedAfterInstall || !mounted) return;
        if (_pluginId != plugin.id || _serverId != targetServerId) return;
        final live = ref.read(pluginsProvider).asData?.value.byId(plugin.id);
        if (live == null || !live.enabled) return;
        // Re-probe after failed or cancelled attempts too, since a package
        // manager may have partially installed packages before aborting.
        unawaited(_loadDeps(live, forceRefresh: true));
      }

      final installed = await showPluginDepsSheet(
        context,
        pluginId: plugin.id,
        pluginTitle: plugin.title,
        serverId: targetServerId,
        report: report,
        expectedGeneration: plugin.generation,
        expectedTargetIdentity: report.targetIdentity ?? targetIdentity,
        preselectTools: preselectTools,
        sudoPrompt: _sudoPrompt,
        onInstalled: handleInstalled,
        onExecutionFinished: handleExecutionFinished,
      );
      if (installed) {
        handleInstalled();
      }
    } finally {
      _openingDepsSheet = false;
    }
  }

  Future<void> _handleRefreshWithDeps(ffi.PluginInfo plugin) async {
    if (plugin.hasDependencies) {
      unawaited(_loadDeps(plugin, forceRefresh: true));
    }
    await _reactiveController.refresh();
  }

  Future<void> _renderUi(ffi.PluginInfo plugin) async {
    if (!plugin.enabled || !plugin.hasNativeUi) return;
    final reqSeq = ++_uiRequestSeq;
    final targetServerId = _serverId;
    final uiMethod = _findUiMethod(plugin, 'spec');
    final locale = Localizations.localeOf(context).toLanguageTag();
    final cacheKey = (
      plugin.id,
      plugin.wasmDigest,
      plugin.generation,
      locale,
      targetServerId,
      plugin.approvedPermissions.join(','),
    );
    final svc = ref.read(pluginServiceProvider);
    final cached = _readCachedSpec(svc, cacheKey);
    if (cached != null) {
      setState(() {
        _attemptedRenderKey = _renderKeyFor(plugin, targetServerId, locale);
        _uiSpec = cached;
        _uiTreeServerId = targetServerId;
        _uiTreePluginId = plugin.id;
        _uiTreeWasmDigest = plugin.wasmDigest;
        _uiTreeGeneration = plugin.generation;
        _loadingUi = false;
        _uiError = null;
      });
      return;
    }
    final codeChanged =
        _uiTreePluginId != plugin.id ||
        _uiTreeWasmDigest != plugin.wasmDigest ||
        _uiTreeGeneration != plugin.generation;
    setState(() {
      _attemptedRenderKey = _renderKeyFor(plugin, targetServerId, locale);
      if (_uiTreeServerId != targetServerId || codeChanged) {
        _uiSpec = null;
        _uiTreeServerId = null;
        _uiTreePluginId = null;
        _uiTreeWasmDigest = null;
        _uiTreeGeneration = null;
      }
      _loadingUi = true;
      _uiError = null;
    });
    try {
      final container = ProviderScope.containerOf(context, listen: false);
      final args = _filteredArgs(uiMethod, {
        'serverId': ?targetServerId,
        'locale': locale,
      });
      final spec = await svc.invokeUiSpec(
        container: container,
        pluginId: plugin.id,
        args: args,
        serverId: targetServerId,
        locale: locale,
        sudoPrompt: _sudoPrompt,
      );
      if (!mounted || reqSeq != _uiRequestSeq) return;
      if (spec.initAction != null && spec.initAction!.isNotEmpty) {
        _writeCachedSpec(svc, cacheKey, spec);
      }
      setState(() {
        _uiSpec = spec;
        _uiTreeServerId = targetServerId;
        _uiTreePluginId = plugin.id;
        _uiTreeWasmDigest = plugin.wasmDigest;
        _uiTreeGeneration = plugin.generation;
        _loadingUi = false;
      });
    } on ffi.PluginBridgeError catch (e) {
      if (!mounted || reqSeq != _uiRequestSeq) return;
      setState(() {
        if (codeChanged) {
          _uiSpec = null;
          _uiTreeServerId = null;
          _uiTreePluginId = null;
          _uiTreeWasmDigest = null;
          _uiTreeGeneration = null;
        }
        _uiError = formatPluginBridgeError(e);
        _loadingUi = false;
      });
    } catch (e) {
      if (!mounted || reqSeq != _uiRequestSeq) return;
      setState(() {
        if (codeChanged) {
          _uiSpec = null;
          _uiTreeServerId = null;
          _uiTreePluginId = null;
          _uiTreeWasmDigest = null;
          _uiTreeGeneration = null;
        }
        _uiError = e.toString();
        _loadingUi = false;
      });
    }
  }

  Future<PluginUiActionResult> _onReactiveAction(
    ffi.PluginInfo plugin,
    String actionId,
    Map<String, Object?> payload, {
    required bool isPoll,
  }) {
    if (!mounted) {
      return Future.error(const ffi.PluginBridgeError.cancelled());
    }
    final targetServerId = _serverId;
    final actionMethod = _findUiMethod(plugin, 'action');
    final svc = ref.read(pluginServiceProvider);
    final locale = Localizations.localeOf(context).toLanguageTag();
    return svc.invokeUiAction(
      container: ProviderScope.containerOf(context, listen: false),
      pluginId: plugin.id,
      args: _filteredArgs(actionMethod, {
        'actionId': actionId,
        'payload': jsonEncode(payload),
        'serverId': ?targetServerId,
        'locale': locale,
      }),
      serverId: targetServerId,
      locale: locale,
      // Suppress interactive sudo prompts on background poll ticks.
      sudoPrompt: isPoll ? null : _sudoPrompt,
    );
  }

  Future<void> _approvePendingPermissions(ffi.PluginInfo plugin) async {
    if (_openingPermissionSheet) return;
    _openingPermissionSheet = true;
    try {
      final hasPending =
          plugin.pendingPermissions.isNotEmpty && plugin.revoked == null;
      final isBuiltIn =
          plugin.signer == null &&
          await ref.read(pluginServiceProvider).isVerifiedBundled(plugin);
      if (!mounted) return;
      final ok = await showPluginPermissionSheet(
        context,
        title: plugin.title,
        id: plugin.id,
        version: plugin.version,
        permissions: plugin.permissions,
        execAllow: plugin.execAllow,
        httpAllow: plugin.httpAllow,
        glyph: plugin.glyph,
        tone: plugin.tone,
        pluginGeneration: plugin.generation,
        iconPath: plugin.icon,
        signer: plugin.signer,
        publisherKey: plugin.publisherKey,
        isBuiltIn: isBuiltIn,
        readOnly: !hasPending,
      );
      if (!ok || !hasPending || !mounted) return;
      try {
        await ref
            .read(pluginsProvider.notifier)
            .approvePermissions(
              plugin.id,
              expectedPermissions: plugin.permissions,
              expectedExecAllow: plugin.execAllow,
              expectedHttpAllow: plugin.httpAllow,
            );
        // Updated approvedPermissions changes `_renderKeyFor`, so build() triggers
        // a single fresh `_renderUi` without duplicate concurrent invocations.
      } on ffi.PluginBridgeError catch (e) {
        Toast.error(formatPluginBridgeError(e));
      } catch (e) {
        Toast.error(e.toString());
      }
    } finally {
      _openingPermissionSheet = false;
    }
  }

  void _notifyApiSheet() {
    if (mounted) _apiRevision.value++;
  }

  Future<void> _callApiMethod(
    ffi.PluginInfo plugin,
    ffi.PluginMethodInfo method,
  ) async {
    if (_calling || !plugin.enabled) return;
    final targetPluginId = plugin.id;
    final targetServerId = _serverId;
    final apiSeq = ++_apiRequestSeq;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final args = <String, Object?>{};
    for (final param in method.params) {
      final value = await context.showInputSheet(
        title: '${method.name} · $param',
        hint: param,
      );
      if (value == null ||
          !mounted ||
          apiSeq != _apiRequestSeq ||
          _pluginId != targetPluginId ||
          _serverId != targetServerId) {
        return;
      }
      args[param] = value;
    }
    if (!mounted ||
        _calling ||
        apiSeq != _apiRequestSeq ||
        _pluginId != targetPluginId ||
        _serverId != targetServerId) {
      return;
    }
    _callingApiSeq = apiSeq;
    setState(() {
      _calling = true;
      _lastCallError = null;
      _lastCallOutput = null;
    });
    _notifyApiSheet();
    try {
      final svc = ref.read(pluginServiceProvider);
      final raw = await svc.invoke(
        container: ProviderScope.containerOf(context, listen: false),
        pluginId: targetPluginId,
        kind: method.kind,
        method: method.name,
        args: args,
        serverId: targetServerId,
        locale: locale,
        sudoPrompt: _sudoPrompt,
      );
      if (!mounted ||
          apiSeq != _apiRequestSeq ||
          _pluginId != targetPluginId ||
          _serverId != targetServerId) {
        return;
      }
      setState(() => _lastCallOutput = _prettyJson(raw));
    } on ffi.PluginBridgeError catch (e) {
      if (!mounted ||
          apiSeq != _apiRequestSeq ||
          _pluginId != targetPluginId ||
          _serverId != targetServerId) {
        return;
      }
      setState(() => _lastCallError = formatPluginBridgeError(e));
    } catch (e) {
      if (!mounted ||
          apiSeq != _apiRequestSeq ||
          _pluginId != targetPluginId ||
          _serverId != targetServerId) {
        return;
      }
      setState(() => _lastCallError = e.toString());
    } finally {
      if (mounted && apiSeq == _callingApiSeq) {
        _callingApiSeq = null;
        setState(() => _calling = false);
        _notifyApiSheet();
      }
    }
  }

  String _prettyJson(String raw) {
    try {
      return const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));
    } catch (_) {
      return raw;
    }
  }

  Future<void> _openWebUi(ffi.PluginInfo plugin) async {
    if (_openingWebUi) return;
    _openingWebUi = true;
    final preview = ref.read(pluginWebPreviewProvider);
    try {
      final uri = await preview.serve(plugin.sourcePath, owner: this);
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        unawaited(preview.stop(owner: this));
        if (mounted) Toast.error(l10n.cloudflareBrowserNotOpened);
      }
    } catch (e) {
      unawaited(preview.stop(owner: this));
      if (mounted) Toast.error(e.toString());
    } finally {
      _openingWebUi = false;
    }
  }

  Future<void> _pickServer(ffi.PluginInfo plugin) async {
    final pick = await pickServerOr<String>(
      context,
      title: libL10n.server,
      selectedId: _serverId == LocalDevice.id ? null : _serverId,
      extras: [
        if (_offersLocalDevice)
          ServerPickerExtra(
            icon: Icons.computer_outlined,
            title: libL10n.local,
            value: LocalDevice.id,
            selected: _serverId == LocalDevice.id,
          ),
      ],
    );
    final picked = switch (pick) {
      PickedServer(:final spi) => spi.id,
      PickedExtra(:final value) => value,
      null => null,
    };
    if (picked == null || picked == _serverId || !mounted) return;
    final pluginsData = ref.read(pluginsProvider).asData?.value;
    final latest = pluginsData != null ? pluginsData.byId(_pluginId) : plugin;
    if (latest == null) return;
    final choices = _targetChoices(ref.read(serversProvider));
    if (!choices.any((c) => c.$1 == picked)) return;
    setState(() {
      _serverId = picked;
      _uiRequestSeq++;
      _attemptedRenderKey = null;
      _uiSpec = null;
      _uiTreeServerId = null;
      _uiTreePluginId = null;
      _uiTreeWasmDigest = null;
      _uiTreeGeneration = null;
      _uiError = null;
      _loadingUi = false;
      _attemptedDepsKey = null;
      _depsRequestSeq++;
      _depsReport = null;
      _depsReportKey = null;
      _apiRequestSeq++;
      _callingApiSeq = null;
      _calling = false;
      _lastCallOutput = null;
      _lastCallError = null;
    });
    _notifyApiSheet();
    if (latest.hasNativeUi && latest.enabled) await _renderUi(latest);
  }

  Future<void> _showApiConsoleSheet(ffi.PluginInfo initialPlugin) async {
    final targetPluginId = initialPlugin.id;
    await context.showSheet<void>(
      title: '${initialPlugin.title} · API',
      child: _apiRevision.listenVal(
        (_) => Consumer(
          builder: (ctx, sheetRef, _) {
            final plugin = sheetRef.watch(
              pluginsProvider.select(
                (async) => async.asData?.value.byId(targetPluginId),
              ),
            );
            final apiMethods =
                plugin?.methods
                    .where((m) => m.kind == ffi.PluginExportKind.api)
                    .toList(growable: false) ??
                const <ffi.PluginMethodInfo>[];
            return SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 10,
                children: [
                  if (plugin == null || apiMethods.isEmpty)
                    Text(libL10n.empty, style: UIs.text13Grey)
                  else
                    for (final m in apiMethods)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.play_arrow_rounded),
                        title: Text(
                          m.name,
                          style: const TextStyle(fontFamily: 'monospace'),
                        ),
                        subtitle: m.params.isEmpty
                            ? null
                            : Text(m.params.join(', '), style: UIs.text12Grey),
                        enabled: plugin.enabled && !_calling,
                        onTap: () => _callApiMethod(plugin, m),
                      ),
                  if (_calling)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: Center(child: LoadingRing.small),
                    ),
                  if (_lastCallError case final err?)
                    Text(
                      err,
                      style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                    ),
                  if (_lastCallOutput case final out?)
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Theme.of(ctx).colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: SelectableText(
                        out,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                        ),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
      actions: Btnx.oks,
    );
  }

  Future<void> _rollback(String id, {String? expectedVersion}) async {
    if (_rollingBack) return;
    setState(() => _rollingBack = true);
    try {
      final info = await ref
          .read(pluginsProvider.notifier)
          .rollback(id, expectedVersion: expectedVersion);
      if (mounted) Toast.success('v${info.version}');
    } on ffi.PluginBridgeError catch (e) {
      Toast.error(formatPluginBridgeError(e));
    } catch (e) {
      Toast.error(e.toString());
    } finally {
      if (mounted) setState(() => _rollingBack = false);
    }
  }

  Future<void> _showPluginActionsSheet(
    ffi.PluginInfo plugin, {
    List<PluginUiHeaderAction> overflowHeaderActions = const [],
  }) async {
    final apiCount = plugin.methods
        .where((m) => m.kind == ffi.PluginExportKind.api)
        .length;
    final jobMethods = plugin.methods
        .where((m) => m.kind == ffi.PluginExportKind.job)
        .toList();
    final choices = _targetChoices(ref.read(serversProvider));
    final canSwitchServer =
        widget.actionsSink != null &&
        widget.args?.initialServerId == null &&
        choices.length > 1;
    final selectedLabel = canSwitchServer
        ? choices
              .firstWhere((e) => e.$1 == _serverId, orElse: () => choices.first)
              .$2
        : null;
    final action = await showRowsSheet<String>(
      context,
      title: plugin.title,
      rows: (sheetCtx) => [
        for (var i = 0; i < overflowHeaderActions.length; i++)
          ListTile(
            leading: Icon(resolvePluginUiIcon(overflowHeaderActions[i].icon)),
            title: Text(overflowHeaderActions[i].label),
            onTap: () => sheetCtx.popSheet('hdr:$i'),
          ),
        if (canSwitchServer)
          ListTile(
            leading: const Icon(Icons.swap_horiz),
            title: Text(libL10n.server),
            trailing: Text(selectedLabel ?? '', style: UIs.text12Grey),
            onTap: () => sheetCtx.popSheet('server'),
          ),
        if (plugin.hasDependencies)
          ListTile(
            leading: const Icon(Icons.inventory_2_outlined),
            title: Text(l10n.pluginDeps),
            trailing: () {
              final locale = Localizations.localeOf(context).toLanguageTag();
              final rep = _matchingDepsReport(
                plugin,
                _serverId,
                _currentTargetIdentity(_serverId),
                locale,
              );
              if (rep == null) return null;
              final count = rep.actionableCount;
              return Text(
                count > 0 ? '$count' : l10n.pluginDepsInstalled,
                style: UIs.text12Grey,
              );
            }(),
            onTap: () => sheetCtx.popSheet('deps'),
          ),
        ListTile(
          leading: const Icon(Icons.shield_outlined),
          title: Text(l10n.pluginPermissions),
          trailing: Text(
            '${plugin.approvedPermissions.length}/${plugin.permissions.length}',
            style: UIs.text12Grey,
          ),
          onTap: () => sheetCtx.popSheet('perms'),
        ),
        ListTile(
          leading: const Icon(Icons.dns_outlined),
          title: Text(l10n.pluginServerScope),
          trailing: Text(
            () {
              final allowed = ref
                  .read(pluginServiceProvider)
                  .allowedServersFor(plugin.id);
              return allowed == null
                  ? l10n.pluginAllServers
                  : '${allowed.length}';
            }(),
            style: UIs.text12Grey,
          ),
          onTap: () => sheetCtx.popSheet('scope'),
        ),
        ListTile(
          leading: const Icon(Icons.analytics_outlined),
          title: Text(l10n.pluginDiagnostics),
          trailing: Text(
            '${ref.read(pluginServiceProvider).diagnostics.callsFor(plugin.id).length}',
            style: UIs.text12Grey,
          ),
          onTap: () => sheetCtx.popSheet('diag'),
        ),
        ListTile(
          leading: const Icon(Icons.refresh),
          title: Text(l10n.pluginReload),
          trailing: Text(
            'gen ${plugin.generation}',
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
          ),
          onTap: () => sheetCtx.popSheet('reload'),
        ),
        if (plugin.previousVersion case final version?)
          ListTile(
            leading: const Icon(Icons.history),
            title: Text(l10n.pluginRollback(version)),
            onTap: () => sheetCtx.popSheet('rollback'),
          ),
        if (apiCount > 0)
          ListTile(
            leading: const Icon(Icons.terminal_rounded),
            title: const Text('API'),
            trailing: Text('$apiCount', style: UIs.text12Grey),
            onTap: () => sheetCtx.popSheet('api'),
          ),
        if (jobMethods.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.play_circle_outline_rounded),
            title: Text(l10n.pluginJobs),
            trailing: Text('${jobMethods.length}', style: UIs.text12Grey),
            onTap: () => sheetCtx.popSheet('jobs'),
          ),
        if (plugin.hasWebUi)
          ListTile(
            leading: const Icon(Icons.public),
            title: Text('${libL10n.open} Web UI'),
            onTap: () => sheetCtx.popSheet('web'),
          ),
        ListTile(
          leading: Icon(
            Icons.delete_outline,
            color: Theme.of(sheetCtx).colorScheme.error,
          ),
          title: Text(
            libL10n.delete,
            style: TextStyle(color: Theme.of(sheetCtx).colorScheme.error),
          ),
          onTap: () => sheetCtx.popSheet('delete'),
        ),
      ],
      actions: (_) => [Btn.cancel()],
    );
    if (!mounted || action == null) return;
    if (action.startsWith('hdr:')) {
      final idx = int.tryParse(action.substring(4));
      if (idx != null && idx >= 0 && idx < overflowHeaderActions.length) {
        await _reactiveController.dispatch(overflowHeaderActions[idx].action);
      }
      return;
    }
    switch (action) {
      case 'server':
        await _pickServer(plugin);
      case 'deps':
        await _openDepsSheet(plugin);
      case 'perms':
        await _approvePendingPermissions(plugin);
      case 'scope':
        await showPluginServerScopeSheet(
          context,
          plugin: plugin,
          service: ref.read(pluginServiceProvider),
          choices: _targetChoices(ref.read(serversProvider)),
        );
      case 'diag':
        await showPluginDiagnosticsSheet(
          context,
          plugin: plugin,
          service: ref.read(pluginServiceProvider),
        );
      case 'reload':
        try {
          final next = await ref
              .read(pluginsProvider.notifier)
              .reloadPlugin(plugin.id);
          if (mounted) {
            Toast.success('gen ${next.generation}');
            // Bumped generation updates `_renderKeyFor`, triggering a single reload in build().
          }
        } on ffi.PluginBridgeError catch (e) {
          Toast.error(formatPluginBridgeError(e));
        } catch (e) {
          Toast.error(e.toString());
        }
      case 'rollback':
        await _rollback(plugin.id, expectedVersion: plugin.previousVersion);
      case 'api':
        await _showApiConsoleSheet(plugin);
      case 'jobs':
        await _showJobsSheet(plugin, jobMethods);
      case 'web':
        await _openWebUi(plugin);
      case 'delete':
        final ok = await context.showSheet<bool>(
          title: libL10n.delete,
          child: Text('${plugin.title} (${plugin.id})'),
          actions: Btnx.cancelRedOk,
        );
        if (ok == true && mounted) {
          try {
            await ref.read(pluginsProvider.notifier).remove(plugin.id);
            if (mounted && widget.actionsSink == null) {
              Navigator.of(context).maybePop();
            }
          } on ffi.PluginBridgeError catch (e) {
            Toast.error(formatPluginBridgeError(e));
          } catch (e) {
            Toast.error(e.toString());
          }
        }
    }
  }

  Future<void> _showJobsSheet(
    ffi.PluginInfo plugin,
    List<ffi.PluginMethodInfo> jobs,
  ) async {
    if (!plugin.enabled || jobs.isEmpty || !mounted) return;
    // Capture the active server before opening sheets so concurrent server-list
    // updates can never silently redirect the job to a different host.
    final targetServerId = _serverId;
    final chosen = jobs.length == 1
        ? jobs.first
        : await showRowsSheet<ffi.PluginMethodInfo>(
            context,
            title: l10n.pluginJobs,
            rows: (sheetCtx) => [
              for (final m in jobs)
                ListTile(
                  leading: const Icon(Icons.play_arrow_rounded),
                  title: Text(m.name),
                  onTap: () => sheetCtx.popSheet(m),
                ),
            ],
            actions: (_) => [Btn.cancel()],
          );
    if (chosen == null || !mounted) return;
    final args = <String, Object?>{};
    for (final param in chosen.params) {
      final value = await context.showInputSheet(
        title: '${chosen.name} · $param',
        hint: param,
      );
      if (value == null || !mounted) return;
      args[param] = value;
    }
    if (targetServerId != null) {
      final choices = _targetChoices(ref.read(serversProvider));
      if (!choices.any((c) => c.$1 == targetServerId)) {
        Toast.error(l10n.pluginServerUnavailable);
        return;
      }
    }
    await showPluginJobSheet(
      context,
      pluginId: plugin.id,
      method: chosen.name,
      args: args,
      title: chosen.name,
      serverId: targetServerId,
      sudoPrompt: _sudoPrompt,
    );
  }

  Widget _buildAppBarTitle(
    BuildContext context, {
    required String title,
    required ffi.PluginInfo? plugin,
    required String? selectedLabel,
    required List<(String id, String label)> choices,
  }) {
    Widget wrapWithIcon(Widget content, {double spacing = 8}) {
      if (plugin == null) return content;
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: spacing,
        children: [
          PluginGlyphBadge.fromInfo(plugin, size: 24),
          Flexible(child: content),
        ],
      );
    }

    if (selectedLabel == null) {
      return wrapWithIcon(
        Text(
          title,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    if (plugin == null || choices.length <= 1) {
      return wrapWithIcon(TwoLineText(up: title, down: selectedLabel));
    }
    final scheme = Theme.of(context).colorScheme;
    final subColor = scheme.onSurfaceVariant;
    return wrapWithIcon(
      spacing: 2,
      Tooltip(
        message: libL10n.server,
        child: Semantics(
          button: true,
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => _pickServer(plugin),
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: CustomAppBar.appBarHeight,
                minWidth: 44,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: MediaQuery.withClampedTextScaling(
                  maxScaleFactor: 1.15,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 15,
                          height: 1.1,
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              selectedLabel,
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.15,
                                color: subColor,
                                fontWeight: FontWeight.w400,
                              ),
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(Icons.expand_more, size: 13, color: subColor),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final (pluginsLoading, plugin) = ref.watch(
      pluginsProvider.select(
        (async) => (async.isLoading, async.asData?.value.byId(_pluginId)),
      ),
    );
    final choices = ref
        .watch(serversProvider.select((s) => _TargetChoices(_targetChoices(s))))
        .items;
    _ensureTargetSelected(choices);
    final activeTargetIdentity = ref.watch(
      serversProvider.select(
        (s) => PluginService.targetIdentityForState(s, _serverId),
      ),
    );

    if (plugin != null && _usageRecordedPluginId != plugin.id) {
      _usageRecordedPluginId = plugin.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) recordPluginUsage(plugin.id);
      });
    }

    if (plugin != null && plugin.hasNativeUi && plugin.enabled) {
      final locale = Localizations.localeOf(context).toLanguageTag();
      final scheduledPluginId = plugin.id;
      final scheduledServerId = _serverId;
      final desiredKey = _renderKeyFor(plugin, scheduledServerId, locale);
      if (_attemptedRenderKey != desiredKey) {
        _attemptedRenderKey = desiredKey;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              _pluginId != scheduledPluginId ||
              _serverId != scheduledServerId) {
            return;
          }
          final fresh = ref
              .read(pluginsProvider)
              .asData
              ?.value
              .byId(scheduledPluginId);
          if (fresh == null || !fresh.enabled || !fresh.hasNativeUi) {
            if (_attemptedRenderKey == desiredKey) _attemptedRenderKey = null;
            return;
          }
          _renderUi(fresh);
        });
      }
    }

    if (plugin != null &&
        plugin.hasDependencies &&
        plugin.enabled &&
        _serverId != null) {
      final locale = Localizations.localeOf(context).toLanguageTag();
      final scheduledPluginId = plugin.id;
      final scheduledServerId = _serverId;
      final depsKey = _depsIdentityKey(
        plugin,
        scheduledServerId,
        activeTargetIdentity,
        locale,
      );
      if (_attemptedDepsKey != depsKey) {
        _attemptedDepsKey = depsKey;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              _pluginId != scheduledPluginId ||
              _serverId != scheduledServerId ||
              _currentTargetIdentity(scheduledServerId) !=
                  activeTargetIdentity) {
            return;
          }
          final fresh = ref
              .read(pluginsProvider)
              .asData
              ?.value
              .byId(scheduledPluginId);
          if (fresh == null || !fresh.enabled || !fresh.hasDependencies) {
            if (_attemptedDepsKey == depsKey) _attemptedDepsKey = null;
            return;
          }
          unawaited(_loadDeps(fresh));
        });
      }
    }

    final selectedLabel = choices.isEmpty
        ? null
        : choices
              .firstWhere((e) => e.$1 == _serverId, orElse: () => choices.first)
              .$2;
    final warnColor = PluginGlyphBadge.resolveTone(context, 'warn');

    final hasCurrentUi =
        plugin != null &&
        _uiTreeServerId == _serverId &&
        _uiTreePluginId == plugin.id &&
        _uiTreeWasmDigest == plugin.wasmDigest &&
        _uiTreeGeneration == plugin.generation;
    final currentSpec = hasCurrentUi && plugin.enabled ? _uiSpec : null;

    return LayoutBuilder(
      builder: (context, cons) {
        final wide = cons.maxWidth >= 720;
        final fabSpec = currentSpec?.fab;
        final refreshAction = currentSpec?.refreshAction;
        final allHeaderActions = [
          for (final ha
              in currentSpec?.headerActions ?? const <PluginUiHeaderAction>[])
            if (!_isDuplicateRefreshHeaderAction(ha, refreshAction)) ha,
        ];
        final inlineHeaderActions = wide
            ? allHeaderActions
            : allHeaderActions.take(1).toList(growable: false);
        final overflowHeaderActions = wide
            ? const <PluginUiHeaderAction>[]
            : allHeaderActions.skip(1).toList(growable: false);
        final sink = widget.actionsSink;
        if (sink != null) {
          _sinkHeaderActions = allHeaderActions;
          _sinkHasRefresh = currentSpec?.refreshAction != null;
          _sinkHasPlugin = plugin != null;
          _sinkPrimaryAction = fabSpec;
          _publishActionsSink();
        }
        return Scaffold(
          appBar: sink != null
              ? null
              : CustomAppBar(
                  title: _buildAppBarTitle(
                    context,
                    title: plugin?.title ?? _pluginId,
                    plugin: plugin,
                    selectedLabel: selectedLabel,
                    choices: choices,
                  ),
                  actions: [
                    if (currentSpec != null)
                      _reactiveController.busyListenable.listenVal(
                        (busy) {
                          final disabledColor = busy
                              ? Theme.of(
                                  context,
                                ).colorScheme.onSurface.withValues(alpha: 0.38)
                              : null;
                          return Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final ha in inlineHeaderActions)
                                Btn.icon(
                                  icon: Icon(
                                    resolvePluginUiIcon(ha.icon),
                                    size: 18,
                                    color: disabledColor,
                                  ),
                                  text: ha.label,
                                  onTap: busy
                                      ? null
                                      : () => _reactiveController.dispatch(
                                          ha.action,
                                        ),
                                ),
                              if (fabSpec != null)
                                Btn.icon(
                                  icon: Icon(
                                    resolvePluginUiIcon(fabSpec.icon),
                                    size: 18,
                                    color: disabledColor,
                                  ),
                                  text: fabSpec.label,
                                  onTap: busy
                                      ? null
                                      : () => _reactiveController.dispatch(
                                          fabSpec.action,
                                        ),
                                ),
                              if (currentSpec.refreshAction != null)
                                if (busy)
                                  const Padding(
                                    padding: EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                    child: LoadingRing.inline,
                                  )
                                else
                                  Btn.icon(
                                    icon: const Icon(Icons.refresh, size: 18),
                                    text: libL10n.refresh,
                                    onTap: () =>
                                        _handleRefreshWithDeps(plugin!),
                                  ),
                            ],
                          );
                        },
                      ),
                    if (plugin != null)
                      Btn.icon(
                        icon: const Icon(Icons.more_vert),
                        text: MaterialLocalizations.of(context).showMenuTooltip,
                        onTap: () => _showPluginActionsSheet(
                          plugin,
                          overflowHeaderActions: overflowHeaderActions,
                        ),
                      ),
                  ],
                ),
          body: pluginsLoading && plugin == null
              ? const Center(child: LoadingRing.medium)
              : plugin == null
              ? Center(child: Text(libL10n.empty, style: UIs.text13Grey))
              : _buildScrollBody(context, plugin, warnColor, wide: wide),
        );
      },
    );
  }

  Widget _buildScrollBody(
    BuildContext context,
    ffi.PluginInfo plugin,
    Color warnColor, {
    required bool wide,
  }) {
    final hasCurrentUi =
        _uiTreeServerId == _serverId &&
        _uiTreePluginId == plugin.id &&
        _uiTreeWasmDigest == plugin.wasmDigest &&
        _uiTreeGeneration == plugin.generation;
    final currentSpec = hasCurrentUi ? _uiSpec : null;
    final hPad = wide ? 20.0 : 13.0;
    final pagePadding = EdgeInsets.fromLTRB(hPad, 12, hPad, 24);
    final pendingPermsCard =
        plugin.pendingPermissions.isEmpty || plugin.revoked != null
        ? null
        : CardX(
            radius: kSurfaceCardRadius,
            child: ListTile(
              leading: Icon(Icons.gpp_maybe_outlined, color: warnColor),
              title: Text(l10n.pluginPermissionsPending),
              subtitle: Text(
                plugin.pendingPermissions.join(', '),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Btn.text(
                text: l10n.pluginGrant,
                textStyle: TextStyle(
                  color: warnColor,
                  fontWeight: FontWeight.w600,
                ),
                onTap: () => _approvePendingPermissions(plugin),
              ),
            ),
          );
    final currentDepsReport = _matchingDepsReport(
      plugin,
      _serverId,
      _currentTargetIdentity(_serverId),
      Localizations.localeOf(context).toLanguageTag(),
    );
    final depsBanner =
        currentDepsReport != null && currentDepsReport.hasAnyBanner
        ? PluginDepsBanner(
            report: currentDepsReport,
            onOpenSheet: () => unawaited(_openDepsSheet(plugin)),
          )
        : null;
    final uiErrorCard = _uiError == null
        ? null
        : CardX(
            radius: kSurfaceCardRadius,
            child: ListTile(
              leading: Icon(
                Icons.error_outline,
                color: Theme.of(context).colorScheme.error,
              ),
              title: Text(_uiError!),
              trailing: Btn.icon(
                icon: const Icon(Icons.refresh, size: 18),
                text: libL10n.refresh,
                onTap: () => _renderUi(plugin),
              ),
            ),
          );

    if (plugin.enabled && plugin.hasNativeUi && currentSpec != null) {
      final headers = <Widget>[
        if (pendingPermsCard != null)
          SliverPadding(
            padding: const EdgeInsets.only(bottom: 10),
            sliver: SliverToBoxAdapter(child: pendingPermsCard),
          ),
        if (depsBanner != null)
          SliverPadding(
            padding: const EdgeInsets.only(bottom: 10),
            sliver: SliverToBoxAdapter(child: depsBanner),
          ),
        if (uiErrorCard != null)
          SliverPadding(
            padding: const EdgeInsets.only(bottom: 10),
            sliver: SliverToBoxAdapter(child: uiErrorCard),
          ),
      ];
      return PluginReactiveView(
        sessionId:
            '${_reactiveSessionBase}_${_serverId ?? ''}_${Localizations.localeOf(context).toLanguageTag()}',
        spec: currentSpec,
        serverId: _serverId,
        pluginId: plugin.id,
        pluginGeneration: plugin.generation,
        allowNetwork: plugin.approvedPermissions.contains('network'),
        httpAllow: plugin.httpAllow,
        controller: _reactiveController,
        scrollable: true,
        headerSlivers: headers,
        scrollPadding: pagePadding,
        scrollPhysics: currentSpec.refreshAction != null
            ? const AlwaysScrollableScrollPhysics()
            : null,
        onRefresh: currentSpec.refreshAction != null
            ? () => _handleRefreshWithDeps(plugin)
            : null,
        onRunJob: (method, args, title) => showPluginJobSheet(
          context,
          pluginId: plugin.id,
          method: method,
          args: args,
          title: title,
          serverId: _serverId,
          sudoPrompt: _sudoPrompt,
        ),
        onOpenDeps: (tools) => _openDepsSheet(plugin, preselectTools: tools),
        onRemoteAction: (actionId, payload, {required isPoll}) =>
            _onReactiveAction(
              plugin,
              actionId,
              payload,
              isPoll: isPoll,
            ),
      );
    }

    if (plugin.enabled &&
        plugin.hasNativeUi &&
        currentSpec == null &&
        (_loadingUi || uiErrorCard == null)) {
      if (pendingPermsCard == null) {
        return const Center(child: LoadingRing.medium);
      }
      return CustomScrollView(
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 0),
            sliver: SliverToBoxAdapter(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: kPluginWorkspaceMaxWidth,
                  ),
                  child: pendingPermsCard,
                ),
              ),
            ),
          ),
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(child: LoadingRing.medium),
          ),
        ],
      );
    }

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (pendingPermsCard != null) ...[
          pendingPermsCard,
          const SizedBox(height: 10),
        ],
        if (!plugin.enabled)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 36),
            child: Column(
              spacing: 16,
              children: [
                if (pluginOffReason(plugin) case final reason?)
                  Text(
                    reason,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                if (plugin.revoked == null)
                  FilledButton.tonal(
                    onPressed: () async {
                      try {
                        await ref
                            .read(pluginsProvider.notifier)
                            .setEnabled(plugin.id, enabled: true);
                      } on ffi.PluginBridgeError catch (e) {
                        Toast.error(formatPluginBridgeError(e));
                      } catch (e) {
                        Toast.error(e.toString());
                      }
                    },
                    child: Text(l10n.enable),
                  ),
                if (plugin.previousVersion case final version?
                    when plugin.tripped != null || plugin.revoked != null)
                  Btn.text(
                    text: l10n.pluginRollback(version),
                    onTap: _rollingBack
                        ? null
                        : () => _rollback(plugin.id, expectedVersion: version),
                  ),
              ],
            ),
          )
        else if (plugin.hasNativeUi) ...[
          if (uiErrorCard != null) ...[
            uiErrorCard,
            const SizedBox(height: 10),
          ],
        ] else if (plugin.hasWebUi)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 36),
            child: Center(
              child: FilledButton.icon(
                onPressed: () => _openWebUi(plugin),
                icon: const Icon(Icons.public, size: 18),
                label: Text('${libL10n.open} Web UI'),
              ),
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 36),
            child: Center(
              child: FilledButton.tonalIcon(
                onPressed: () => _showApiConsoleSheet(plugin),
                icon: const Icon(Icons.terminal_rounded, size: 18),
                label: const Text('API'),
              ),
            ),
          ),
      ],
    );
    return ListView(
      padding: pagePadding,
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxWidth: kPluginWorkspaceMaxWidth,
            ),
            child: content,
          ),
        ),
      ],
    );
  }
}

final class _TargetChoices {
  final List<(String id, String label)> items;
  const _TargetChoices(this.items);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _TargetChoices || other.items.length != items.length) {
      return false;
    }
    for (var i = 0; i < items.length; i++) {
      if (other.items[i] != items[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(items);
}

bool _isDuplicateRefreshHeaderAction(
  PluginUiHeaderAction ha,
  String? refreshAction,
) {
  if (refreshAction == null) return false;
  return switch (ha.action) {
    PluginUiActionRemote(
      :final action,
      :final args,
      :final sendKeys,
      :final fromRow,
      :final confirm,
    ) =>
      action == refreshAction &&
          args.isEmpty &&
          sendKeys.isEmpty &&
          fromRow.isEmpty &&
          confirm == null,
    _ => false,
  };
}
