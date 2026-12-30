import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/utils/app_auth.dart';
import 'package:server_box/data/store/local_vault_service.dart';
import 'package:server_box/generated/l10n/l10n.dart';

/// Ensures both a persistent vault backend AND an on-disk encrypted database
/// are active before saving sensitive data.
///
/// Returns `true` immediately when neither [LocalVault] nor [SqliteDb] is in
/// ephemeral mode. If [LocalVault] already switched to a persistent mode but a
/// previous DB promotion failed (split-brain), retries promotion here and only
/// permits saving once the database is on disk.
Future<bool> ensureVaultPersisted(BuildContext context) async {
  if (LocalVault.isEphemeral) {
    final chosen = await showLocalVaultSetupSheet(context, forSave: true);
    if (!chosen || !context.mounted) return false;
  }
  if (SqliteDb.isEphemeral ||
      LocalVaultService.onPromotedFromEphemeral != null) {
    try {
      await LocalVaultService.promoteEphemeralIfNeeded();
    } catch (e) {
      if (context.mounted) Toast.error('$e');
      return false;
    }
  }
  return !LocalVault.isEphemeral && !SqliteDb.isEphemeral;
}

LocalVaultMode _defaultTargetSelection(
  LocalVaultMode current,
  bool keystoreReady,
) {
  if (keystoreReady && current != LocalVaultMode.system) {
    return LocalVaultMode.system;
  }
  if (current != LocalVaultMode.passphrase) return LocalVaultMode.passphrase;
  return LocalVaultMode.keyfile;
}

/// Opens the unified local data protection setup / backend switcher sheet
/// supporting Mode 1A (master passphrase), Mode 1B (local keyfile), and the
/// operating system's built-in keystore.
///
/// Returns `true` if the user applied a backend change.
Future<bool> showLocalVaultSetupSheet(
  BuildContext context, {
  LocalVaultMode? initialSelection,
  bool forSave = false,
}) async {
  final current = LocalVault.mode;
  final fallback = _defaultTargetSelection(
    current,
    LocalVault.isKeystoreAvailable,
  );
  final initial = (initialSelection != null && initialSelection != current)
      ? initialSelection
      : fallback;
  final result = await context.showSheet<bool>(
    title: context.l10n.vaultChooseTitle,
    child: _LocalVaultSetupBody(
      initialSelection: initial,
      forSave: forSave,
    ),
  );
  return result == true;
}

/// Opens the Mode 1A passphrase rotation sheet.
Future<bool> showChangeVaultPassphraseSheet(BuildContext context) async {
  final result = await context.showSheet<bool>(
    title: context.l10n.vaultChangePassphrase,
    child: const _ChangePassphraseBody(),
  );
  return result == true;
}

class _LocalVaultSetupBody extends StatefulWidget {
  const _LocalVaultSetupBody({
    required this.initialSelection,
    required this.forSave,
  });

  final LocalVaultMode initialSelection;
  final bool forSave;

  @override
  State<_LocalVaultSetupBody> createState() => _LocalVaultSetupBodyState();
}

