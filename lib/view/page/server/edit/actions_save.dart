part of 'edit.dart';

extension _SaveActions on _ServerEditPageState {
  /// Validates Simple-mode fields and builds a [RouteDraftState], returning
  /// `null` if validation fails.
  Future<RouteDraftState?> _validateSimpleDraft() async {
    final local = _local.value;
    final useSsh = !local && _useSsh.value;
    final useMonitor = !local && _useMonitorHttp.value;
    if (!local && !useSsh && !useMonitor) {
      Toast.error(l10n.routeErrNoEnabled);
      return null;
    }

    final ownedNodes = <String, Node>{};
    final ownedCreds = <String, rc.Credential>{};
    final routes = <ServerRoute>[];

    if (local) {
      final lid = _simpleLocalNodeId ??= RouteDraftState.newId();
      ownedNodes[lid] = LocalNode(id: lid, ownerServerId: _serverId);
      routes.add(ServerRoute(nodeId: lid));
    }

    SshNode? builtSshNode;
    TailcatNode? builtParkedTailcatNode;
    rc.SshCredential? builtSshCred;
    final hasParkedSsh = !useSsh && _ipController.text.trim().isNotEmpty;
    if (useSsh || hasParkedSsh) {
      final selectedKeyIds = _useKeyAuth.value ? _keyIds.value : const <String>[];
      final liveKeysById = {
        for (final k in ref.read(privateKeyProvider).keys) k.id: k,
      };
      if (useSsh && selectedKeyIds.any((id) => !liveKeysById.containsKey(id))) {
        Toast.show('${libL10n.invalid}: ${libL10n.key}');
        return null;
      }

      final host = _ipController.text.trim();
      if (useSsh && host.isEmpty) {
        Toast.show('${libL10n.empty} ${libL10n.host}');
        return null;
      }
      final verifiedTailcat = _verifiedTailcatAddress(host);
      if (useSsh && verifiedTailcat != null) {
        Toast.show(l10n.hostHintTailcatTip);
        return null;
      }
      if (useSsh && !_hostReg.hasMatch(host)) {
        Toast.show(l10n.invalidHostFormat);
        return null;
      }
      final rawPort = _portController.text.trim();
      final parsedPort = rawPort.isEmpty ? 22 : int.tryParse(rawPort);
      if (useSsh && (parsedPort == null || parsedPort < 1 || parsedPort > 65535)) {
        Toast.show('${libL10n.invalid}: ${libL10n.port}');
        return null;
      }
      final port = parsedPort;
      final hasKeyFile =
          _useKeyAuth.value &&
          selectedKeyIds.isEmpty &&
          _keyPath.value != null &&
          _simpleIdentityFiles.isNotEmpty;
      final hasAgent = _identityAgent != null;
      if (useSsh &&
          _passwordController.text.isEmpty &&
          selectedKeyIds.isEmpty &&
          !hasKeyFile &&
          !hasAgent) {
        final ok = await context.showSheet<bool>(
          title: libL10n.attention,
          child: Text(libL10n.askContinue(l10n.useNoPwd)),
          actions: Btnx.cancelRedOk,
        );
        if (ok != true || !mounted) return null;
      }

      if (host.isNotEmpty &&
          port != null &&
          port >= 1 &&
          port <= 65535 &&
          (verifiedTailcat != null || _hostReg.hasMatch(host))) {
        final cid = _simpleSshCredId ??= RouteDraftState.newId();
        final nid = _simpleSshNodeId ??= RouteDraftState.newId();
        final user = _usernameController.text.trim().selfNotEmptyOrNull ?? 'root';
        builtSshCred = rc.SshCredential(
          id: cid,
          ownerServerId: _serverId,
          user: user,
          pwd: _passwordController.text.selfNotEmptyOrNull,
          keyIds: selectedKeyIds.where(liveKeysById.containsKey).toList(),
          identityFiles: hasKeyFile ? _simpleIdentityFiles : const [],
          identityAgent: _identityAgent,
          forwardAgent: sshAgentSupported
              ? (_useAgent.value ? _forwardAgent.value : false)
              : _forwardAgent.value,
        );
        String? parkedViaId;
        if (verifiedTailcat != null) {
          final tcId = RouteDraftState.newId();
          builtParkedTailcatNode = TailcatNode(
            id: tcId,
            ownerServerId: _serverId,
            address: verifiedTailcat,
          );
          parkedViaId = tcId;
        }
        builtSshNode = SshNode(
          id: nid,
          ownerServerId: _serverId,
          host: verifiedTailcat != null ? TailcatNode.displayHost : host,
          port: port,
          credentialId: cid,
          via: parkedViaId,
          alias: _simpleSshAlias,
        );
      }
    }

    MonitorNode? builtMonitorNode;
    rc.MonitorCredential? builtMonitorCred;
    final hasParkedMonitor =
        !useMonitor && _monitor.addrCtrl.text.trim().isNotEmpty;
    if (useMonitor || hasParkedMonitor) {
      final rawUrl = _monitor.addrCtrl.text.trim();
      final uri = Uri.tryParse(rawUrl);
      if (useMonitor &&
          (uri == null ||
              (uri.scheme != 'http' && uri.scheme != 'https') ||
              uri.host.isEmpty)) {
        Toast.show(libL10n.invalidUrl);
        return null;
      }
      if (uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty) {
        final cid = _simpleMonitorCredId ??= RouteDraftState.newId();
        final nid = _simpleMonitorNodeId ??= RouteDraftState.newId();
        builtMonitorCred = rc.MonitorCredential(
          id: cid,
          ownerServerId: _serverId,
          pwd: _monitor.pwdCtrl.text.selfNotEmptyOrNull,
        );
        builtMonitorNode = MonitorNode(
          id: nid,
          ownerServerId: _serverId,
          url: uri,
          credentialId: cid,
          certSha256: _monitor.pinnedCertForCurrentAddr,
          allowInsecure: _monitor.allowInsecure.value,
        );
      }
    }

    for (final method in _methodOrder) {
      switch (method) {
        case _Method.ssh:
          if (builtSshNode != null && builtSshCred != null) {
            if (builtParkedTailcatNode != null) {
              ownedNodes[builtParkedTailcatNode.id] = builtParkedTailcatNode;
            }
            ownedCreds[builtSshCred.id] = builtSshCred;
            ownedNodes[builtSshNode.id] = builtSshNode;
            routes.add(ServerRoute(nodeId: builtSshNode.id, enabled: useSsh));
          }
        case _Method.monitorHttp:
          if (builtMonitorNode != null && builtMonitorCred != null) {
            ownedCreds[builtMonitorCred.id] = builtMonitorCred;
            ownedNodes[builtMonitorNode.id] = builtMonitorNode;
            routes.add(
              ServerRoute(nodeId: builtMonitorNode.id, enabled: useMonitor),
            );
          }
      }
    }

    return RouteDraftState(
      routes: routes,
      ownedNodes: ownedNodes,
      ownedCredentials: ownedCreds,
      clearedPendingViaNodeIds: Set<String>.of(_clearedPendingViaNodeIds),
    );
  }

