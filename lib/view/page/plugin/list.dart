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
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/catalog.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/plugin/run.dart';
import 'package:server_box/view/page/setting/header_override.dart';
import 'package:server_box/view/widget/plugin_command.dart';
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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final locale = Localizations.localeOf(context).toLanguageTag();
      ref.read(pluginCatalogProvider.notifier).checkIfDue(locale: locale);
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

  void _reportBatchResult(
    String verb,
    int succeeded,
    int total,
    Object? firstError,
  ) {
    if (firstError != null) {
      final msg = firstError is ffi.PluginBridgeError
          ? formatPluginBridgeError(firstError)
          : firstError.toString();
      Toast.error(succeeded > 0 ? '$verb ($succeeded/$total) · $msg' : msg);
    } else if (succeeded > 0) {
      Toast.success('$verb ($succeeded)');
    }
  }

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
      _refreshCatalog(context);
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

  Future<void> _batchSetEnabled(
    List<ffi.PluginInfo> targets, {
    required bool enabled,
  }) async {
    if (_busy || targets.isEmpty) return;
    final toChange = [for (final p in targets) if (p.enabled != enabled) p];
    if (toChange.isEmpty) return;
    setState(() => _batchBusy = true);
    final failed = <String>{};
    Object? firstError;
    var succeeded = 0;
    try {
      final notifier = ref.read(pluginsProvider.notifier);
      for (final p in toChange) {
        try {
          await notifier.setEnabled(p.id, enabled: enabled);
          succeeded++;
        } catch (e) {
          failed.add(p.id);
          firstError ??= e;
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _batchBusy = false;
          if (failed.isEmpty) {
            _selectMode = false;
            _selectedIds.clear();
          } else {
            _selectedIds
              ..clear()
              ..addAll(failed);
          }
        });
      }
    }
    if (!mounted) return;
    _reportBatchResult(
      enabled ? l10n.enable : l10n.disable,
      succeeded,
      toChange.length,
      firstError,
    );
  }

  Future<void> _batchUninstall(
    BuildContext context,
    List<ffi.PluginInfo> targets,
  ) async {
    if (_busy || targets.isEmpty) return;
    final confirmed = await context.showSheet<bool>(
      title: '${libL10n.delete} (${targets.length})',
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 280),
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: targets.length,
          itemBuilder: (_, idx) {
            final p = targets[idx];
            return CardX(
              child: ListTile(
                dense: true,
                leading: PluginGlyphBadge.fromInfo(p),
                title: Text(p.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                  p.id,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            );
          },
        ),
      ),
      actions: Btnx.cancelRedOk,
    );
    if (confirmed != true || !mounted) return;

    setState(() => _batchBusy = true);
    final failed = <String>{};
    Object? firstError;
    var removed = 0;
    try {
      final notifier = ref.read(pluginsProvider.notifier);
      for (final p in targets) {
        try {
          await notifier.remove(p.id);
          removed++;
        } catch (e) {
          failed.add(p.id);
          firstError ??= e;
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _batchBusy = false;
          if (failed.isEmpty) {
            _selectMode = false;
            _selectedIds.clear();
          } else {
            _selectedIds
              ..clear()
              ..addAll(failed);
          }
        });
      }
    }
    if (!mounted) return;
    _reportBatchResult(libL10n.delete, removed, targets.length, firstError);
  }

  Future<void> _batchInstallEntries(
    BuildContext context,
    List<PluginCatalogEntry> entries,
    Map<String, ffi.PluginInfo> installedById,
  ) async {
    if (_busy || entries.isEmpty) return;
    final allInstalled = entries.every((e) => installedById.containsKey(e.id));
    final noneInstalled = entries.every((e) => !installedById.containsKey(e.id));
    final actionVerb = allInstalled
        ? libL10n.update
        : (noneInstalled
              ? libL10n.install
              : '${libL10n.install} / ${libL10n.update}');

    final declaredPerms = <String>{
      for (final e in entries) ...e.permissions,
    }.toList()..sort();

    final confirmed = await context.showSheet<bool>(
      title: '$actionVerb (${entries.length})',
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 240),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: entries.length,
                itemBuilder: (ctx, idx) {
                  final e = entries[idx];
                  final okColor = PluginGlyphBadge.resolveTone(ctx, 'ok');
                  final warnColor = PluginGlyphBadge.resolveTone(ctx, 'warn');
                  return CardX(
                    child: ListTile(
                      dense: true,
                      leading: PluginGlyphBadge.fromCatalog(e),
                      title: Row(
                        spacing: 5,
                        children: [
                          Flexible(
                            child: Text(
                              e.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (e.isOfficial && e.hasTrustedFirstPartyClaim)
                            Icon(Icons.verified, size: 14, color: okColor),
                        ],
                      ),
                      subtitle: Text(
                        [
                          e.isOfficial
                              ? 'v${e.version} · ${e.id}'
                              : 'v${e.version} · ${e.sourceHost}',
                          if (e.permissions.isNotEmpty)
                            e.permissions.join(', '),
                        ].join('\n'),
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          color: e.isOfficial ? null : warnColor,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  );
                },
              ),
            ),
            if (declaredPerms.isNotEmpty) ...[
              Text(
                l10n.pluginPermissions,
                style: UIs.text12Grey,
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final perm in declaredPerms)
                    Builder(
                      builder: (ctx) {
                        final isHighRisk = pluginHighRiskPermissions.contains(
                          perm,
                        );
                        final scheme = Theme.of(ctx).colorScheme;
                        return Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: isHighRisk
                                ? scheme.errorContainer
                                : scheme.surfaceContainerHigh,
                            borderRadius: BorderRadius.circular(6),
                            border: isHighRisk
                                ? null
                                : Border.all(
                                    width: Hairline.thickness,
                                    color: Hairline.color(ctx),
                                  ),
                          ),
                          child: Text(
                            perm,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              color: isHighRisk
                                  ? scheme.onErrorContainer
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: Btnx.cancelOk,
    );
    if (confirmed != true || !mounted) return;

    setState(() => _batchBusy = true);
    final failed = <String>{};
    Object? firstError;
    var installedCount = 0;
    try {
      final svc = ref.read(pluginServiceProvider);
      final notifier = ref.read(pluginsProvider.notifier);
      for (final entry in entries) {
        if (!mounted) break;
        final requireFirstParty =
            entry.isOfficial ||
            (entry.signedBy != null &&
                PluginCatalog.trustedFirstPartyKeys.contains(entry.signedBy));
        try {
          final bytes = await PluginCatalog.downloadAndVerify(svc, entry);
          if (!mounted) break;
          final preview = await notifier.inspectFsba(bytes);
          if (!mounted) break;
          if (preview.id != entry.id) {
            throw ffi.PluginBridgeError.idMismatch(
              expected: entry.id,
              actual: preview.id,
            );
          }
          if (requireFirstParty &&
              (preview.signer == null ||
                  !PluginCatalog.trustedFirstPartyKeys.contains(
                    preview.signer,
                  ))) {
            throw const ffi.PluginBridgeError.badSignature();
          }
          final liveExisting = ref
              .read(pluginsProvider)
              .asData
              ?.value
              .byId(entry.id);
          final coveredByExisting =
              liveExisting != null &&
              PluginCatalog.canAutoUpdatePreview(liveExisting, preview);
          final coveredByBatchReview =
              entry.isOfficial &&
              preview.signer != null &&
              PluginCatalog.trustedFirstPartyKeys.contains(preview.signer) &&
              preview.version == entry.version &&
              entry.permissions.toSet().containsAll(preview.permissions) &&
              !preview.permissions.any(pluginHighRiskPermissions.contains) &&
              preview.execAllow.isEmpty &&
              preview.httpAllow.isEmpty &&
              (liveExisting == null || liveExisting.httpAllow.isEmpty);
          if (!coveredByExisting && !coveredByBatchReview) {
            final ok = await showPluginPermissionSheet(
              this.context,
              title: preview.title,
              id: preview.id,
              version: preview.version,
              permissions: preview.permissions,
              execAllow: preview.execAllow,
              httpAllow: preview.httpAllow,
              glyph: preview.glyph,
              tone: preview.tone,
              iconBytes: preview.iconBytes,
              iconMime: preview.iconMime,
              iconUrl: entry.iconUrl,
              iconBlake3: entry.iconBlake3,
              iconSha256: entry.iconSha256,
              signer: preview.signer,
              publisherKey: preview.publisherKey,
            );
            if (!ok || !mounted) {
              failed.add(entry.id);
              continue;
            }
          }
          await notifier.installFsba(
            bytes,
            approvePermissions: !coveredByExisting,
            reviewedPermissions: coveredByExisting ? null : preview.permissions,
            reviewedExecAllow: coveredByExisting ? null : preview.execAllow,
            reviewedHttpAllow: coveredByExisting ? null : preview.httpAllow,
          );
          installedCount++;
        } catch (e) {
          failed.add(entry.id);
          firstError ??= e;
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _batchBusy = false;
          if (failed.isEmpty) {
            _selectMode = false;
            _selectedIds.clear();
          } else {
            _selectedIds
              ..clear()
              ..addAll(failed);
          }
        });
      }
    }
    if (!mounted) return;
    _reportBatchResult(actionVerb, installedCount, entries.length, firstError);
  }

  Future<void> _installFsbaBytes(
    BuildContext context,
    List<int> bytes, {
    String? expectedId,
    bool requireFirstPartySigner = false,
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
    if (requireFirstPartySigner &&
        (preview.signer == null ||
            !PluginCatalog.trustedFirstPartyKeys.contains(preview.signer))) {
      throw const ffi.PluginBridgeError.badSignature();
    }
    final confirmed = await showPluginPermissionSheet(
      context,
      title: preview.title,
      id: preview.id,
      version: preview.version,
      permissions: preview.permissions,
      execAllow: preview.execAllow,
      httpAllow: preview.httpAllow,
      glyph: preview.glyph,
      tone: preview.tone,
      iconBytes: preview.iconBytes,
      iconMime: preview.iconMime,
      signer: preview.signer,
      publisherKey: preview.publisherKey,
    );
    if (!confirmed || !context.mounted) return;
    final info = await notifier.installFsba(
      bytes,
      approvePermissions: true,
      reviewedPermissions: preview.permissions,
      reviewedExecAllow: preview.execAllow,
      reviewedHttpAllow: preview.httpAllow,
    );
    if (!context.mounted) return;
    Toast.success('${info.title} v${info.version}');
    if (mounted && _tab != _PluginsTab.installed) {
      setState(() => _tab = _PluginsTab.installed);
    }
  }

  Future<void> _installFsba(BuildContext context) async {
    if (_busy) return;
    final picked = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['fsba'],
      dialogTitle: l10n.pluginInstallPackage,
    );
    final path = picked?.path;
    if (path == null || !context.mounted || _busy) return;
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
    if (_busy) return;
    final url = await context.showInputSheet(
      title: l10n.pluginInstallPackage,
      hint: 'https://example.com/plugin.fsba',
    );
    if (url == null || url.trim().isEmpty || !context.mounted || _busy) {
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
    if (_busy) return;
    final dirUri = await FilePicker.pickDirectory(
      dialogTitle: l10n.pluginMountDevDir,
    );
    if (dirUri == null || !context.mounted || _busy) return;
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
        httpAllow: preview.httpAllow,
        glyph: preview.glyph,
        tone: preview.tone,
        iconBytes: preview.iconBytes,
        iconMime: preview.iconMime,
        signer: preview.signer,
        publisherKey: preview.publisherKey,
      );
      if (!confirmed || !context.mounted) return;
      final info = await notifier.mountDevDir(
        dir,
        approvePermissions: true,
        reviewedPermissions: preview.permissions,
        reviewedExecAllow: preview.execAllow,
        reviewedHttpAllow: preview.httpAllow,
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
    await context.showSheet<void>(
      title: l10n.pluginSources,
      child: Consumer(
        builder: (ctx, sheetRef, _) {
          final catalog = sheetRef.watch(pluginCatalogProvider);
          final notifier = sheetRef.read(pluginCatalogProvider.notifier);
          final officialErr =
              catalog.sourceErrors[Urls.officialPluginCatalogUrls.first];
          final scheme = Theme.of(ctx).colorScheme;
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                CardX(
                  child: ListTile(
                    title: Text(l10n.pluginAutoUpdate),
                    trailing: SwitchX(
                      value: catalog.autoUpdate,
                      onChanged: catalog.loading
                          ? null
                          : (next) =>
                                notifier.setAutoUpdate(next, locale: locale),
                    ),
                    onTap: catalog.loading
                        ? null
                        : () => notifier.setAutoUpdate(
                            !catalog.autoUpdate,
                            locale: locale,
                          ),
                  ),
                ),
                CardX(
                  child: ListTile(
                    leading: Icon(
                      Icons.verified,
                      size: 20,
                      color: PluginGlyphBadge.resolveTone(ctx, 'ok'),
                    ),
                    title: Text(l10n.pluginOfficial),
                    subtitle: Text(
                      officialErr ?? catalog.activeOfficialUrl,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontFamily: 'monospace',
                        color: officialErr != null ? scheme.error : null,
                      ),
                    ),
                  ),
                ),
                for (final url in catalog.customUrls)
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
                          color: catalog.sourceErrors.containsKey(url)
                              ? scheme.error
                              : null,
                        ),
                      ),
                      trailing: Btn.icon(
                        text: libL10n.delete,
                        icon: const Icon(Icons.delete_outline, size: 19),
                        onTap: catalog.loading
                            ? null
                            : () => notifier.removeCustomSource(
                                url,
                                locale: locale,
                              ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
      actions: [
        Consumer(
          builder: (ctx, sheetRef, _) {
            final catalog = sheetRef.watch(pluginCatalogProvider);
            final notifier = sheetRef.read(pluginCatalogProvider.notifier);
            return Btn.text(
              text: l10n.pluginAddSource,
              onTap:
                  catalog.loading ||
                      catalog.customUrls.length >=
                          PluginCatalog.maxCustomSources
                  ? null
                  : () async {
                      final raw = await ctx.showInputSheet(
                        title: l10n.pluginAddSource,
                        hint: 'https://example.com/plugins/index.json',
                      );
                      if (raw == null || !ctx.mounted) return;
                      final normalized = PluginBackup.normalizeCatalogUrl(raw);
                      if (normalized == null) {
                        Toast.error('${libL10n.fail}: ${raw.trim()}');
                        return;
                      }
                      final result = await notifier.addCustomSource(
                        normalized,
                        locale: locale,
                      );
                      if (!ctx.mounted) return;
                      switch (result) {
                        case PluginSourceAddResult.official:
                          Toast.info(l10n.pluginSourceAlreadyOfficial);
                        case PluginSourceAddResult.limitReached:
                          Toast.info(
                            l10n.pluginSourceLimitReached(
                              PluginCatalog.maxCustomSources,
                            ),
                          );
                        case PluginSourceAddResult.invalid:
                          Toast.error('${libL10n.fail}: ${raw.trim()}');
                        case PluginSourceAddResult.added:
                        case PluginSourceAddResult.duplicate:
                        case PluginSourceAddResult.cancelled:
                          break;
                      }
                    },
            );
          },
        ),
        Btnx.ok,
      ],
    );
  }

  Future<void> _installCatalogEntry(
    BuildContext context,
    PluginCatalogEntry entry,
  ) async {
    if (_busy) return;
    final requireFirstParty =
        entry.isOfficial ||
        (entry.signedBy != null &&
            PluginCatalog.trustedFirstPartyKeys.contains(entry.signedBy));
    setState(() => _installing = true);
    try {
      final svc = ref.read(pluginServiceProvider);
      final bytes = await PluginCatalog.downloadAndVerify(svc, entry);
      if (!mounted) return;
      await _installFsbaBytes(
        this.context,
        bytes,
        expectedId: entry.id,
        requireFirstPartySigner: requireFirstParty,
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
        httpAllow: plugin.httpAllow,
        glyph: plugin.glyph,
        tone: plugin.tone,
        pluginGeneration: plugin.generation,
        iconPath: plugin.icon,
        signer: plugin.signer,
        publisherKey: plugin.publisherKey,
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
              expectedHttpAllow: plugin.httpAllow,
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

  Future<void> _showAddSheet() async {
    if (!mounted || _busy) return;
    final ctx = context;
    final choice = await showRowsSheet<String>(
      ctx,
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
    if (!mounted || choice == null) return;
    switch (choice) {
      case 'catalog':
        _switchTab(context, _PluginsTab.catalog, ref.read(pluginCatalogProvider));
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
    required bool hasCommands,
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
      hasCommands,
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

    final hasCommands =
        data?.commandsIn(const {
          ffi.PluginCommandContext.global,
          ffi.PluginCommandContext.server,
        }).isNotEmpty ??
        false;
    final normalActions = [
      if (busy)
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 11),
          child: LoadingRing.inline,
        ),
      if (hasCommands)
        _headerIconBtn(
          icon: const Icon(Icons.bolt_outlined),
          text: l10n.kbAppCommands,
          onTap: () => showPluginPalette(context),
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
            onTap: () => _showDevServerSheet(ctx),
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
        hasCommands: hasCommands,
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
            err is ffi.PluginBridgeError
                ? formatPluginBridgeError(err)
                : err.toString(),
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
            _buildPluginCard(
              context,
              plugin,
              catalogById[plugin.id],
              selected: effectiveSelected.contains(plugin.id),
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
        data,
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
              padding: EdgeInsets.fromLTRB(
                16,
                16,
                16,
                16 + bottomInset,
              ),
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
    PluginsState data,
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
        Builder(
          builder: (ctx) {
            final scheme = Theme.of(ctx).colorScheme;
            final cur = installedById[entry.id];
            final hasUpdate =
                cur != null &&
                !cur.isDev &&
                (cur.pendingPermissions.isEmpty || cur.revoked != null) &&
                entry.updates(cur.version);
            final upToDate = cur != null && !hasUpdate;
            final actionable = !upToDate;
            final isSelected =
                _selectMode && actionable && effectiveSelected.contains(entry.id);
            final subtitle = entry.isOfficial
                ? 'v${entry.version} · ${entry.id}'
                : 'v${entry.version} · ${entry.id} · ${entry.sourceHost}';
            final card = CardX(
              color: isSelected
                  ? Color.alphaBlend(
                      scheme.primaryContainer.withValues(alpha: 0.24),
                      scheme.surfaceContainerLow,
                    )
                  : null,
              child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(13),
                  border: isSelected
                      ? Border.all(
                          color: scheme.primary.withValues(alpha: 0.55),
                          width: 1.2,
                        )
                      : null,
                ),
                child: Semantics(
                  checked: _selectMode && actionable ? isSelected : null,
                  child: ListTile(
                  leading: PluginGlyphBadge.fromCatalog(entry),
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
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: _selectMode
                      ? (actionable
                            ? _SelectionCheck(selected: isSelected)
                            : Text(
                                'v${cur.version}',
                                style: UIs.text12Grey,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ))
                      : upToDate
                      ? Text(
                          'v${cur.version}',
                          style: UIs.text12Grey,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        )
                      : Btn.text(
                          text: hasUpdate ? libL10n.update : libL10n.install,
                          textStyle: const TextStyle(
                            fontWeight: FontWeight.w600,
                          ),
                          onTap: _busy
                              ? null
                              : () => _installCatalogEntry(context, entry),
                        ),
                  onTap: _selectMode && actionable
                      ? () => _toggleSelected(entry.id)
                      : null,
                  onLongPress: !_selectMode && actionable
                      ? () => _enterSelectMode(entry.id)
                      : null,
                ),
              ),
              ),
            );
            final interactiveCard = GestureDetector(
              onSecondaryTap: actionable
                  ? () => _selectMode
                        ? _toggleSelected(entry.id)
                        : _enterSelectMode(entry.id)
                  : null,
              child: card,
            );
            return _selectMode && !actionable
                ? Opacity(opacity: 0.5, child: interactiveCard)
                : interactiveCard;
          },
        ),
    ];
  }

  Widget _buildPluginCard(
    BuildContext context,
    ffi.PluginInfo plugin,
    PluginCatalogEntry? catalogEntry, {
    bool selected = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final hasPending = plugin.pendingPermissions.isNotEmpty;
    final hasUpdate =
        !plugin.isDev &&
        (!hasPending || plugin.revoked != null) &&
        catalogEntry != null &&
        catalogEntry.updates(plugin.version);
    final warnColor = PluginGlyphBadge.resolveTone(context, 'warn');
    final okColor = PluginGlyphBadge.resolveTone(context, 'ok');
    final isSelected = _selectMode && selected;

    return GestureDetector(
      onSecondaryTap: () => _selectMode
          ? _toggleSelected(plugin.id)
          : _enterSelectMode(plugin.id),
      child: CardX(
        color: isSelected
            ? Color.alphaBlend(
                scheme.primaryContainer.withValues(alpha: 0.24),
                scheme.surfaceContainerLow,
              )
            : null,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(13),
            border: isSelected
                ? Border.all(
                    color: scheme.primary.withValues(alpha: 0.55),
                    width: 1.2,
                  )
                : null,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Semantics(
                checked: _selectMode ? isSelected : null,
                child: ListTile(
                leading: PluginGlyphBadge.fromInfo(plugin),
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
                trailing: _selectMode
                    ? _SelectionCheck(selected: isSelected)
                    : SwitchX(
                        value: plugin.enabled,
                        onChanged:
                            _togglingIds.contains(plugin.id) ||
                                _opBusy ||
                                plugin.revoked != null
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
                onTap: _selectMode
                    ? () => _toggleSelected(plugin.id)
                    : () => PluginRunPage.route.go(
                        context,
                        args: PluginRunArgs(plugin.id),
                      ),
                onLongPress: _selectMode
                    ? null
                    : () => _enterSelectMode(plugin.id),
              ),
              ),
              if (pluginOffReason(plugin) case final reason?)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  color: scheme.errorContainer,
                  child: Row(
                    spacing: 8,
                    children: [
                      Icon(
                        Icons.power_off_outlined,
                        size: 16,
                        color: scheme.onErrorContainer,
                      ),
                      Expanded(
                        child: Text(
                          reason,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onErrorContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (!_selectMode && hasPending && plugin.revoked == null)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: warnColor.withValues(alpha: 0.14),
                  ),
                  child: Row(
                    spacing: 8,
                    children: [
                      Icon(
                        Icons.gpp_maybe_outlined,
                        size: 16,
                        color: warnColor,
                      ),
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
              else if (!_selectMode && hasUpdate)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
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
                      Icon(
                        Icons.system_update_alt,
                        size: 15,
                        color: scheme.primary,
                      ),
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
                      Btn.text(
                        text: libL10n.update,
                        textStyle: TextStyle(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                        onTap: _busy
                            ? null
                            : () => _installCatalogEntry(context, catalogEntry),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

final class _SelectionCheck extends StatelessWidget {
  final bool selected;

  const _SelectionCheck({required this.selected});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: Durations.short2,
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        color: selected ? scheme.primary : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: selected ? scheme.primary : scheme.outlineVariant,
          width: 2,
        ),
      ),
      child: selected
          ? Icon(Icons.check, size: 15, color: scheme.onPrimary)
          : null,
    );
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
