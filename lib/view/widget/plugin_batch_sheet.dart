import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_batch.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

/// Runs [batch] and shows how each server does, until it is closed. [batch] is
/// disposed of then.
Future<void> showPluginBatchSheet(
  BuildContext context, {
  required String title,
  required PluginBatch batch,
}) {
  unawaited(batch.run());
  return showResizableSheet<void>(
    context,
    // Closing it would lose what the servers still have to answer.
    isDismissible: false,
    builder: (_) => DisposeWith(
      notifiers: [batch],
      child: ListenableBuilder(
        listenable: batch,
        builder: (context, _) => _build(context, title, batch),
      ),
    ),
  );
}

Widget _build(BuildContext context, String title, PluginBatch batch) {
  final failed = batch.count(PluginBatchStatus.failed);
  final cancelled = batch.count(PluginBatchStatus.cancelled);
  return SheetScaffold.rows(
    title: Text(title),
    header: Align(
      alignment: AlignmentDirectional.centerStart,
      child: Text(
        [
          l10n.pluginBatchDone(
            '${batch.count(PluginBatchStatus.done)}',
            '${batch.entries.length}',
          ),
          if (failed > 0) l10n.pluginBatchFailed('$failed'),
        ].join(' · '),
        style: UIs.text12Grey,
      ),
    ),
    rows: [for (final entry in batch.entries) _EntryTile(entry)],
    actions: batch.isRunning
        ? [Btn.cancel(onTap: batch.cancel)]
        : [
            Btn.text(
              text: libL10n.copy,
              onTap: () {
                Pfs.copy(batchReport(batch));
                Toast.success(libL10n.success);
              },
            ),
            if (failed + cancelled > 0)
              Btn.text(
                text: l10n.snippetBatchRetryFailed,
                onTap: () => unawaited(batch.retry()),
              ),
            Btn.ok(),
          ],
  );
}

class _EntryTile extends StatelessWidget {
  const _EntryTile(this.entry);

  final PluginBatchEntry entry;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      leading: SizedBox.square(
        dimension: 22,
        child: switch (entry.status) {
          PluginBatchStatus.waiting => Icon(
            Icons.schedule,
            size: 22,
            color: scheme.outline,
          ),
          PluginBatchStatus.running => const LoadingRing(size: 22, padding: 0),
          PluginBatchStatus.done => Icon(
            Icons.check_circle,
            size: 22,
            color: scheme.primary,
          ),
          PluginBatchStatus.failed => Icon(
            Icons.error,
            size: 22,
            color: scheme.error,
          ),
          PluginBatchStatus.cancelled => Icon(
            Icons.block,
            size: 22,
            color: scheme.outline,
          ),
        },
      ),
      title: Text(entry.spi.name),
      subtitle: switch (_text(entry)) {
        '' => null,
        final text => SelectableText(text, style: UIs.text12Grey),
      },
    );
  }
}

/// What there is to say of [entry]: its answer, its error, or that it waits.
String _text(PluginBatchEntry entry) => switch (entry.status) {
  PluginBatchStatus.waiting => l10n.snippetBatchQueued,
  PluginBatchStatus.running => '',
  PluginBatchStatus.done => entry.said ?? '',
  PluginBatchStatus.failed => switch (entry.error) {
    final ffi.PluginBridgeError e => formatPluginBridgeError(e),
    final e => '$e',
  },
  PluginBatchStatus.cancelled => l10n.snippetBatchSkipped,
};

/// Every server's result as text, one after the other.
String batchReport(PluginBatch batch) => [
  for (final entry in batch.entries)
    switch (_text(entry)) {
      '' => '${entry.spi.name}: ${libL10n.success}',
      final text when text.contains('\n') => '${entry.spi.name}:\n$text',
      final text => '${entry.spi.name}: $text',
    },
].join('\n');
