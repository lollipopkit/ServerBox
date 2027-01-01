part of 'edit.dart';

extension _Discovery on _ServerEditPageState {
  /// Fills this form in from a discovered host: only what the source knew,
  /// and the name only while it is still empty.
  Future<void> _onTapDiscover() async {
    final found = await pickDiscoveredHost(context);
    if (!mounted || found == null) return;
    final cmdEntries = <ProxyCommandReviewEntry>[
      if (found.server.anyProxyCommand case final cmd?)
        (name: found.server.name, command: cmd),
      for (final hop in found.via)
        if (hop.anyProxyCommand case final cmd?) (name: hop.name, command: cmd),
    ];
    var includeProxyCommands = false;
    if (cmdEntries.isNotEmpty) {
      final choice = await showProxyCommandImportReviewSheet(
        context,
        cmdEntries,
      );
      if (choice == null || !mounted) return;
      includeProxyCommands = choice;
    }
    SshHostDraft applyCmdPolicy(SshHostDraft d) {
      if (d.anyProxyCommand == null) return d;
      return includeProxyCommands
          ? d.withProxyCommand(d.anyProxyCommand)
          : d.withoutProxyCommand();
    }

    final resolvedFound = DiscoveredSshHost(
      key: found.key,
      server: applyCmdPolicy(found.server),
      detail: found.detail,
      online: found.online,
      via: [for (final hop in found.via) applyCmdPolicy(hop)],
      userKnown: found.userKnown,
    );
    final ssh = resolvedFound.server;
    final cred = ssh.credential;
    final controlPath = ssh.node.controlPath?.trim().selfNotEmptyOrNull;

    final hasJump = resolvedFound.via.isNotEmpty;
    final proxyCommand = ssh.proxyCommand;
    final tailscaleAccountId = ssh.tailscaleAccountId;

    if (!hasJump &&
        proxyCommand == null &&
        !ssh.isCloudflare &&
        tailscaleAccountId == null &&
        controlPath == null) {
      if (_advancedMode.value) {
        final cur = _routeDraft.value;
        final credId = RouteDraftState.newId();
        final nodeId = RouteDraftState.newId();
        final ownedCreds = Map<String, Credential>.from(
          cur.ownedCredentials,
        )..[credId] = SshCredential(
          id: credId,
          ownerServerId: _serverId,
          user: found.userKnown ? ssh.user : 'root',
          identityFiles: cred.identityFiles,
          identityAgent: cred.identityAgent,
          forwardAgent: cred.forwardAgent,
        );
        final ownedNodes = Map<String, Node>.from(cur.ownedNodes)
          ..[nodeId] = SshNode(
            id: nodeId,
            ownerServerId: _serverId,
            host: ssh.host,
            port: ssh.port,
            credentialId: credId,
            alias: ssh.node.alias,
          );
        _routeDraft.value = cur.copyWith(
          routes: [...cur.routes, ServerRoute(nodeId: nodeId)],
          ownedNodes: ownedNodes,
          ownedCredentials: ownedCreds,
        );
      } else {
        _simpleSshAlias = ssh.node.alias;
        _ipController.text = ssh.host;
        _portController.text = '${ssh.port}';
        if (found.userKnown) _usernameController.text = ssh.user;
        final files = cred.identityFiles;
        if (files.isNotEmpty) {
          _simpleIdentityFiles = List<String>.from(files);
          _keyPath.value = files.first;
          _useKeyAuth.value = true;
        }
        if (cred.identityAgent case final agent?) {
          _simpleHiddenIdentityAgent = agent;
          _useAgent.value = true;
          _identityAgentCtrl.text = agent == SshCredential.authSock ? '' : agent;
        }
        if (cred.forwardAgent) _forwardAgent.value = true;
      }
      if (_nameController.text.isEmpty) {
        _nameController.text = found.server.name;
      }
      return;
    }

    if (!_advancedMode.value && !_validateSimpleBeforeAdvanced()) return;
    final baseDraft = _advancedMode.value
        ? _routeDraft.value
        : _materializeSimpleDraftLenient();
    String? viaNodeId;
    final ownedNodes = Map<String, Node>.from(baseDraft.ownedNodes);
    final ownedCreds = Map<String, Credential>.from(
      baseDraft.ownedCredentials,
    );
    final pendingTs = Map<String, TailscaleNode>.from(
      baseDraft.pendingTailscaleNodes,
    );

    if (hasJump) {
      final notifier = ref.read(serversProvider.notifier);
      final plan = planDiscoveredServers([
        resolvedFound,
      ], ref.read(serversProvider).servers.values.toList());
      final resolvedJumpPairs = [
        for (final origId in ssh.jumpServerIds)
          (
            origId: origId,
            serverId: plan.ids[origId] ?? origId,
            matchedNodeId: plan.matchedNodeIds[origId],
          ),
      ];
      final plannedAddById = {
        for (final hop in plan.add)
          if (hop.id != resolvedFound.server.id) hop.id: hop,
      };
      // Verify every referenced jump hop can produce an enabled SSH node
      // before persisting any newly planned jump servers.
      for (final jump in resolvedJumpPairs) {
        final planned = plannedAddById[jump.serverId];
        if (planned != null) {
          if (planned.host.trim().isEmpty) {
            if (mounted) {
              Toast.error(libL10n.fail, body: l10n.routeErrMissingNode);
            }
            return;
          }
          continue;
        }
        final existingJump = Stores.server.fetchOne(jump.serverId);
        final hasEnabledSsh = jump.matchedNodeId != null
            ? (existingJump?.routes.any(
                    (r) =>
                        r.enabled &&
                        r.nodeId == jump.matchedNodeId &&
                        Stores.node.fetchOneRaw(r.nodeId) is SshNode,
                  ) ??
                  false)
            : (existingJump?.routes.any(
                    (r) =>
                        r.enabled &&
                        Stores.node.fetchOneRaw(r.nodeId) is SshNode,
                  ) ??
                  false);
        if (!hasEnabledSsh) {
          if (mounted) {
            Toast.error(libL10n.fail, body: l10n.routeErrMissingNode);
          }
          return;
        }
      }
      try {
        for (final hop in plan.add) {
          if (hop.id == resolvedFound.server.id) continue;
          final ({
            Spi spi,
            List<Node> nodes,
            List<Credential> credentials,
            List<TailscaleNode> sharedTailscaleNodes,
          }) server;
          try {
            server = discoveredServer(
              hop,
              resolvedJumpNodes: plan.jumpNodeOverrides[hop.id],
            );
          } on SshDiscoveryRouteException {
            if (mounted) {
              Toast.error(libL10n.fail, body: l10n.routeErrMissingNode);
            }
            return;
          }
          await notifier.save(
            null,
            server.spi,
            routes: OwnedRouteCommit(
              credentials: server.credentials,
              nodes: server.nodes,
              pendingTailscaleNodes: {
                for (final n in server.sharedTailscaleNodes) n.id: n,
              },
            ),
            autoRefresh: hop.proxyCommand == null,
          );
        }
      } catch (e, s) {
        if (mounted) context.showErrSheet(e, s);
        return;
      }
      String? prevVia;
      for (final jump in resolvedJumpPairs) {
        final jumpServer = Stores.server.fetchOne(jump.serverId);
        final jumpNodeId =
            jump.matchedNodeId ??
            jumpServer?.routes
                .where((r) => r.enabled)
                .map((r) => r.nodeId)
                .firstWhereOrNull(
                  (nid) => Stores.node.fetchOneRaw(nid) is SshNode,
                );
        final jumpNode = jumpNodeId == null
            ? null
            : Stores.node.fetchOneRaw(jumpNodeId);
        if (jumpNode is! SshNode) {
          if (mounted) {
            Toast.error(libL10n.fail, body: l10n.routeErrMissingNode);
          }
          return;
        }
        if (prevVia == null || jumpNode.via == prevVia) {
          prevVia = jumpNode.id;
        } else {
          // Chain multi-hop ProxyJump (e.g. `ProxyJump hop1,hop2`): clone hop2
          // as an owned intermediate hop routed via hop1, cloning its owned
          // credential too so ownership rules remain valid.
          var hopCredId = jumpNode.credentialId;
          final hopCred = Stores.credential.fetchOneRaw(hopCredId);
          if (hopCred != null && hopCred.isOwned) {
            final clonedCredId = RouteDraftState.newId();
            ownedCreds[clonedCredId] = hopCred
                .withId(clonedCredId)
                .withOwnership(name: null, ownerServerId: _serverId);
            hopCredId = clonedCredId;
          }
          final clonedNodeId = RouteDraftState.newId();
          ownedNodes[clonedNodeId] = SshNode(
            id: clonedNodeId,
            ownerServerId: _serverId,
            host: jumpNode.host,
            port: jumpNode.port,
            credentialId: hopCredId,
            via: prevVia,
            legacyAlgorithms: jumpNode.legacyAlgorithms,
            alias:
                jumpNode.normalizedAlias ??
                SshNode.normalizeAlias(jumpServer?.name) ??
                SshNode.normalizeAlias(jumpNode.name),
          );
          prevVia = clonedNodeId;
        }
      }
      viaNodeId = prevVia;
    } else if (tailscaleAccountId case final tsId?) {
      final tsAcc = Stores.tailscaleAccount.fetchOne(tsId);
      if (tsAcc != null) {
        viaNodeId = _stageTailscaleHop(
          tsAcc.id,
          accountName: tsAcc.name,
          pendingTs: pendingTs,
        );
      } else {
        // Keep the missing hop visible in Advanced mode instead of silently
        // falling back to direct SSH.
        viaNodeId = RouteIds.tailscaleNode(tsId);
        Toast.warn(l10n.routeErrMissingTailscale);
      }
    } else if (proxyCommand != null) {
      final cmdId = RouteDraftState.newId();
      ownedNodes[cmdId] = CommandNode(
        id: cmdId,
        ownerServerId: _serverId,
        command: proxyCommand,
      );
      viaNodeId = cmdId;
    } else if (ssh.isCloudflare) {
      final cfId = RouteDraftState.newId();
      ownedNodes[cfId] = CloudflareNode(id: cfId, ownerServerId: _serverId);
      viaNodeId = cfId;
    }

    final credId = RouteDraftState.newId();
    final nodeId = RouteDraftState.newId();
    ownedCreds[credId] = SshCredential(
      id: credId,
      ownerServerId: _serverId,
      user: found.userKnown ? ssh.user : 'root',
      identityFiles: cred.identityFiles,
      identityAgent: cred.identityAgent,
      forwardAgent: cred.forwardAgent,
    );
    ownedNodes[nodeId] = SshNode(
      id: nodeId,
      ownerServerId: _serverId,
      host: ssh.host,
      port: ssh.port,
      credentialId: credId,
      via: viaNodeId,
      controlPath: viaNodeId == null ? controlPath : null,
      alias: ssh.node.alias,
    );
    _commitAdvancedDraft(
      baseDraft.copyWith(
        routes: [...baseDraft.routes, ServerRoute(nodeId: nodeId)],
        ownedNodes: ownedNodes,
        ownedCredentials: ownedCreds,
        pendingTailscaleNodes: pendingTs,
      ),
    );
    if (_nameController.text.isEmpty) {
      _nameController.text = found.server.name;
    }
  }

