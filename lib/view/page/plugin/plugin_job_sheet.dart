import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/plugin/plugin_log_view.dart';
import 'package:server_box/view/widget/progress_line.dart';

/// Launches a plugin's streaming `jobs.<method>` inside a native bottom sheet
/// with live monospace log output and cooperative cancellation.
Future<void> showPluginJobSheet(
  BuildContext context, {
  required String pluginId,
  required String method,
  Map<String, Object?> args = const {},
  String? title,
  String? serverId,
  PluginSudoPrompt? sudoPrompt,
}) async {
  if (!context.mounted) return;
  await context.showSheet<void>(
    title: title ?? method,
    child: _PluginJobSheetBody(
      pluginId: pluginId,
      method: method,
      args: args,
      serverId: serverId,
      sudoPrompt: sudoPrompt,
    ),
  );
}

enum _JobStatus { running, succeeded, failed, cancelled }

class _PluginJobSheetBody extends ConsumerStatefulWidget {
  final String pluginId;
  final String method;
  final Map<String, Object?> args;
  final String? serverId;
  final PluginSudoPrompt? sudoPrompt;

  const _PluginJobSheetBody({
    required this.pluginId,
    required this.method,
    required this.args,
    this.serverId,
    this.sudoPrompt,
  });

  @override
  ConsumerState<_PluginJobSheetBody> createState() =>
      _PluginJobSheetBodyState();
}

class _PluginJobSheetBodyState extends ConsumerState<_PluginJobSheetBody> {
  final PluginLogBufferController _logBuffer = PluginLogBufferController();
  PluginCancelHandle? _cancel;
  _JobStatus _status = _JobStatus.running;
  String? _resultText;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _cancel?.dispose();
    _cancel = null;
    _logBuffer.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    final svc = ref.read(pluginServiceProvider);
    final container = ProviderScope.containerOf(context, listen: false);
    final session = svc.startJob(
      container: container,
      pluginId: widget.pluginId,
      method: widget.method,
      args: widget.args,
      serverId: widget.serverId,
      sudoPrompt: widget.sudoPrompt,
      onLine: _logBuffer.appendLine,
    );
    _cancel = session.cancel;
    try {
      final raw = await session.result;
      if (!mounted) return;
      _logBuffer.flushNow();
      setState(() {
        _status = _JobStatus.succeeded;
        _resultText = (raw.isEmpty || raw == 'null') ? null : raw;
      });
    } on ffi.PluginBridgeError catch (e) {
      if (!mounted) return;
      _logBuffer.flushNow();
      setState(() {
        _status = e is ffi.PluginBridgeError_Cancelled
            ? _JobStatus.cancelled
            : _JobStatus.failed;
        _errorText = formatPluginBridgeError(e);
      });
    } catch (e) {
      if (!mounted) return;
      _logBuffer.flushNow();
      setState(() {
        _status = _JobStatus.failed;
        _errorText = e.toString();
      });
    } finally {
      _cancel?.dispose();
      _cancel = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final running = _status == _JobStatus.running;

    final exitCode = _resultText != null ? int.tryParse(_resultText!) : null;
    final showRawResult =
        _resultText != null && _logBuffer.isNotEmpty && exitCode == null;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 460),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          if (running) const ProgressLine(height: 2),
          Flexible(
            child: PluginStreamingLogView(
              controller: _logBuffer,
              running: running,
              emptyText: _errorText ?? _resultText ?? '—',
            ),
          ),
          if (_errorText case final err?)
            Text(
              err,
              style: TextStyle(fontSize: 12, color: scheme.error),
            ),
          if (showRawResult)
            SelectableText(
              _resultText!,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: scheme.primary,
              ),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8,
            children: [
              if (exitCode != null) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: (exitCode == 0 ? Colors.green : scheme.error)
                        .withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    l10n.pluginExitCode(exitCode),
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: exitCode == 0 ? Colors.green : scheme.error,
                    ),
                  ),
                ),
                const Spacer(),
              ],
              if (running)
                Btn.text(
                  text: libL10n.cancel,
                  onTap: () => _cancel?.cancel(),
                )
              else
                Btn.ok(onTap: () => context.popSheet()),
            ],
          ),
        ],
      ),
    );
  }
}
