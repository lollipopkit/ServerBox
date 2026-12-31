part of 'run.dart';

extension _PluginRunActions on _PluginRunPageState {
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
        guards: plugin.guards,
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
              expectedGeneration: plugin.generation,
              expectedWasmDigest: plugin.wasmDigest,
              expectedGuards: plugin.guards,
            );
        // Updated approvedPermissions changes `_renderKeyFor`, so build() triggers
        // a single fresh `_renderUi` without duplicate concurrent invocations.
      } catch (e, s) {
        showPluginErrorToast(e, s, 'approvePermissions');
      }
    } finally {
      _openingPermissionSheet = false;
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
    } on PluginWebPreviewSupersededException {
      // Superseded by a newer preview or page teardown; ignore silently.
    } catch (e, s) {
      unawaited(preview.stop(owner: this));
      if (mounted) showPluginErrorToast(e, s, 'openWebUi');
    } finally {
      _openingWebUi = false;
    }
  }

  Future<void> _pickServer(ffi.PluginInfo plugin) async {
    final pick = await pickServerOr<String>(
      context,
      title: libL10n.server,
      where: (_, spi) =>
          _offersLocalDevice || !SpiRouteQuery.isLocalServer(spi),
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
    _setState(() {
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

  Future<void> _rollback(String id, {String? expectedVersion}) async {
    if (_rollingBack) return;
    _setState(() => _rollingBack = true);
    try {
      final info = await ref
          .read(pluginsProvider.notifier)
          .rollback(id, expectedVersion: expectedVersion);
      if (mounted) Toast.success('v${info.version}');
    } catch (e, s) {
      showPluginErrorToast(e, s, 'rollback');
    } finally {
      if (mounted) _setState(() => _rollingBack = false);
    }
  }

  Widget? _depsActionTrailing(ffi.PluginInfo plugin) {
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
  }

  String _serverScopeTrailing(String pluginId) {
    final allowed = ref.read(pluginServiceProvider).allowedServersFor(pluginId);
    return allowed == null ? l10n.pluginAllServers : '${allowed.length}';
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
        if (plugin.hasSettings)
          ListTile(
            leading: const Icon(Icons.tune),
            title: Text(libL10n.setting),
            onTap: () => sheetCtx.popSheet('settings'),
          ),
        if (plugin.hasDependencies)
          ListTile(
            leading: const Icon(Icons.inventory_2_outlined),
            title: Text(l10n.pluginDeps),
            trailing: _depsActionTrailing(plugin),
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
        if (plugin.pendingPermissions.isEmpty &&
            plugin.revoked == null &&
            plugin.tripped == null &&
            plugin.commands.any((c) => c.tool != null))
          ListTile(
            leading: const Icon(Icons.smart_toy_outlined),
            title: Text(l10n.pluginAgentCommands),
            trailing: Text(
              '${ref.read(pluginServiceProvider).agentCommandsFor(plugin.id).where((id) => plugin.commands.any((c) => c.tool != null && c.id == id)).length}',
              style: UIs.text12Grey,
            ),
            onTap: () => sheetCtx.popSheet('agent'),
          ),
        ListTile(
          leading: const Icon(Icons.dns_outlined),
          title: Text(l10n.pluginServerScope),
          trailing: Text(
            _serverScopeTrailing(plugin.id),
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
    final pluginsData = ref.read(pluginsProvider).asData?.value;
    final latest = pluginsData != null ? pluginsData.byId(plugin.id) : plugin;
    if (latest == null) return;
    final latestJobMethods = latest.methods
        .where((m) => m.kind == ffi.PluginExportKind.job)
        .toList();
    switch (action) {
      case 'server':
        await _pickServer(latest);
      case 'settings':
        await showPluginSettingsSheet(context, ref, plugin: latest);
      case 'deps':
        await _openDepsSheet(latest);
      case 'perms':
        await _approvePendingPermissions(latest);
      case 'agent':
        await showPluginAgentSheet(context, plugin: latest);
      case 'scope':
        await showPluginServerScopeSheet(
          context,
          plugin: latest,
          service: ref.read(pluginServiceProvider),
          choices: _targetChoices(ref.read(serversProvider)),
        );
        if (mounted && latest.hasNativeUi) {
          await _renderUi(latest);
        }
      case 'diag':
        await showPluginDiagnosticsSheet(
          context,
          plugin: latest,
          service: ref.read(pluginServiceProvider),
        );
      case 'reload':
        try {
          final next = await ref
              .read(pluginsProvider.notifier)
              .reloadPlugin(latest.id);
          if (mounted) {
            Toast.success('gen ${next.generation}');
            // Bumped generation updates `_renderKeyFor`, triggering a single reload in build().
          }
        } catch (e, s) {
          showPluginErrorToast(e, s, 'reload');
        }
      case 'rollback':
        await _rollback(latest.id, expectedVersion: plugin.previousVersion);
      case 'api':
        await _showApiConsoleSheet(latest);
      case 'jobs':
        await _showJobsSheet(latest, latestJobMethods);
      case 'web':
        await _openWebUi(latest);
      case 'delete':
        final ok = await context.showSheet<bool>(
          title: libL10n.delete,
          child: Text('${latest.title} (${latest.id})'),
          actions: Btnx.cancelRedOk,
        );
        if (ok == true && mounted) {
          try {
            await ref.read(pluginsProvider.notifier).remove(latest.id);
            if (mounted && widget.actionsSink == null) {
              unawaited(Navigator.of(context).maybePop());
            }
          } catch (e, s) {
            showPluginErrorToast(e, s, 'remove');
          }
        }
    }
  }
}
