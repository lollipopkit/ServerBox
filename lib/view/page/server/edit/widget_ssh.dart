part of 'edit.dart';

extension _SshWidgets on _ServerEditPageState {
  static const _kMaxRecommendedKeys = 3;

  Widget _buildAuth() {
    // Reads both sources: a server imported with an IdentityFile authenticates
    // with a key even though nothing is selected among the stored ones, and a
    // switch that showed "off" there would be describing the wrong thing.
    final switch_ = ListTile(
      title: Text(l10n.keyAuth),
      trailing: _useKeyAuth.listenVal(
        (useKey) => _keyPath.listenVal(
          (path) => SwitchX(
            value: useKey || path != null,
            onChanged: (on) {
              if (on) {
                // Already on by way of a file: leave the file alone rather
                // than adding an empty stored-key selection beside it
                if (path == null) _useKeyAuth.value = true;
              } else {
                _useKeyAuth.value = false;
                _keyIds.value = const [];
                _keyPath.value = null;
                _simpleIdentityFiles = const [];
              }
            },
          ),
        ),
      ),
    );
    final password = Input(
      controller: _passwordController,
      obscureText: true,
      onReveal: _revealStored(_passwordController),
      type: TextInputType.text,
      label: libL10n.pwd,
      icon: Icons.password,
      suggestion: false,
      onSubmitted: (_) => _onSave(),
    );

    /// Keep static auth fields outside [ValueBuilder] to avoid rebuilding them.
    return _useKeyAuth.listenVal((on) {
      final children = <Widget>[switch_];
      if (on) {
        children.add(_buildKeyAuth());
      }
      children.add(_buildKeyPath());
      if (sshAgentSupported) children.add(_buildAgent());
      children.add(password);
      return Column(children: children);
    });
  }

  /// The key file an `~/.ssh/config` import pointed at, when there is one.
  ///
  /// Read-only: nothing on this page writes a path, and the field exists so a
  /// server imported with an `IdentityFile` shows what it authenticates with
  /// instead of an empty key picker. Clearing it is offered because the only
  /// other way off it is to pick a stored key, which not every setup wants.
  Widget _buildKeyPath() {
    return _keyPath.listenVal((path) {
      if (path == null) return UIs.placeholder;
      return ListTile(
        leading: const Icon(Icons.description),
        title: Text(path, style: UIs.text13),
        subtitle: Text(l10n.sshConfigImport, style: UIs.textGrey),
        trailing: Btn.icon(
          text: libL10n.close,
          icon: const Icon(Icons.close, size: 20),
          onTap: () {
            _keyPath.value = null;
            _simpleIdentityFiles = const [];
          },
        ),
      ).cardx;
    });
  }

  Widget _buildAgent() {
    return _useAgent.listenVal((on) {
      final toggle = ListTile(
        title: Text(l10n.sshAgent),
        trailing: SwitchX(value: on, onChanged: (v) => _useAgent.value = v),
      );
      if (!on) return toggle;
      return Column(
        children: [
          toggle,
          Input(
            controller: _identityAgentCtrl,
            type: TextInputType.text,
            label: 'IdentityAgent',
            hint: rc.SshCredential.authSock,
            icon: Icons.cable,
            suggestion: false,
          ),
          _forwardAgent.listenVal(
            (forward) => ListTile(
              title: Text(l10n.sshAgentForward),
              trailing: SwitchX(
                value: forward,
                onChanged: (v) => _forwardAgent.value = v,
              ),
            ),
          ),
        ],
      );
    });
  }

  Widget _buildKeyAuth() => _buildKeyAuthFor(_keyIds);

