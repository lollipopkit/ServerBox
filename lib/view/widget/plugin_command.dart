import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_batch.dart';
import 'package:server_box/core/plugin/plugin_service.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/plugin/run.dart';
import 'package:server_box/view/widget/plugin_batch_sheet.dart';
import 'package:server_box/view/widget/plugin_picker_sheet.dart';
import 'package:server_box/view/widget/plugin_settings_sheet.dart';
import 'package:server_box/view/widget/plugin_ui.dart';
import 'package:server_box/view/widget/server_picker.dart';

IconData pluginCommandIcon(OfferedCommand offered) =>
    resolvePluginUiIcon(offered.command.icon ?? offered.plugin.glyph);

/// The commands of [context] that may run on server [serverId], each asking and
/// answering for itself: for the menu of what [target] is.
List<ContextMenuAction> pluginCommandActions(
  BuildContext context, {
  required String serverId,
  required ffi.PluginCommandTarget target,
}) => [
  for (final offered in pluginCommandsOn(context, serverId, target.context))
    ContextMenuAction(
      icon: pluginCommandIcon(offered),
      text: offered.command.title,
      note: offered.plugin.title,
      destructive: offered.command.destructive,
      onTap: () => unawaited(
        runPluginCommand(context, offered, serverId: serverId, target: target),
      ),
    ),
];

/// The commands of [kind] whose plugins are allowed on server [serverId].
List<OfferedCommand> pluginCommandsOn(
  BuildContext context,
  String serverId,
  ffi.PluginCommandContext kind,
) {
  final container = ProviderScope.containerOf(context, listen: false);
  final service = container.read(pluginServiceProvider);
  return [
    for (final offered
        in container.read(pluginsProvider).asData?.value.commandsIn({kind}) ??
            const <OfferedCommand>[])
      if (service.isServerAllowed(offered.plugin.id, serverId)) offered,
  ];
}

extension PluginCommandTargetX on ffi.PluginCommandTarget {
  ffi.PluginCommandContext get context => switch (this) {
    ffi.PluginCommandTarget_Global() => ffi.PluginCommandContext.global,
    ffi.PluginCommandTarget_Server() => ffi.PluginCommandContext.server,
    ffi.PluginCommandTarget_File() => ffi.PluginCommandContext.file,
    ffi.PluginCommandTarget_Container() => ffi.PluginCommandContext.container,
    ffi.PluginCommandTarget_Process() => ffi.PluginCommandContext.process,
  };
}

/// Every command that needs nothing to be run on but a server, and every plugin
/// with a page, to pick one of.
Future<void> showPluginPalette(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final state = await container.read(pluginsProvider.future);
  if (!context.mounted) return;
  final picked = await showPluginPickerSheet(
    context,
    plugins: state.runnableUi.items,
    commands: state.commandsIn(const {
      ffi.PluginCommandContext.global,
      ffi.PluginCommandContext.server,
    }),
  );
  if (picked == null || !context.mounted) return;
  switch (picked) {
    case PickedPlugin(:final plugin):
      await PluginRunPage.route.go(context, args: PluginRunArgs(plugin.id));
    case PickedCommand(:final offered):
      await runPluginCommandAnywhere(context, offered);
  }
}

/// [runPluginCommand] with nothing chosen yet: on the App itself where the
/// command is for that, else on the servers that are asked for.
Future<void> runPluginCommandAnywhere(
  BuildContext context,
  OfferedCommand offered,
) async {
  if (offered.command.contexts.contains(ffi.PluginCommandContext.global)) {
    return runPluginCommand(
      context,
      offered,
      target: const ffi.PluginCommandTarget.global(),
    );
  }
  final container = ProviderScope.containerOf(context, listen: false);
  final service = container.read(pluginServiceProvider);
  bool allowed(Spi spi) => service.isServerAllowed(offered.plugin.id, spi.id);
  final servers = container.read(serversProvider).servers.values.where(allowed);
  final chosen = servers.length == 1
      ? servers.toList()
      : await pickServers(
          context,
          title: offered.command.title,
          where: (_, spi) => allowed(spi),
        );
  if (chosen == null || chosen.isEmpty || !context.mounted) return;
  if (chosen.length > 1) {
    return runPluginCommandOnServers(context, offered, chosen);
  }
  await runPluginCommand(
    context,
    offered,
    serverId: chosen.single.id,
    target: const ffi.PluginCommandTarget.server(),
  );
}

