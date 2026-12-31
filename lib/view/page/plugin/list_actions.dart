part of 'list.dart';

extension _PluginsPageActions on _PluginsPageState {
  void _reportBatchResult(
    String verb,
    int succeeded,
    int total,
    Object? firstError,
  ) {
    if (firstError != null) {
      final msg = formatPluginError(firstError);
      Toast.error(succeeded > 0 ? '$verb ($succeeded/$total) · $msg' : msg);
    } else if (succeeded > 0) {
      Toast.success('$verb ($succeeded)');
    }
  }

  Future<void> _togglePluginEnabled(ffi.PluginInfo plugin, bool enabled) async {
    if (!_togglingIds.add(plugin.id)) return;
    _setState(() {});
    try {
      await ref
          .read(pluginsProvider.notifier)
          .setEnabled(plugin.id, enabled: enabled);
    } catch (e, s) {
      showPluginErrorToast(e, s, 'setEnabled');
    } finally {
      _togglingIds.remove(plugin.id);
      if (mounted) _setState(() {});
    }
  }

  Future<void> _batchSetEnabled(
    List<ffi.PluginInfo> targets, {
    required bool enabled,
  }) async {
    if (_busy || targets.isEmpty) return;
    final toChange = [for (final p in targets) if (p.enabled != enabled) p];
    if (toChange.isEmpty) return;
    _setState(() => _batchBusy = true);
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
        _setState(() {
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
                title: Text(
                  p.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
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

    _setState(() => _batchBusy = true);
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
        _setState(() {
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
              Text(l10n.pluginPermissions, style: UIs.text12Grey),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final perm in declaredPerms)
                    Builder(
                      builder: (ctx) {
                        final isHighRisk = PluginPermissions.isHighRisk(perm);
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

    _setState(() => _batchBusy = true);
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
          final liveExisting = await notifier.livePluginById(entry.id);
          if (!mounted) break;
          final coveredByExisting =
              liveExisting != null &&
              PluginCatalog.canAutoUpdatePreview(liveExisting, preview);
          final coveredByBatchReview =
              entry.isOfficial &&
              preview.signer != null &&
              PluginCatalog.trustedFirstPartyKeys.contains(preview.signer) &&
              preview.version == entry.version &&
              entry.permissions.toSet().containsAll(preview.permissions) &&
              !PluginPermissions.hasHighRisk(preview.permissions) &&
              preview.execAllow.isEmpty &&
              preview.httpAllow.isEmpty &&
              preview.guards == null &&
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
              guards: preview.guards,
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
            reviewedGuards: coveredByExisting ? null : preview.guards,
            expectedState: coveredByExisting
                ? ffi.PluginExpectedInstall(
                    generation: liveExisting.generation,
                    version: liveExisting.version,
                    wasmDigest: liveExisting.wasmDigest,
                  )
                : null,
          );
          installedCount++;
        } catch (e) {
          failed.add(entry.id);
          firstError ??= e;
        }
      }
    } finally {
      if (mounted) {
        _setState(() {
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
      guards: preview.guards,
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
      reviewedGuards: preview.guards,
    );
    if (!context.mounted) return;
    Toast.success('${info.title} v${info.version}');
    if (mounted && _tab != _PluginsTab.installed) {
      _setState(() => _tab = _PluginsTab.installed);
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
    _setState(() => _installing = true);
    try {
      final file = File(path);
      if (await file.length() > PluginService.maxPackageBytes) {
        throw const ffi.PluginBridgeError.packageTooLarge();
      }
      final bytes = await file.readAsBytes();
      if (!context.mounted) return;
      await _installFsbaBytes(context, bytes);
    } catch (e, s) {
      showPluginErrorToast(e, s, 'installFsba');
    } finally {
      if (mounted) _setState(() => _installing = false);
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
    _setState(() => _installing = true);
    try {
      final svc = ref.read(pluginServiceProvider);
      final bytes = await svc.downloadFsba(url);
      if (!context.mounted) return;
      await _installFsbaBytes(context, bytes);
    } catch (e, s) {
      showPluginErrorToast(e, s, 'installFromUrl');
    } finally {
      if (mounted) _setState(() => _installing = false);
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
    _setState(() => _installing = true);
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
        guards: preview.guards,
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
        reviewedGuards: preview.guards,
      );
      if (!context.mounted) return;
      Toast.success('${info.title} (dev)');
    } catch (e, s) {
      showPluginErrorToast(e, s, 'mountDevDir');
    } finally {
      if (mounted) _setState(() => _installing = false);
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
    _setState(() => _installing = true);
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
    } catch (e, s) {
      showPluginErrorToast(e, s, 'installFromCatalog');
    } finally {
      if (mounted) _setState(() => _installing = false);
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
        guards: plugin.guards,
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
              expectedGeneration: plugin.generation,
              expectedWasmDigest: plugin.wasmDigest,
              expectedGuards: plugin.guards,
            );
      } catch (e, s) {
        showPluginErrorToast(e, s, 'approvePermissions');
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
        _switchTab(
          context,
          _PluginsTab.catalog,
          ref.read(pluginCatalogProvider),
        );
      case 'file':
        await _installFsba(context);
      case 'url':
        await _installFromUrl(context);
      case 'dir':
        await _mountDevDir(context);
    }
  }
}