  /// The private-key picker, parameterised by which selection it drives.
  ///
  /// Two independent SSH credentials can be on this page — the direct one and
  /// the tunnel's — and they must not share a selection.
  Widget _buildKeyAuthFor(ValueNotifier<List<String>> keyIds) {
    final pkis = ref.watch(privateKeyProvider).keys;
    final byId = {for (final k in pkis) k.id: k};
    return keyIds.listenVal((ids) {
      final selected = [for (final id in ids) ?byId[id]];
      final hasMissing = selected.length != ids.length;
      final tile = LayoutBuilder(
        builder: (context, cons) {
          final maxSummaryWidth = cons.maxWidth.isFinite
              ? math.min(180.0, math.max(72.0, cons.maxWidth * 0.42))
              : 160.0;
          return ListTile(
            leading: Icon(
              Icons.key,
              color: hasMissing ? Theme.of(context).colorScheme.error : null,
            ),
            title: Text(l10n.privateKey),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxSummaryWidth),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          selected.isEmpty
                              ? libL10n.empty
                              : selected.first.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: selected.isNotEmpty
                              ? UIs.text15
                              : UIs.text15.copyWith(color: UIs.textGrey.color),
                        ),
                      ),
                      if (selected.length > 1)
                        Text(' +${selected.length - 1}', style: UIs.text15),
                    ],
                  ),
                ),
                UIs.width7,
                const Icon(Icons.keyboard_arrow_right),
              ],
            ),
            onTap: () => _onTapPrivateKey(keyIds),
          ).cardx;
        },
      );
      if (!hasMissing && selected.length <= _kMaxRecommendedKeys) return tile;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          tile,
          if (hasMissing)
            _buildKeyWarning('${libL10n.invalid}: ${libL10n.key}'),
          if (selected.length > _kMaxRecommendedKeys)
            _buildTooManyKeysWarning(),
        ],
      );
    });
  }

  Widget _buildTooManyKeysWarning({
    EdgeInsetsGeometry padding = const EdgeInsets.fromLTRB(7, 2, 7, 7),
  }) => _buildKeyWarning(l10n.sshTooManyKeysWarning, padding: padding);

  Widget _buildKeyWarning(
    String message, {
    EdgeInsetsGeometry padding = const EdgeInsets.fromLTRB(7, 2, 7, 7),
  }) {
    final color = Theme.of(context).colorScheme.error;
    return Padding(
      padding: padding,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber_rounded, size: 16, color: color),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              message,
              style: UIs.text12Grey.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }

  /// SSH+shell and monitor's HTTP API — peer ways of reaching this server,
  /// either or both.
  ///
  /// Two switches rather than the segmented control this replaced. Both at
  /// once is a real configuration: an agent that reports status without
  /// holding a shell open, and sshd for the things the agent has no endpoint
  /// for. What survives of the exclusivity is the order, which only has to be
  /// asked when there are two things to order.
  Widget _buildSshConnFields() {
    final hasTailscaleAccounts = ref.watch(
      tailscaleAccountProvider.select((s) => s.accounts.isNotEmpty),
    );
    final portField = Input(
      controller: _portController,
      type: TextInputType.number,
      node: _portFocus,
      onSubmitted: (_) => _focusScope.requestFocus(_usernameFocus),
      label: libL10n.port,
      icon: Bootstrap.number_123,
      hint: '22',
      suggestion: false,
    );
    return ListenableBuilder(
      listenable: Listenable.merge([
        _ipController,
        _cfProbing,
        _cfVerifiedApp,
        _dismissedSshHintKey,
        _simpleNeedsDirectHost,
      ]),
      builder: (context, _) {
        final needsDirectHost =
            _simpleNeedsDirectHost.value && _ipController.text.trim().isEmpty;
        final verified = _cfVerifiedApp.value;
        final probing = _cfProbing.value;
        final hint = detectSshHostHint(
          _ipController.text,
          verifiedCloudflare: verified,
          tailcatAvailable: _tailcatAvailable,
          verifyTailcatAddress:
              TailscaleManager.shared.verifyTailcatAddressIfAvailable,
        );
        final showHint = hint != null && _dismissedSshHintKey.value != hint.key;
        final showProbeSuffix =
            hint == null &&
            (probing || isPublicCloudflareProbeHost(_ipController.text));
        final theme = Theme.of(context);
        final motionDuration = MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : Durations.short4;
        // Keep the Theme wrapper unconditional with zero min suffix constraints
        // so the animated Probe pill expands from 0x0 without inflating row
        // height or unmounting `Input` / dropping focus & IME state.
        final hostField = Theme(
          data: theme.copyWith(
            cardTheme: needsDirectHost
                ? cardThemeWithBorder(context, color: theme.colorScheme.error)
                : CardTheme.of(context),
            inputDecorationTheme: theme.inputDecorationTheme.copyWith(
              suffixIconConstraints: const BoxConstraints(
                minWidth: 0,
                minHeight: 0,
              ),
            ),
          ),
          child: Input(
            controller: _ipController,
            type: TextInputType.url,
            onSubmitted: (_) => _focusScope.requestFocus(_portFocus),
            node: _ipFocus,
            label: libL10n.host,
            icon: BoxIcons.bx_server,
            hint: 'example.com',
            suggestion: false,
            suffix: AnimatedSizeX(
              duration: motionDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.centerRight,
              child: AnimatedSwitcher(
                duration: motionDuration,
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                layoutBuilder: _nonInteractiveOutgoingLayout(
                  Alignment.centerRight,
                ),
                transitionBuilder: (child, anim) => FadeTransition(
                  opacity: anim,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.92, end: 1.0).animate(anim),
                    child: child,
                  ),
                ),
                child: !showProbeSuffix
                    ? const SizedBox.shrink(key: ValueKey('cf-probe-empty'))
                    : _buildCloudflareProbeSuffix(probing: probing),
              ),
            ),
          ),
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _FieldPair(
              first: hostField,
              second: portField,
              firstFlex: 5,
              secondFlex: 3,
            ),
            if (needsDirectHost)
              _buildKeyWarning(l10n.routeFlattenTailcatHint),
            _HostHintReveal(
              hint: showHint ? hint : null,
              builder: (context, activeHint) => _buildSimpleHostHintCallout(
                activeHint,
                forMonitor: false,
                hasTailscaleAccounts: hasTailscaleAccounts,
                probing: probing,
              ),
            ),
            Input(
              controller: _usernameController,
              type: TextInputType.text,
              node: _usernameFocus,
              label: libL10n.user,
              icon: Icons.account_box,
              hint: 'root',
              suggestion: false,
            ),
            _buildSimpleViaCard(forMonitor: false),
          ],
        );
      },
    );
  }

  Widget _buildCloudflareProbeSuffix({required bool probing}) {
    if (probing) {
      return const Padding(
        key: ValueKey('cf-probe-loading'),
        padding: EdgeInsets.only(right: 6),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: SizedLoading(
            16,
            padding: 0,
            builder: SizedLoading.circularBuilder,
          ),
        ),
      );
    }
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      key: const ValueKey('cf-probe-btn'),
      padding: const EdgeInsets.only(right: 2),
      child: Material(
        color: scheme.secondaryContainer.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(7),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _probeSimpleCloudflareHost(_ipController.text),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  nodeKindIcon(NodeKind.cloudflare),
                  size: 13,
                  color: scheme.onSecondaryContainer,
                ),
                const SizedBox(width: 4),
                Text(
                  l10n.hostHintProbeCloudflare,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSecondaryContainer,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSimpleHostHintCallout(
    SimpleHostHint hint, {
    required bool forMonitor,
    required bool hasTailscaleAccounts,
    required bool probing,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, title, body, primaryLabel) = switch (hint.kind) {
      SimpleHostHintKind.tailscale => (
        nodeKindIcon(NodeKind.tailscale),
        l10n.hostHintTailscaleTitle,
        l10n.hostHintTailscaleTip,
        hasTailscaleAccounts
            ? l10n.hostHintUseHop(l10n.tailscaleAccounts)
            : l10n.hostHintSwitchAdvanced,
      ),
      SimpleHostHintKind.cloudflare => (
        nodeKindIcon(NodeKind.cloudflare),
        l10n.cloudflareSignInTitle,
        switch ((hint.authDomain, hint.isCommand ? hint.extractedHost : null)) {
          (final domain?, _) => '$domain\n${l10n.hostHintCloudflareTip}',
          (null, final extracted?) =>
            '$extracted\n${l10n.hostHintCloudflareTip}',
          _ => l10n.hostHintCloudflareTip,
        },
        l10n.hostHintUseHop(l10n.sshRouteCloudflare),
      ),
      SimpleHostHintKind.tailcat => (
        nodeKindIcon(NodeKind.tailcat),
        l10n.tailcatAddress,
        l10n.hostHintTailcatTip,
        l10n.hostHintUseHop(l10n.sshRouteTailcat),
      ),
    };
    final probeHost = !forMonitor ? hint.probeHost : null;

    return CardX(
      color: scheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.all(13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(icon, size: 19, color: scheme.primary),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      Text(
                        body,
                        style: UIs.text12Grey.copyWith(height: 1.5),
                      ),
                    ],
                  ),
                ),
                Btn.icon(
                  padding: const EdgeInsets.all(5),
                  text: libL10n.close,
                  onTap: () {
                    if (forMonitor) {
                      _dismissedMonHintKey.value = hint.key;
                    } else {
                      _dismissedSshHintKey.value = hint.key;
                    }
                  },
                  icon: Icon(Icons.close, size: 17, color: scheme.onSurfaceVariant),
                ),
              ],
            ),
            const SizedBox(height: 9),
            Padding(
              padding: const EdgeInsets.only(left: 28),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                    ),
                    onPressed: () =>
                        _applySimpleHostHint(hint, forMonitor: forMonitor),
                    child: Text(primaryLabel),
                  ),
                  if (probeHost != null)
                    probing
                        ? const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 10),
                            child: SizedLoading(
                              14,
                              padding: 0,
                              builder: SizedLoading.circularBuilder,
                            ),
                          )
                        : Btn.text(
                            onTap: () => _probeSimpleCloudflareHost(
                              _ipController.text,
                            ),
                            text: l10n.hostHintProbeCloudflare,
                          ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