/// Asks what [offered] needs to know once, and runs it on each of [servers].
Future<void> runPluginCommandOnServers(
  BuildContext context,
  OfferedCommand offered,
  List<Spi> servers,
) async {
  final (:plugin, :command) = offered;
  final container = ProviderScope.containerOf(context, listen: false);
  final service = container.read(pluginServiceProvider);
  recordPluginUsage(plugin.id);
  Map<String, Object?>? args;
  final asked = await _ask(
    context,
    offered,
    note: [
      l10n.pluginBatchServers('${servers.length}'),
      servers.map((spi) => spi.name).join(', '),
    ].join('\n'),
    run: (entered) async {
      // Checked before any server runs it: they would all refuse the same.
      final problems = command.args.isEmpty
          ? const <ffi.PluginSettingProblem>[]
          : await service.checkCommand(plugin.id, command.id, entered);
      if (problems.isEmpty) args = entered;
      return problems;
    },
  );
  if (!asked || args == null || !context.mounted) return;

  // One password at a time, whichever servers want theirs.
  Future<void> prompts = Future.value();
  Future<String?> askSudo(Spi spi, PluginCancelHandle cancel, String? label) {
    final answer = prompts.then((_) async {
      if (cancel.isCancelled || !context.mounted) return null;
      return SudoPassword.ask(
        context,
        spi.id,
        label: [spi.name, ?label].join(' · '),
      );
    });
    prompts = answer.then((_) {}, onError: (_) {});
    return answer;
  }

  await showPluginBatchSheet(
    context,
    title: command.title,
    batch: PluginBatch(
      servers: servers,
      createCancelHandle: service.createCancelHandle,
      runOn: (spi, cancel) => service.runCommand(
        container: container,
        pluginId: plugin.id,
        command: command.id,
        target: const ffi.PluginCommandTarget.server(),
        args: args!,
        serverId: spi.id,
        cancel: cancel,
        sudoPrompt: (_, label) => askSudo(spi, cancel, label),
      ),
    ),
  );
}

/// Asks what [offered] needs to know, runs it on [target] and shows what it has
/// to say.
Future<void> runPluginCommand(
  BuildContext context,
  OfferedCommand offered, {
  String? serverId,
  required ffi.PluginCommandTarget target,
}) async {
  final (:plugin, :command) = offered;
  final container = ProviderScope.containerOf(context, listen: false);
  recordPluginUsage(plugin.id);
  ffi.PluginCommandAnswer_Done? done;

  Future<List<ffi.PluginSettingProblem>> run(Map<String, Object?> args) async {
    if (!context.mounted) return const [];
    final answer = await _underWay(
      context,
      container,
      command.title,
      (cancel) => container
          .read(pluginServiceProvider)
          .runCommand(
            container: container,
            pluginId: plugin.id,
            command: command.id,
            target: target,
            args: args,
            serverId: serverId,
            cancel: cancel,
            sudoPrompt: (serverId, label) => context.mounted
                ? SudoPassword.ask(context, serverId, label: label)
                : Future.value(),
          ),
    );
    switch (answer) {
      case ffi.PluginCommandAnswer_Refused(:final problems):
        return problems;
      case ffi.PluginCommandAnswer_Done():
        done = answer;
        return const [];
    }
  }

  await _ask(context, offered, run: run);
  // Once the form is gone: a sheet raised over it would be what it pops.
  if (done != null && context.mounted) _say(context, command.title, done!);
}

