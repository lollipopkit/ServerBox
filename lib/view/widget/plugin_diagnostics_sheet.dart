import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/widget/surface_widgets.dart';

/// Opens a sheet restricting which servers [plugin] may target on this device.
Future<void> showPluginServerScopeSheet(
  BuildContext context, {
  required ffi.PluginInfo plugin,
  required PluginService service,
  required List<(String id, String label)> choices,
}) async {
  final initial = service.allowedServersFor(plugin.id);
  final choiceIds = {for (final (id, _) in choices) id};
  var allowAll = initial == null;
  final selected = <String>{
    if (initial != null)
      for (final id in initial)
        if (choiceIds.contains(id)) id,
  };

  void setAllowAll(StateSetter setModalState, bool value) => setModalState(() {
    allowAll = value;
    if (value) selected.clear();
  });

  final saved = await showRowsSheet<bool>(
    context,
    title: l10n.pluginServerScope,
    rows: (_) => [
      StatefulBuilder(
        builder: (ctx, setModalState) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MergeSemantics(
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.pluginAllServers),
                trailing: ExcludeFocus(
                  child: SwitchX(
                    value: allowAll,
                    onChanged: (v) => setAllowAll(setModalState, v),
                  ),
                ),
                onTap: () => setAllowAll(setModalState, !allowAll),
              ),
            ),
            if (!allowAll) ...[
              const Divider(height: 12),
              if (choices.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Center(
                    child: Text(libL10n.empty, style: UIs.text12Grey),
                  ),
                ),
              for (final (id, label) in choices)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: selected.contains(id),
                  title: Text(label),
                  subtitle: Text(
                    id,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                  ),
                  onChanged: (checked) => setModalState(() {
                    if (checked == true) {
                      selected.add(id);
                    } else {
                      selected.remove(id);
                    }
                  }),
                ),
            ],
          ],
        ),
      ),
    ],
    actions: (sheetCtx) => [
      Btn.cancel(),
      Btn.elevated(
        text: libL10n.ok,
        onTap: () => sheetCtx.popSheet(true),
      ),
    ],
  );
  if (saved == true) {
    service.setAllowedServers(plugin.id, allowAll ? null : selected);
  }
}

/// Opens a read-only snapshot sheet showing per-plugin invocation diagnostics
/// and redacted command execution audit entries (zero background polling).
Future<void> showPluginDiagnosticsSheet(
  BuildContext context, {
  required ffi.PluginInfo plugin,
  required PluginService service,
}) async {
  final usage = await service.usageOf(plugin.id);
  if (!context.mounted) return;
  await showRowsSheet<void>(
    context,
    title: l10n.pluginDiagnostics,
    rows: (ctx) {
      final calls = service.diagnostics.callsFor(plugin.id);
      final execs = service.diagnostics.execAuditFor(plugin.id);
      final avgMs = calls.isEmpty
          ? 0
          : (calls.fold<int>(0, (s, c) => s + c.durationMs) / calls.length)
                .round();
      final errCount = calls.where((c) => c.errorKind != null).length;
      final hostTotal = calls.fold<int>(0, (s, c) => s + c.totalHostCalls);

      return [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _MetricChip(label: l10n.pluginDiagCalls, value: '${calls.length}'),
            _MetricChip(label: l10n.pluginDiagAvg, value: '${avgMs}ms'),
            _MetricChip(label: l10n.pluginDiagErrors, value: '$errCount'),
            _MetricChip(label: l10n.pluginDiagHostCalls, value: '$hostTotal'),
          ],
        ),
        const SizedBox(height: 12),
        if (usage != null) ...[
          PluginUsageView(usage: usage),
          const SizedBox(height: 12),
        ],
        if (calls.isNotEmpty) ...[
          for (final c in calls.take(20))
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: CardX(
                radius: kSurfaceCardRadius,
                child: ListTile(
                  dense: true,
                  title: Text(
                    c.entryPoint,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                  ),
                  subtitle: Text(
                    [
                      if (c.serverId != null) c.serverId!,
                      if (c.hostCalls.isNotEmpty)
                        c.hostCalls.entries
                            .map((e) => '${e.key}:${e.value}')
                            .join(' '),
                      if (c.errorKind != null) c.errorKind!,
                    ].join(' · '),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: UIs.text12Grey,
                  ),
                  trailing: Text(
                    '${c.durationMs}ms',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      color: c.errorKind != null
                          ? Theme.of(ctx).colorScheme.error
                          : null,
                    ),
                  ),
                ),
              ),
            ),
        ],
        if (execs.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            l10n.pluginExecAudit,
            style: Theme.of(ctx).textTheme.labelMedium,
          ),
          const SizedBox(height: 6),
          for (final e in execs.take(30))
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: CardX(
                radius: kSurfaceCardRadius,
                child: ListTile(
                  dense: true,
                  title: Text(
                    e.command,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                    ),
                  ),
                  subtitle: Text(
                    [
                      e.kind,
                      e.serverId,
                      if (e.exitCode != null) l10n.pluginDiagExitCode(e.exitCode!),
                      if (e.errorKind != null) e.errorKind!,
                    ].join(' · '),
                    style: UIs.text12Grey,
                  ),
                  trailing: Text(
                    '${e.durationMs}ms',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                    ),
                  ),
                ),
              ),
            ),
        ],
        if (usage == null && calls.isEmpty && execs.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Center(
              child: Text(libL10n.empty, style: UIs.text12Grey),
            ),
          ),
      ];
    },
    actions: (sheetCtx) => [
      Btn.text(
        text: libL10n.clear,
        onTap: () {
          service.diagnostics.clearFor(plugin.id);
          sheetCtx.popSheet();
        },
      ),
      Btn.cancel(),
    ],
  );
}

