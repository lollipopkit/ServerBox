part of 'edit.dart';

/// Only permit ipv4 / ipv6 / domain chars (including IPv6 zone identifier like %en0)
final _hostReg = RegExp(r'^[a-zA-Z0-9\.\-_:%;]+$');

extension _RouteActions on _ServerEditPageState {
  String? get _identityAgent {
    if (!sshAgentSupported) return _simpleHiddenIdentityAgent;
    if (!_useAgent.value) return null;
    return _identityAgentCtrl.text.trim().selfNotEmptyOrNull ??
        SshCredential.authSock;
  }

  Iterable<ShellCmdType> get _diskInfoCmdTypes => const [
    StatusCmdType.disk,
    BSDStatusCmdType.disk,
    WindowsStatusCmdType.disk,
  ];

  void _refreshStoredSudoPasswordState() {
    if (!mounted) return;
    _pendingSudoPassword ??= SudoPassword.saved(_serverId);
    _hasStoredSudoPassword.value =
        _pendingSudoPassword != null && _pendingSudoPassword!.isNotEmpty;
  }

  Future<bool> Function() _revealStored(TextEditingController ctrl) =>
      () async {
        if (!_storedSecrets.contains(ctrl)) return true;
        return AppAuth.confirm();
      };

  void _setPendingSudoPassword(String? value) {
    _pendingSudoPassword = value;
    _sudoPasswordDirty = true;
    _hasStoredSudoPassword.value = value != null && value.isNotEmpty;
    // Always notify EditGuard even when replacing an already-stored password
    // (`true -> true`), which does not trigger `_hasStoredSudoPassword`.
    _sudoPasswordRev.value++;
  }

  bool get _isLocalSelected {
    if (!_advancedMode.value) return _local.value;
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final draft = _routeDraft.value;
    final merged = draft.mergedMaps(
      serverId: _serverId,
      storeNodes: storeNodes,
      storeCreds: const {},
    );
    return draft.routes.any(
      (r) => r.enabled && merged.nodesById[r.nodeId] is LocalNode,
    );
  }

  void _onRouteSelectionChanged() => _syncLocalOptionalRetention();

  /// Captures which non-local optional sections already hold data when entering
  /// local mode so existing or synced configurations stay editable instead of
  /// vanishing mid-edit or being silently hidden.
  void _syncLocalOptionalRetention({bool force = false}) {
    final isLocal = _isLocalSelected;
    if (force || (isLocal && !_wasLocalSelected)) {
      if (isLocal) {
        _keepLocalPve.value =
            _pve.hasAnyInput ||
            (force && widget.args?.section == ServerEditSection.pve);
        _keepLocalBmc.value = _bmc.hasAnyInput;
        _keepLocalWol.value = _wol.hasAnyInput;
      }
    }
    _wasLocalSelected = isLocal;
  }

  void _clearLocalPve() {
    _pve.clear();
    _storedSecrets.removeAll(_pve.secretControllers);
    _keepLocalPve.value = false;
  }

  void _clearLocalBmc() {
    _bmc.clear();
    _keepLocalBmc.value = false;
  }

  void _clearLocalWol() {
    _wol.clear();
    _storedSecrets.removeAll(_wol.secretControllers);
    _keepLocalWol.value = false;
  }

  bool get _hasAnySshConfigured {
    if (!_advancedMode.value) return _useSsh.value && !_local.value;
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final storeCreds = {for (final c in Stores.credential.fetch()) c.id: c};
    final draft = _routeDraft.value;
    final merged = draft.mergedMaps(
      serverId: _serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );
    return draft.primarySshCredential(
          allNodes: merged.nodesById,
          allCreds: merged.credsById,
        ) !=
        null;
  }

  /// Whether any SSH route (enabled or disabled) provides a credential for PVE
  /// password login, matching `PveBackend.of`.
  bool get _hasPveSshCredential {
    if (!_advancedMode.value) {
      return !_local.value && _ipController.text.trim().isNotEmpty;
    }
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final storeCreds = {for (final c in Stores.credential.fetch()) c.id: c};
    final draft = _routeDraft.value;
    final merged = draft.mergedMaps(
      serverId: _serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );
    return draft.primarySshCredential(
          allNodes: merged.nodesById,
          allCreds: merged.credsById,
          includeDisabled: true,
        ) !=
        null;
  }

  bool get _isMoshBlockedByRoute {
    if (!_advancedMode.value) return _local.value || !_useSsh.value;
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    return !_routeDraft.value.hasDirectSshRoute(storeNodes);
  }

  /// Extracts and verifies a Tailcat `tc...` address from [raw] when Tailcat
  /// is available on this platform, returning `null` otherwise.
  String? _verifiedTailcatAddress(String raw) {
    if (!_tailcatAvailable) return null;
    final parsed = TailcatAddress.extractFromQr(raw);
    if (parsed == null) return null;
    if (!TailscaleManager.shared.verifyTailcatAddressIfAvailable(parsed)) {
      return null;
    }
    return parsed;
  }

  /// Validates Simple-mode SSH port and Monitor URL before materializing into
  /// Advanced mode so malformed or schemeless fields are never silently dropped.
  bool _validateSimpleBeforeAdvanced({bool allowSchemelessMonitor = false}) {
    if (!_local.value && _useSsh.value) {
      final rawPort = _portController.text.trim();
      if (rawPort.isNotEmpty) {
        final parsed = int.tryParse(rawPort);
        if (parsed == null || parsed < 1 || parsed > 65535) {
          Toast.show('${libL10n.invalid}: ${libL10n.port}');
          return false;
        }
      }
    }
    if (!_local.value && _useMonitorHttp.value) {
      final rawUrl = _monitor.addrCtrl.text.trim();
      if (rawUrl.isNotEmpty) {
        final uri = allowSchemelessMonitor
            ? parseMonitorCandidateUri(rawUrl)
            : Uri.tryParse(rawUrl);
        if (uri == null ||
            (uri.scheme != 'http' && uri.scheme != 'https') ||
            uri.host.isEmpty) {
          Toast.show(libL10n.invalidUrl);
          return false;
        }
      }
    }
    return true;
  }

