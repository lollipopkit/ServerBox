import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/store/local_vault_service.dart';
import 'package:server_box/view/page/rescue/scaffold.dart';

/// Full-screen unlock prompt for Mode 1A (master passphrase) local vaults.
///
/// Used both during cold launch (inside `RescueApp`) and when the user locks
/// an active session manually or via idle auto-lock.
class LocalVaultUnlockPage extends StatefulWidget {
  const LocalVaultUnlockPage({
    super.key,
    required this.onUnlock,
    this.onArchiveAndReset,
  });

  /// Attempts to unlock with the entered passphrase. Throwing
  /// [WrongPasswordException] surfaces an inline error.
  final Future<void> Function(String passphrase) onUnlock;

  /// Optional reset handler when the user forgot their master passphrase.
  final Future<void> Function()? onArchiveAndReset;

  @override
  State<LocalVaultUnlockPage> createState() => _LocalVaultUnlockPageState();
}

class _LocalVaultUnlockPageState extends State<LocalVaultUnlockPage> {
  final _pwdCtrl = TextEditingController();
  final _focusNode = FocusNode();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _pwdCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final pass = _pwdCtrl.text;
    if (pass.isEmpty) {
      setState(() => _error = context.l10n.vaultPassphraseMinLen);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onUnlock(pass);
      // Clear the entered passphrase immediately and keep `_busy = true` while
      // the host replaces this screen (cold-launch initApp or LockGate).
      if (!mounted) return;
      _pwdCtrl.clear();
    } on WrongPasswordException {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = context.l10n.vaultPassphraseWrong;
      });
      _focusNode.requestFocus();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  Future<void> _confirmReset() async {
    final reset = widget.onArchiveAndReset;
    if (reset == null || _busy) return;
    final l10n = context.l10n;
    final confirmed = await context.showSheet<bool>(
      title: l10n.vaultResetTitle,
      child: Text(l10n.vaultResetBody),
      actions: Btnx.cancelRedOk,
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await reset();
      if (!mounted) return;
      _pwdCtrl.clear();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return RescueScaffold(
      children: [
        RescueHeader(
          icon: Icons.lock_outline,
          iconColor: scheme.primary,
          title: l10n.vaultUnlockTitle,
        ),
        UIs.height13,
        Text(
          l10n.vaultUnlockBody,
          style: UIs.textGrey,
          textAlign: TextAlign.center,
        ),
        UIs.height13,
        Input(
          controller: _pwdCtrl,
          node: _focusNode,
          autoFocus: true,
          obscureText: true,
          suggestion: false,
          label: l10n.vaultPassphraseLabel,
          action: TextInputAction.done,
          onSubmitted: (_) => _submit(),
        ),
        if (_error case final err?) ...[
          UIs.height7,
          Text(
            err,
            style: TextStyle(color: scheme.error, fontSize: 12.5),
            textAlign: TextAlign.center,
          ),
        ],
        UIs.height13,
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: SizedLoading.small,
                )
              : Text(l10n.vaultUnlockAction),
        ),
        if (widget.onArchiveAndReset != null) ...[
          UIs.height7,
          Center(
            child: Btn.text(
              text: l10n.vaultForgotPassphrase,
              onTap: _busy ? null : _confirmReset,
            ),
          ),
        ],
      ],
    );
  }
}

/// Guard screen shown when an encrypted `store.db` already exists without a
/// local vault and the OS keystore is unavailable or locked.
///
/// Prevents silent downgrade or key overwrite: the user can unlock/fix their
/// system keystore and retry, or explicitly archive the existing database to
/// choose a local vault backend (1A passphrase / 1B keyfile).
class LocalVaultKeystoreGuardPage extends StatefulWidget {
  const LocalVaultKeystoreGuardPage({
    super.key,
    this.detail,
    required this.onChoice,
  });

  final String? detail;

  /// `true` to retry probing the system keystore, `false` to archive existing
  /// files and start fresh with another storage backend.
  final void Function(bool retry) onChoice;

  @override
  State<LocalVaultKeystoreGuardPage> createState() =>
      _LocalVaultKeystoreGuardPageState();
}

class _LocalVaultKeystoreGuardPageState
    extends State<LocalVaultKeystoreGuardPage> {
  bool _busy = false;

  void _choose(bool retry) {
    if (_busy) return;
    setState(() => _busy = true);
    widget.onChoice(retry);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return RescueScaffold(
      children: [
        RescueHeader(
          icon: Icons.key_off,
          title: l10n.vaultExistingKeystoreTitle,
        ),
        UIs.height13,
        Text(
          '${l10n.vaultExistingKeystoreBody} (${LocalVaultService.systemKeystoreName})',
          textAlign: TextAlign.center,
        ),
        // #1784: a rooted Android Keystore module (e.g. TrickyStore) can break
        // Keystore decryption; surface the hint alongside local vault recovery.
        if (isAndroid) ...[
          UIs.height13,
          Text(l10n.storeVaultFailedRootHint, textAlign: TextAlign.center),
        ],
        if (widget.detail case final msg? when msg.isNotEmpty) ...[
          UIs.height13,
          SelectableText(msg, style: UIs.textGrey, textAlign: TextAlign.center),
        ],
        UIs.height13,
        FilledButton(
          onPressed: _busy ? null : () => _choose(true),
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: SizedLoading.small,
                )
              : Text(libL10n.retry),
        ),
        UIs.height13,
        FilledButton.tonal(
          onPressed: _busy
              ? null
              : () async {
                  final confirmed = await context.showSheet<bool>(
                    title: l10n.vaultResetTitle,
                    child: Text(l10n.vaultKeystoreResetBody),
                    actions: Btnx.cancelRedOk,
                  );
                  if (confirmed == true && mounted) _choose(false);
                },
          child: Text(l10n.vaultExistingKeystoreReset),
        ),
      ],
    );
  }
}