/// What a plugin used since it was loaded: in all, by what called it, and the
/// probes the app runs for it.
class PluginUsageView extends StatelessWidget {
  const PluginUsageView({super.key, required this.usage});

  final ffi.PluginUsage usage;

  static String _time(int us) => us < 1000000
      ? '${(us / 1000).toStringAsFixed(us < 10000 ? 1 : 0)}ms'
      : '${(us / 1000000).toStringAsFixed(1)}s';

  @override
  Widget build(BuildContext context) {
    final entries = [...usage.entries]
      ..sort((a, b) => b.cpuUs.compareTo(a.cpuUs));
    final cpu = entries.fold(0, (sum, e) => sum + e.cpuUs);
    const mono = TextStyle(fontFamily: 'monospace', fontSize: 12);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l10n.pluginUsage, style: Theme.of(context).textTheme.labelMedium),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _MetricChip(label: l10n.pluginUsageCpu, value: _time(cpu)),
            _MetricChip(
              label: l10n.pluginUsageMemory,
              value: usage.peakMemory.bytes2Str,
            ),
          ],
        ),
        const SizedBox(height: 6),
        CardX(
          radius: kSurfaceCardRadius,
          child: Column(
            children: [
              for (final e in entries)
                ListTile(
                  dense: true,
                  title: Text(e.kind.name, style: mono),
                  subtitle: Text(
                    [
                      '${l10n.pluginDiagCalls}: ${e.calls}',
                      if (e.unanswered > 0)
                        '${l10n.pluginDiagErrors}: ${e.unanswered}',
                      l10n.pluginUsageLongest(_time(e.maxCpuUs)),
                    ].join(' · '),
                    style: UIs.text12Grey,
                  ),
                  trailing: Text(_time(e.cpuUs), style: mono),
                ),
              for (final p in usage.probes)
                ListTile(
                  dense: true,
                  title: Text(p.id, style: mono),
                  subtitle: Text(
                    l10n.pluginUsageEvery(
                      '${p.backgroundSecs}s',
                      '${p.focusedSecs}s',
                    ),
                    style: UIs.text12Grey,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _MetricChip extends StatelessWidget {
  final String label;
  final String value;

  const _MetricChip({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        '$label: $value',
        style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
      ),
    );
  }
}