  /// Switches between Simple and Advanced route editing modes.
  void _switchMode(bool toAdvanced) {
    if (toAdvanced == _advancedMode.value || _switchingMode) return;
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final storeCreds = {for (final c in Stores.credential.fetch()) c.id: c};

    if (toAdvanced) {
      if (_simpleNeedsDirectHost.value &&
          _useSsh.value &&
          !_local.value &&
          _ipController.text.trim().isEmpty) {
        Toast.info(l10n.routeFlattenTailcatHint);
        return;
      }
      if (!_validateSimpleBeforeAdvanced()) return;
      _switchUndo.value = null;
      _advancedSwitchUndo.value = null;
      _simpleNeedsDirectHost.value = false;
      _commitAdvancedDraft(_materializeSimpleDraftLenient());
      return;
    }

    final draft = _routeDraft.value;
    _advancedSwitchUndo.value = null;
    final merged = draft.mergedMaps(
      serverId: _serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );
    if (RouteDraftState.isSimple(
      serverId: _serverId,
      routes: draft.routes,
      dialMode: draft.dialMode,
      allNodes: merged.nodesById,
      allCreds: merged.credsById,
    )) {
      _switchUndo.value = null;
      _clearedPendingViaNodeIds.addAll(draft.clearedPendingViaNodeIds);
      _simpleNeedsDirectHost.value = false;
      _hydrateSimpleFromDraft(
        draft,
        allNodes: merged.nodesById,
        allCreds: merged.credsById,
      );
      _advancedMode.value = false;
      return;
    }

    final tsAccounts = {
      for (final a in ref.read(tailscaleAccountProvider).accounts) a.id: a,
    };
    final serversById = ref.read(serversProvider).servers;

    if (draft.routes.length <= 1) {
      final result = RouteDraftState.flattenRouteForSimple(
        serverId: _serverId,
        sourceDraft: draft,
        route: draft.routes.firstOrNull,
        allNodes: merged.nodesById,
        allCreds: merged.credsById,
        tsAccounts: tsAccounts,
        serversById: serversById,
      );
      _applyFlattenToSimple(
        result,
        previousDraft: draft,
        previousClearedPending: Set<String>.of(_clearedPendingViaNodeIds),
        storeNodes: storeNodes,
        storeCreds: storeCreds,
        keptLabel: null,
        droppedCount: 0,
      );
      return;
    }

    unawaited(
      _pickRouteAndSwitchToSimple(
        draft: draft,
        merged: merged,
        tsAccounts: tsAccounts,
        serversById: serversById,
      ),
    );
  }

  Future<void> _pickRouteAndSwitchToSimple({
    required RouteDraftState draft,
    required ({
      Map<String, Node> nodesById,
      Map<String, Credential> credsById,
    })
    merged,
    required Map<String, TailscaleAccount> tsAccounts,
    required Map<String, Spi> serversById,
  }) async {
    _switchingMode = true;
    final ServerRoute? picked;
    try {
      picked = await showKeepOneRouteSheet(
        context,
        serverId: _serverId,
        draft: draft,
        allNodes: merged.nodesById,
        allCreds: merged.credsById,
        tsAccounts: tsAccounts,
        serversById: serversById,
      );
    } finally {
      _switchingMode = false;
    }
    if (picked == null || !mounted || !_advancedMode.value) return;
    if (!identical(_routeDraft.value, draft)) return;

    // Re-read stores after the async sheet so concurrent edits to shared objects
    // are not overwritten with stale snapshots.
    final freshStoreNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final freshStoreCreds = {
      for (final c in Stores.credential.fetch()) c.id: c,
    };
    final freshMerged = draft.mergedMaps(
      serverId: _serverId,
      storeNodes: freshStoreNodes,
      storeCreds: freshStoreCreds,
    );
    final freshTsAccounts = {
      for (final a in ref.read(tailscaleAccountProvider).accounts) a.id: a,
    };
    final freshServersById = ref.read(serversProvider).servers;

    final result = RouteDraftState.flattenRouteForSimple(
      serverId: _serverId,
      sourceDraft: draft,
      route: picked,
      allNodes: freshMerged.nodesById,
      allCreds: freshMerged.credsById,
      tsAccounts: freshTsAccounts,
      serversById: freshServersById,
    );
    final node = freshMerged.nodesById[picked.nodeId];
    final keptLabel = node == null
        ? picked.nodeId
        : RouteDraftState.describeNode(
            node,
            allCreds: freshMerged.credsById,
            tsAccounts: freshTsAccounts,
            serversById: freshServersById,
          );
    _applyFlattenToSimple(
      result,
      previousDraft: draft,
      previousClearedPending: Set<String>.of(_clearedPendingViaNodeIds),
      storeNodes: freshStoreNodes,
      storeCreds: freshStoreCreds,
      keptLabel: keptLabel,
      droppedCount: draft.routes.length - 1,
    );
  }

