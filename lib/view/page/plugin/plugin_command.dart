import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_metrics.dart';
import 'package:server_box/core/route/server_capabilities.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/plugin/plugin_batch.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/res/status.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/page/plugin/plugin_batch_sheet.dart';
import 'package:server_box/view/page/plugin/plugin_settings_sheet.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';
import 'package:server_box/view/widget/plugin_picker_sheet.dart';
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

bool _pluginSupportsServer(
  ProviderContainer container,
  ffi.PluginInfo plugin,
  String serverId,
) {
  if (!container.read(serversProvider.exists)) return true;
  final spi = container.read(serversProvider).servers[serverId];
  if (spi == null) return true;
  final isLocal = SpiRouteQuery.isLocalServer(spi);
  final srv = container.read(serverProvider(serverId).exists)
      ? container.read(serverProvider(serverId))
      : null;
  final targetOs = srv != null
      ? knownServerOs(srv.status, isLocal: isLocal)
      : (isLocal ? resolveCanonicalServerOs(InitStatus.status, isLocal: true) : null);
  final hasShellAccess = SpiCapabilities.ofSpi(
    spi,
    granted: srv?.agentAccess,
  ).shell;
  return plugin.supportsServer(
    targetOs: targetOs,
    hasShellAccess: hasShellAccess,
  );
}

/// The commands of [kind] whose plugins are allowed on and support server
/// [serverId].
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
      if (service.isServerAllowed(offered.plugin.id, serverId) &&
          _pluginSupportsServer(container, offered.plugin, serverId))
        offered,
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
  if (LocalVault.isLocked) return;
  final container = ProviderScope.containerOf(context, listen: false);
  final state = await container.read(pluginsProvider.future);
  if (!context.mounted || LocalVault.isLocked) return;
  final picked = await showPluginPickerSheet(
    context,
    plugins: state.runnableUi.items,
    commands: state.commandsIn(const {
      ffi.PluginCommandContext.global,
      ffi.PluginCommandContext.server,
    }),
  );
  if (picked == null || !context.mounted || LocalVault.isLocked) return;
  switch (picked) {
    case PickedPlugin(:final plugin):
      await AppRoutes.openPluginRun(context, PluginRunArgs(plugin.id));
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
  if (LocalVault.isLocked) return;
  if (offered.command.contexts.contains(ffi.PluginCommandContext.global)) {
    return runPluginCommand(
      context,
      offered,
      target: const ffi.PluginCommandTarget.global(),
    );
  }
  final container = ProviderScope.containerOf(context, listen: false);
  final service = container.read(pluginServiceProvider);
  bool allowed(Spi spi) =>
      service.isServerAllowed(offered.plugin.id, spi.id) &&
      _pluginSupportsServer(container, offered.plugin, spi.id);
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
  if (LocalVault.isLocked) return;
  final (:plugin, :command) = offered;
  final container = ProviderScope.containerOf(context, listen: false);
  final service = container.read(pluginServiceProvider);
  final expectedIdentities = {
    for (final spi in servers)
      spi.id: PluginService.targetIdentityFor(container, spi.id),
  };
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
  if (!asked || args == null || !context.mounted || LocalVault.isLocked) return;

  // One password at a time, whichever servers want theirs, releasing queued
  // waiters immediately if their server is cancelled or times out.
  late final PluginBatch batch;
  var sudoBusy = false;
  final sudoWaiters = <Completer<bool>>[];
  void releaseSudo() {
    while (sudoWaiters.isNotEmpty) {
      final next = sudoWaiters.removeAt(0);
      if (!next.isCompleted) {
        next.complete(true);
        return;
      }
    }
    sudoBusy = false;
  }

  Future<String?> askSudo(
    Spi spi,
    PluginCancelHandle cancel,
    String? label,
  ) async {
    if (cancel.isCancelled || !context.mounted || LocalVault.isLocked) {
      return null;
    }
    if (sudoBusy) {
      final waiter = Completer<bool>();
      sudoWaiters.add(waiter);
      unawaited(
        cancel.onCancel.then((_) {
          if (!waiter.isCompleted) {
            sudoWaiters.remove(waiter);
            waiter.complete(false);
          }
        }),
      );
      final granted = await waiter.future;
      if (!granted) return null;
    } else {
      sudoBusy = true;
    }
    try {
      if (cancel.isCancelled || !context.mounted || LocalVault.isLocked) {
        return null;
      }
      final trimmedLabel = label?.trim();
      final sudoLabel =
          trimmedLabel == null ||
              trimmedLabel.isEmpty ||
              trimmedLabel == spi.name
          ? spi.name
          : '${spi.name} · $trimmedLabel';
      return await _askBatchSudo(
        context,
        serverId: spi.id,
        label: sudoLabel,
        cancel: cancel,
        onCancelBatch: batch.cancel,
      );
    } finally {
      releaseSudo();
    }
  }

  batch = PluginBatch(
    servers: servers,
    createCancelHandle: service.createCancelHandle,
    runOn: (spi, cancel) async {
      if (LocalVault.isLocked) {
        throw const ffi.PluginBridgeError.cancelled();
      }
      final expected = expectedIdentities[spi.id];
      final current = PluginService.targetIdentityFor(container, spi.id);
      if (current != expected) {
        throw const ffi.PluginBridgeError.invalidArguments(
          detail: PluginService.targetChangedErrorCode,
        );
      }
      return service.runCommand(
        container: container,
        pluginId: plugin.id,
        command: command.id,
        target: const ffi.PluginCommandTarget.server(),
        args: args!,
        serverId: spi.id,
        cancel: cancel,
        sudoPrompt: (_, label) => askSudo(spi, cancel, label),
      );
    },
  );

  await showPluginBatchSheet(context, title: command.title, batch: batch);
}

