import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/utils/app_auth.dart';
import 'package:server_box/data/store/local_vault_service.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';

/// Settings card exposing the active key storage backend and proactive
/// switching between the OS keystore, Mode 1A (master passphrase), and
/// Mode 1B (local keyfile) on all native platforms.
class LocalVaultSettingsTile extends StatefulWidget {
  const LocalVaultSettingsTile({super.key});

  @override
  State<LocalVaultSettingsTile> createState() => _LocalVaultSettingsTileState();
}

class _LocalVaultSettingsTileState extends State<LocalVaultSettingsTile> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return LocalVault.status.listenVal((status) {
      final modeLabel = switch (status.mode) {
        LocalVaultMode.system => l10n.vaultModeSystem,
        LocalVaultMode.passphrase => l10n.vaultModePassphrase,
        LocalVaultMode.keyfile => l10n.vaultModeKeyfile,
        LocalVaultMode.ephemeral => l10n.vaultModeEphemeral,
      };
      final modeIcon = switch (status.mode) {
        LocalVaultMode.system => Icons.verified_user_outlined,
        LocalVaultMode.passphrase => Icons.lock_outline,
        LocalVaultMode.keyfile => Icons.key_outlined,
        LocalVaultMode.ephemeral => Icons.shield_outlined,
      };
      final permSuffix = LocalVault.supportsPosixChmod ? ' (0600)' : '';
      final pathDesc = switch (status.mode) {
        LocalVaultMode.system => LocalVaultService.systemKeystoreName,
        LocalVaultMode.passphrase =>
          '${LocalVault.passphraseKeyFileName} + ${LocalVault.encFileName}$permSuffix',
        LocalVaultMode.keyfile =>
          '${LocalVault.keyfileName} + ${LocalVault.encFileName}$permSuffix',
        LocalVaultMode.ephemeral => ':memory:',
      };

      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: Icon(modeIcon),
            title: Text(modeLabel),
            subtitle: Text(pathDesc, style: UIs.text12Grey),
            trailing: status.mode == LocalVaultMode.system
                ? null
                : Btn.text(
                    text: l10n.vaultRecheckKeystore,
                    onTap: _busy ? null : () => unawaited(_recheck()),
                  ),
          ),
          if (status.mode == LocalVaultMode.passphrase) ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(l10n.vaultAutoLock, style: UIs.text13Grey),
                  UIs.height7,
                  LocalVaultService.autoLock.listenVal(
                    (policy) => SegmentedTabs<VaultAutoLock>(
                      selected: policy,
                      expand: true,
                      segments: [
                        SegmentedTab(
                          value: VaultAutoLock.onLaunchOnly,
                          label: l10n.vaultAutoLockLaunch,
                        ),
                        SegmentedTab(
                          value: VaultAutoLock.idle15m,
                          label: l10n.vaultAutoLock15m,
                        ),
                        SegmentedTab(
                          value: VaultAutoLock.idle60m,
                          label: l10n.vaultAutoLock60m,
                        ),
                      ],
                      onSelected: (v) => unawaited(_setAutoLock(v)),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.password_outlined),
              title: Text(l10n.vaultChangePassphrase),
              trailing: const Icon(Icons.keyboard_arrow_right),
              onTap: _busy
                  ? null
                  : () => unawaited(showChangeVaultPassphraseSheet(context)),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.lock_clock_outlined),
              title: Text(l10n.vaultLockNow),
              trailing: const Icon(Icons.keyboard_arrow_right),
              onTap: _busy ? null : () => unawaited(_lockNow()),
            ),
          ],
          if (status.mode != LocalVaultMode.passphrase) ...[
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.lock_outline),
              title: Text(l10n.vaultSwitchToPassphrase),
              trailing: const Icon(Icons.keyboard_arrow_right),
              onTap: _busy
                  ? null
                  : () => unawaited(
                      showLocalVaultSetupSheet(
                        context,
                        initialSelection: LocalVaultMode.passphrase,
                      ),
                    ),
            ),
          ],
          if (status.mode != LocalVaultMode.keyfile) ...[
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.key_outlined),
              title: Text(l10n.vaultSwitchToKeyfile),
              trailing: const Icon(Icons.keyboard_arrow_right),
              onTap: _busy
                  ? null
                  : () => unawaited(
                      showLocalVaultSetupSheet(
                        context,
                        initialSelection: LocalVaultMode.keyfile,
                      ),
                    ),
            ),
          ],
          if (status.mode != LocalVaultMode.system) ...[
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.verified_user_outlined),
              title: Text(l10n.vaultMigrateSystem),
              subtitle: Text(
                switch (status.keystoreState) {
                  SystemKeystoreState.available =>
                    '${l10n.vaultOptSystemReadyDesc} (${LocalVaultService.systemKeystoreName})',
                  SystemKeystoreState.unknown =>
                    '${l10n.vaultOptSystemUnknownDesc} (${LocalVaultService.systemKeystoreName})',
                  SystemKeystoreState.unavailable ||
                  SystemKeystoreState.locked => l10n.vaultOptSystemMissingDesc,
                },
                style: UIs.text12Grey,
              ),
              trailing: const Icon(Icons.keyboard_arrow_right),
              onTap: _busy ? null : () => unawaited(_migrateSystem()),
            ),
            if (isAndroid &&
                status.keystoreState == SystemKeystoreState.unavailable) ...[
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.restart_alt_outlined),
                title: Text(l10n.vaultResetAndroidKeystore),
                trailing: const Icon(Icons.keyboard_arrow_right),
                onTap: _busy ? null : () => unawaited(_resetAndroidKeystore()),
              ),
            ],
          ],
        ],
      );
    });
  }

  Future<void> _recheck() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final ok = await LocalVaultService.recheckKeystore();
      if (!mounted) return;
      if (ok) {
        Toast.success(context.l10n.vaultKeystoreDetected);
      } else {
        Toast.info(context.l10n.vaultKeystoreNotFound);
      }
    } catch (e) {
      if (mounted) Toast.error('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _migrateSystem() async {
    if (_busy) return;
    // Leaving Mode 1A requires current passphrase verification (plus AppAuth),
    // which the setup sheet already handles inline.
    if (LocalVault.mode == LocalVaultMode.passphrase) {
      await showLocalVaultSetupSheet(
        context,
        initialSelection: LocalVaultMode.system,
      );
      return;
    }
    setState(() => _busy = true);
    try {
      final ok = await LocalVaultService.recheckKeystore();
      if (!mounted) return;
      if (!ok) {
        Toast.info(context.l10n.vaultKeystoreNotFound);
        return;
      }
      if (!LocalVault.isEphemeral) {
        if (!await AppAuth.confirm() || !mounted) return;
      }
      await LocalVaultService.migrateToSystem();
      if (mounted) Toast.success(context.l10n.vaultMigratedSystem);
    } catch (e) {
      if (mounted) Toast.error('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _resetAndroidKeystore() async {
    if (_busy) return;
    final l10n = context.l10n;
    final confirmed = await context.showSheet<bool>(
      title: l10n.vaultResetAndroidKeystore,
      child: Text(l10n.vaultResetAndroidKeystoreConfirm),
      actions: Btnx.cancelRedOk,
    );
    if (confirmed != true || !mounted) return;
    if (!LocalVault.isEphemeral) {
      if (!await AppAuth.confirm() || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      final ok = await LocalVaultService.resetSystemKeystore();
      if (!mounted) return;
      if (ok) {
        Toast.success(l10n.vaultResetAndroidKeystoreDone);
      } else {
        Toast.info(l10n.vaultKeystoreNotFound);
      }
    } catch (e) {
      if (mounted) Toast.error('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setAutoLock(VaultAutoLock next) async {
    if (_busy || next == LocalVaultService.autoLock.value) return;
    try {
      await LocalVaultService.setAutoLock(next);
    } catch (e) {
      if (mounted) Toast.error('$e');
    }
  }

  Future<void> _lockNow() async {
    if (_busy) return;
    try {
      await LocalVaultService.lockNow();
    } catch (e) {
      if (mounted) Toast.error('$e');
    }
  }
}