  void _applyFlattenToSimple(
    RouteFlattenResult result, {
    required RouteDraftState previousDraft,
    required Set<String> previousClearedPending,
    required Map<String, Node> storeNodes,
    required Map<String, Credential> storeCreds,
    required String? keptLabel,
    required int droppedCount,
  }) {
    final prevNeedsDirectHost = _simpleNeedsDirectHost.value;
    final prevHadSshSecret = _storedSecrets.contains(_passwordController);
    final prevHadMonSecret = _storedSecrets.contains(_monitor.pwdCtrl);

    _clearedPendingViaNodeIds
      ..clear()
      ..addAll(result.draft.clearedPendingViaNodeIds);
    _routeDraft.value = result.draft;
    final nextMerged = result.draft.mergedMaps(
      serverId: _serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );
    String? addedPersistedCredId;
    if (result.clonedFromCredId case final origId?) {
      final origCred = storeCreds[origId];
      if (origCred != null && _credHasStoredPwd(origCred)) {
        final clonedCred = result.draft.ownedCredentials.values
            .firstWhereOrNull(
              (c) =>
                  (c is SshCredential || c is MonitorCredential) &&
                  _credHasStoredPwd(c),
            );
        // Track cloned saved-password IDs before hydrating so protection
        // survives subsequent Simple <-> Advanced round trips on the draft.
        if (clonedCred != null && _persistedCredIdsWithPwd.add(clonedCred.id)) {
          addedPersistedCredId = clonedCred.id;
        }
      }
    }
    _hydrateSimpleFromDraft(
      result.draft,
      allNodes: nextMerged.nodesById,
      allCreds: nextMerged.credsById,
    );
    _simpleNeedsDirectHost.value = result.needsDirectHost;
    _advancedMode.value = false;

    final seenLabels = <String>{};
    final changeParts = [
      for (final c in result.changes)
        if (seenLabels.add(routeFlattenChangeLabel(c)))
          routeFlattenChangeLabel(c),
    ];
    final title = droppedCount > 0 && keptLabel != null
        ? l10n.routeSwitchSimpleDoneMulti(keptLabel, droppedCount)
        : l10n.routeSwitchSimpleDone;
    final detail = changeParts.isEmpty ? null : changeParts.join(' · ');

    if (droppedCount > 0 || !result.isLossless) {
      _switchUndo.value = _SwitchSimpleUndo(
        title: title,
        detail: detail,
        previousDraft: previousDraft,
        previousClearedPending: previousClearedPending,
        previousNeedsDirectHost: prevNeedsDirectHost,
        previousHadSshSecret: prevHadSshSecret,
        previousHadMonSecret: prevHadMonSecret,
        addedPersistedCredId: addedPersistedCredId,
      );
    } else {
      _switchUndo.value = null;
    }
  }

  void _undoSwitchToSimple() {
    final snap = _switchUndo.value;
    if (snap == null || _advancedMode.value) return;
    _switchUndo.value = null;
    _clearedPendingViaNodeIds
      ..clear()
      ..addAll(snap.previousClearedPending);
    _routeDraft.value = snap.previousDraft;
    _simpleNeedsDirectHost.value = snap.previousNeedsDirectHost;
    if (snap.previousHadSshSecret) {
      _storedSecrets.add(_passwordController);
    } else {
      _storedSecrets.remove(_passwordController);
    }
    if (snap.previousHadMonSecret) {
      _storedSecrets.add(_monitor.pwdCtrl);
    } else {
      _storedSecrets.remove(_monitor.pwdCtrl);
    }
    if (snap.addedPersistedCredId case final id?) {
      _persistedCredIdsWithPwd.remove(id);
    }
    _advancedMode.value = true;
  }

  String? _currentCloudflareTargetHost() {
    final text = _ipController.text;
    return parseCloudflaredCommand(text)?.host ??
        normalizeCloudflareProbeHost(text);
  }

  void _onSshHostChanged() {
    final current = _currentCloudflareTargetHost();
    if (_cfVerifiedApp.value case final verified? when verified.host != current) {
      _cfVerifiedApp.value = null;
    }
    if (_cfProbing.value && _cfProbingHost != current) {
      _cancelSimpleCloudflareProbe();
    }
    final dismissed = _dismissedSshHintKey.value;
    if (dismissed != null) {
      final hint = detectSshHostHint(
        _ipController.text,
        verifiedCloudflare: _cfVerifiedApp.value,
        tailcatAvailable: _tailcatAvailable,
        verifyTailcatAddress:
            TailscaleManager.shared.verifyTailcatAddressIfAvailable,
      );
      if (hint?.key != dismissed) {
        _dismissedSshHintKey.value = null;
      }
    }
  }

  void _onMonitorAddrChanged() {
    final dismissed = _dismissedMonHintKey.value;
    if (dismissed != null) {
      final hint = detectMonitorUrlHint(_monitor.addrCtrl.text);
      if (hint?.key != dismissed) {
        _dismissedMonHintKey.value = null;
      }
    }
  }

  void _cancelSimpleCloudflareProbe() {
    _cfProbeSeq++;
    _cfProbingHost = null;
    if (_cfProbing.value) _cfProbing.value = false;
  }

  Future<void> _probeSimpleCloudflareHost(String rawHost) async {
    if (_cfProbing.value) return;
    final cmdHost = parseCloudflaredCommand(rawHost)?.host;
    final host = cmdHost ?? normalizeCloudflareProbeHost(rawHost);
    if (host == null || !isPublicCloudflareProbeHost(host)) return;

    final seq = ++_cfProbeSeq;
    _cfProbingHost = host;
    _cfProbing.value = true;
    try {
      final discover =
          ServerEditPage.cloudflareDiscoverOverride ??
          CloudflareAccessManager.shared.discover;
      final app = await discover(host);
      if (!mounted ||
          seq != _cfProbeSeq ||
          _advancedMode.value ||
          _local.value ||
          !_useSsh.value) {
        return;
      }
      if (app != null) {
        final authDomain = app.authDomain.trim().toLowerCase();
        _cfVerifiedApp.value = (
          host: host,
          authDomain: authDomain.isNotEmpty ? authDomain : host,
        );
        _dismissedSshHintKey.value = null;
      } else {
        Toast.info(l10n.cloudflareNoPolicy);
      }
    } on CloudflareAccessErr catch (e) {
      if (!mounted ||
          seq != _cfProbeSeq ||
          _advancedMode.value ||
          _local.value ||
          !_useSsh.value) {
        return;
      }
      Toast.error(e.messageWithDetail);
    } catch (e, s) {
      Loggers.app.warning('Simple host Cloudflare probe failed', e, s);
      if (!mounted ||
          seq != _cfProbeSeq ||
          _advancedMode.value ||
          _local.value ||
          !_useSsh.value) {
        return;
      }
      Toast.error(libL10n.fail);
    } finally {
      if (mounted && seq == _cfProbeSeq) {
        _cfProbingHost = null;
        _cfProbing.value = false;
      }
    }
  }

