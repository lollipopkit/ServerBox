part of 'edit.dart';

/// The BMC account picker's "create a new one" entry.
const _kNewEntity = '\u0000new';

extension _Tags on _ServerEditPageState {
  Future<void> _onEditTags(BuildContext context) {
    return showManagedTagPicker(
      context,
      scope: TagScope.server,
      tags: _tags,
    );
  }

  void _onTagRegistryChanged(TagRegistryState? prev, TagRegistryState next) {
    _baseline.unlessEdited(
      () => syncTagSelectionOnRegistryChange(_tags, prev, next),
    );
    final baseline = spi;
    if (baseline == null) return;
    final expectedTags = applyTagRegistryChangeToList(
      baseline.tags,
      prev,
      next,
    );
    if (listEquals(expectedTags, baseline.tags)) return;
    final sortedExpectedTags = expectedTags == null
        ? null
        : (List<String>.of(expectedTags)..sort());
    final current = Stores.server.fetch().firstWhereOrNull(
      (s) => s.id == baseline.id,
    );
    if (current == baseline.copyWith(tags: sortedExpectedTags)) {
      spi = current;
    }
  }
}

extension _SectionActions on _ServerEditPageState {
  Future<void> _onTapBmcAccount() async {
    final creds = ref.read(bmcCredentialProvider).creds;
    final current = _bmc.credId.value;
    final picked = await context.showPickSheet<String>(
      title: l10n.bmcAccount,
      items: [...creds.map((e) => e.id), _kNewEntity],
      display: (id) {
        if (id == _kNewEntity) return '+ ${libL10n.add}';
        final cred = creds.firstWhereOrNull((e) => e.id == id);
        return cred == null ? id : '${cred.name} (${cred.user})';
      },
      multi: false,
      initial: current == null ? null : [current],
      clearable: true,
    );
    if (picked == null || !mounted) return;

    final choice = picked.firstOrNull;
    if (choice != _kNewEntity) {
      _bmc.credId.value = choice;
      return;
    }
    final created = await BmcCredentialEditPage.route.go(context);
    if (!mounted) return;
    if (created is BmcCredential) _bmc.credId.value = created.id;
  }

  Future<void> _onTapBmcCert() async {
    final addr = _bmc.addrCtrl.text.trim();
    final cfg = BmcCfg(addr: addr);
    final uri = cfg.uri;
    final port = cfg.port;
    if (uri == null || port == null) {
      Toast.error(libL10n.fail, body: l10n.bmcAddrInvalid);
      return;
    }
    final pin = await _reviewCert(
      uri.host,
      port,
      pinned: _bmc.pinnedCertForCurrentAddr,
    );
    if (pin != null) {
      _bmc.setPinnedCert(addr: addr, pin: pin);
    }
  }

  Future<void> _onTapMonitorCert() async {
    final addr = _monitor.tlsAddr ?? _monitor.addrCtrl.text.trim();
    final uri = Uri.tryParse(addr);
    if (uri == null || uri.host.isEmpty || !uri.isScheme('https')) {
      Toast.error(libL10n.fail, body: l10n.monitorHttpsRequired);
      return;
    }
    bool routeChanged() =>
        !mounted || (_monitor.tlsAddr ?? _monitor.addrCtrl.text.trim()) != addr;
    final pin = await _reviewCert(
      uri.host,
      uri.port,
      pinned: _monitor.pinnedCertForCurrentAddr,
      isStale: routeChanged,
    );
    if (pin == null || routeChanged()) return;
    _monitor.setPinnedCert(addr: addr, pin: pin);
  }

  Future<String?> _reviewCert(
    String host,
    int port, {
    String? pinned,
    bool Function()? isStale,
  }) => reviewServerTlsCert(
    context,
    host: host,
    port: port,
    pinned: pinned,
    isStale: isStale,
  );

  Future<void> _onTapForgetPveCert() async {
    final ok = await context.showSheet<bool>(
      title: l10n.pveCertForget,
      child: Text(l10n.pveCertForgetTip),
      actions: Btnx.cancelRedOk,
    );
    if (ok != true || !mounted) return;
    _pve.forgetCert();
  }