  Future<void> _onSave() async {
    if (_saving.value) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _saving.value = true;
    try {
      await _onSaveBody();
    } finally {
      if (mounted) _saving.value = false;
    }
  }

  Future<void> _onSaveBody() async {
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final storeCreds = {for (final c in Stores.credential.fetch()) c.id: c};

    final RouteDraftState rawDraft;
    if (_advancedMode.value) {
      rawDraft = _routeDraft.value;
    } else {
      final validated = await _validateSimpleDraft();
      if (validated == null || !mounted) return;
      rawDraft = validated;
    }

    final pruned = rawDraft
        .rekeyCollidingPendingTailscale(storeNodes)
        .draft
        .pruned(storeNodes);
    final merged = pruned.mergedMaps(
      serverId: _serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );

    // Validate endpoint syntax for enabled owned nodes across both modes
    // (Simple -> Advanced switch is intentionally lenient for half-typed hosts).
    for (final r in pruned.routes) {
      if (!r.enabled) continue;
      final n = pruned.ownedNodes[r.nodeId];
      if (n is SshNode) {
        final viaNode = n.via == null ? null : merged.nodesById[n.via];
        if (viaNode is! TailcatNode) {
          final host = n.host.trim();
          if (host.isEmpty ||
              !SshProxy.isValidHost(SshProxy.stripBrackets(host))) {
            Toast.show(l10n.invalidHostFormat);
            return;
          }
        }
        if (n.port < 1 || n.port > 65535) {
          Toast.show('${libL10n.invalid}: ${libL10n.port}');
          return;
        }
      } else if (n is MonitorNode) {
        if ((n.url.scheme != 'http' && n.url.scheme != 'https') ||
            n.url.host.isEmpty) {
          Toast.show(libL10n.invalidUrl);
          return;
        }
      }
    }

    // Validate optional subsystems (Geo, PVE, BMC, WoL).
    final geoText = _geoCtrl.text.trim();
    final GeoCoord? geo;
    if (geoText.isEmpty) {
      geo = null;
    } else {
      geo = GeoCoord.tryParse(geoText);
      if (geo == null) {
        Toast.show('${libL10n.invalid}: ${libL10n.location}');
        return;
      }
    }

    final primarySshCred = pruned.primarySshCredential(
      allNodes: merged.nodesById,
      allCreds: merged.credsById,
    );
    final pveSshCred =
        primarySshCred ??
        pruned.primarySshCredential(
          allNodes: merged.nodesById,
          allCreds: merged.credsById,
          includeDisabled: true,
        );
    final liveKeyIds = {
      for (final k in ref.read(privateKeyProvider).keys) k.id,
    };
    final liveSshKeyId = pveSshCred?.keyIds.firstWhereOrNull(
      liveKeyIds.contains,
    );
    final PveConfig? pve;
    switch (_pve.validate(
      hasSshUser: pveSshCred != null,
      sshKeyId: liveSshKeyId,
      stored: Stores.pve.fetch(_serverId),
    )) {
      case SectionValid(:final value):
        pve = value;
      case SectionInvalid(:final error):
        Toast.show(switch (error) {
          PveValidationError.missingSshUser =>
            '${libL10n.empty} ${libL10n.user}: ${l10n.pveAuthToken}',
          PveValidationError.invalidTokenId => l10n.pveTokenIdInvalid,
          PveValidationError.missingTokenSecret =>
            '${libL10n.empty} ${l10n.pveTokenSecret}',
        });
        return;
    }

    final BmcCfg? bmc;
    switch (_bmc.validate()) {
      case SectionValid(:final value):
        bmc = value;
      case SectionInvalid(:final error):
        Toast.show(switch (error) {
          BmcValidationError.invalidAddr => l10n.bmcAddrInvalid,
          BmcValidationError.missingAccount =>
            '${libL10n.empty} ${l10n.bmcAccount}',
        });
        return;
    }

    final WakeOnLanCfg? wol;
    switch (_wol.validate()) {
      case SectionValid(:final value):
        wol = value;
      case SectionInvalid(:final error):
        Toast.error(libL10n.fail, body: error?.toString());
        return;
    }

    final hasDirectSsh = pruned.hasDirectSshRoute(merged.nodesById);
    final SshUsage sshUsage;
    switch (_sshUsage.validate(
      hasDirectSsh: hasDirectSsh,
      existing: spi?.sshUsage,
    )) {
      case SectionValid(:final value):
        sshUsage = value;
      case SectionInvalid(:final error):
        Toast.error(
          libL10n.fail,
          body: switch (error) {
            SshUsageValidationError.invalidMoshPort =>
              '${l10n.moshUdpPort}: 60000:61000',
            SshUsageValidationError.invalidMoshServerPath =>
              l10n.moshServerPath,
          },
        );
        return;
    }

    final custom = ServerCustom(
      preferTempDev: _preferTempDevCtrl.text.selfNotEmptyOrNull,
      tempIsCelsius: _tempIsCelsius.value,
      logoUrl: _logoUrlCtrl.text.selfNotEmptyOrNull,
      netDev: _netDevCtrl.text.selfNotEmptyOrNull,
      scriptDir: _scriptDirCtrl.text.selfNotEmptyOrNull,
      geo: geo,
      diskCountsNetwork: _diskCountsNetwork.value,
    );

    final defaultName = pruned.defaultServerName(
      allNodes: merged.nodesById,
      localHostname: Platform.localHostname,
    );
    final nameBeforeWait = _nameController.text;
    final draftBeforeWait = _routeDraft.value;

    // Fetch best-effort Tailscale peer lists for save-time peer warning check.
    final basePlanner = Stores.server.routePlanner();
    final referencedTsIds = pruned.referencedTailscaleAccountIds(
      merged.nodesById,
    );
    final referencedTsAccounts = [
      for (final id in referencedTsIds)
        ?basePlanner.tailscaleAccountsById[id],
    ];
    final peerMap = referencedTsAccounts.isEmpty
        ? null
        : await TailscaleManager.shared.peerAddressesForSave(
            referencedTsAccounts,
          );
    // The plaintext check needs the same proof the dialer uses: tailnet IPs
    // and MagicDNS names, never bare host names.
    final plaintextPeerMap = referencedTsAccounts.isEmpty
        ? null
        : TailscaleManager.shared.cachedSafePeerHostsFor(referencedTsAccounts);
    if (!mounted) return;
    // If the user edited the name or route draft while awaiting Tailscale peer
    // lists, stay on the form so edits are never silently discarded.
    if (_nameController.text != nameBeforeWait ||
        !identical(_routeDraft.value, draftBeforeWait)) {
      return;
    }

    final draftSpi = Spi(
      id: _serverId,
      name: _nameController.text.isNotEmpty ? _nameController.text : defaultName,
      routes: pruned.routes,
      dialMode: pruned.dialMode,
      sshUsage: sshUsage.isDefault ? null : sshUsage,
      tags: _tags.value.isEmpty ? null : _tags.value.toList(),
      autoConnect: _autoConnect.value,
      custom: custom,
      wolCfg: wol,
      envs: _env.value.isEmpty ? null : _env.value,
      customSystemType: _systemType.value,
      disabledCmdTypes: _disabledCmdTypes.value.isEmpty
          ? null
          : _disabledCmdTypes.value.toList(),
      createdAt: switch (widget.args?.spi) {
        final existing? =>
          existing.createdAt ?? Spi.tryDecodeShortIdCreatedAtMs(_serverId),
        null =>
          Spi.tryDecodeShortIdCreatedAtMs(_serverId) ??
              DateTime.now().millisecondsSinceEpoch,
      },
    );

    final planner = pruned.buildPlanner(
      serverId: _serverId,
      basePlanner: basePlanner,
      tailscalePeersByAccountId: peerMap,
    );
    final validation = planner.validate(
      draftSpi,
      requireEnabledDestination: true,
    );
    if (!validation.isValid) {
      Toast.error(routeValidationErrorMessage(validation.errors.first));
      return;
    }

    if (validation.warnings.isNotEmpty) {
      final action = await confirmRouteSaveWarnings(
        context,
        validation.warnings,
        nodesById: merged.nodesById,
        tailscaleAccountsById: basePlanner.tailscaleAccountsById,
        canSwitchThroughServer: (nodeId) =>
            pruned.ownedNodes.containsKey(nodeId),
      );
      if (!mounted) return;
      switch (action) {
        case RouteSaveWarningCancel():
          return;
        case RouteSaveWarningSwitchThroughServer(:final nodeId):
          await _switchNodeHopThroughServer(nodeId);
          return;
        case RouteSaveWarningProceed():
          break;
      }
    }

    final saved = await _persist(
      draftSpi,
      ownedCredentials: pruned.ownedCredentials.values.toList(),
      ownedNodes: pruned.ownedNodes.values.toList(),
      pendingTailscaleNodes: pruned.pendingTailscaleNodes,
      clearedPendingViaNodeIds: pruned.clearedPendingViaNodeIds,
      oldNodes: storeNodes,
      nextNodes: merged.nodesById,
      pve: pve,
      bmc: bmc,
    );
    if (!saved || !mounted) return;
    _switchUndo.value = null;
    if (pruned.pendingTailscaleNodes.isNotEmpty) {
      ref.read(routeNodesProvider.notifier).reload();
    }

    _reportSaved(
      pruned: pruned,
      mergedNodes: merged.nodesById,
      primarySshCred: primarySshCred,
      geo: geo,
      pve: pve,
      bmc: bmc,
      wol: wol,
    );

    // Warn when an enabled Monitor route uses plaintext HTTP that needs the
    // per-server opt-in. [plaintextPeerMap] is the save-time snapshot of what
    // proves a tailnet peer: an account it does not name is not known yet, and
    // warns about nothing.
    final needsInsecureOptIn = pruned.routes.any((r) {
      if (!r.enabled) return false;
      final n = merged.nodesById[r.nodeId];
      return n is MonitorNode &&
          n.needsInsecureOptInVia(
            n.via == null ? null : merged.nodesById[n.via],
            tailscalePeerHostsByAccountId: plaintextPeerMap,
          );
    });
    if (needsInsecureOptIn) {
      Toast.warn(
        l10n.monitorHttpsRequired,
        body: l10n.monitorAllowInsecureHttpTip,
      );
    }
    context.pop();
  }