  void _ensureMonitorUrlScheme() {
    final trimmed = _monitor.addrCtrl.text.trim();
    if (trimmed.isEmpty || trimmed.contains('://')) return;
    final uri = parseMonitorCandidateUri(trimmed);
    if (uri != null) {
      _monitor.addrCtrl.text = uri.toString();
    }
  }

  /// Commits a materialized Simple -> Advanced [draft] and only then clears any
  /// pasted Tailcat capability token from `_ipController`, so aborted callers
  /// (such as a failing SSH discovery jump save) never lose the pasted token.
  void _commitAdvancedDraft(RouteDraftState draft) {
    _cancelSimpleCloudflareProbe();
    if (_verifiedTailcatAddress(_ipController.text) != null &&
        draft.ownedNodes.values.any((n) => n is TailcatNode)) {
      _ipController.text = TailcatNode.displayHost;
    }
    _routeDraft.value = draft;
    _advancedMode.value = true;
  }

  _SwitchAdvancedUndo _captureAdvancedUndoSnapshot() => _SwitchAdvancedUndo(
    previousDraft: _routeDraft.value,
    previousClearedPending: Set<String>.of(_clearedPendingViaNodeIds),
    previousIpText: _ipController.text,
    previousMonitorUrl: _monitor.addrCtrl.text,
    previousNeedsDirectHost: _simpleNeedsDirectHost.value,
  );

  void _undoSwitchToAdvanced() {
    final undo = _advancedSwitchUndo.value;
    if (undo == null) return;
    _advancedSwitchUndo.value = null;
    _clearedPendingViaNodeIds
      ..clear()
      ..addAll(undo.previousClearedPending);
    if (_ipController.text != undo.previousIpText) {
      _ipController.text = undo.previousIpText;
    }
    if (_monitor.addrCtrl.text != undo.previousMonitorUrl) {
      _monitor.addrCtrl.text = undo.previousMonitorUrl;
    }
    _simpleNeedsDirectHost.value = undo.previousNeedsDirectHost;
    _routeDraft.value = undo.previousDraft;
    _advancedMode.value = false;
  }

  RouteGuideTab _defaultRouteGuideTab() {
    if (_advancedMode.value) {
      final draft = _routeDraft.value;
      if (draft.routes.length > 1) return RouteGuideTab.multiRoute;
      final storeNodes = {for (final n in ref.read(routeNodesProvider)) n.id: n};
      final merged = draft.mergedMaps(
        serverId: _serverId,
        storeNodes: storeNodes,
        storeCreds: const {},
      );
      final firstNode = draft.routes
          .map((r) => merged.nodesById[r.nodeId])
          .firstWhereOrNull((n) => n != null);
      final host = switch (firstNode) {
        SshNode(:final host) => host,
        MonitorNode(:final url) => url.host,
        _ => '',
      };
      if (detectSshHostHint(host, tailcatAvailable: _tailcatAvailable)?.kind ==
          SimpleHostHintKind.tailscale) {
        return RouteGuideTab.tailscale;
      }
      if (isPrivateLanHost(host)) return RouteGuideTab.jump;
      return RouteGuideTab.proxy;
    }
    final raw = _useSsh.value ? _ipController.text : _monitor.addrCtrl.text;
    if (detectSshHostHint(raw, tailcatAvailable: _tailcatAvailable)?.kind ==
            SimpleHostHintKind.tailscale ||
        detectMonitorUrlHint(raw)?.kind == SimpleHostHintKind.tailscale) {
      return RouteGuideTab.tailscale;
    }
    if (isPrivateLanHost(raw) || isPrivateLanMonitorUrl(raw)) {
      return RouteGuideTab.jump;
    }
    return RouteGuideTab.proxy;
  }

  Future<void> _openRouteGuide() async {
    if (_switchingMode) return;
    _switchingMode = true;
    final RouteQuickAction? action;
    try {
      action = await showRouteGuideSheet(
        context,
        initialTab: _defaultRouteGuideTab(),
      );
    } finally {
      _switchingMode = false;
    }
    if (action == null || !mounted) return;
    await _runRouteQuickAction(
      action,
      forMonitor: !_useSsh.value && _useMonitorHttp.value,
    );
  }

