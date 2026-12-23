import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/app_navigator.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';

/// Installs the modal confirmation sheet behind [ProxyCommandTrust.showPrompt].
void installProxyCommandSheet() =>
    ProxyCommandSheet.show = _showProxyCommandSheet;

Future<bool> _showProxyCommandSheet(
  ProxyCommandPromptInfo info,
  BuildContext? context,
) async {
  final ctx = context?.mounted == true ? context : AppNavigator.context;
  if (ctx == null) {
    Loggers.app.warning(
      'ProxyCommand prompt skipped: navigator context unavailable.',
    );
    return false;
  }

  final cancel = info.cancel;
  if (cancel?.isCancelled == true) return false;

  final hostLine = info.endpoint ?? SpiRouteQuery.displayAddrOf(info.spi);
  final showResolved = info.resolvedCommand.trim() != info.command.trim();
  final scheme = Theme.of(ctx).colorScheme;

  void Function()? disposeCancel;
  final result = await ctx.showSheet<bool>(
    title: l10n.proxyCommandApprovalTitle,
    dismissible: false,
    onShown: cancel == null
        ? null
        : (close) => disposeCancel = cancel.listen(close),
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 360),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.proxyCommandApprovalDesc(info.spi.name)),
            const SizedBox(height: 12),
            SelectableText('${libL10n.server}: ${info.spi.name}'),
            if (hostLine.isNotEmpty)
              SelectableText('${libL10n.addr}: $hostLine'),
            const SizedBox(height: 12),
            const Text('ProxyCommand', style: UIs.text13Grey),
            const SizedBox(height: 6),
            _CommandBlock(command: info.command, scheme: scheme),
            if (showResolved) ...[
              const SizedBox(height: 10),
              Text(l10n.proxyCommandExpanded, style: UIs.text13Grey),
              const SizedBox(height: 6),
              _CommandBlock(command: info.resolvedCommand, scheme: scheme),
            ],
          ],
        ),
      ),
    ),
    actions: [
      Btn.cancel(onTap: () => ctx.popSheet(false)),
      Btn.ok(onTap: () => ctx.popSheet(true)),
    ],
  );

  disposeCancel?.call();
  return result ?? false;
}

/// A `(serverOrNodeName, command)` entry shown in import/restore review sheets.
typedef ProxyCommandReviewEntry = ({String name, String command});

/// Displays every imported `ProxyCommand` verbatim and lets the user decide
/// whether to cancel (`null`), import without `ProxyCommand` (`false`, default),
/// or explicitly opt in to including `ProxyCommand` entries (`true`).
Future<bool?> showProxyCommandImportReviewSheet(
  BuildContext context,
  List<ProxyCommandReviewEntry> entries,
) async {
  if (entries.isEmpty) return false;
  var includeCommands = false;
  return context.showSheet<bool>(
    title: l10n.proxyCommandImportTitle,
    dismissible: false,
    child: StatefulBuilder(
      builder: (sheetCtx, setState) {
        return ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 400),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l10n.proxyCommandImportDesc),
                const SizedBox(height: 12),
                ProxyCommandListView(entries: entries),
                const SizedBox(height: 8),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: includeCommands,
                  onChanged: (v) => setState(() => includeCommands = v == true),
                  title: Text(l10n.proxyCommandImportInclude),
                ),
              ],
            ),
          ),
        );
      },
    ),
    actions: [
      Btn.cancel(onTap: () => context.popSheet<bool>(null)),
      Btn.ok(onTap: () => context.popSheet<bool>(includeCommands)),
    ],
  );
}

/// Renders a list of `(name, command)` pairs with full untruncated monospace
/// command blocks.
final class ProxyCommandListView extends StatelessWidget {
  const ProxyCommandListView({super.key, required this.entries});

  final List<ProxyCommandReviewEntry> entries;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (index, entry) in entries.indexed) ...[
          if (index > 0) const SizedBox(height: 10),
          Text(
            entry.name,
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
          ),
          const SizedBox(height: 4),
          _CommandBlock(command: entry.command, scheme: scheme),
        ],
      ],
    );
  }
}

/// [command] with what it would otherwise hide spelled out: the characters
/// that are not drawn or that reorder the rest, and a run of blanks long enough
/// to push the end of the command out of sight. What is approved here comes
/// from a backup, a synced device or a config file, and runs as it is, not as
/// it looks.
@visibleForTesting
String revealCommand(String command) => command
    .replaceAllMapped(
      _hiddenChars,
      (m) {
        final runes = m[0]!.runes;
        final code = runes.first.toRadixString(16).toUpperCase().padLeft(4, '0');
        final times = runes.length > 1 ? '\u00D7${runes.length}' : '';
        return '\u27E8U+$code$times\u27E9';
      },
    )
    .replaceAllMapped(
      _longBlank,
      // The line break stays: it ends a comment, and starts another command.
      (m) => '${m[0]!.contains('\n') ? '\n' : ' '}'
          '\u27E8\u2423\u00D7${m[0]!.length}\u27E9 ',
    );

/// Control and format characters, those Unicode says may be drawn as nothing,
/// and the braille blank, a run of one as one match; bar the tab and newline, which show as blanks.
final _hiddenChars = RegExp(
  r'(?![\t\n])([\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}\u2800])\1*',
  unicode: true,
);
final _longBlank = RegExp(r'\s{8,}');

final class _CommandBlock extends StatelessWidget {
  const _CommandBlock({required this.command, required this.scheme});

  final String command;
  final ColorScheme scheme;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Hairline.color(context)),
      ),
      child: SelectableText(
        revealCommand(command),
        style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
      ),
    );
  }
}
