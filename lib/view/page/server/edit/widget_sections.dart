part of 'edit.dart';

extension _SectionWidgets on _ServerEditPageState {
  /// The PVE address, how to log in, and the certificate that was confirmed.
  ///
  /// Token first: it is what a new configuration gets, and what PVE itself
  /// recommends for an app — its permissions are its own and it never asks for
  /// a TOTP code. The password stays for configurations that already use it.
  Widget _buildPVEs() {
    const addr = PveConfig.localAddr;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Input(
          controller: _pve.addrCtrl,
          type: TextInputType.url,
          icon: MingCute.web_line,
          label: 'URL',
          hint: addr,
          suggestion: false,
        ),
        _buildPveAuthMode(),
        _pve.useToken.listenVal((useToken) {
          if (useToken) return _buildPveToken();
          return _buildPvePassword();
        }),
        _buildPveCert(),
      ],
    );
  }

  Widget _buildPveAuthMode() {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _pve.useToken,
        _advancedMode,
        _routeDraft,
        _useSsh,
        _local,
        _ipController,
      ]),
      builder: (_, _) => _buildPveAuthModeTile(_pve.useToken.value),
    );
  }

  Widget _buildPveAuthModeTile(bool useToken) {
    final token = l10n.pveAuthToken;
    final pwd = libL10n.pwd;
    final hasSsh = _hasPveSshCredential;
    return ListTile(
      leading: const Icon(MingCute.key_2_line),
      title: TipText(
        libL10n.login,
        useToken
            ? [
                l10n.pveTokenTip,
                l10n.pveTokenTipCreate,
                l10n.pveTokenTipHardware,
                l10n.pveTokenTipBackup,
                l10n.pveTokenTipStorage,
              ].join('\n')
            : l10n.pvePasswordAuthTip,
      ),
      trailing: ContextMenuButton(
        actions: () => [
          ContextMenuAction(
            text: token,
            checked: useToken,
            onTap: () => _pve.useToken.value = true,
          ),
          ContextMenuAction(
            text: pwd,
            checked: !useToken,
            enabled: hasSsh,
            onTap: () => _pve.useToken.value = false,
          ),
        ],
        child: ContextMenuButton.value(Text(useToken ? token : pwd)),
      ),
    ).cardx;
  }

  Widget _buildPveToken() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Input(
          controller: _pve.tokenIdCtrl,
          type: TextInputType.text,
          icon: MingCute.user_2_line,
          label: l10n.pveTokenId,
          hint: 'root@pam!serverbox',
          suggestion: false,
        ),
        Input(
          controller: _pve.tokenSecretCtrl,
          type: TextInputType.visiblePassword,
          icon: MingCute.lock_line,
          label: l10n.pveTokenSecret,
          hint: 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx',
          obscureText: true,
          onReveal: _revealStored(_pve.tokenSecretCtrl),
          suggestion: false,
        ),
      ],
    );
  }

  /// The PVE password, only where the SSH login has none to lend: with a
  /// password there, that is what is sent.
  Widget _buildPvePassword() {
    final liveIds = {
      for (final k in ref.watch(privateKeyProvider).keys) k.id,
    };
    return ListenableBuilder(
      listenable: Listenable.merge([_keyAuthChanges, _advancedMode, _routeDraft]),
      builder: (_, _) {
        final bool useKeyAuth;
        if (_advancedMode.value) {
          final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
          final storeCreds = {for (final c in Stores.credential.fetch()) c.id: c};
          final primary = _routeDraft.value.primarySshCredential(
            allNodes: storeNodes,
            allCreds: storeCreds,
            includeDisabled: true,
          );
          useKeyAuth = primary != null && primary.keyIds.any(liveIds.contains);
        } else {
          useKeyAuth =
              _useKeyAuth.value && _keyIds.value.any(liveIds.contains);
        }
        if (!useKeyAuth) return UIs.placeholder;
        return Input(
          controller: _pve.pwdCtrl,
          type: TextInputType.visiblePassword,
          icon: MingCute.lock_line,
          label: l10n.pvePassword,
          hint: l10n.pvePasswordHint,
          obscureText: true,
          onReveal: _revealStored(_pve.pwdCtrl),
          suggestion: false,
        );
      },
    );
  }

  /// The certificate the user confirmed, and the way to make the next
  /// connection ask again.
  ///
  /// Nothing here sets it. PVE's certificate is seen when the app connects,
  /// through whichever transport the server uses — which this page cannot
  /// reach — so the confirmation is asked for there.
  Widget _buildPveCert() {
    return _pve.cert.listenVal((pinned) {
      final has = pinned != null && pinned.isNotEmpty;
      return ListTile(
        leading: Icon(has ? Icons.verified_user : MingCute.certificate_line),
        title: Text(l10n.bmcCert),
        subtitle: has
            ? SelectableText(
                'SHA-256: ${prettyCertFingerprint(pinned)}',
                style: UIs.textGrey,
              )
            : Text(l10n.pveCertUnpinned, style: UIs.textGrey),
        trailing: has
            ? Btn.icon(
                text: libL10n.delete,
                icon: const Icon(Icons.delete_outline),
                onTap: _onTapForgetPveCert,
              )
            : null,
      ).cardx;
    });
  }

  Widget _buildBmc() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Input(
          controller: _bmc.addrCtrl,
          type: TextInputType.url,
          label: libL10n.addr,
          icon: MingCute.web_line,
          hint: 'https://10.0.0.9',
          suggestion: false,
        ),
        _buildBmcAccount(),
        _buildBmcCert(),
      ],
    );
  }

  /// Which account this server's BMC is opened with.
  ///
  /// A picker rather than a user and a password field, because the account is
  /// shared: BMCs are provisioned a rack at a time, so the same credentials
  /// open twenty of them. Typed per server, a rotation means twenty edits and
  /// no way to tell which one was missed.
  ///
  /// The subtitle says how many servers point at the record, since editing it
  /// here changes what all of them use.
  Widget _buildBmcAccount() {
    return _bmc.credId.listenVal((id) {
      // Watched rather than fetched: editing the account from the page this
      // tile opens has to be visible here when it returns.
      final creds = ref.watch(bmcCredentialProvider).creds;
      final cred = creds.firstWhereOrNull((e) => e.id == id);
      final shared = cred == null
          ? 0
          : ref.read(bmcCredentialProvider.notifier).serversUsing(cred.id);
      return ListTile(
        leading: Icon(
          cred == null ? Icons.person_off_outlined : Icons.person,
          color: cred == null ? Colors.orange : null,
        ),
        title: Text(l10n.bmcAccount),
        subtitle: Text(switch (cred) {
          null => l10n.bmcAccountUnset,
          final c when shared > 1 =>
            '${c.name} (${c.user}) - ${l10n.bmcAccountShared(shared)}',
          final c => '${c.name} (${c.user})',
        }, style: UIs.textGrey),
        trailing: cred == null
            ? const Icon(Icons.keyboard_arrow_right)
            : Btn.icon(
                text: libL10n.edit,
                icon: const Icon(Icons.edit),
                // Awaited, and the result read back. That page can delete the
                // account, and leaving without doing so left `_bmcCredId`
                // naming a row that is gone: the tile rebuilt as "none picked"
                // from the provider while the value behind it did not move, so
                // the two disagreed with nothing on screen to say so, and Save
                // took a foreign key error out of the editor.
                onTap: () async {
                  await BmcCredentialEditPage.route.go(
                    context,
                    args: BmcCredentialEditPageArgs(
                      cred: cred,
                      onOpenTarget: (ctx, target) => unawaited(
                        BmcTargetEditPage.route.go(
                          ctx,
                          args: BmcTargetEditArgs(target: target),
                        ),
                      ),
                    ),
                  );
                  if (!mounted) return;
                  final live = ref.read(bmcCredentialProvider).creds;
                  if (!live.any((e) => e.id == cred.id)) {
                    _bmc.credId.value = null;
                  }
                },
              ),
        onTap: _onTapBmcAccount,
      ).cardx;
    });
  }

  /// The certificate the BMC presents, and whether it has been reviewed.
  ///
  /// A step of its own because it has to be: the TLS callbacks that decide
  /// whether to accept a certificate are synchronous, so the question cannot be
  /// put to anyone from inside them. Reviewing here means the check at request
  /// time answers by itself, with nothing to interrupt — see `cert_pin.dart`.
  Widget _buildBmcCert() {
    return ListenableBuilder(
      listenable: Listenable.merge([_bmc.cert, _bmc.addrCtrl]),
      builder: (_, _) {
        final pinned = _bmc.pinnedCertForCurrentAddr;
        final has = pinned?.isNotEmpty == true;
        return ListTile(
          leading: Icon(
            has ? Icons.verified_user : Icons.gpp_maybe,
            color: has ? null : Colors.orange,
          ),
          title: Text(l10n.bmcCert),
          subtitle: Text(
            has ? l10n.bmcCertPinned : l10n.bmcCertUnreviewed,
            style: UIs.textGrey,
          ),
          trailing: const Icon(Icons.keyboard_arrow_right),
          onTap: _onTapBmcCert,
        ).cardx;
      },
    );
  }

  Widget _buildWOLs() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Input(
          controller: _wol.macCtrl,
          type: TextInputType.text,
          label: 'MAC ${libL10n.addr}',
          icon: Icons.computer,
          hint: '00:11:22:33:44:55',
          suggestion: false,
        ),
        Input(
          controller: _wol.ipCtrl,
          type: TextInputType.text,
          label: 'IP ${libL10n.addr}',
          icon: ZondIcons.network,
          hint: '192.168.1.x',
          suggestion: false,
        ),
        Input(
          controller: _wol.pwdCtrl,
          type: TextInputType.text,
          obscureText: true,
          onReveal: _revealStored(_wol.pwdCtrl),
          label: libL10n.pwd,
          icon: Icons.password,
          suggestion: false,
        ),
      ],
    );
  }
}