  Future<void> _runRouteQuickAction(
    RouteQuickAction action, {
    bool forMonitor = false,
  }) async {
    if (_switchingMode) return;
    _switchingMode = true;
    try {
      if (_advancedMode.value) {
        await _runAdvancedQuickAction(action);
        return;
      }
      if (_local.value) return;

      if (action == RouteQuickAction.multiRoute) {
        if (!_validateSimpleBeforeAdvanced(allowSchemelessMonitor: forMonitor)) {
          return;
        }
        final undoSnapshot = _captureAdvancedUndoSnapshot();
        if (forMonitor) _ensureMonitorUrlScheme();
        final materialized = _materializeSimpleDraftLenient();
        _switchUndo.value = null;
        _simpleNeedsDirectHost.value = false;
        _advancedSwitchUndo.value = undoSnapshot;
        _commitAdvancedDraft(materialized);
        if (!mounted) return;
        final otherIsLocal = _isOtherServerLocal();
        final updated = await showRouteItemEditorSheet(
          context,
          ref: ref,
          serverId: _serverId,
          draft: _routeDraft.value,
          routeIndex: null,
          initialDestKind: forMonitor ? NodeKind.monitor : NodeKind.ssh,
          allowLocal: LocalServer.isSupported && !otherIsLocal,
          tailcatAvailable: _tailcatAvailable,
          persistedCredIdsWithPwd: _persistedCredIdsWithPwd,
        );
        if (!mounted) return;
        if (updated != null) {
          _routeDraft.value = updated;
        } else if (materialized.routes.isEmpty) {
          _undoSwitchToAdvanced();
        }
        return;
      }

      final targetHost = forMonitor
          ? _monitor.addrCtrl.text.trim()
          : _ipController.text.trim();
      final targetNodeId = forMonitor ? _simpleMonitorNodeId : _simpleSshNodeId;
      final picked = await pickRouteHopForNode(
        context,
        ref: ref,
        serverId: _serverId,
        draft: const RouteDraftState(),
        destKind: forMonitor ? NodeKind.monitor : NodeKind.ssh,
        targetNodeId: targetNodeId,
        targetHost: targetHost,
        tailcatAvailable: _tailcatAvailable,
        showMultiRouteOption: true,
        directAction: action == RouteQuickAction.via ? null : action,
      );
      if (picked == null || !mounted || _advancedMode.value || _local.value) {
        return;
      }

      switch (picked) {
        case RouteHopPickDirect():
          return;
        case RouteHopPickMultiRoute():
          // Release lock temporarily to re-enter multiRoute flow cleanly.
          _switchingMode = false;
          await _runRouteQuickAction(
            RouteQuickAction.multiRoute,
            forMonitor: forMonitor,
          );
          return;
        case RouteHopPickUpdated(
          :final draft,
          :final viaNodeId,
          :final overrideSshHost,
        ):
          if (!_validateSimpleBeforeAdvanced(
            allowSchemelessMonitor: forMonitor,
          )) {
            return;
          }
          final undoSnapshot = _captureAdvancedUndoSnapshot();
          final rawSshHost = _ipController.text.trim();
          final hasSpecialSshSyntax =
              !forMonitor &&
              (_verifiedTailcatAddress(rawSshHost) != null ||
                  parseCloudflaredCommand(rawSshHost) != null);

          if (forMonitor) {
            _ensureMonitorUrlScheme();
          } else if (overrideSshHost != null && rawSshHost.isEmpty) {
            _ipController.text = overrideSshHost;
          } else if (!hasSpecialSshSyntax) {
            _ipController.text = ProxyNode.stripBrackets(_ipController.text);
          }

          final base = _materializeSimpleDraftLenient();
          final freshStoreNodes = {for (final n in Stores.node.fetch()) n.id: n};
          // Keep freshly materialized Simple nodes on top; only import newly
          // created hop nodes/credentials from the picker draft.
          final ownedNodes = <String, Node>{
            ...draft.ownedNodes,
            ...base.ownedNodes,
          };
          final ownedCreds = <String, Credential>{
            ...draft.ownedCredentials,
            ...base.ownedCredentials,
          };
          final resolvedTargetId =
              forMonitor ? _simpleMonitorNodeId : _simpleSshNodeId;
          final mergedDraft = base.copyWith(
            ownedNodes: ownedNodes,
            ownedCredentials: ownedCreds,
            pendingTailscaleNodes: {
              ...base.pendingTailscaleNodes,
              ...draft.pendingTailscaleNodes,
            },
            authoredProxyCommands: {
              ...base.authoredProxyCommands,
              ...draft.authoredProxyCommands,
            },
          );

          final currentTarget =
              resolvedTargetId == null ? null : ownedNodes[resolvedTargetId];
          final canAttachToCurrent =
              currentTarget != null &&
              (!hasSpecialSshSyntax || overrideSshHost != null);
          if (canAttachToCurrent) {
            if (forMonitor && currentTarget is MonitorNode) {
              ownedNodes[resolvedTargetId!] = MonitorNode(
                id: currentTarget.id,
                name: currentTarget.name,
                ownerServerId: currentTarget.ownerServerId,
                url: currentTarget.url,
                credentialId: currentTarget.credentialId,
                certSha256: null,
                allowInsecure: currentTarget.allowInsecure,
                via: viaNodeId,
              );
            } else if (!forMonitor && currentTarget is SshNode) {
              ownedNodes[resolvedTargetId!] = currentTarget.copyWith(
                host:
                    overrideSshHost ??
                    ProxyNode.stripBrackets(currentTarget.host),
                via: () => viaNodeId,
                controlPath: () => null,
              );
            }
            _switchUndo.value = null;
            _simpleNeedsDirectHost.value = false;
            _advancedSwitchUndo.value = undoSnapshot;
            _commitAdvancedDraft(
              mergedDraft
                  .copyWith(ownedNodes: ownedNodes)
                  .pruned(freshStoreNodes),
            );
            return;
          }

          // User picked a hop before typing a valid direct host (or while a
          // Tailcat/cloudflared snippet is in the field): strip any unparsed
          // placeholder SSH route, switch to Advanced, and open the route
          // editor pre-wired with the selected hop.
          var draftForEditor = mergedDraft;
          if (hasSpecialSshSyntax && resolvedTargetId != null) {
            final filteredRoutes = [
              for (final r in draftForEditor.routes)
                if (r.nodeId != resolvedTargetId) r,
            ];
            final filteredOwned = Map<String, Node>.from(
              draftForEditor.ownedNodes,
            )..remove(resolvedTargetId);
            draftForEditor = draftForEditor.copyWith(
              routes: filteredRoutes,
              ownedNodes: filteredOwned,
            );
          }
          _switchUndo.value = null;
          _simpleNeedsDirectHost.value = false;
          _advancedSwitchUndo.value = undoSnapshot;
          _commitAdvancedDraft(draftForEditor);
          if (!mounted) return;
          final otherIsLocal = _isOtherServerLocal();
          final updated = await showRouteItemEditorSheet(
            context,
            ref: ref,
            serverId: _serverId,
            draft: _routeDraft.value,
            routeIndex: null,
            initialDestKind: forMonitor ? NodeKind.monitor : NodeKind.ssh,
            initialViaNodeId: viaNodeId,
            allowLocal: LocalServer.isSupported && !otherIsLocal,
            tailcatAvailable: _tailcatAvailable,
            persistedCredIdsWithPwd: _persistedCredIdsWithPwd,
          );
          if (!mounted) return;
          if (updated != null) {
            _routeDraft.value = updated;
          } else {
            _undoSwitchToAdvanced();
          }
      }
    } finally {
      _switchingMode = false;
    }
  }

