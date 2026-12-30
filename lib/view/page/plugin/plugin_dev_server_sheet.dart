import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_dev_server.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/view/page/plugin/error.dart';

/// Opens the local plugin hot-reload dev server control sheet.
Future<void> showPluginDevServerSheet(BuildContext context) async {
  // Capture ProviderContainer rather than WidgetRef so incoming HTTP
  // reloads keep working after PluginsPage or this sheet closes.
  final container = ProviderScope.containerOf(context, listen: false);
  final server = container.read(pluginDevServerProvider);

  await context.showSheet<void>(
    title: l10n.pluginReload,
    child: _PluginDevServerSheetBody(container: container, server: server),
    actions: Btnx.oks,
  );
}

final class _PluginDevServerSheetBody extends StatefulWidget {
  final ProviderContainer container;
  final PluginDevServer server;

  const _PluginDevServerSheetBody({
    required this.container,
    required this.server,
  });

  @override
  State<_PluginDevServerSheetBody> createState() =>
      _PluginDevServerSheetBodyState();
}

class _PluginDevServerSheetBodyState extends State<_PluginDevServerSheetBody> {
  bool _toggling = false;
  late bool _allowLan;
  String? _selectedHost;

  @override
  void initState() {
    super.initState();
    _allowLan = widget.server.endpoints.any((e) => e.label == 'LAN');
  }

  Future<void> _startServer(bool lan) {
    final svc = widget.container.read(pluginServiceProvider);
    return widget.server.start(
      allowNetwork: true,
      allowLan: lan,
      logStream: svc.devLogs.map((e) => e.toJson()),
      onReload: (bytes) => widget.container
          .read(pluginsProvider.notifier)
          .installFsba(bytes, approvePermissions: false),
    );
  }

  Future<void> _toggleRunning(bool enable) async {
    setState(() => _toggling = true);
    try {
      if (enable) {
        await _startServer(_allowLan);
      } else {
        await widget.server.stop();
      }
    } catch (e, s) {
      showPluginErrorToast(e, s, 'devServerToggle');
    } finally {
      if (mounted) setState(() => _toggling = false);
    }
  }

  Future<void> _toggleLan(bool next, {required bool running}) async {
    final prevAllowLan = _allowLan;
    _allowLan = next;
    if (!running) {
      setState(() {});
      return;
    }
    setState(() => _toggling = true);
    try {
      await _startServer(_allowLan);
    } catch (e, s) {
      _allowLan = prevAllowLan;
      showPluginErrorToast(e, s, 'devServerLanToggle');
    } finally {
      if (mounted) setState(() => _toggling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final server = widget.server;
    return server.runningListenable.listenVal((running) {
      final endpoints = server.endpoints;
      if (endpoints.isNotEmpty &&
          !endpoints.any((e) => e.host == _selectedHost)) {
        _selectedHost = endpoints.first.host;
      }
      final activeHost = _selectedHost ?? server.bindHost;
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
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
              trailing: SwitchX(
                value: running,
                onChanged: _toggling ? null : _toggleRunning,
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.lan),
              trailing: SwitchX(
                value: _allowLan,
                onChanged: _toggling
                    ? null
                    : (next) => _toggleLan(next, running: running),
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
                  onSelected: (next) => setState(() => _selectedHost = next),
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
                      setState(() => _selectedHost = next.first);
                    }
                  },
                ),
            if (cliCmd != null) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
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
                    color: Theme.of(context).colorScheme.surfaceContainerLowest,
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
    });
  }
}
