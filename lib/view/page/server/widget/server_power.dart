import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/exec.dart';
import 'package:server_box/core/utils/privileged_exec.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/app/scripts/shell_func.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/plugin/plugin_guards.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi_plugin;

/// Suspending, shutting down or rebooting a server.
///
/// Shared because two places offer it — the flipped server card and the
/// function-button row — and none of the interesting part is the button: the
/// confirmation, the sudo password that turns out to be needed, and reading
/// the result rather than assuming it worked.
abstract final class ServerPower {
  static final _inFlight = <String>{};

  /// The three, in the order they get less drastic to be wrong about.
  static const funcs = [
    ShellFunc.suspend,
    ShellFunc.reboot,
    ShellFunc.shutdown,
  ];

  static String label(ShellFunc func) => switch (func) {
    ShellFunc.suspend => libL10n.suspend,
    ShellFunc.reboot => libL10n.reboot,
    ShellFunc.shutdown => libL10n.shutdown,
    _ => func.name,
  };

  static IconData icon(ShellFunc func) => switch (func) {
    ShellFunc.suspend => Icons.stop,
    ShellFunc.reboot => Icons.restart_alt,
    ShellFunc.shutdown => Icons.power_off,
    _ => Icons.power_settings_new,
  };

  /// Asks which of the three, then does it.
  ///
  /// For the function-button row, which has one button for all three — three
  /// buttons of its own would be three of the eight entries a user can fit on
  /// that row spent on the same thing.
  static Future<void> pick(
    BuildContext context,
    WidgetRef ref,
    Spi spi,
  ) async {
    if (_inFlight.contains(spi.id)) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final targetIdentity = PluginService.targetIdentityFor(container, spi.id);
    final func = await context.showPickSingleSheet<ShellFunc>(
      title: l10n.power,
      items: funcs,
      display: label,
    );
    if (func == null || !context.mounted) return;
    await _confirmAndRun(
      context,
      ref,
      spi,
      func,
      targetIdentity: targetIdentity,
    );
  }

  /// Confirms, then runs it.
  static Future<void> confirmAndRun(
    BuildContext context,
    WidgetRef ref,
    Spi spi,
    ShellFunc func,
  ) async {
    if (_inFlight.contains(spi.id)) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final targetIdentity = PluginService.targetIdentityFor(container, spi.id);
    await _confirmAndRun(
      context,
      ref,
      spi,
      func,
      targetIdentity: targetIdentity,
    );
  }

  static Future<void> _confirmAndRun(
    BuildContext context,
    WidgetRef ref,
    Spi spi,
    ShellFunc func, {
    required String? targetIdentity,
  }) async {
    if (!_inFlight.add(spi.id)) return;
    try {
      // Said once, and before the confirmation rather than after it: it is a
      // reason someone might answer no.
      if (func == ShellFunc.suspend && Stores.setting.showSuspendTip.fetch()) {
        await context.showSheet(
          title: libL10n.attention,
          child: Text(l10n.suspendTip),
        );
        Stores.setting.showSuspendTip.put(false);
        if (!context.mounted) return;
      }

      final sure = await context.showSheet<bool>(
        title: libL10n.attention,
        child: Text(
          libL10n.askContinue('${label(func)} ${libL10n.server}(${spi.name})'),
        ),
        actions: Btnx.cancelOk,
      );
      if (sure != true || !context.mounted) return;
      await _run(
        context,
        ref,
        spi,
        func,
        targetIdentity: targetIdentity,
      );
    } finally {
      _inFlight.remove(spi.id);
    }
  }

  static Future<void> _run(
    BuildContext context,
    WidgetRef ref,
    Spi spi,
    ShellFunc func, {
    required String? targetIdentity,
  }) async {
    final action = switch (func) {
      ShellFunc.suspend => ffi_plugin.PluginPowerAction.suspend,
      ShellFunc.reboot => ffi_plugin.PluginPowerAction.reboot,
      ShellFunc.shutdown => ffi_plugin.PluginPowerAction.shutdown,
      _ => throw ArgumentError.value(func, 'func', 'not a power action'),
    };
    // Confirmed: done also when the page it was asked on is gone by now, which
    // takes [ref] with it.
    final container = ProviderScope.containerOf(context, listen: false);
    bool targetUnchanged() =>
        targetIdentity != null &&
        PluginService.targetIdentityFor(container, spi.id) == targetIdentity;
    try {
      if (!targetUnchanged()) {
        _failed(func, spi, libL10n.fail);
        return;
      }
      // Ask guards before dialing or staging remote scripts so a refused action
      // never touches the server.
      final refusal = await guardRefusal(
        container,
        spi.id,
        ffi_plugin.PluginGuardedAction.power(action: action),
      );
      if (refusal != null) {
        if (!context.mounted) return _failed(func, spi, refusal);
        await context.showSheet(title: libL10n.error, child: Text(refusal));
        return;
      }
      // Recheck after awaiting guards so a server edited or removed while
      // guards ran cannot dial or execute a power action on a stale target.
      if (!targetUnchanged()) {
        _failed(func, spi, libL10n.fail);
        return;
      }
      final notifier = container.read(serverProvider(spi.id).notifier);
      // It is the *script* these run, so the script has to be there: a monitor
      // server's status never writes one, and a shell that cannot find it
      // exits 127 quietly, which reads as a machine that ignored the request.
      final exec = await notifier.ensureScriptExec();
      if (!targetUnchanged()) {
        _failed(func, spi, libL10n.fail);
        return;
      }
      final currentState = container.read(serverProvider(spi.id));
      final currentSpi = currentState.spi;
      final cmd = func.exec(
        currentSpi.id,
        systemType: currentState.status.system,
        customDir: currentSpi.custom?.scriptDir,
      );

      // Tried without one first, then any known (session or saved) password,
      // then prompting through the shared [SudoPassword] flow.
      final fallbackLabel = exec is SshExec
          ? (SpiRouteQuery.primarySshUserOf(currentSpi) ?? currentSpi.name)
          : currentSpi.name;
      final result = await SudoPassword.retry(
        context,
        currentSpi.id,
        label: fallbackLabel,
        resolveLabel: () async {
          final identity = await PrivilegedExec.resolveIdentity(
            exec,
            spi: currentSpi,
          );
          return identity.user ?? fallbackLabel;
        },
        attempt: (pwd) => exec.runWithSudo(cmd, password: pwd),
        rejected: (r) => r.sudoRejected,
      );
      if (result == null) {
        // Nobody was asked for the password it needs.
        if (!context.mounted) _failed(func, spi, libL10n.sudoPassword);
        return;
      }

      // Checked rather than assumed: powering a machine down and being told
      // nothing is indistinguishable from it having worked, right up until the
      // status keeps refreshing.
      if (!result.succeeded) _failed(func, spi, result.combined.trim());
    } catch (e, s) {
      Loggers.app.warning('${func.name} ${spi.name}', e, s);
      _failed(func, spi, '$e');
    }
  }

  /// Names what failed: it may be read on another page.
  static void _failed(ShellFunc func, Spi spi, String why) => Toast.error(
    '${label(func)} ${spi.name}: ${libL10n.fail}',
    body: why.isEmpty ? null : why,
  );
}