class _LocalVaultSetupBodyState extends State<_LocalVaultSetupBody> {
  late LocalVaultMode _selected = widget.initialSelection;
  final _currentPwdCtrl = TextEditingController();
  final _pwdCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  bool _ackKeyfile = false;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _pwdCtrl.addListener(_onPwdInput);
  }

  @override
  void dispose() {
    _pwdCtrl.removeListener(_onPwdInput);
    _currentPwdCtrl.dispose();
    _pwdCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  String _systemOptionDesc(AppLocalizations l10n, SystemKeystoreState state) =>
      switch (state) {
        SystemKeystoreState.available =>
          '${l10n.vaultOptSystemReadyDesc} (${LocalVaultService.systemKeystoreName})',
        SystemKeystoreState.unknown =>
          '${l10n.vaultOptSystemUnknownDesc} (${LocalVaultService.systemKeystoreName})',
        SystemKeystoreState.unavailable || SystemKeystoreState.locked =>
          l10n.vaultOptSystemMissingDesc,
      };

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
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ok = await LocalVaultService.resetSystemKeystore();
      if (!mounted) return;
      setState(() => _busy = false);
      if (ok) {
        Toast.success(l10n.vaultResetAndroidKeystoreDone);
      } else {
        Toast.info(l10n.vaultKeystoreNotFound);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  void _onPwdInput() {
    if (mounted) setState(() {});
  }

  int _strengthOf(String value) {
    if (value.isEmpty) return 0;
    final len = value.runes.length;
    var score = 1;
    if (len >= LocalVault.minPassphraseLength) score++;
    if (len >= 12 ||
        (RegExp('[A-Z]').hasMatch(value) && RegExp('[0-9]').hasMatch(value))) {
      score++;
    }
    if (len >= 14 && RegExp('[^A-Za-z0-9]').hasMatch(value)) score++;
    return score.clamp(1, 4);
  }

  Future<void> _recheckKeystore() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ok = await LocalVaultService.recheckKeystore();
      if (!mounted) return;
      setState(() => _busy = false);
      if (ok) {
        Toast.success(context.l10n.vaultKeystoreDetected);
      } else {
        Toast.info(context.l10n.vaultKeystoreNotFound);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  Future<void> _submit() async {
    if (_busy) return;
    final l10n = context.l10n;
    final currentMode = LocalVault.mode;
    final keystoreState = LocalVault.status.value.keystoreState;
    setState(() => _error = null);

    switch (_selected) {
      case LocalVaultMode.passphrase:
        final p1 = _pwdCtrl.text;
        final p2 = _confirmCtrl.text;
        if (p1.runes.length < LocalVault.minPassphraseLength ||
            p1.trim().isEmpty) {
          setState(() => _error = l10n.vaultPassphraseMinLen);
          return;
        }
        if (p1 != p2) {
          setState(() => _error = l10n.vaultPassphraseMismatch);
          return;
        }
        if (!LocalVault.isEphemeral) {
          if (!await AppAuth.confirm() || !mounted) return;
        }
        setState(() => _busy = true);
        try {
          await LocalVaultService.enablePassphrase(p1);
          if (!mounted) return;
          _pwdCtrl.clear();
          _confirmCtrl.clear();
          Toast.success(l10n.vaultEnabledPassphrase);
          context.popSheet(true);
        } catch (e) {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _error = '$e';
          });
        }
      case LocalVaultMode.keyfile:
        if (!_ackKeyfile) return;
        final currentPass = currentMode == LocalVaultMode.passphrase
            ? _currentPwdCtrl.text
            : null;
        if (currentMode == LocalVaultMode.passphrase &&
            (currentPass == null || currentPass.isEmpty)) {
          setState(() => _error = l10n.vaultPassphraseWrong);
          return;
        }
        if (!LocalVault.isEphemeral) {
          if (!await AppAuth.confirm() || !mounted) return;
        }
        setState(() => _busy = true);
        try {
          await LocalVaultService.enableKeyfile(currentPassphrase: currentPass);
          if (!mounted) return;
          _currentPwdCtrl.clear();
          Toast.success(l10n.vaultEnabledKeyfile);
          context.popSheet(true);
        } on WrongPasswordException {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _error = l10n.vaultPassphraseWrong;
          });
        } catch (e) {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _error = '$e';
          });
        }
      case LocalVaultMode.system:
        if (keystoreState == SystemKeystoreState.unavailable ||
            keystoreState == SystemKeystoreState.locked) {
          await _recheckKeystore();
          return;
        }
        final currentPass = currentMode == LocalVaultMode.passphrase
            ? _currentPwdCtrl.text
            : null;
        if (currentMode == LocalVaultMode.passphrase &&
            (currentPass == null || currentPass.isEmpty)) {
          setState(() => _error = l10n.vaultPassphraseWrong);
          return;
        }
        setState(() => _busy = true);
        try {
          if (keystoreState == SystemKeystoreState.unknown) {
            final ok = await LocalVaultService.recheckKeystore();
            if (!mounted) return;
            if (!ok) {
              setState(() => _busy = false);
              Toast.info(l10n.vaultKeystoreNotFound);
              return;
            }
          }
          if (!LocalVault.isEphemeral) {
            if (!await AppAuth.confirm()) {
              if (mounted) setState(() => _busy = false);
              return;
            }
            if (!mounted) return;
          }
          await LocalVaultService.migrateToSystem(
            currentPassphrase: currentPass,
          );
          if (!mounted) return;
          _currentPwdCtrl.clear();
          Toast.success(l10n.vaultMigratedSystem);
          context.popSheet(true);
        } on WrongPasswordException {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _error = l10n.vaultPassphraseWrong;
          });
        } catch (e) {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _error = '$e';
          });
        }
      case LocalVaultMode.ephemeral:
        context.popSheet(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;

    return LocalVault.status.listenVal((vaultStatus) {
      final currentMode = vaultStatus.mode;
      final keystoreState = vaultStatus.keystoreState;
      final keystoreReady = vaultStatus.keystoreAvailable;
      final keystoreBlocked =
          keystoreState == SystemKeystoreState.unavailable ||
          keystoreState == SystemKeystoreState.locked;
      if (_selected == currentMode) {
        _selected = _defaultTargetSelection(currentMode, keystoreReady);
      }
      final needsCurrentPass =
          currentMode == LocalVaultMode.passphrase &&
          (_selected == LocalVaultMode.keyfile ||
              (_selected == LocalVaultMode.system && !keystoreBlocked));
      final canSubmit = switch (_selected) {
        LocalVaultMode.keyfile => _ackKeyfile && !_busy,
        _ => !_busy,
      };
      final submitLabel =
          _selected == LocalVaultMode.system && keystoreBlocked
          ? l10n.vaultRecheckKeystore
          : libL10n.ok;

      return PopScope(
        canPop: !_busy,
        child: SingleChildScrollView(
          child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.forSave) ...[
              Text(l10n.vaultChooseForSaveNote, style: UIs.text13Grey),
              UIs.height13,
            ],
            if (currentMode != LocalVaultMode.passphrase) ...[
              _OptionCard(
                selected: _selected == LocalVaultMode.passphrase,
                title: l10n.vaultModePassphrase,
                badge: l10n.vaultRecommended,
                description: l10n.vaultOptPassphraseDesc,
                onTap: _busy
                    ? null
                    : () => setState(() {
                        _selected = LocalVaultMode.passphrase;
                        _error = null;
                      }),
              ),
              UIs.height7,
            ],
            if (currentMode != LocalVaultMode.keyfile) ...[
              _OptionCard(
                selected: _selected == LocalVaultMode.keyfile,
                title: l10n.vaultModeKeyfile,
                badge: LocalVault.supportsPosixChmod ? '0600' : null,
                badgeWarning: true,
                description: l10n.vaultOptKeyfileDesc,
                onTap: _busy
                    ? null
                    : () => setState(() {
                        _selected = LocalVaultMode.keyfile;
                        _error = null;
                      }),
              ),
              UIs.height7,
            ],
            if (currentMode != LocalVaultMode.system)
              _OptionCard(
                selected: _selected == LocalVaultMode.system,
                title: l10n.vaultModeSystem,
                badge: keystoreReady ? libL10n.ok : null,
                description: _systemOptionDesc(l10n, keystoreState),
                onTap: _busy
                    ? null
                    : () => setState(() {
                        _selected = LocalVaultMode.system;
                        _error = null;
                      }),
              ),
            if (_selected == LocalVaultMode.passphrase) ...[
              UIs.height13,
              Input(
                controller: _pwdCtrl,
                obscureText: true,
                suggestion: false,
                label: l10n.vaultPassphraseLabel,
                hint: l10n.vaultPassphraseMinLen,
                action: TextInputAction.next,
              ),
              UIs.height7,
              _StrengthBar(score: _strengthOf(_pwdCtrl.text)),
              UIs.height7,
              Input(
                controller: _confirmCtrl,
                obscureText: true,
                suggestion: false,
                label: l10n.vaultPassphraseConfirm,
                hint: l10n.vaultPassphraseMinLen,
                action: TextInputAction.done,
                onSubmitted: (_) => _submit(),
              ),
            ],
            if (_selected == LocalVaultMode.keyfile) ...[
              UIs.height13,
              CardX(
                color: scheme.surfaceContainerHigh,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 18,
                        color: scheme.error,
                      ),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          l10n.vaultKeyfileRisk,
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              UIs.height7,
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _ackKeyfile,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _ackKeyfile = v == true),
                title: Text(
                  l10n.vaultKeyfileAck,
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
            ],
            if (needsCurrentPass) ...[
              UIs.height7,
              Input(
                controller: _currentPwdCtrl,
                obscureText: true,
                suggestion: false,
                label: l10n.vaultPassphraseCurrent,
                action: TextInputAction.done,
                onSubmitted: (_) {
                  if (canSubmit) _submit();
                },
              ),
            ],
            if (isAndroid &&
                _selected == LocalVaultMode.system &&
                keystoreState == SystemKeystoreState.unavailable) ...[
              UIs.height7,
              Align(
                alignment: Alignment.centerLeft,
                child: Btn.text(
                  text: l10n.vaultResetAndroidKeystore,
                  onTap: _busy ? null : () => unawaited(_resetAndroidKeystore()),
                ),
              ),
            ],
            if (_error case final err?) ...[
              UIs.height7,
              Text(err, style: TextStyle(color: scheme.error, fontSize: 12.5)),
            ],
            UIs.height13,
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Btn.cancel(onTap: _busy ? null : () => context.popSheet(false)),
                UIs.width7,
                FilledButton(
                  onPressed: canSubmit ? _submit : null,
                  child: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: SizedLoading.small,
                        )
                      : Text(submitLabel),
                ),
              ],
            ),
          ],
        ),
        ),
      );
    });
  }
}