/// Asks for [serverId]'s sudo password during a batch run, auto-dismissing if
/// [cancel] triggers (e.g. wall timeout or batch cancellation) and letting the
/// user abort the entire batch in one tap via [onCancelBatch].
Future<String?> _askBatchSudo(
  BuildContext context, {
  required String serverId,
  required String label,
  required PluginCancelHandle cancel,
  required VoidCallback onCancelBatch,
}) async {
  if (cancel.isCancelled || !context.mounted || LocalVault.isLocked) return null;
  final sessionEpoch = SudoPassword.sessionEpoch;
  TextEditingController? made;
  TextEditingController ctrl() => made ??= TextEditingController();
  VoidCallback? closeSheet;
  var closed = false;
  void finishSheet(BuildContext ctx, [String? result]) {
    if (closed) return;
    closed = true;
    closeSheet = null;
    ctx.popSheet(result);
  }

  unawaited(
    cancel.onCancel.then((_) {
      if (closed) return;
      closed = true;
      closeSheet?.call();
      closeSheet = null;
    }),
  );
  try {
    final pwd = await context.showSheet<String>(
      title: libL10n.sudoPassword,
      onShown: (close) {
        if (closed || cancel.isCancelled) {
          close();
        } else {
          closeSheet = close;
        }
      },
      childBuilder: (ctx) => DisposeWith(
        notifiers: [ctrl()],
        child: Input(
          controller: ctrl(),
          autoFocus: true,
          type: TextInputType.visiblePassword,
          obscureText: true,
          label: label,
          onSubmitted: (val) => finishSheet(ctx, val),
        ),
      ),
      actionsBuilder: (ctx) => [
        Btn.text(
          text: libL10n.stop,
          textStyle: UIs.textRed,
          onTap: () {
            if (closed) return;
            closed = true;
            closeSheet = null;
            onCancelBatch();
            ctx.popSheet();
          },
        ),
        Btn.cancel(onTap: () => finishSheet(ctx)),
        Btn.ok(onTap: () => finishSheet(ctx, ctrl().text)),
      ],
    );
    if (cancel.isCancelled || LocalVault.isLocked || pwd == null || pwd.isEmpty) {
      return null;
    }
    if (SudoPassword.sessionEpoch == sessionEpoch) {
      SudoPassword.remember(serverId, pwd);
    }
    return pwd;
  } finally {
    closed = true;
    closeSheet = null;
  }
}