  bool _isOtherServerLocal() {
    final servers = ref.read(serversProvider).servers;
    final routeNodes = ref.read(routeNodesProvider);
    final nodesById = SpiRouteQuery.nodesByIdFor(servers.values, routeNodes);
    return servers.values.any(
      (e) =>
          SpiRouteQuery.isLocalServer(e, nodesById: nodesById) &&
          e.id != _serverId,
    );
  }

  Future<void> _runAdvancedQuickAction(RouteQuickAction action) async {
    final otherIsLocal = _isOtherServerLocal();
    if (action == RouteQuickAction.multiRoute ||
        _routeDraft.value.routes.isEmpty) {
      final updated = await showRouteItemEditorSheet(
        context,
        ref: ref,
        serverId: _serverId,
        draft: _routeDraft.value,
        routeIndex: null,
        allowLocal: LocalServer.isSupported && !otherIsLocal,
        tailcatAvailable: _tailcatAvailable,
        persistedCredIdsWithPwd: _persistedCredIdsWithPwd,
      );
      if (updated != null && mounted) {
        _advancedSwitchUndo.value = null;
        _routeDraft.value = updated;
      }
      return;
    }

    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final draft = _routeDraft.value;
    final merged = draft.mergedMaps(
      serverId: _serverId,
      storeNodes: storeNodes,
      storeCreds: const {},
    );
    bool isEditableOwnedDest(Node? n) =>
        n != null &&
        n.isOwned &&
        n.ownerServerId == _serverId &&
        (n is SshNode || n is MonitorNode);

    Node? targetNode;
    for (final r in draft.routes) {
      if (!r.enabled) continue;
      final n = merged.nodesById[r.nodeId];
      if (isEditableOwnedDest(n)) {
        targetNode = n;
        break;
      }
    }
    targetNode ??= draft.routes
        .map((r) => merged.nodesById[r.nodeId])
        .firstWhereOrNull(isEditableOwnedDest);

    if (targetNode == null) {
      final updated = await showRouteItemEditorSheet(
        context,
        ref: ref,
        serverId: _serverId,
        draft: draft,
        routeIndex: null,
        allowLocal: LocalServer.isSupported && !otherIsLocal,
        tailcatAvailable: _tailcatAvailable,
        persistedCredIdsWithPwd: _persistedCredIdsWithPwd,
      );
      if (updated != null && mounted) {
        _advancedSwitchUndo.value = null;
        _routeDraft.value = updated;
      }
      return;
    }

    final picked = await pickRouteHopForNode(
      context,
      ref: ref,
      serverId: _serverId,
      draft: draft,
      destKind: targetNode.kind,
      targetNodeId: targetNode.id,
      targetHost: switch (targetNode) {
        SshNode(:final host) => host,
        MonitorNode(:final url) => url.host,
        _ => null,
      },
      currentViaId: targetNode.via,
      tailcatAvailable: _tailcatAvailable,
      directAction: action == RouteQuickAction.via ? null : action,
    );
    if (picked == null || !mounted || !identical(_routeDraft.value, draft)) {
      return;
    }
    final updatedDraft = await applyRouteHopPickToNode(
      context,
      serverId: _serverId,
      targetNode: targetNode,
      currentDraft: draft,
      picked: picked,
    );
    if (updatedDraft == null ||
        !mounted ||
        !identical(_routeDraft.value, draft)) {
      return;
    }
    _advancedSwitchUndo.value = null;
    _clearedPendingViaNodeIds.addAll(updatedDraft.clearedPendingViaNodeIds);
    _routeDraft.value = updatedDraft;
  }