  Future<bool> _persist(
    Spi nextSpi, {
    required List<rc.Credential> ownedCredentials,
    required List<Node> ownedNodes,
    Map<String, TailscaleNode> pendingTailscaleNodes = const {},
    Set<String> clearedPendingViaNodeIds = const {},
    required Map<String, Node> oldNodes,
    required Map<String, Node> nextNodes,
    required PveConfig? pve,
    required BmcCfg? bmc,
  }) async {
    final sudoPassword = _pendingSudoPassword;
    final updateSudoPassword = _sudoPasswordDirty;
    final authoredCommands = _routeDraft.value.authoredProxyCommands;
    final toApprove = <CommandNode>[
      for (final n in ownedNodes)
        if (n is CommandNode &&
            authoredCommands[n.id] == n.command &&
            !ProxyCommandTrust.isApproved(n.id, n.command))
          n,
    ];
    final previousApprovals = toApprove.isEmpty
        ? const <String, String?>{}
        : () {
            final current = ProxyCommandTrust.loadAll();
            return {for (final n in toApprove) n.id: current[n.id]};
          }();
    if (toApprove.isNotEmpty) {
      await ProxyCommandTrust.approveNodes(toApprove);
    }
    try {
      await ref.read(serversProvider.notifier).save(
        spi,
        nextSpi,
        expectedOwnedCredentials: _initialOwnedCredentials,
        expectedOwnedNodes: _initialOwnedNodes,
        ownedCredentials: ownedCredentials,
        ownedNodes: ownedNodes,
        pendingTailscaleNodes: pendingTailscaleNodes,
        clearedPendingViaNodeIds: clearedPendingViaNodeIds,
        pve: PveSectionState.keepPinFor(
          pve,
          oldSpi: spi,
          nextSpi: nextSpi,
          oldNodes: oldNodes,
          nextNodes: nextNodes,
        ),
        bmc: bmc,
        sudoPassword: sudoPassword,
        updateSudoPassword: updateSudoPassword,
      );
      if (updateSudoPassword && _pendingSudoPassword == sudoPassword) {
        _sudoPasswordDirty = false;
        _refreshStoredSudoPasswordState();
      }
    } on RouteValidationException catch (e) {
      await ProxyCommandTrust.restoreDigests(previousApprovals);
      if (mounted && e.errors.isNotEmpty) {
        Toast.error(routeValidationErrorMessage(e.errors.first));
      }
      return false;
    } on DuplicateServerIdException catch (e) {
      await ProxyCommandTrust.restoreDigests(previousApprovals);
      if (mounted) Toast.show('${l10n.sameIdServerExist}: ${e.id}');
      return false;
    } on DuplicateNameException catch (e) {
      await ProxyCommandTrust.restoreDigests(previousApprovals);
      if (mounted) Toast.error(l10n.nameAlreadyExistsFmt(e.name));
      return false;
    } catch (e, s) {
      await ProxyCommandTrust.restoreDigests(previousApprovals);
      if (mounted) context.showErrSheet(e, s);
      return false;
    }
    return true;
  }

