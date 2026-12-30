part of 'run.dart';

extension _PluginRunApi on _PluginRunPageState {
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
    _setState(() {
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
      _setState(() => _lastCallOutput = _prettyJson(raw));
    } on ffi.PluginBridgeError catch (e) {
      if (!mounted ||
          apiSeq != _apiRequestSeq ||
          _pluginId != targetPluginId ||
          _serverId != targetServerId) {
        return;
      }
      _setState(() => _lastCallError = formatPluginBridgeError(e));
    } catch (e) {
      if (!mounted ||
          apiSeq != _apiRequestSeq ||
          _pluginId != targetPluginId ||
          _serverId != targetServerId) {
        return;
      }
      _setState(() => _lastCallError = e.toString());
    } finally {
      if (mounted && apiSeq == _callingApiSeq) {
        _callingApiSeq = null;
        _setState(() => _calling = false);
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
}