  Future<void> _applySimpleHostHint(
    SimpleHostHint hint, {
    required bool forMonitor,
  }) async {
    if (!_validateSimpleBeforeAdvanced(allowSchemelessMonitor: forMonitor)) {
      return;
    }

    switch (hint.kind) {
      case SimpleHostHintKind.tailscale:
        final accounts = ref.read(tailscaleAccountProvider).accounts;
        if (accounts.isEmpty) {
          if (forMonitor) {
            _ensureMonitorUrlScheme();
          } else {
            _ipController.text = ProxyNode.stripBrackets(_ipController.text);
          }
          _commitAdvancedDraft(_materializeSimpleDraftLenient());
          return;
        }
        final TailscaleAccount selected;
        if (accounts.length == 1) {
          selected = accounts.first;
        } else {
          final picked = await context.showPickSheet<TailscaleAccount>(
            title: l10n.tailscaleAccount,
            items: accounts,
            display: (a) => a.name,
            multi: false,
            clearable: false,
          );
          if (picked == null || picked.isEmpty || !mounted) return;
          selected = picked.first;
        }
        if (forMonitor) {
          _ensureMonitorUrlScheme();
        } else {
          _ipController.text = ProxyNode.stripBrackets(_ipController.text);
        }
        final pendingTs = <String, TailscaleNode>{};
        final viaId = _stageTailscaleHop(
          selected.id,
          accountName: selected.name,
          pendingTs: pendingTs,
        );
        final base = _materializeSimpleDraftLenient();
        final ownedNodes = Map<String, Node>.from(base.ownedNodes);
        final targetId = forMonitor ? _simpleMonitorNodeId : _simpleSshNodeId;
        if (targetId != null) {
          final current = ownedNodes[targetId];
          if (forMonitor && current is MonitorNode) {
            ownedNodes[targetId] = current.copyWith(via: () => viaId);
          } else if (!forMonitor && current is SshNode) {
            ownedNodes[targetId] = current.copyWith(
              host: ProxyNode.stripBrackets(current.host),
              via: () => viaId,
            );
          }
        }
        _commitAdvancedDraft(
          base.copyWith(
            ownedNodes: ownedNodes,
            pendingTailscaleNodes: {
              ...base.pendingTailscaleNodes,
              ...pendingTs,
            },
          ),
        );

      case SimpleHostHintKind.cloudflare:
        final cleanHost = hint.isCommand
            ? (hint.extractedHost ?? '')
            : hint.host;
        _cancelSimpleCloudflareProbe();
        _ipController.text = cleanHost;
        final base = _materializeSimpleDraftLenient();
        final ownedNodes = Map<String, Node>.from(base.ownedNodes);
        final ownedCreds = Map<String, Credential>.from(
          base.ownedCredentials,
        );
        final routes = List<ServerRoute>.from(base.routes);
        final cfId = RouteDraftState.newId();
        ownedNodes[cfId] = CloudflareNode(id: cfId, ownerServerId: _serverId);
        final existingSshId = _simpleSshNodeId;
        if (existingSshId != null && ownedNodes[existingSshId] is SshNode) {
          ownedNodes[existingSshId] = (ownedNodes[existingSshId]! as SshNode)
              .copyWith(host: cleanHost, via: () => cfId);
        } else {
          final cid = _simpleSshCredId ??= RouteDraftState.newId();
          final nid = _simpleSshNodeId ??= RouteDraftState.newId();
          final port = (int.tryParse(_portController.text.trim()) ?? 22).clamp(
            1,
            65535,
          );
          ownedCreds[cid] = _buildSimpleSshCredential(cid);
          ownedNodes[nid] = SshNode(
            id: nid,
            ownerServerId: _serverId,
            host: cleanHost,
            port: port,
            credentialId: cid,
            via: cfId,
            alias: _simpleSshAlias,
          );
          final sshRoute = ServerRoute(
            nodeId: nid,
            enabled: !_local.value && _useSsh.value,
          );
          if (!_preferMonitorHttp.value) {
            final insertAt = _local.value ? 1 : 0;
            routes.insert(insertAt.clamp(0, routes.length), sshRoute);
          } else {
            routes.add(sshRoute);
          }
        }
        _commitAdvancedDraft(
          base.copyWith(
            routes: routes,
            ownedNodes: ownedNodes,
            ownedCredentials: ownedCreds,
          ),
        );

      case SimpleHostHintKind.tailcat:
        final tcAddr = hint.tailcatAddress;
        if (tcAddr == null || tcAddr.isEmpty) return;
        _commitAdvancedDraft(_materializeSimpleDraftLenient());
    }
  }

  SshCredential _buildSimpleSshCredential(String cid) {
    final user = _usernameController.text.trim().selfNotEmptyOrNull ?? 'root';
    return SshCredential(
      id: cid,
      ownerServerId: _serverId,
      user: user,
      pwd: _passwordController.text.selfNotEmptyOrNull,
      keyIds: _useKeyAuth.value ? _keyIds.value : const [],
      identityFiles:
          _useKeyAuth.value && _keyIds.value.isEmpty && _keyPath.value != null
          ? _simpleIdentityFiles
          : const [],
      identityAgent: _identityAgent,
      forwardAgent: sshAgentSupported
          ? (_useAgent.value ? _forwardAgent.value : false)
          : _forwardAgent.value,
    );
  }

  /// Builds a [RouteDraftState] from the Simple form without rejecting
  /// half-typed fields, used when switching Simple -> Advanced.
  RouteDraftState _materializeSimpleDraftLenient() {
    final ownedNodes = <String, Node>{};
    final ownedCreds = <String, Credential>{};
    final routes = <ServerRoute>[];

    final isLocal = _local.value;
    if (isLocal) {
      final lid = _simpleLocalNodeId ??= RouteDraftState.newId();
      ownedNodes[lid] = LocalNode(id: lid, ownerServerId: _serverId);
      routes.add(ServerRoute(nodeId: lid));
    }

    for (final method in _methodOrder) {
      switch (method) {
        case _Method.ssh:
          final host = _ipController.text.trim();
          if (host.isEmpty) continue;
          final port = int.tryParse(_portController.text.trim()) ?? 22;
          final cid = _simpleSshCredId ??= RouteDraftState.newId();
          final nid = _simpleSshNodeId ??= RouteDraftState.newId();
          ownedCreds[cid] = _buildSimpleSshCredential(cid);
          final tcAddr = _verifiedTailcatAddress(host);
          String? viaId;
          var effectiveHost = host;
          if (tcAddr != null) {
            final tcId = RouteDraftState.newId();
            ownedNodes[tcId] = TailcatNode(
              id: tcId,
              ownerServerId: _serverId,
              address: tcAddr,
            );
            viaId = tcId;
            effectiveHost = TailcatNode.displayHost;
          }
          ownedNodes[nid] = SshNode(
            id: nid,
            ownerServerId: _serverId,
            host: effectiveHost,
            port: port.clamp(1, 65535),
            credentialId: cid,
            via: viaId,
            alias: _simpleSshAlias,
          );
          routes.add(
            ServerRoute(nodeId: nid, enabled: !isLocal && _useSsh.value),
          );
        case _Method.monitorHttp:
          final raw = _monitor.addrCtrl.text.trim();
          final uri = Uri.tryParse(raw);
          if (uri == null ||
              (uri.scheme != 'http' && uri.scheme != 'https') ||
              uri.host.isEmpty) {
            continue;
          }
          final cid = _simpleMonitorCredId ??= RouteDraftState.newId();
          final nid = _simpleMonitorNodeId ??= RouteDraftState.newId();
          ownedCreds[cid] = MonitorCredential(
            id: cid,
            ownerServerId: _serverId,
            pwd: _monitor.pwdCtrl.text.selfNotEmptyOrNull,
          );
          ownedNodes[nid] = MonitorNode(
            id: nid,
            ownerServerId: _serverId,
            url: uri,
            credentialId: cid,
            certSha256: _monitor.pinnedCertForCurrentAddr,
            allowInsecure: _monitor.allowInsecure.value,
          );
          routes.add(
            ServerRoute(
              nodeId: nid,
              enabled: !isLocal && _useMonitorHttp.value,
            ),
          );
      }
    }
    return RouteDraftState(
      routes: routes,
      ownedNodes: ownedNodes,
      ownedCredentials: ownedCreds,
      clearedPendingViaNodeIds: Set<String>.of(_clearedPendingViaNodeIds),
    );
  }

