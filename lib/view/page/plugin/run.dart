import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:get_it/get_it.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/core/plugin/plugin_permissions.dart';
import 'package:server_box/core/plugin/plugin_web_preview.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/plugin/deps.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/plugin/plugin_deps_sheet.dart';
import 'package:server_box/view/page/plugin/plugin_diagnostics_sheet.dart';
import 'package:server_box/view/page/plugin/plugin_job_sheet.dart';
import 'package:server_box/view/page/plugin/plugin_permission_sheet.dart';
import 'package:server_box/view/page/plugin/plugin_reactive_view.dart';
import 'package:server_box/view/page/routes.dart' show PluginRunArgs;
import 'package:server_box/view/widget/actions_sink.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/plugin_ui.dart';
import 'package:server_box/view/widget/server_picker.dart';
import 'package:server_box/view/widget/surface_widgets.dart';
import 'package:url_launcher/url_launcher.dart';

export 'package:server_box/view/page/routes.dart' show PluginRunArgs;

part 'run_actions.dart';
part 'run_api.dart';
part 'run_deps.dart';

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

  void _setState(VoidCallback fn) => setState(fn);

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
              unawaited(_showPluginActionsSheet(latest));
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
    final offersLocal = _offersLocalDevice;
    if (offersLocal) {
      list.add((LocalDevice.id, libL10n.local));
    }
    final seen = <String>{};
    for (final id in servers.serverOrder) {
      final spi = servers.servers[id];
      if (spi != null &&
          (offersLocal || !SpiRouteQuery.isLocalServer(spi)) &&
          seen.add(id)) {
        list.add((spi.id, spi.name));
      }
    }
    for (final spi in servers.servers.values) {
      if ((offersLocal || !SpiRouteQuery.isLocalServer(spi)) &&
          seen.add(spi.id)) {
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

  Future<void> _renderUi(ffi.PluginInfo plugin) async {
    if (!plugin.enabled || !plugin.hasNativeUi) return;
    final reqSeq = ++_uiRequestSeq;
    final targetServerId = _serverId;
    final uiMethod = _findUiMethod(plugin, 'spec');
    final locale = Localizations.localeOf(context).toLanguageTag();
    final svc = ref.read(pluginServiceProvider);
    final cached = svc.readCachedUiSpec(
      pluginId: plugin.id,
      wasmDigest: plugin.wasmDigest,
      generation: plugin.generation,
      locale: locale,
      serverId: targetServerId,
      approvedPermissions: plugin.approvedPermissions,
    );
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
      svc.cacheUiSpec(
        pluginId: plugin.id,
        wasmDigest: plugin.wasmDigest,
        generation: plugin.generation,
        locale: locale,
        serverId: targetServerId,
        approvedPermissions: plugin.approvedPermissions,
        spec: spec,
      );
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
        if (codeChanged || e is ffi.PluginBridgeError_PermissionDenied) {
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
          unawaited(_renderUi(fresh));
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
        allowNetwork: plugin.approvedPermissions.contains(
          PluginPermissions.network,
        ),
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
                      } catch (e, s) {
                        showPluginErrorToast(e, s, 'setEnabled');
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