/// Asks what [offered] needs to know, runs it on [target] and shows what it has
/// to say.
Future<void> runPluginCommand(
  BuildContext context,
  OfferedCommand offered, {
  String? serverId,
  required ffi.PluginCommandTarget target,
}) async {
  if (LocalVault.isLocked) return;
  final (:plugin, :command) = offered;
  final container = ProviderScope.containerOf(context, listen: false);
  final expectedTargetIdentity = serverId != null
      ? PluginService.targetIdentityFor(container, serverId)
      : null;
  recordPluginUsage(plugin.id);
  ffi.PluginCommandAnswer_Done? done;
  PluginCancelHandle? activeCancel;
  var dismissed = false;

  Future<List<ffi.PluginSettingProblem>> run(Map<String, Object?> args) async {
    if (!context.mounted || LocalVault.isLocked || dismissed) {
      throw const ffi.PluginBridgeError.cancelled();
    }
    if (serverId != null) {
      final liveIdentity = PluginService.targetIdentityFor(container, serverId);
      if (liveIdentity != expectedTargetIdentity) {
        throw const ffi.PluginBridgeError.invalidArguments(
          detail: PluginService.targetChangedErrorCode,
        );
      }
    }
    final answer = await _underWay(
      context,
      container,
      command.title,
      onCancelCreated: (cancel) {
        activeCancel = cancel;
        if (dismissed) cancel.cancel();
      },
      (cancel, pauseForPrompt) => container
          .read(pluginServiceProvider)
          .runCommand(
            container: container,
            pluginId: plugin.id,
            command: command.id,
            target: target,
            args: args,
            serverId: serverId,
            cancel: cancel,
            sudoPrompt: (serverId, label) => pauseForPrompt(
              () =>
                  dismissed ||
                      cancel.isCancelled ||
                      LocalVault.isLocked ||
                      !context.mounted
                  ? Future.value()
                  : SudoPassword.ask(context, serverId, label: label),
            ),
          ),
    );
    activeCancel = null;
    if (dismissed) throw const ffi.PluginBridgeError.cancelled();
    switch (answer) {
      case ffi.PluginCommandAnswer_Refused(:final detail, :final problems):
        if (problems.isEmpty) {
          throw ffi.PluginBridgeError.invalidArguments(detail: detail);
        }
        return problems;
      case ffi.PluginCommandAnswer_Done():
        done = answer;
        return const [];
    }
  }

  final ran = await _ask(
    context,
    offered,
    run: run,
    onDismissed: () {
      dismissed = true;
      activeCancel?.cancel();
    },
  );
  // Once the form is gone: a sheet raised over it would be what it pops.
  if (ran && done != null && context.mounted) {
    _say(context, command.title, done!);
  }
}