  Future<void> _onTapSudoPassword() async {
    final controller = TextEditingController();
    controller.text = _pendingSudoPassword ?? '';
    final stored = !_sudoPasswordDirty && controller.text.isNotEmpty;
    if (!mounted) return;

    await context.showSheet(
      title: libL10n.sudoPwdTitle(libL10n.pwd),
      child: DisposeWith(
        notifiers: [controller],
        child: Input(
          controller: controller,
          type: TextInputType.visiblePassword,
          obscureText: true,
          onReveal: stored ? AppAuth.confirm : null,
          label: libL10n.pwd,
          icon: Icons.password,
          suggestion: false,
          onSubmitted: (_) => _saveSudoPassword(controller.text),
        ),
      ),
      actions: [
        if (_hasStoredSudoPassword.value == true)
          Btn.text(
            text: libL10n.clear,
            onTap: () async {
              _setPendingSudoPassword(null);
              if (!mounted) return;
              context.popSheet();
            },
          ),
        Btn.cancel(onTap: context.popSheet),
        Btn.text(
          text: libL10n.save,
          onTap: () => _saveSudoPassword(controller.text),
        ),
      ],
    );
  }

  void _saveSudoPassword(String value) {
    if (value.isEmpty) {
      Toast.show(libL10n.empty);
      return;
    }
    _setPendingSudoPassword(value);
    if (!mounted) return;
    context.popSheet();
  }

  void _setCmdTypeDisabled(String display, bool disabled) {
    final next = {..._disabledCmdTypes.value};
    if (disabled) {
      next.add(display);
    } else {
      next.remove(display);
    }
    _disabledCmdTypes.value = next;
  }

  bool _isCmdGroupDisabled(Iterable<ShellCmdType> cmdTypes) {
    final disabled = _disabledCmdTypes.value;
    return cmdTypes.every((cmdType) => disabled.contains(cmdType.displayName));
  }

  void _setCmdGroupDisabled(Iterable<ShellCmdType> cmdTypes, bool disabled) {
    final next = {..._disabledCmdTypes.value};
    for (final cmdType in cmdTypes) {
      if (disabled) {
        next.add(cmdType.displayName);
      } else {
        next.remove(cmdType.displayName);
      }
    }
    _disabledCmdTypes.value = next;
  }

  String _cmdTypeTitle(ShellCmdType cmdType) {
    return switch (cmdType) {
      StatusCmdType.disk ||
      BSDStatusCmdType.disk ||
      WindowsStatusCmdType.disk => libL10n.disk,
      _ => cmdType.name,
    };
  }

  void _onTapCustomItem() async {
    final spi = this.spi;
    if (spi == null) {
      Toast.show('${libL10n.save} ${libL10n.server}');
      return;
    }
    await CustomCmdsPage.route.go(context, SpiRequiredArgs(spi));
  }

  void _onTapDisabledCmdTypes() async {
    final allCmdTypes = ShellCmdType.all;
    allCmdTypes.remove(StatusCmdType.time);
    await _showCmdTypesDialog(allCmdTypes);
  }

  Future<void> _showCmdTypesDialog(Set<ShellCmdType> allCmdTypes) {
    return showRowsSheet<void>(
      context,
      title: '${libL10n.disabled} ${libL10n.cmd}',
      rows: (_) => [
        for (final cmdType in allCmdTypes)
          _disabledCmdTypes.listenVal((disabled) {
            final display = cmdType.displayName;
            return CheckboxListTile(
              secondary: Icon(cmdType.sysType.icon, size: 20),
              title: Text(_cmdTypeTitle(cmdType)),
              subtitle: Text(display, style: UIs.text12Grey),
              value: disabled.contains(display),
              onChanged: (value) {
                if (value == null) return;
                _setCmdTypeDisabled(display, value);
              },
            );
          }),
      ],
      actions: (_) => Btnx.oks,
    );
  }