class _ChangePassphraseBody extends StatefulWidget {
  const _ChangePassphraseBody();

  @override
  State<_ChangePassphraseBody> createState() => _ChangePassphraseBodyState();
}

class _ChangePassphraseBodyState extends State<_ChangePassphraseBody> {
  final _currentCtrl = TextEditingController();
  final _nextCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _currentCtrl.dispose();
    _nextCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final l10n = context.l10n;
    final current = _currentCtrl.text;
    final next = _nextCtrl.text;
    final confirm = _confirmCtrl.text;
    if (current.isEmpty) {
      setState(() => _error = l10n.vaultPassphraseWrong);
      return;
    }
    if (next.runes.length < LocalVault.minPassphraseLength ||
        next.trim().isEmpty) {
      setState(() => _error = l10n.vaultPassphraseMinLen);
      return;
    }
    if (next != confirm) {
      setState(() => _error = l10n.vaultPassphraseMismatch);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await LocalVaultService.changePassphrase(
        currentPassphrase: current,
        newPassphrase: next,
      );
      if (!mounted) return;
      _currentCtrl.clear();
      _nextCtrl.clear();
      _confirmCtrl.clear();
      Toast.success(l10n.vaultPassphraseChanged);
      context.popSheet(true);
    } on WrongPasswordException {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = l10n.vaultPassphraseWrong;
      });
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
    return PopScope(
      canPop: !_busy,
      child: SingleChildScrollView(
        child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Input(
            controller: _currentCtrl,
            obscureText: true,
            suggestion: false,
            label: l10n.vaultPassphraseCurrent,
            action: TextInputAction.next,
          ),
          UIs.height7,
          Input(
            controller: _nextCtrl,
            obscureText: true,
            suggestion: false,
            label: l10n.vaultPassphraseNew,
            hint: l10n.vaultPassphraseMinLen,
            action: TextInputAction.next,
          ),
          UIs.height7,
          Input(
            controller: _confirmCtrl,
            obscureText: true,
            suggestion: false,
            label: l10n.vaultPassphraseConfirm,
            hint: l10n.vaultPassphraseMinLen,
            action: TextInputAction.done,
            onSubmitted: (_) => _submit(),
          ),
          if (_error case final err?) ...[
            UIs.height7,
            Text(err, style: TextStyle(color: scheme.error, fontSize: 12.5)),
          ],
          UIs.height13,
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Btn.cancel(onTap: _busy ? null : () => context.popSheet(false)),
              UIs.width7,
              FilledButton(
                onPressed: _busy ? null : _submit,
                child: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: SizedLoading.small,
                      )
                    : Text(libL10n.ok),
              ),
            ],
          ),
        ],
      ),
      ),
    );
  }
}