  void _reportSaved({
    required RouteDraftState pruned,
    required Map<String, Node> mergedNodes,
    required rc.SshCredential? primarySshCred,
    required GeoCoord? geo,
    required PveConfig? pve,
    required BmcCfg? bmc,
    required WakeOnLanCfg? wol,
  }) {
    final enabledNodes = [
      for (final r in pruned.routes)
        if (r.enabled) ?mergedNodes[r.nodeId],
    ];
    final hasLocal = enabledNodes.any((n) => n is LocalNode);
    final hasSsh = enabledNodes.any((n) => n is SshNode);
    final hasMonitor = enabledNodes.any((n) => n is MonitorNode);
    final hasHop = enabledNodes.any((n) => n.via != null);

    String auth() {
      if (primarySshCred == null) return 'none';
      if (primarySshCred.keyIds.isNotEmpty ||
          primarySshCred.identityFiles.isNotEmpty) {
        return 'key';
      }
      if (primarySshCred.pwd?.isNotEmpty == true) return 'password';
      if (primarySshCred.identityAgent != null) return 'agent';
      return 'none';
    }

    Diag.crumb(
      SbDiag.server,
      'edit saved',
      data: {
        'mode': spi == null ? 'new' : 'existing',
        'editor': _advancedMode.value ? 'advanced' : 'simple',
        'routeCount': '${pruned.routes.length}',
        'transport': hasLocal
            ? 'local'
            : hasSsh && hasMonitor
            ? 'both'
            : hasMonitor
            ? 'monitor'
            : 'ssh',
        'auth': auth(),
        'via': hasHop ? 'hop' : 'direct',
        'pve': pve == null ? 'no' : 'yes',
        'bmc': bmc == null ? 'no' : 'yes',
        'wol': wol == null ? 'no' : 'yes',
        'geo': geo == null ? 'no' : 'yes',
      },
    );
  }
}
