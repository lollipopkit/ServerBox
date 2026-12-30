part of 'run.dart';

extension _PluginRunDeps on _PluginRunPageState {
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
      _setState(() {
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
              );
        } catch (e, s) {
          if (mounted) showPluginErrorToast(e, s, 'checkDependencies');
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
          _setState(() {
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
}