/// Asks for [offered]'s arguments, or whether to go on with one that destroys
/// something, and hands them to [run]; whether it took them. [note] says what
/// it is about to run on.
Future<bool> _ask(
  BuildContext context,
  OfferedCommand offered, {
  String? note,
  required Future<List<ffi.PluginSettingProblem>> Function(
    Map<String, Object?> args,
  )
  run,
}) async {
  final (:plugin, :command) = offered;
  if (command.args.isEmpty) {
    if (command.destructive) {
      final sure = await context.showSheet<bool>(
        title: command.title,
        child: Text([command.description ?? plugin.title, ?note].join('\n\n')),
        actions: Btnx.cancelRedOk,
      );
      if (sure != true) return false;
    }
    try {
      return (await run(const {})).isEmpty;
    } on ffi.PluginBridgeError_Cancelled {
      return false;
    } on ffi.PluginBridgeError catch (e) {
      Toast.error(command.title, body: formatPluginBridgeError(e));
      return false;
    }
  }

  final form = PluginSettingsForm(command.args, secrets: const {}, save: run);
  var taken = false;
  Future<void> submit() async {
    if (!await form.submit()) return;
    taken = true;
    if (context.mounted) context.popSheet();
  }

  await context.showSheet<void>(
    title: command.title,
    child: DisposeWith(
      notifiers: [form],
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final text in [?command.description, ?note])
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(text, style: UIs.text13Grey),
              ),
            PluginSettingsFields(form: form, onSubmit: submit),
          ],
        ),
      ),
    ),
    actions: [
      Btn.cancel(),
      Btn.ok(onTap: submit, red: command.destructive),
    ],
  );
  return taken;
}

/// What a command answered: a line in passing, more than one to be read.
void _say(
  BuildContext context,
  String title,
  ffi.PluginCommandAnswer_Done answer,
) {
  final text = answer.text?.trim() ?? '';
  if (text.isEmpty) {
    Toast.success(title);
  } else if (text.length <= 100 && !text.contains('\n')) {
    Toast.success(text);
  } else {
    unawaited(
      context.showSheet<void>(
        title: title,
        child: SingleChildScrollView(child: SelectableText(text)),
        actions: Btnx.oks,
      ),
    );
  }
}

/// Which of [plugin]'s commands agents may run, of those it calls fit for one.
Future<void> showPluginAgentSheet(
  BuildContext context, {
  required ffi.PluginInfo plugin,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final service = container.read(pluginServiceProvider);
  final fit = plugin.commands.where((c) => c.tool != null).toList();
  final allowed = service.agentCommandsFor(plugin.id).vn;
  final saved = await context.showSheet<bool>(
    title: l10n.pluginAgentCommands,
    child: DisposeWith(
      notifiers: [allowed],
      child: SingleChildScrollView(
        child: allowed.listenVal(
          (ids) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final command in fit)
                ListTile(
                  leading: Icon(
                    pluginCommandIcon((plugin: plugin, command: command)),
                  ),
                  title: Text(command.title),
                  subtitle: switch (command.description) {
                    final description? => Text(
                      description,
                      style: UIs.text12Grey,
                    ),
                    null => null,
                  },
                  trailing: SwitchX(
                    value: ids.contains(command.id),
                    onChanged: (on) => allowed.value = {
                      ...ids.where((id) => id != command.id),
                      if (on) command.id,
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
    actions: Btnx.cancelOk,
  );
  if (saved != true) return;
  service.setAgentCommands(plugin.id, {
    for (final command in fit)
      if (allowed.value.contains(command.id)) command.id,
  });
}

/// [work] behind a sheet that can cancel it, gone once it is done.
Future<T> _underWay<T>(
  BuildContext context,
  ProviderContainer container,
  String title,
  Future<T> Function(PluginCancelHandle cancel) work,
) async {
  final cancel = container.read(pluginServiceProvider).createCancelHandle();
  VoidCallback? close;
  // Most are done before a sheet would have come up.
  final slow = Timer(const Duration(milliseconds: 400), () {
    if (!context.mounted) return;
    unawaited(
      context.showSheet<void>(
        title: title,
        dismissible: false,
        child: const Padding(
          padding: EdgeInsets.symmetric(vertical: 13),
          child: UIs.centerLoading,
        ),
        actions: [Btn.cancel(onTap: cancel.cancel)],
        onShown: (it) => close = it,
      ),
    );
  });
  try {
    return await work(cancel);
  } finally {
    slow.cancel();
    close?.call();
    cancel.dispose();
  }
}
