import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/utils/app_auth.dart';
import 'package:server_box/data/store/local_vault_service.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';

/// Compact status banner shown at the top of the Servers tab while running
/// under a fallback vault mode (ephemeral session or local keyfile) or when an
/// ephemeral database still needs disk promotion.
///
/// Intentionally uses calm, non-error styling and wording in ephemeral mode so
/// first-time launches without a system keystore (including headless Linux /
/// AppImageHub sandboxes) present a clean setup cue rather than an error state.
class LocalVaultBanner extends StatefulWidget {
  const LocalVaultBanner({super.key});

  @override
  State<LocalVaultBanner> createState() => _LocalVaultBannerState();
}

class _LocalVaultBannerState extends State<LocalVaultBanner> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        LocalVault.status,
        LocalVaultService.dbEphemeral,
      ]),
      builder: (context, _) {
        final status = LocalVault.status.value;
        final dbStillEphemeral = SqliteDb.isEphemeral;
        final splitBrain =
            status.mode != LocalVaultMode.ephemeral && dbStillEphemeral;

        if (!splitBrain &&
            (status.mode == LocalVaultMode.system ||
                status.mode == LocalVaultMode.passphrase)) {
          return UIs.placeholder;
        }

        final l10n = context.l10n;
        final scheme = Theme.of(context).colorScheme;

        final IconData icon;
        final Color accent;
        final Color tint;
        final String title;
        final String body;
        final String actionLabel;
        final VoidCallback? onAction;

        if (splitBrain) {
          icon = Icons.save_outlined;
          accent = scheme.tertiary;
          tint = scheme.tertiaryContainer.withValues(alpha: 0.35);
          title = l10n.vaultModeEphemeral;
          body = l10n.vaultChooseForSaveNote;
          actionLabel = libL10n.retry;
          onAction = _busy ? null : () => unawaited(_promoteDb());
        } else if (status.mode == LocalVaultMode.ephemeral) {
          icon = Icons.shield_outlined;
          accent = scheme.primary;
          tint = scheme.primaryContainer.withValues(alpha: 0.25);
          title = status.keystoreState == SystemKeystoreState.locked
              ? l10n.vaultKeystoreLockedTitle
              : l10n.vaultNoKeystoreTitle;
          body = l10n.vaultNoKeystoreBody;
          actionLabel = l10n.vaultSetupAction;
          onAction = _busy
              ? null
              : () => unawaited(showLocalVaultSetupSheet(context));
        } else if (status.keystoreAvailable) {
          icon = Icons.verified_user_outlined;
          accent = scheme.primary;
          tint = scheme.primaryContainer.withValues(alpha: 0.28);
          title = l10n.vaultSystemReadyBannerTitle;
          body = l10n.vaultSystemReadyBannerBody;
          actionLabel = l10n.vaultMigrateSystem;
          onAction = _busy ? null : () => unawaited(_migrateToSystem());
        } else {
          icon = Icons.key_outlined;
          accent = scheme.tertiary;
          tint = scheme.tertiaryContainer.withValues(alpha: 0.35);
          title = l10n.vaultKeyfileBannerTitle;
          body = status.keyfilePermissionsTightened
              ? '${l10n.vaultKeyfilePermTightened} ${l10n.vaultKeyfileBannerBody}'
              : l10n.vaultKeyfileBannerBody;
          actionLabel = l10n.vaultUpgradeAction;
          onAction = _busy
              ? null
              : () => unawaited(
                  showLocalVaultSetupSheet(
                    context,
                    initialSelection: LocalVaultMode.passphrase,
                  ),
                );
        }

        return Padding(
          padding: const EdgeInsets.fromLTRB(13, 8, 13, 4),
          child: CardX(
            color: tint,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
              child: Row(
                children: [
                  Icon(icon, size: 20, color: accent),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 13.5,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(body, style: UIs.text12Grey),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.tonal(
                    onPressed: onAction,
                    child: _busy
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: SizedLoading.small,
                          )
                        : Text(actionLabel),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _promoteDb() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await LocalVaultService.promoteEphemeralIfNeeded();
      if (mounted) Toast.success(libL10n.success);
    } catch (e) {
      if (mounted) Toast.error('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _migrateToSystem() async {
    if (_busy) return;
    if (LocalVault.mode == LocalVaultMode.passphrase) {
      await showLocalVaultSetupSheet(
        context,
        initialSelection: LocalVaultMode.system,
      );
      return;
    }
    if (!LocalVault.isEphemeral) {
      if (!await AppAuth.confirm() || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      await LocalVaultService.migrateToSystem();
      if (mounted) Toast.success(context.l10n.vaultMigratedSystem);
    } catch (e) {
      if (mounted) Toast.error('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}