/// Asks for [offered]'s arguments, or whether to go on with one that destroys
/// something, and hands them to [run]; whether it took them. [note] says what
/// it is about to run on.
Future<bool> _ask(
  BuildContext context,
  OfferedCommand offered, {
  String? note,
  VoidCallback? onDismissed,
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
      final problems = await run(const {});
      if (problems.isNotEmpty) {
        Toast.error(
          command.title,
          body: problems.map((p) => '${p.key}: ${p.error.name}').join('\n'),
        );
        return false;
      }
      return true;
    } on ffi.PluginBridgeError_Cancelled {
      return false;
    } on ffi.PluginBridgeError catch (e) {
      Toast.error(command.title, body: formatPluginBridgeError(e));
      return false;
    } catch (e, s) {
      Loggers.app.warning('Run plugin command ${command.id}', e, s);
      Toast.error(command.title, body: '$e');
      return false;
    }
  }

  final form = PluginSettingsForm(command.args, secrets: const {}, save: run);
  VoidCallback? closeSheet;
  var sheetClosed = false;
  var taken = false;
  Future<void> submit() async {
    if (sheetClosed) return;
    if (!await form.submit() || sheetClosed) return;
    taken = true;
    sheetClosed = true;
    closeSheet?.call();
    closeSheet = null;
  }

  try {
    await context.showSheet<void>(
      title: command.title,
      onShown: (close) {
        if (sheetClosed) {
          close();
        } else {
          closeSheet = close;
        }
      },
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
  } finally {
    if (!taken) {
      sheetClosed = true;
      onDismissed?.call();
    }
    closeSheet = null;
  }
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
  if (plugin.pendingPermissions.isNotEmpty ||
      plugin.revoked != null ||
      plugin.tripped != null) {
    return;
  }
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
  if (saved != true || !context.mounted) return;
  if (!await ensureVaultPersisted(context) || !context.mounted) return;
  if (container.read(pluginsProvider.exists)) {
    final live = container.read(pluginsProvider).asData?.value.byId(plugin.id);
    if (live == null ||
        live.generation != plugin.generation ||
        live.wasmDigest != plugin.wasmDigest ||
        live.pendingPermissions.isNotEmpty ||
        live.revoked != null ||
        live.tripped != null) {
      return;
    }
  }
  service.setAgentCommands(plugin.id, {
    for (final command in fit)
      if (allowed.value.contains(command.id)) command.id,
  });
}

/// [work] behind a sheet that can cancel it, gone once it is done.
/// [pauseForPrompt] cancels the delayed spinner and hides any open spinner
/// sheet while an interactive prompt (e.g. sudo password) is shown so the
/// non-dismissible spinner can never cover the prompt and deadlock it.
Future<T> _underWay<T>(
  BuildContext context,
  ProviderContainer container,
  String title,
  Future<T> Function(
    PluginCancelHandle cancel,
    Future<R> Function<R>(Future<R> Function() prompt) pauseForPrompt,
  )
  work, {
  void Function(PluginCancelHandle cancel)? onCancelCreated,
}) async {
  final cancel = container.read(pluginServiceProvider).createCancelHandle();
  onCancelCreated?.call(cancel);
  VoidCallback? close;
  Timer? slow;
  var finished = false;
  var promptDepth = 0;

  void dismissSpinner() {
    slow?.cancel();
    slow = null;
    close?.call();
    close = null;
  }

  void armSpinner() {
    if (finished || promptDepth > 0 || slow != null || close != null) return;
    // Most are done before a sheet would have come up.
    slow = Timer(const Duration(milliseconds: 400), () {
      slow = null;
      if (finished || promptDepth > 0 || !context.mounted) return;
      unawaited(
        context.showSheet<void>(
          title: title,
          dismissible: false,
          child: const Padding(
            padding: EdgeInsets.symmetric(vertical: 13),
            child: UIs.centerLoading,
          ),
          actions: [Btn.cancel(onTap: cancel.cancel)],
          onShown: (it) {
            if (finished || promptDepth > 0) {
              it();
            } else {
              close = it;
            }
          },
        ),
      );
    });
  }

  Future<R> pauseForPrompt<R>(Future<R> Function() prompt) async {
    promptDepth++;
    dismissSpinner();
    try {
      return await prompt();
    } finally {
      promptDepth--;
      if (!finished && promptDepth == 0 && !cancel.isCancelled) {
        armSpinner();
      }
    }
  }

  armSpinner();
  try {
    return await work(cancel, pauseForPrompt);
  } finally {
    finished = true;
    dismissSpinner();
    cancel.dispose();
  }
}