class _OptionCard extends StatelessWidget {
  const _OptionCard({
    required this.selected,
    required this.title,
    required this.description,
    this.badge,
    this.badgeWarning = false,
    required this.onTap,
  });

  final bool selected;
  final String title;
  final String description;
  final String? badge;
  final bool badgeWarning;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final borderColor = selected ? scheme.primary : Hairline.color(context);
    return Semantics(
      checked: selected,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      child: CardX(
        color: selected
            ? scheme.primaryContainer.withValues(alpha: 0.28)
            : null,
        child: InkWell(
          onTap: onTap,
          child: Container(
            decoration: BoxDecoration(
              border: Border.all(color: borderColor, width: selected ? 1.5 : 1),
              borderRadius: BorderRadius.circular(13),
            ),
            padding: const EdgeInsets.all(12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  size: 20,
                  color: selected ? scheme.primary : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              title,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 13.5,
                              ),
                            ),
                          ),
                          if (badge case final tag?) ...[
                            const SizedBox(width: 7),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: badgeWarning
                                    ? scheme.tertiaryContainer
                                    : scheme.primaryContainer,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                tag,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: badgeWarning
                                      ? scheme.onTertiaryContainer
                                      : scheme.onPrimaryContainer,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(description, style: UIs.text12Grey),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StrengthBar extends StatelessWidget {
  const _StrengthBar({required this.score});

  final int score;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final activeColor = switch (score) {
      1 => scheme.error,
      2 => scheme.tertiary,
      3 => scheme.secondary,
      _ => scheme.primary,
    };
    return Row(
      children: [
        for (var i = 1; i <= 4; i++) ...[
          if (i > 1) const SizedBox(width: 5),
          Expanded(
            child: Container(
              height: 4,
              decoration: BoxDecoration(
                color: i <= score ? activeColor : scheme.outlineVariant,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
