import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/catalog.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/plugin/run.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/plugin_permission_sheet.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

enum _PluginsTab { installed, catalog }

class PluginsPage extends ConsumerStatefulWidget {
  final bool embedded;

  const PluginsPage({super.key, this.embedded = false});

  @override
  ConsumerState<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends ConsumerState<PluginsPage> {
  _PluginsTab _tab = _PluginsTab.installed;
  bool _installing = false;
  bool _openingPermissionSheet = false;
  final Set<String> _togglingIds = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final locale = Localizations.localeOf(context).toLanguageTag();
      ref.read(pluginCatalogProvider.notifier).checkIfDue(locale: locale);
    });
  }

  Future<void> _installFsbaBytes(
    BuildContext context,
    List<int> bytes, {
    String? expectedId,
    String? expectedSigner,
  }) async {
    final notifier = ref.read(pluginsProvider.notifier);
    final preview = await notifier.inspectFsba(bytes);
    if (!context.mounted) return;
    if (expectedId != null && preview.id != expectedId) {
      throw ffi.PluginBridgeError.idMismatch(
        expected: expectedId,
        actual: preview.id,
      );
    }
    if (expectedSigner != null && preview.signer != expectedSigner) {
      throw const ffi.PluginBridgeError.badSignature();
    }
    final confirmed = await showPluginPermissionSheet(
      context,
      title: preview.title,
      id: preview.id,
      version: preview.version,
      permissions: preview.permissions,
      execAllow: preview.execAllow,
      glyph: preview.glyph,
      tone: preview.tone,
      signer: preview.signer,
    );
    if (!confirmed || !context.mounted) return;
    final info = await notifier.installFsba(
      bytes,
      approvePermissions: true,
      reviewedPermissions: preview.permissions,
      reviewedExecAllow: preview.execAllow,
    );
    if (!context.mounted) return;
    Toast.success('${info.title} v${info.version}');
    if (mounted && _tab != _PluginsTab.installed) {
      setState(() => _tab = _PluginsTab.installed);
    }
  }

  Future<void> _installFsba(BuildContext context) async {
    if (_installing) return;
    final picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['fsba'],
      dialogTitle: l10n.pluginInstallPackage,
    );
    final path = picked?.path;
    if (path == null || !context.mounted || _installing) return;
    setState(() => _installing = true);
    try {
      final file = File(path);
      if (await file.length() > PluginService.maxPackageBytes) {
        throw const ffi.PluginBridgeError.packageTooLarge();
      }
      final bytes = await file.readAsBytes();
      if (!context.mounted) return;
      await _installFsbaBytes(context, bytes);
    } on ffi.PluginBridgeError catch (e) {
      Toast.error(formatPluginBridgeError(e));
    } catch (e) {
      Toast.error(e.toString());
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<void> _installFromUrl(BuildContext context) async {
    if (_installing) return;
    final url = await context.showInputSheet(
      title: l10n.pluginInstallPackage,
      hint: 'https://example.com/plugin.fsba',
    );
    if (url == null || url.trim().isEmpty || !context.mounted || _installing) {
      return;
    }
    setState(() => _installing = true);
    try {
      final svc = ref.read(pluginServiceProvider);
      final bytes = await svc.downloadFsba(url);
      if (!context.mounted) return;
      await _installFsbaBytes(context, bytes);
    } on ffi.PluginBridgeError catch (e) {
      Toast.error(formatPluginBridgeError(e));
    } catch (e) {
      Toast.error(e.toString());
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<void> _mountDevDir(BuildContext context) async {
    if (_installing) return;
    final dirUri = await FilePicker.pickDirectory(
      dialogTitle: l10n.pluginMountDevDir,
    );
    if (dirUri == null || !context.mounted || _installing) return;
    final dir = dirUri.scheme == 'file' ? dirUri.toFilePath() : dirUri.path;
    if (dir.isEmpty) return;
    setState(() => _installing = true);
    try {
      final notifier = ref.read(pluginsProvider.notifier);
      final preview = await notifier.inspectDevDir(dir);
      if (!context.mounted) return;
      final confirmed = await showPluginPermissionSheet(
        context,
        title: preview.title,
        id: preview.id,
        version: preview.version,
        permissions: preview.permissions,
        execAllow: preview.execAllow,
        glyph: preview.glyph,
        tone: preview.tone,
        signer: preview.signer,
      );
      if (!confirmed || !context.mounted) return;
      final info = await notifier.mountDevDir(
        dir,
        approvePermissions: true,
        reviewedPermissions: preview.permissions,
        reviewedExecAllow: preview.execAllow,
      );
      if (!context.mounted) return;
      Toast.success('${info.title} (dev)');
    } on ffi.PluginBridgeError catch (e) {
      Toast.error(formatPluginBridgeError(e));
    } catch (e) {
      Toast.error(e.toString());
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<void> _refreshCatalog(
    BuildContext context, {
    bool force = true,
  }) async {
    final locale = Localizations.localeOf(context).toLanguageTag();
    await ref
        .read(pluginCatalogProvider.notifier)
        .refresh(force: force, locale: locale);
  }

  Future<void> _manageCatalogSources(BuildContext context) async {
    final locale = Localizations.localeOf(context).toLanguageTag();
    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) => Consumer(
        builder: (ctx, sheetRef, _) {
          final catalog = sheetRef.watch(pluginCatalogProvider);
          final notifier = sheetRef.read(pluginCatalogProvider.notifier);
          final officialErr =
              catalog.sourceErrors[Urls.officialPluginCatalogUrls.first];
          final scheme = Theme.of(ctx).colorScheme;
          final maxHeight = MediaQuery.sizeOf(ctx).height * 0.72;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            l10n.pluginSources,
                            style: Theme.of(ctx).textTheme.titleMedium,
                          ),
                        ),
                        Btn.text(
                          text: l10n.pluginAddSource,
                          onTap:
                              catalog.loading ||
                                  catalog.customUrls.length >=
                                      PluginCatalog.maxCustomSources
                              ? null
                              : () async {
                                  final raw = await ctx.showInputSheet(
                                    title: l10n.pluginAddSource,
                                    hint:
                                        'https://example.com/plugins/index.json',
                                  );
                                  if (raw == null || !ctx.mounted) return;
                                  final normalized =
                                      PluginBackup.normalizeCatalogUrl(raw);
                                  if (normalized == null) {
                                    Toast.error(
                                      '${libL10n.fail}: ${raw.trim()}',
                                    );
                                    return;
                                  }
                                  final result = await notifier.addCustomSource(
                                    normalized,
                                    locale: locale,
                                  );
                                  if (!ctx.mounted) return;
                                  switch (result) {
                                    case PluginSourceAddResult.official:
                                      Toast.info(
                                        l10n.pluginSourceAlreadyOfficial,
                                      );
                                    case PluginSourceAddResult.limitReached:
                                      Toast.info(
                                        l10n.pluginSourceLimitReached(
                                          PluginCatalog.maxCustomSources,
                                        ),
                                      );
                                    case PluginSourceAddResult.invalid:
                                      Toast.error(
                                        '${libL10n.fail}: ${raw.trim()}',
                                      );
                                    case PluginSourceAddResult.added:
                                    case PluginSourceAddResult.duplicate:
                                    case PluginSourceAddResult.cancelled:
                                      break;
                                  }
                                },
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Flexible(
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            CardX(
                              child: SwitchListTile(
                                value: catalog.autoUpdate,
                                title: Text(l10n.pluginAutoUpdate),
                                onChanged: catalog.loading
                                    ? null
                                    : (next) => notifier.setAutoUpdate(
                                        next,
                                        locale: locale,
                                      ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            CardX(
                              child: ListTile(
                                leading: Icon(
                                  Icons.verified,
                                  size: 20,
                                  color: PluginGlyphBadge.resolveTone(
                                    ctx,
                                    'ok',
                                  ),
                                ),
                                title: Text(l10n.pluginOfficial),
                                subtitle: Text(
                                  officialErr ?? catalog.activeOfficialUrl,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontFamily: 'monospace',
                                    color: officialErr != null
                                        ? scheme.error
                                        : null,
                                  ),
                                ),
                              ),
                            ),
                            for (final url in catalog.customUrls) ...[
                              const SizedBox(height: 8),
                              CardX(
                                child: ListTile(
                                  leading: const Icon(Icons.link, size: 20),
                                  title: Text(
                                    Uri.tryParse(url)?.host ?? url,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    catalog.sourceErrors[url] ?? url,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontFamily: 'monospace',
                                      color:
                                          catalog.sourceErrors.containsKey(url)
                                          ? scheme.error
                                          : null,
                                    ),
                                  ),
                                  trailing: IconButton(
                                    tooltip: libL10n.delete,
                                    icon: const Icon(
                                      Icons.delete_outline,
                                      size: 20,
                                    ),
                                    onPressed: catalog.loading
                                        ? null
                                        : () => notifier.removeCustomSource(
                                            url,
                                            locale: locale,
                                          ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _installCatalogEntry(
    BuildContext context,
    PluginCatalogEntry entry,
  ) async {
    if (_installing) return;
    final expectedSigner = entry.isOfficial
        ? (entry.signedBy ?? PluginCatalog.trustedFirstPartyKeys.first)
        : entry.signedBy;
    setState(() => _installing = true);
    try {
      final svc = ref.read(pluginServiceProvider);
      final bytes = await PluginCatalog.downloadAndVerify(svc, entry);
      if (!mounted) return;
      await _installFsbaBytes(
        this.context,
        bytes,
        expectedId: entry.id,
        expectedSigner: expectedSigner,
      );
    } on ffi.PluginBridgeError catch (e) {
      Toast.error(formatPluginBridgeError(e));
    } catch (e) {
      Toast.error(e.toString());
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  Future<void> _approvePending(
    BuildContext context,
    ffi.PluginInfo plugin,
  ) async {
    if (_openingPermissionSheet) return;
    _openingPermissionSheet = true;
    try {
      final isBuiltIn =
          plugin.signer == null &&
          await ref.read(pluginServiceProvider).isVerifiedBundled(plugin);
      if (!context.mounted) return;
      final ok = await showPluginPermissionSheet(
        context,
        title: plugin.title,
        id: plugin.id,
        version: plugin.version,
        permissions: plugin.permissions,
        execAllow: plugin.execAllow,
        glyph: plugin.glyph,
        tone: plugin.tone,
        signer: plugin.signer,
        isBuiltIn: isBuiltIn,
      );
      if (!ok || !context.mounted) return;
      try {
        await ref
            .read(pluginsProvider.notifier)
            .approvePermissions(
              plugin.id,
              expectedPermissions: plugin.permissions,
              expectedExecAllow: plugin.execAllow,
            );
      } on ffi.PluginBridgeError catch (e) {
        Toast.error(formatPluginBridgeError(e));
      } catch (e) {
        Toast.error(e.toString());
      }
    } finally {
      _openingPermissionSheet = false;
    }
  }

  Future<void> _showAddSheet(BuildContext context) async {
    final choice = await showRowsSheet<String>(
      context,
      title: l10n.pluginInstallPackage,
      rows: (sheetCtx) => [
        ListTile(
          leading: const Icon(Icons.storefront_outlined),
          title: Text(l10n.pluginCatalog),
          onTap: () => sheetCtx.popSheet('catalog'),
        ),
        ListTile(
          leading: const Icon(Icons.file_upload_outlined),
          title: Text(l10n.pluginInstallPackage),
          onTap: () => sheetCtx.popSheet('file'),
        ),
        ListTile(
          leading: const Icon(Icons.link),
          title: Text(l10n.pluginInstallFromUrl),
          onTap: () => sheetCtx.popSheet('url'),
        ),
        if (isDesktop)
          ListTile(
            leading: const Icon(Icons.folder_open_outlined),
            title: Text(l10n.pluginMountDevDir),
            onTap: () => sheetCtx.popSheet('dir'),
          ),
      ],
      actions: (_) => [Btn.cancel()],
    );
    if (!context.mounted || choice == null) return;
    switch (choice) {
      case 'catalog':
        setState(() => _tab = _PluginsTab.catalog);
        final catalog = ref.read(pluginCatalogProvider);
        if (catalog.entries.isEmpty && !catalog.loading) {
          await _refreshCatalog(context);
        }
      case 'file':
        await _installFsba(context);
      case 'url':
        await _installFromUrl(context);
      case 'dir':
        await _mountDevDir(context);
    }
  }

  Future<void> _showDevServerSheet(BuildContext context) async {
    // Capture ProviderContainer rather than WidgetRef so incoming HTTP
    // reloads keep working after PluginsPage or this sheet closes.
    final container = ProviderScope.containerOf(context, listen: false);
    final server = container.read(pluginDevServerProvider);
    var toggling = false;
    var allowLan = server.endpoints.any((e) => e.label == 'LAN');
    String? selectedHost;

    Future<void> startServer(bool lan) {
      final svc = container.read(pluginServiceProvider);
      return server.start(
        allowNetwork: true,
        allowLan: lan,
        logStream: svc.devLogs.map((e) => e.toJson()),
        onReload: (bytes) => container
            .read(pluginsProvider.notifier)
            .installFsba(bytes, approvePermissions: false),
      );
    }

    await context.showSheet<void>(
      title: l10n.pluginReload,
      child: server.runningListenable.listenVal(
        (running) => StatefulBuilder(
          builder: (ctx, setSheetState) {
            final endpoints = server.endpoints;
            if (endpoints.isNotEmpty &&
                !endpoints.any((e) => e.host == selectedHost)) {
              selectedHost = endpoints.first.host;
            }
            final activeHost = selectedHost ?? server.bindHost;
            final cliCmd = server.devCliCommand(host: activeHost);
            final curlCmd = server.curlCommand(host: activeHost);
            final uniqueLabels =
                endpoints.map((e) => e.label).toSet().length == endpoints.length;

            return SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 10,
                children: [
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      running && activeHost != null
                          ? 'http://$activeHost:${server.port}'
                          : l10n.syncOff,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                    ),
                    trailing: SwitchX(
                      value: running,
                      onChanged: toggling
                          ? null
                          : (enable) async {
                              toggling = true;
                              if (ctx.mounted) setSheetState(() {});
                              try {
                                if (enable) {
                                  await startServer(allowLan);
                                } else {
                                  await server.stop();
                                }
                              } catch (e) {
                                Toast.error(e.toString());
                              } finally {
                                toggling = false;
                                if (ctx.mounted) setSheetState(() {});
                              }
                            },
                    ),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.lan),
                    trailing: SwitchX(
                      value: allowLan,
                      onChanged: toggling
                          ? null
                          : (next) async {
                              final prevAllowLan = allowLan;
                              allowLan = next;
                              if (!running) {
                                if (ctx.mounted) setSheetState(() {});
                                return;
                              }
                              toggling = true;
                              if (ctx.mounted) setSheetState(() {});
                              try {
                                await startServer(allowLan);
                              } catch (e) {
                                allowLan = prevAllowLan;
                                Toast.error(e.toString());
                              } finally {
                                toggling = false;
                                if (ctx.mounted) setSheetState(() {});
                              }
                            },
                    ),
                  ),
                  if (running && endpoints.length > 1)
                    if (endpoints.length == 2 && uniqueLabels)
                      SegmentedTabs<String>(
                        expand: true,
                        segments: [
                          for (final ep in endpoints)
                            SegmentedTab(value: ep.host, label: ep.label),
                        ],
                        selected: activeHost ?? endpoints.first.host,
                        onSelected: (next) =>
                            setSheetState(() => selectedHost = next),
                      )
                    else
                      ChoiceWidget<String>(
                        multi: false,
                        clearable: false,
                        items: [for (final ep in endpoints) ep.host],
                        selected: activeHost != null ? [activeHost] : const [],
                        display: (host) {
                          final ep = endpoints.firstWhere(
                            (e) => e.host == host,
                            orElse: () => endpoints.first,
                          );
                          return '${ep.label} · ${ep.host}';
                        },
                        onChanged: (next) {
                          if (next.isNotEmpty) {
                            setSheetState(() => selectedHost = next.first);
                          }
                        },
                      ),
                  if (cliCmd != null) ...[
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Theme.of(ctx).colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: SelectableText(
                        cliCmd,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                        ),
                      ),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        Btn.text(
                          text: '${libL10n.copy} CLI',
                          onTap: () {
                            Pfs.copy(cliCmd);
                            Toast.show(libL10n.copy);
                          },
                        ),
                        if (curlCmd != null)
                          Btn.text(
                            text: '${libL10n.copy} curl',
                            onTap: () {
                              Pfs.copy(curlCmd);
                              Toast.show(libL10n.copy);
                            },
                          ),
                      ],
                    ),
                    server.logRevisionListenable.listenVal((_) {
                      final logs = server.recentLogs;
                      if (logs.isEmpty) return const SizedBox.shrink();
                      return Container(
                        constraints: const BoxConstraints(maxHeight: 120),
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Theme.of(ctx)
                              .colorScheme
                              .surfaceContainerLowest,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: logs.length,
                          itemBuilder: (_, i) {
                            final evt = logs[logs.length - 1 - i];
                            final lvl = (evt['level'] ?? 'info')
                                .toString()
                                .toUpperCase();
                            final pid = evt['pluginId'] ?? '';
                            final msg = evt['message'] ?? '';
                            return Text(
                              '[$lvl] $pid $msg',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.5,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            );
                          },
                        ),
                      );
                    }),
                  ],
                ],
              ),
            );
          },
        ),
      ),
      actions: Btnx.oks,
    );
  }

  @override
  Widget build(BuildContext context) {
    final asyncState = ref.watch(pluginsProvider);
    final devServer = ref.watch(pluginDevServerProvider);
    final catalogLoading = ref.watch(
      pluginCatalogProvider.select((s) => s.loading),
    );
    final actions = [
      if (_installing || catalogLoading)
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 11),
          child: LoadingRing.inline,
        ),
      devServer.runningListenable.listenVal(
        (devRunning) => Builder(
          builder: (ctx) => Btn.icon(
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
            onTap: () => _showDevServerSheet(ctx),
          ),
        ),
      ),
      Btn.icon(
        icon: const Icon(Icons.add),
        text: l10n.pluginInstallPackage,
        onTap: _installing ? null : () => _showAddSheet(context),
      ),
    ];

    final body = asyncState.when(
      loading: () => const Center(child: LoadingRing.medium),
      error: (err, _) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            err is ffi.PluginBridgeError
                ? formatPluginBridgeError(err)
                : err.toString(),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      ),
      data: (data) =>
          _buildContent(context, data, widget.embedded ? actions : null),
    );

    if (widget.embedded) return body;
    return Scaffold(
      appBar: CustomAppBar(title: Text(l10n.plugins), actions: actions),
      body: body,
    );
  }

  Widget _buildContent(
    BuildContext context,
    PluginsState data,
    List<Widget>? inlineActions,
  ) {
    final catalog = ref.watch(pluginCatalogProvider);
    final catalogById = {for (final e in catalog.entries) e.id: e};
    return ListView(
      padding: EdgeInsets.fromLTRB(
        13,
        13,
        13,
        13 + MediaQuery.paddingOf(context).bottom,
      ),
      children: [
        if (inlineActions != null) ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: inlineActions,
          ),
          const SizedBox(height: 8),
        ],
        SegmentedTabs<_PluginsTab>(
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
          onSelected: (next) {
            setState(() => _tab = next);
            if (next == _PluginsTab.catalog &&
                catalog.entries.isEmpty &&
                !catalog.loading) {
              _refreshCatalog(context);
            }
          },
        ),
        const SizedBox(height: 10),
        if (data.lastReloadError case final err?) ...[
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
          const SizedBox(height: 10),
        ],
        if (_tab == _PluginsTab.installed)
          ..._buildInstalledList(context, data, catalogById, catalog)
        else
          ..._buildCatalogList(context, data, catalog),
      ],
    );
  }

  List<Widget> _buildInstalledList(
    BuildContext context,
    PluginsState data,
    Map<String, PluginCatalogEntry> catalogById,
    PluginCatalogState catalog,
  ) {
    if (data.plugins.isEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 14,
            children: [
              EmptyMark(icon: Icons.extension_outlined, label: libL10n.empty),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: () {
                      setState(() => _tab = _PluginsTab.catalog);
                      if (catalog.entries.isEmpty && !catalog.loading) {
                        _refreshCatalog(context);
                      }
                    },
                    icon: const Icon(Icons.storefront_outlined, size: 18),
                    label: Text(l10n.pluginCatalog),
                  ),
                  OutlinedButton.icon(
                    onPressed: _installing ? null : () => _installFsba(context),
                    icon: const Icon(Icons.file_upload_outlined, size: 18),
                    label: Text(l10n.pluginInstallPackage),
                  ),
                ],
              ),
            ],
          ),
        ),
      ];
    }
    return [
      for (final plugin in data.plugins) ...[
        _buildPluginCard(context, plugin, catalogById[plugin.id]),
        const SizedBox(height: 10),
      ],
    ];
  }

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
    PluginsState data,
    PluginCatalogState catalog,
  ) {
    final installedById = {for (final p in data.plugins) p.id: p};
    if (catalog.entries.isEmpty) {
      if (catalog.loading) {
        return const [
          Padding(
            padding: EdgeInsets.symmetric(vertical: 48),
            child: Center(child: LoadingRing.medium),
          ),
        ];
      }
      return [
        if (catalog.sourceErrors.isNotEmpty) ...[
          _buildCatalogSourceErrors(context, catalog),
          const SizedBox(height: 8),
        ],
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 44, horizontal: 16),
          child: EmptyMark(
            icon: Icons.storefront_outlined,
            label: libL10n.empty,
            action: Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: catalog.loading
                      ? null
                      : () => _refreshCatalog(context),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(libL10n.refresh),
                ),
                OutlinedButton.icon(
                  onPressed: catalog.loading
                      ? null
                      : () => _manageCatalogSources(context),
                  icon: const Icon(Icons.link, size: 18),
                  label: Text(l10n.pluginSources),
                ),
              ],
            ),
          ),
        ),
      ];
    }

    return [
      Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Btn.text(
            text: libL10n.refresh,
            onTap: catalog.loading ? null : () => _refreshCatalog(context),
          ),
          Btn.text(
            text: l10n.pluginSources,
            onTap: catalog.loading
                ? null
                : () => _manageCatalogSources(context),
          ),
        ],
      ),
      if (catalog.sourceErrors.isNotEmpty) ...[
        const SizedBox(height: 6),
        _buildCatalogSourceErrors(context, catalog),
      ],
      const SizedBox(height: 6),
      for (final entry in catalog.entries) ...[
        Builder(
          builder: (ctx) {
            final cur = installedById[entry.id];
            final hasUpdate =
                cur != null &&
                !cur.isDev &&
                cur.pendingPermissions.isEmpty &&
                PluginCatalog.isUpdateAvailable(entry.version, cur.version);
            final upToDate = cur != null && !hasUpdate;
            final subtitle = entry.isOfficial
                ? 'v${entry.version} · ${entry.id}'
                : 'v${entry.version} · ${entry.id} · ${entry.sourceHost}';
            return CardX(
              child: ListTile(
                leading: PluginGlyphBadge(glyph: entry.glyph, tone: entry.tone),
                title: Row(
                  spacing: 6,
                  children: [
                    Flexible(
                      child: Text(
                        entry.title,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (entry.isOfficial && entry.hasTrustedFirstPartyClaim)
                      Icon(
                        Icons.verified,
                        size: 14,
                        color: PluginGlyphBadge.resolveTone(ctx, 'ok'),
                      ),
                  ],
                ),
                subtitle: Text(
                  subtitle,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 96),
                  child: upToDate
                      ? Text(
                          'v${cur.version}',
                          style: UIs.text12Grey,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        )
                      : FilledButton.tonal(
                          onPressed: _installing
                              ? null
                              : () => _installCatalogEntry(context, entry),
                          child: Text(
                            hasUpdate ? libL10n.update : libL10n.install,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 8),
      ],
    ];
  }

  Widget _buildPluginCard(
    BuildContext context,
    ffi.PluginInfo plugin,
    PluginCatalogEntry? catalogEntry,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final hasPending = plugin.pendingPermissions.isNotEmpty;
    final hasUpdate =
        !plugin.isDev &&
        !hasPending &&
        catalogEntry != null &&
        PluginCatalog.isUpdateAvailable(catalogEntry.version, plugin.version);
    final warnColor = PluginGlyphBadge.resolveTone(context, 'warn');
    final okColor = PluginGlyphBadge.resolveTone(context, 'ok');

    return CardX(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: PluginGlyphBadge(glyph: plugin.glyph, tone: plugin.tone),
            title: Row(
              spacing: 6,
              children: [
                Flexible(
                  child: Text(
                    plugin.title,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (plugin.signer != null)
                  Icon(Icons.verified, size: 14, color: okColor),
                if (plugin.isDev)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      'DEV · gen ${plugin.generation}',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                  ),
              ],
            ),
            subtitle: Text(
              'v${plugin.version} · ${plugin.id}',
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: SwitchX(
              value: plugin.enabled,
              onChanged: _togglingIds.contains(plugin.id)
                  ? null
                  : (v) async {
                      if (!_togglingIds.add(plugin.id)) return;
                      setState(() {});
                      try {
                        await ref
                            .read(pluginsProvider.notifier)
                            .setEnabled(plugin.id, enabled: v);
                      } on ffi.PluginBridgeError catch (e) {
                        Toast.error(formatPluginBridgeError(e));
                      } catch (e) {
                        Toast.error(e.toString());
                      } finally {
                        _togglingIds.remove(plugin.id);
                        if (mounted) setState(() {});
                      }
                    },
            ),
            onTap: () => PluginRunPage.route.go(
              context,
              args: PluginRunArgs(plugin.id),
            ),
          ),
          if (hasPending)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: warnColor.withValues(alpha: 0.14),
              ),
              child: Row(
                spacing: 8,
                children: [
                  Icon(Icons.gpp_maybe_outlined, size: 16, color: warnColor),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          l10n.pluginPermissionsPending,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: warnColor,
                          ),
                        ),
                        Text(
                          plugin.pendingPermissions.join(', '),
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: scheme.onSurfaceVariant,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  Btn.text(
                    text: l10n.pluginGrant,
                    textStyle: TextStyle(
                      color: warnColor,
                      fontWeight: FontWeight.w600,
                    ),
                    onTap: () => _approvePending(context, plugin),
                  ),
                ],
              ),
            )
          else if (hasUpdate)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    width: Hairline.thickness,
                    color: Hairline.color(context),
                  ),
                ),
              ),
              child: Row(
                spacing: 8,
                children: [
                  Icon(Icons.system_update_alt, size: 15, color: scheme.primary),
                  Expanded(
                    child: Text(
                      'v${catalogEntry.version}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                  FilledButton.tonal(
                    onPressed: _installing
                        ? null
                        : () => _installCatalogEntry(context, catalogEntry),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    child: Text(libL10n.update),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