  /// Hydrates Simple form controllers from a simple [RouteDraftState].
  void _hydrateSimpleFromDraft(
    RouteDraftState draft, {
    required Map<String, Node> allNodes,
    required Map<String, Credential> allCreds,
  }) {
    _local.value = false;
    _useSsh.value = false;
    _useMonitorHttp.value = false;
    _preferMonitorHttp.value = false;
    _simpleSshNodeId = null;
    _simpleSshCredId = null;
    _simpleSshAlias = null;
    _simpleMonitorNodeId = null;
    _simpleMonitorCredId = null;
    _simpleLocalNodeId = null;

    var sawSsh = false;
    var sawMonitor = false;

    for (final r in draft.routes) {
      final node = allNodes[r.nodeId];
      switch (node) {
        case LocalNode():
          if (r.enabled) {
            _local.value = true;
            _simpleLocalNodeId = node.id;
          }
        case SshNode():
          sawSsh = true;
          _useSsh.value = r.enabled;
          _simpleSshNodeId = node.id;
          _simpleSshCredId = node.credentialId;
          _simpleSshAlias = node.alias;
          _ipController.text = node.host;
          _portController.text = '${node.port}';
          final cred = allCreds[node.credentialId];
          if (cred is SshCredential) {
            _usernameController.text = cred.user;
            _passwordController.text = cred.pwd ?? '';
            if (cred.pwd != null &&
                cred.pwd!.isNotEmpty &&
                _persistedCredIdsWithPwd.contains(cred.id)) {
              _storedSecrets.add(_passwordController);
            } else {
              _storedSecrets.remove(_passwordController);
            }
            final liveIds = {
              for (final k in ref.read(privateKeyProvider).keys) k.id,
            };
            final validKeyIds = [
              for (final id in cred.keyIds)
                if (liveIds.contains(id)) id,
            ];
            _keyIds.value = validKeyIds;
            _simpleIdentityFiles = List<String>.from(cred.identityFiles);
            _keyPath.value = cred.identityFiles.firstOrNull;
            _useKeyAuth.value =
                validKeyIds.isNotEmpty || cred.identityFiles.isNotEmpty;
            _simpleHiddenIdentityAgent = cred.identityAgent;
            _useAgent.value = cred.identityAgent != null;
            _forwardAgent.value = cred.forwardAgent;
            _identityAgentCtrl.text = switch (cred.identityAgent) {
              null || SshCredential.authSock => '',
              final agent => agent,
            };
          }
        case MonitorNode():
          if (!sawSsh) _preferMonitorHttp.value = true;
          sawMonitor = true;
          _useMonitorHttp.value = r.enabled;
          _simpleMonitorNodeId = node.id;
          _simpleMonitorCredId = node.credentialId;
          final cred = allCreds[node.credentialId];
          _monitor.initFromNode(
            node,
            cred is MonitorCredential ? cred : null,
          );
          if (cred is MonitorCredential &&
              cred.pwd != null &&
              cred.pwd!.isNotEmpty &&
              _persistedCredIdsWithPwd.contains(cred.id)) {
            _storedSecrets.add(_monitor.pwdCtrl);
          } else {
            _storedSecrets.remove(_monitor.pwdCtrl);
          }
        default:
          break;
      }
    }

    if (!sawSsh) {
      _ipController.clear();
      _portController.text = '22';
      _usernameController.clear();
      _passwordController.clear();
      _storedSecrets.remove(_passwordController);
      _keyIds.value = const [];
      _simpleIdentityFiles = const [];
      _keyPath.value = null;
      _useKeyAuth.value = false;
      _simpleHiddenIdentityAgent = null;
      _useAgent.value = false;
      _forwardAgent.value = false;
      _identityAgentCtrl.clear();
    }
    if (!sawMonitor) {
      _monitor.clear();
      _storedSecrets.remove(_monitor.pwdCtrl);
    }

    if (!sawSsh && !sawMonitor && !_local.value) {
      _useSsh.value = true;
    }
  }

  /// Opens the "Through a server" hop picker to replace a Tailscale hop that
  /// triggered a `tailscaleTargetNotInPeers` warning.
  Future<void> _switchNodeHopThroughServer(String carriedNodeId) async {
    if (!_advancedMode.value) {
      _switchMode(true);
    }
    final current = _routeDraft.value.ownedNodes[carriedNodeId];
    if (current == null) return;
    final pickedVia = await pickThroughServerHopSheet(
      context,
      ref,
      excludeServerId: _serverId,
      currentViaId: current.via,
    );
    if (pickedVia == null || !mounted) return;
    final updated = switch (current) {
      SshNode n => n.copyWith(via: () => pickedVia, controlPath: () => null),
      MonitorNode n => n.copyWith(via: () => pickedVia),
      ProxyNode n => n.copyWith(via: () => pickedVia),
      _ => current,
    };
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    _routeDraft.value = _routeDraft.value
        .copyWith(ownedNodes: {..._routeDraft.value.ownedNodes, updated.id: updated})
        .pruned(storeNodes);
  }
}