  void _openSection(ServerEditSection section) {
    switch (section) {
      case ServerEditSection.pve:
        _keepLocalPve.value = true;
        _pve.ensureLocalAddr();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final ctx = _pve.key.currentContext;
          final object = ctx?.findRenderObject();
          if (ctx == null || !ctx.mounted || object == null) return;
          Scrollable.maybeOf(ctx)?.position.ensureVisible(
            object,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutCubic,
          );
        });
    }
  }

  bool _credHasStoredPwd(Credential c) => switch (c) {
    SshCredential(:final pwd) => pwd != null && pwd.isNotEmpty,
    MonitorCredential(:final pwd) => pwd != null && pwd.isNotEmpty,
    ProxyCredential(:final pwd) => pwd != null && pwd.isNotEmpty,
    CloudflareCredential() => true,
  };

  void _initWithSpi(Spi spi) {
    _nameController.text = spi.name;

    final allNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final allCreds = {for (final c in Stores.credential.fetch()) c.id: c};
    final storedDraft = RouteDraftState.fromStored(
      spi,
      allNodes: allNodes,
      allCreds: allCreds,
    );
    if (spi.routes.isNotEmpty) {
      _initialOwnedCredentials = Map<String, Credential>.of(
        storedDraft.ownedCredentials,
      );
      _initialOwnedNodes = Map<String, Node>.of(storedDraft.ownedNodes);
    } else {
      _initialOwnedCredentials = null;
      _initialOwnedNodes = null;
    }
    _clearedPendingViaNodeIds.clear();
    _persistedCredIdsWithPwd
      ..clear()
      ..addAll([
        for (final c in storedDraft.ownedCredentials.values)
          if (_credHasStoredPwd(c)) c.id,
      ]);
    _routeDraft.value = storedDraft;
    final merged = storedDraft.mergedMaps(
      serverId: spi.id,
      storeNodes: allNodes,
      storeCreds: allCreds,
    );

    final simple = RouteDraftState.isSimple(
      serverId: spi.id,
      routes: storedDraft.routes,
      dialMode: storedDraft.dialMode,
      allNodes: merged.nodesById,
      allCreds: merged.credsById,
    );
    if (simple) {
      _advancedMode.value = false;
      _hydrateSimpleFromDraft(
        storedDraft,
        allNodes: merged.nodesById,
        allCreds: merged.credsById,
      );
    } else {
      _advancedMode.value = true;
    }

    _sshUsage.init(spi.sshUsage);

    _tags.value = spi.tags?.toSet() ?? {};
    _autoConnect.value = spi.autoConnect;

    final custom = spi.custom;
    if (custom != null) {
      _preferTempDevCtrl.text = custom.preferTempDev ?? '';
      _tempIsCelsius.value = custom.tempIsCelsius;
      _diskCountsNetwork.value = custom.diskCountsNetwork;
      _logoUrlCtrl.text = custom.logoUrl ?? '';
      _geoCtrl.text = custom.geo?.text ?? '';
    }

    _pve.init(Stores.pve.fetch(spi.id));
    _bmc.init(ref.read(bmcTargetsProvider).forServer(spi.id));
    _wol.init(spi.wolCfg);

    _storedSecrets.addAll(
      [
        _passwordController,
        ..._pve.secretControllers,
        ..._monitor.secretControllers,
        ..._wol.secretControllers,
      ].where((c) => c.text.isNotEmpty),
    );

    _env.value = spi.envs ?? {};
    _netDevCtrl.text = spi.custom?.netDev ?? '';
    _scriptDirCtrl.text = spi.custom?.scriptDir ?? '';
    _systemType.value = spi.customSystemType;

    final disabledCmdTypes = spi.disabledCmdTypes?.toSet() ?? {};
    final allAvailableCmdTypes = ShellCmdType.all.map((e) => e.displayName);
    disabledCmdTypes.removeWhere((e) => !allAvailableCmdTypes.contains(e));
    _disabledCmdTypes.value = disabledCmdTypes;

    _syncLocalOptionalRetention(force: true);
  }

  Future<void> _onTapPrivateKey(ValueNotifier<List<String>> keyIds) async {
    final pkis = ref.read(privateKeyProvider).keys;
    final liveIds = {for (final k in pkis) k.id};
    final initial = [
      for (final id in keyIds.value)
        if (liveIds.contains(id)) id,
    ];
    if (initial.length != keyIds.value.length) {
      keyIds.value = initial;
    }

    final scheme = Theme.of(context).colorScheme;
    final picked = await showRowsSheet<_KeyPickAction>(
      context,
      title: l10n.privateKey,
      header: keyIds.listenVal(
        (ids) => ids.length > _SshWidgets._kMaxRecommendedKeys
            ? _buildTooManyKeysWarning(padding: const EdgeInsets.only(bottom: 4))
            : UIs.placeholder,
      ),
      rows: (ctx) => [
        if (pkis.isEmpty)
          Padding(
            padding: const EdgeInsets.all(17),
            child: Text(libL10n.empty, style: UIs.textGrey),
          )
        else
          for (final pki in pkis)
            keyIds.listenVal((ids) {
              final order = ids.indexOf(pki.id);
              final selected = order >= 0;
              return SheetChoiceTile(
                leading: selected
                    ? Container(
                        width: 22,
                        height: 22,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: scheme.primary,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '${order + 1}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: scheme.onPrimary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      )
                    : const Icon(Icons.key),
                title: pki.name,
                selected: selected,
                action: Btn.icon(
                  text: libL10n.edit,
                  icon: const Icon(Icons.edit_outlined, size: 18),
                  onTap: () => Navigator.of(ctx).pop(_KeyPickEdit(pki)),
                ),
                onTap: () {
                  final next = List<String>.from(keyIds.value);
                  if (next.contains(pki.id)) {
                    next.remove(pki.id);
                  } else {
                    next.add(pki.id);
                    _keyPath.value = null;
                    _simpleIdentityFiles = const [];
                  }
                  keyIds.value = next;
                },
              );
            }),
        const Divider(height: 1),
        ListTile(
          leading: const Icon(Icons.add),
          title: Text(libL10n.add),
          onTap: () => Navigator.of(ctx).pop(const _KeyPickAdd()),
        ),
      ],
      actions: (ctx) => [
        keyIds.listenVal(
          (ids) => ids.isEmpty
              ? UIs.placeholder
              : Btn.text(
                  onTap: () => keyIds.value = const [],
                  text: libL10n.clear,
                ),
        ),
        Btn.ok(onTap: () => Navigator.of(ctx).pop()),
      ],
    );
    if (picked == null || !mounted) return;

    switch (picked) {
      case _KeyPickEdit(:final pki):
        await PrivateKeyEditPage.route.go(
          context,
          args: PrivateKeyEditPageArgs(pki: pki),
        );
        if (!mounted) return;
        final live = {for (final k in ref.read(privateKeyProvider).keys) k.id};
        keyIds.value = [
          for (final id in keyIds.value)
            if (live.contains(id)) id,
        ];
      case _KeyPickAdd():
        final created = await PrivateKeyEditPage.route.go(context);
        if (!mounted) return;
        final live = {for (final k in ref.read(privateKeyProvider).keys) k.id};
        final next = [
          for (final id in keyIds.value)
            if (live.contains(id)) id,
        ];
        if (created is PrivateKeyInfo &&
            live.contains(created.id) &&
            !next.contains(created.id)) {
          next.add(created.id);
          _keyPath.value = null;
          _simpleIdentityFiles = const [];
        }
        keyIds.value = next;
    }
  }
}

sealed class _KeyPickAction {
  const _KeyPickAction();
}

final class _KeyPickEdit extends _KeyPickAction {
  final PrivateKeyInfo pki;
  const _KeyPickEdit(this.pki);
}

final class _KeyPickAdd extends _KeyPickAction {
  const _KeyPickAdd();
}