  /// Resolves an existing shared [TailscaleNode] for [accountId], or stages a
  /// pending one in [pendingTs] so nothing is written to SQLite until Save.
  String _stageTailscaleHop(
    String accountId, {
    required String accountName,
    required Map<String, TailscaleNode> pendingTs,
  }) {
    final derivedId = RouteIds.tailscaleNode(accountId);
    final existingById = Stores.node.fetchOneRaw(derivedId);
    if (existingById is TailscaleNode &&
        existingById.isShared &&
        existingById.accountId == accountId) {
      return existingById.id;
    }
    final existingByAccount = Stores.node
        .fetchShared(kind: NodeKind.tailscale)
        .firstWhereOrNull(
          (n) => n is TailscaleNode && n.accountId == accountId,
        );
    if (existingByAccount != null) {
      return existingByAccount.id;
    }
    final occupied = <String, Node>{
      for (final n in Stores.node.fetch()) n.id: n,
      ...pendingTs,
    };
    final stagedId = RouteDraftState.uniquePendingTailscaleAlias(
      accountId,
      occupied,
    );
    pendingTs[stagedId] = TailscaleNode(
      id: stagedId,
      name: accountName,
      accountId: accountId,
    );
    return stagedId;
  }

  void _initWithDraft(ServerDraft draft, {String? tailscaleAccountId}) {
    _nameController.text = draft.name ?? draft.host ?? '';
    final tsId = tailscaleAccountId?.trim();
    if (tsId != null && tsId.isNotEmpty) {
      final tsAcc = Stores.tailscaleAccount.fetchOne(tsId);
      final pendingTs = <String, TailscaleNode>{};
      final String viaId;
      if (tsAcc != null) {
        viaId = _stageTailscaleHop(
          tsAcc.id,
          accountName: tsAcc.name,
          pendingTs: pendingTs,
        );
      } else {
        // Never silently downgrade a requested Tailscale draft to direct SSH:
        // keep the missing hop visible in Advanced mode so the user picks a
        // replacement or explicitly switches to Direct.
        viaId = RouteIds.tailscaleNode(tsId);
        Toast.warn(l10n.routeErrMissingTailscale);
      }
      final credId = RouteDraftState.newId();
      final nodeId = RouteDraftState.newId();
      _routeDraft.value = RouteDraftState(
        routes: [ServerRoute(nodeId: nodeId)],
        ownedCredentials: {
          credId: SshCredential(
            id: credId,
            ownerServerId: _serverId,
            user: draft.user?.selfNotEmptyOrNull ?? 'root',
          ),
        },
        ownedNodes: {
          nodeId: SshNode(
            id: nodeId,
            ownerServerId: _serverId,
            host: draft.host?.trim() ?? '',
            port: draft.port ?? 22,
            credentialId: credId,
            via: viaId,
          ),
        },
        pendingTailscaleNodes: pendingTs,
      );
      _advancedMode.value = true;
      return;
    }
    if (draft.host case final host?) _ipController.text = host;
    if (draft.port case final port?) _portController.text = '$port';
    if (draft.user case final user?) _usernameController.text = user;
  }

  void _markSSHConfigImportHandled() {
    Stores.setting.firstTimeReadSSHCfg.put(false);
  }

  Future<void> _checkSSHConfigImport() async {
    final hasExistingServers = ref.read(serversProvider).servers.isNotEmpty;
    var hasHosts = false;
    if (!hasExistingServers && await SshConfigDiscovery.isAvailable()) {
      try {
        hasHosts = (await const SshConfigDiscovery().discover()).hosts.isNotEmpty;
      } catch (e, s) {
        Loggers.app.warning('Reading SSH config for the first server', e, s);
      }
    }
    if (!hasHosts) {
      _markSSHConfigImportHandled();
      return;
    }
    if (!mounted) return;

    final shouldImport = await context.showSheet<bool>(
      title: l10n.sshConfigImport,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.sshConfigFound),
          const SizedBox(height: 8),
          Text(l10n.sshConfigImportPermission),
        ],
      ),
      actions: Btnx.cancelOk,
    );
    _markSSHConfigImportHandled();
    if (shouldImport != true || !mounted) return;
    await showSshDiscoverySheet(
      context,
      sources: const [SshConfigDiscovery()],
    );
  }
}
