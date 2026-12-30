import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:file_picker/file_picker.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/plugin/plugin_permissions.dart';
import 'package:server_box/data/provider/plugin/catalog.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/plugin/plugin_card.dart';
import 'package:server_box/view/page/plugin/plugin_dev_server_sheet.dart';
import 'package:server_box/view/page/plugin/plugin_permission_sheet.dart';
import 'package:server_box/view/page/plugin/run.dart';
import 'package:server_box/view/page/setting/header_override.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

part 'list_actions.dart';

enum _PluginsTab { installed, catalog }

class PluginsPage extends ConsumerStatefulWidget {
  final bool embedded;

  const PluginsPage({super.key, this.embedded = false});

  @override
  ConsumerState<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends ConsumerState<PluginsPage> {
  static const _settingsNodeId = 'plugins';

  _PluginsTab _tab = _PluginsTab.installed;
  bool _installing = false;
  bool _batchBusy = false;
  bool _openingPermissionSheet = false;
  bool _selectMode = false;
  final Set<String> _selectedIds = <String>{};
  final Set<String> _togglingIds = <String>{};

  ValueNotifier<SettingsHeaderOverride?>? _headerController;
  SettingsHeaderOverride? _lastPublishedHeader;
  Object? _lastHeaderSig;
  List<String> _latestPool = const [];
  final FocusNode _shortcutsFocus = FocusNode(skipTraversal: true);

  void _setState(VoidCallback fn) => setState(fn);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final locale = Localizations.localeOf(context).toLanguageTag();
      unawaited(
        ref.read(pluginCatalogProvider.notifier).checkIfDue(locale: locale),
      );
    });
  }

  @override
  void dispose() {
    final controller = _headerController;
    final published = _lastPublishedHeader;
    _headerController = null;
    _lastPublishedHeader = null;
    if (controller != null && published != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        try {
          if (identical(controller.value, published)) {
            controller.value = null;
          }
        } catch (_) {
          // Ignore if host SettingsPage already disposed the controller.
        }
      });
    }
    _shortcutsFocus.dispose();
    super.dispose();
  }

  bool get _opBusy => _installing || _batchBusy;
  bool get _busy => _opBusy || _togglingIds.isNotEmpty;

  void _enterSelectMode([String? initialId]) {
    if (!mounted || _busy) return;
    setState(() {
      _selectMode = true;
      _selectedIds.clear();
      if (initialId != null) _selectedIds.add(initialId);
    });
    if (isDesktop) {
      _shortcutsFocus.requestFocus();
    }
  }

  void _exitSelectMode() {
    if (!mounted || !_selectMode || _batchBusy) return;
    setState(() {
      _selectMode = false;
      _selectedIds.clear();
    });
  }

  void _toggleSelected(String id) {
    if (!mounted || _batchBusy) return;
    setState(() {
      if (!_selectedIds.remove(id)) {
        _selectedIds.add(id);
      }
    });
  }

  void _toggleSelectAll(List<String> pool) {
    if (!mounted || _batchBusy || pool.isEmpty) return;
    final allPicked = pool.every(_selectedIds.contains);
    setState(() {
      if (allPicked) {
        _selectedIds.clear();
      } else {
        _selectedIds
          ..clear()
          ..addAll(pool);
      }
    });
  }

  void _switchTab(
    BuildContext context,
    _PluginsTab next,
    PluginCatalogState catalog,
  ) {
    if (!mounted || _batchBusy) return;
    setState(() {
      _tab = next;
      _selectMode = false;
      _selectedIds.clear();
    });
    if (next == _PluginsTab.catalog &&
        catalog.entries.isEmpty &&
        !catalog.loading) {
      unawaited(_refreshCatalog(context));
    }
  }

  bool _isCatalogEntryActionable(
    PluginCatalogEntry entry,
    Map<String, ffi.PluginInfo> installedById,
  ) {
    final cur = installedById[entry.id];
    if (cur == null) return true;
    return !cur.isDev &&
        (cur.pendingPermissions.isEmpty || cur.revoked != null) &&
        entry.updates(cur.version);
  }

  List<String> _selectablePool(
    PluginsState? data,
    PluginCatalogState catalog,
  ) {
    if (data == null) return const [];
    if (_tab == _PluginsTab.installed) {
      return [for (final p in data.plugins) p.id];
    }
    final installedById = {for (final p in data.plugins) p.id: p};
    return [
      for (final e in catalog.entries)
        if (_isCatalogEntryActionable(e, installedById)) e.id,
    ];
  }

  Widget _headerIconBtn({
    required Widget icon,
    required String text,
    required VoidCallback? onTap,
  }) {
    final btn = IconTheme.merge(
      data: IconThemeData(size: isDesktop ? 19 : 20),
      child: Btn.icon(icon: icon, text: text, onTap: onTap),
    );
    return onTap == null ? Opacity(opacity: 0.38, child: btn) : btn;
  }

  void _syncHostHeader({
    required ValueNotifier<SettingsHeaderOverride?>? controller,
    required bool selectMode,
    required int selectedCount,
    required bool allSelected,
    required bool poolEmpty,
    required bool catalogLoading,
    required Object devServer,
    required List<Widget> normalActions,
  }) {
    if (!identical(_headerController, controller)) {
      final oldCtrl = _headerController;
      final oldPub = _lastPublishedHeader;
      _headerController = controller;
      _lastPublishedHeader = null;
      _lastHeaderSig = null;
      if (oldCtrl != null && oldPub != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          try {
            if (identical(oldCtrl.value, oldPub)) oldCtrl.value = null;
          } catch (_) {}
        });
      }
    }
    if (controller == null) return;
    final busy = _busy || catalogLoading;
    final sig = (
      selectMode,
      selectedCount,
      allSelected,
      poolEmpty,
      _installing,
      _batchBusy,
      _togglingIds.isNotEmpty,
      catalogLoading,
      devServer,
      _tab,
      Localizations.localeOf(context),
    );
    if (_lastHeaderSig == sig) return;
    _lastHeaderSig = sig;
    final override = selectMode
        ? SettingsHeaderOverride(
            nodeId: _settingsNodeId,
            title: l10n.selected(selectedCount),
            leading: _headerIconBtn(
              icon: const Icon(Icons.close),
              text: libL10n.close,
              onTap: _batchBusy ? null : _exitSelectMode,
            ),
            actions: [
              if (busy)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 11),
                  child: LoadingRing.inline,
                ),
              Btn.text(
                text: allSelected ? libL10n.clear : libL10n.all,
                onTap: poolEmpty || _batchBusy
                    ? null
                    : () => _toggleSelectAll(_latestPool),
              ),
            ],
            // Keep onBack non-null throughout select mode so back navigation is
            // blocked while a batch operation is running (_exitSelectMode no-ops).
            onBack: _exitSelectMode,
            highlighted: true,
          )
        : SettingsHeaderOverride(
            nodeId: _settingsNodeId,
            actions: normalActions,
          );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(_headerController, controller)) return;
      controller.value = override;
      _lastPublishedHeader = override;
    });
  }

  @override
  Widget build(BuildContext context) {
    final asyncState = ref.watch(pluginsProvider);
    final devServer = ref.watch(pluginDevServerProvider);
    final catalog = ref.watch(pluginCatalogProvider);
    final data = asyncState.asData?.value;
    final pool = _selectablePool(data, catalog);
    _latestPool = pool;
    if (data != null && !_batchBusy && _selectMode && pool.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _selectMode && !_batchBusy && _latestPool.isEmpty) {
          _exitSelectMode();
        }
      });
    }
    final poolSet = pool.toSet();
    final effectiveSelected = _selectMode
        ? _selectedIds.where(poolSet.contains).toSet()
        : const <String>{};
    final allSelected =
        pool.isNotEmpty && effectiveSelected.length == pool.length;
    final busy = _busy || catalog.loading;

    final normalActions = [
      if (busy)
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 11),
          child: LoadingRing.inline,
        ),
      _headerIconBtn(
        icon: const Icon(Icons.checklist_outlined),
        text: libL10n.select,
        onTap: pool.isEmpty || _busy ? null : () => _enterSelectMode(),
      ),
      devServer.runningListenable.listenVal(
        (devRunning) => Builder(
          builder: (ctx) => _headerIconBtn(
            icon: Badge(
              isLabelVisible: devRunning,
              smallSize: 7,
              backgroundColor: PluginGlyphBadge.resolveTone(ctx, 'ok'),
              child: Icon(
                Icons.wifi_tethering_outlined,
                color: devRunning ? Theme.of(ctx).colorScheme.primary : null,
              ),
            ),
            text: l10n.pluginReload,
            onTap: () => showPluginDevServerSheet(ctx),
          ),
        ),
      ),
      _headerIconBtn(
        icon: const Icon(Icons.add),
        text: l10n.pluginInstallPackage,
        onTap: _busy ? null : _showAddSheet,
      ),
    ];

    final hostHeader = widget.embedded
        ? SettingsHeaderScope.maybeOf(context)
        : null;
    if (widget.embedded) {
      _syncHostHeader(
        controller: hostHeader,
        selectMode: _selectMode,
        selectedCount: effectiveSelected.length,
        allSelected: allSelected,
        poolEmpty: pool.isEmpty,
        catalogLoading: catalog.loading,
        devServer: devServer,
        normalActions: normalActions,
      );
    }

    final fallbackInlineActions =
        widget.embedded && hostHeader == null ? normalActions : null;

    final body = asyncState.when(
      loading: () => const Center(child: LoadingRing.medium),
      error: (err, _) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            formatPluginError(err),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      ),
      data: (loaded) => _buildContent(
        context,
        loaded,
        catalog,
        pool: pool,
        effectiveSelected: effectiveSelected,
        allSelected: allSelected,
        fallbackInlineActions: fallbackInlineActions,
      ),
    );

    Widget wrapInteractive(Widget child) => PopScope(
      canPop: !_selectMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selectMode && !_batchBusy) {
          _exitSelectMode();
        }
      },
      child: CallbackShortcuts(
        bindings: {
          if (_selectMode && !_batchBusy)
            const SingleActivator(LogicalKeyboardKey.escape): _exitSelectMode,
        },
        child: Focus(
          focusNode: _shortcutsFocus,
          skipTraversal: true,
          child: child,
        ),
      ),
    );

    if (widget.embedded) return wrapInteractive(body);
    return wrapInteractive(
      Scaffold(
        appBar: CustomAppBar(
          backgroundColor: _selectMode
              ? Theme.of(context).colorScheme.surfaceContainerHigh
              : null,
          leading: _selectMode
              ? _headerIconBtn(
                  icon: const Icon(Icons.close),
                  text: libL10n.close,
                  onTap: _batchBusy ? null : _exitSelectMode,
                )
              : null,
          title: Text(
            _selectMode
                ? l10n.selected(effectiveSelected.length)
                : l10n.plugins,
          ),
          actions: _selectMode
              ? [
                  if (busy)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 11),
                      child: LoadingRing.inline,
                    ),
                  Btn.text(
                    text: allSelected ? libL10n.clear : libL10n.all,
                    onTap: pool.isEmpty || _batchBusy
                        ? null
                        : () => _toggleSelectAll(_latestPool),
                  ),
                ]
              : normalActions,
        ),
        body: body,
      ),
    );
  }

  Widget _buildContent(
    BuildContext context,
    PluginsState data,
    PluginCatalogState catalog, {
    required List<String> pool,
    required Set<String> effectiveSelected,
    required bool allSelected,
    List<Widget>? fallbackInlineActions,
  }) {
    final catalogById = {for (final e in catalog.entries) e.id: e};
    final installedById = {for (final p in data.plugins) p.id: p};
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final pinnedHeader = Padding(
      padding: const EdgeInsets.fromLTRB(13, 8, 13, 7),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (fallbackInlineActions != null) ...[
            if (_selectMode)
              CardX(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 4,
                  ),
                  child: Row(
                    children: [
                      Btn.icon(
                        icon: const Icon(Icons.close),
                        text: libL10n.close,
                        onTap: _batchBusy ? null : _exitSelectMode,
                      ),
                      Expanded(
                        child: Text(
                          l10n.selected(effectiveSelected.length),
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Btn.text(
                        text: allSelected ? libL10n.clear : libL10n.all,
                        onTap: pool.isEmpty || _batchBusy
                            ? null
                            : () => _toggleSelectAll(pool),
                      ),
                    ],
                  ),
                ),
              )
            else
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: fallbackInlineActions,
              ),
            UIs.height7,
          ],
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: SegmentedTabs<_PluginsTab>(
              expand: true,
              segments: [
                SegmentedTab(
                  value: _PluginsTab.installed,
                  label: catalog.updateCount > 0
                      ? '${l10n.plugins} (${data.plugins.length}) · ↑${catalog.updateCount}'
                      : '${l10n.plugins} (${data.plugins.length})',
                ),
                SegmentedTab(
                  value: _PluginsTab.catalog,
                  label: catalog.entries.isEmpty
                      ? l10n.pluginCatalog
                      : '${l10n.pluginCatalog} (${catalog.entries.length})',
                ),
              ],
              selected: _tab,
              onSelected: (next) => _switchTab(context, next, catalog),
            ),
          ),
        ],
      ),
    );

    final bannerItems = <Widget>[
      if (data.lastReloadError case final err?)
        CardX(
          child: ListTile(
            leading: Icon(
              Icons.warning_amber_rounded,
              color: Theme.of(context).colorScheme.error,
            ),
            title: Text(data.lastReloadPluginId ?? l10n.pluginReload),
            subtitle: Text(err),
          ),
        ),
    ];

    final Widget? centeredBody;
    final List<Widget> listItems;
    if (_tab == _PluginsTab.installed) {
      if (data.plugins.isEmpty) {
        centeredBody = _buildInstalledEmpty(context, catalog);
        listItems = const [];
      } else {
        centeredBody = null;
        listItems = [
          for (final plugin in data.plugins)
            PluginInstalledCard(
              plugin: plugin,
              catalogEntry: catalogById[plugin.id],
              selectMode: _selectMode,
              selected: effectiveSelected.contains(plugin.id),
              busy: _busy,
              opBusy: _opBusy,
              toggling: _togglingIds.contains(plugin.id),
              onToggleEnabled: (v) => unawaited(_togglePluginEnabled(plugin, v)),
              onTap: _selectMode
                  ? () => _toggleSelected(plugin.id)
                  : () => PluginRunPage.route.go(
                      context,
                      args: PluginRunArgs(plugin.id),
                    ),
              onLongPress: _selectMode
                  ? null
                  : () => _enterSelectMode(plugin.id),
              onSecondaryTap: () => _selectMode
                  ? _toggleSelected(plugin.id)
                  : _enterSelectMode(plugin.id),
              onApprovePending: () =>
                  unawaited(_approvePending(context, plugin)),
              onUpdate: () {
                final entry = catalogById[plugin.id];
                if (entry != null) {
                  unawaited(_installCatalogEntry(context, entry));
                }
              },
            ),
        ];
      }
    } else if (catalog.entries.isEmpty) {
      if (!catalog.loading && catalog.sourceErrors.isNotEmpty) {
        bannerItems.add(_buildCatalogSourceErrors(context, catalog));
      }
      centeredBody = catalog.loading
          ? LoadingRing.medium
          : _buildCatalogEmpty(context, catalog);
      listItems = const [];
    } else {
      centeredBody = null;
      listItems = _buildCatalogList(
        context,
        catalog,
        installedById,
        effectiveSelected,
      );
    }

    final scrollBody = CustomScrollView(
      slivers: [
        if (bannerItems.isNotEmpty || listItems.isNotEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              13,
              0,
              13,
              centeredBody == null ? (_selectMode ? 88 : 13) + bottomInset : 0,
            ),
            sliver: SliverList.list(children: [...bannerItems, ...listItems]),
          ),
        if (centeredBody != null)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + bottomInset),
              child: Center(child: centeredBody),
            ),
          ),
      ],
    );

    final list = Column(
      children: [
        pinnedHeader,
        Expanded(child: scrollBody),
      ],
    );

    if (!_selectMode) return list;
    return Stack(
      children: [
        list,
        Positioned(
          left: 12,
          right: 12,
          bottom: 12 + bottomInset,
          child: _buildBatchActionBar(
            context,
            data: data,
            catalog: catalog,
            catalogById: catalogById,
            installedById: installedById,
            effectiveSelected: effectiveSelected,
          ),
        ),
      ],
    );
  }

  Widget _buildBatchActionBar(
    BuildContext context, {
    required PluginsState data,
    required PluginCatalogState catalog,
    required Map<String, PluginCatalogEntry> catalogById,
    required Map<String, ffi.PluginInfo> installedById,
    required Set<String> effectiveSelected,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(18);
    Widget inner;
    if (_tab == _PluginsTab.installed) {
      final selectedPlugins = [
        for (final p in data.plugins)
          if (effectiveSelected.contains(p.id)) p,
      ];
      final canEnable = selectedPlugins.any((p) => !p.enabled);
      final canDisable = selectedPlugins.any((p) => p.enabled);
      final updatableEntries = [
        for (final p in selectedPlugins)
          if (!p.isDev &&
              (p.pendingPermissions.isEmpty || p.revoked != null) &&
              (catalogById[p.id]?.updates(p.version) ?? false))
            catalogById[p.id]!,
      ];
      inner = Row(
        children: [
          _BatchIconAction(
            icon: Icons.check_circle_outline,
            label: l10n.enable,
            enabled: !_busy && canEnable,
            onTap: () => _batchSetEnabled(selectedPlugins, enabled: true),
          ),
          _BatchIconAction(
            icon: Icons.block_outlined,
            label: l10n.disable,
            enabled: !_busy && canDisable,
            onTap: () => _batchSetEnabled(selectedPlugins, enabled: false),
          ),
          if (updatableEntries.isNotEmpty)
            _BatchIconAction(
              icon: Icons.system_update_alt,
              label: '${libL10n.update} (${updatableEntries.length})',
              color: scheme.primary,
              enabled: !_busy,
              onTap: () => _batchInstallEntries(
                context,
                updatableEntries,
                installedById,
              ),
            ),
          _BatchIconAction(
            icon: Icons.delete_outline,
            label: libL10n.delete,
            color: scheme.error,
            enabled: !_busy && selectedPlugins.isNotEmpty,
            onTap: () => _batchUninstall(context, selectedPlugins),
          ),
        ],
      );
    } else {
      final selectedEntries = [
        for (final e in catalog.entries)
          if (effectiveSelected.contains(e.id)) e,
      ];
      final allInstalled =
          selectedEntries.isNotEmpty &&
          selectedEntries.every((e) => installedById.containsKey(e.id));
      final noneInstalled =
          selectedEntries.isEmpty ||
          selectedEntries.every((e) => !installedById.containsKey(e.id));
      final label = allInstalled
          ? '${libL10n.update} (${selectedEntries.length})'
          : noneInstalled
          ? '${libL10n.install} (${selectedEntries.length})'
          : '${libL10n.install} / ${libL10n.update} (${selectedEntries.length})';
      inner = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: SizedBox(
          width: double.infinity,
          child: Btn.elevated(
            text: label,
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
            onTap: _busy || selectedEntries.isEmpty
                ? null
                : () => _batchInstallEntries(
                    context,
                    selectedEntries,
                    installedById,
                  ),
          ),
        ),
      );
    }

    return Material(
      color: Colors.transparent,
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: 0.24),
      borderRadius: radius,
      child: ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh.withValues(alpha: 0.90),
              borderRadius: radius,
              border: Border.all(
                width: Hairline.thickness,
                color: scheme.outlineVariant,
              ),
            ),
            child: inner,
          ),
        ),
      ),
    );
  }

  Widget _buildInstalledEmpty(
    BuildContext context,
    PluginCatalogState catalog,
  ) => EmptyMark(
    icon: Icons.extension_outlined,
    label: libL10n.empty,
    action: Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.center,
      children: [
        Btn.elevated(
          onTap: _batchBusy
              ? null
              : () => _switchTab(context, _PluginsTab.catalog, catalog),
          icon: const Icon(Icons.storefront_outlined, size: 18),
          gap: 7,
          mainAxisSize: MainAxisSize.min,
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
          text: l10n.pluginCatalog,
        ),
        Btn.row(
          onTap: _busy ? null : () => _installFsba(context),
          icon: const Icon(Icons.file_upload_outlined, size: 18),
          gap: 7,
          mainAxisSize: MainAxisSize.min,
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
          text: l10n.pluginInstallPackage,
        ),
      ],
    ),
  );

  Widget _buildCatalogEmpty(
    BuildContext context,
    PluginCatalogState catalog,
  ) => EmptyMark(
    icon: Icons.storefront_outlined,
    label: libL10n.empty,
    action: Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.center,
      children: [
        Btn.elevated(
          onTap: catalog.loading || _busy
              ? null
              : () => _refreshCatalog(context),
          icon: const Icon(Icons.refresh, size: 18),
          gap: 7,
          mainAxisSize: MainAxisSize.min,
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
          text: libL10n.refresh,
        ),
        Btn.row(
          onTap: catalog.loading || _busy
              ? null
              : () => _manageCatalogSources(context),
          icon: const Icon(Icons.link, size: 18),
          gap: 7,
          mainAxisSize: MainAxisSize.min,
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
          text: l10n.pluginSources,
        ),
      ],
    ),
  );

  Widget _buildCatalogSourceErrors(
    BuildContext context,
    PluginCatalogState catalog,
  ) => CardX(
    child: ListTile(
      leading: Icon(
        Icons.warning_amber_rounded,
        color: Theme.of(context).colorScheme.error,
        size: 20,
      ),
      title: Text(
        catalog.sourceErrors.keys
            .map((u) => Uri.tryParse(u)?.host ?? u)
            .join(', '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onTap: () => _manageCatalogSources(context),
    ),
  );

  List<Widget> _buildCatalogList(
    BuildContext context,
    PluginCatalogState catalog,
    Map<String, ffi.PluginInfo> installedById,
    Set<String> effectiveSelected,
  ) {
    return [
      Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Btn.text(
            text: libL10n.refresh,
            onTap: catalog.loading || _busy
                ? null
                : () => _refreshCatalog(context),
          ),
          Btn.text(
            text: l10n.pluginSources,
            onTap: catalog.loading || _busy
                ? null
                : () => _manageCatalogSources(context),
          ),
        ],
      ),
      if (catalog.sourceErrors.isNotEmpty)
        _buildCatalogSourceErrors(context, catalog),
      for (final entry in catalog.entries)
        PluginCatalogCard(
          entry: entry,
          installed: installedById[entry.id],
          selectMode: _selectMode,
          selected: effectiveSelected.contains(entry.id),
          busy: _busy,
          onInstall: () => unawaited(_installCatalogEntry(context, entry)),
          onToggleSelected: () => _toggleSelected(entry.id),
          onEnterSelectMode: () => _enterSelectMode(entry.id),
        ),
    ];
  }
}

final class _BatchIconAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? color;
  final bool enabled;
  final VoidCallback onTap;

  const _BatchIconAction({
    required this.icon,
    required this.label,
    required this.enabled,
    required this.onTap,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = enabled
        ? (color ?? scheme.onSurface)
        : scheme.onSurface.withValues(alpha: 0.35);
    return Expanded(
      child: Semantics(
        button: true,
        enabled: enabled,
        label: label,
        onTap: enabled ? onTap : null,
        excludeSemantics: true,
        child: InkWell(
          onTap: enabled ? onTap : null,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                Icon(icon, size: 19, color: fg),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
