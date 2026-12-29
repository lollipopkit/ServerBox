part of 'edit.dart';

enum _Method {
  monitorHttp,
  ssh;

  IconData get icon => switch (this) {
    _Method.monitorHttp => MingCute.web_line,
    _Method.ssh => Icons.terminal,
  };

  String get label => switch (this) {
    _Method.monitorHttp => l10n.monitorAgent,
    _Method.ssh => 'SSH',
  };

  /// What the method is, where it needs saying: the agent has to be
  /// installed first, and the docs say how.
  String? get tip => switch (this) {
    _Method.monitorHttp => l10n.monitorHttpTip(Urls.monitorAgentDoc),
    _Method.ssh => null,
  };
}

extension _ConnectionWidgets on _ServerEditPageState {
  Widget _buildGroupTitle(String title, {String? tip}) =>
      GroupTitle(title, tip: tip);

  /// A line of explanation under a group, in the form's own voice.
  Widget _buildGroupNote(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(3, 0, 3, 7),
    child: Text(text, style: UIs.text12Grey),
  );

  // --- The two ways in ---

  /// The order the two methods are dialled in, first to last.
  List<_Method> get _methodOrder => _preferMonitorHttp.value
      ? const [_Method.monitorHttp, _Method.ssh]
      : const [_Method.ssh, _Method.monitorHttp];

  bool _methodOn(_Method method) => switch (method) {
    _Method.monitorHttp => _useMonitorHttp.value,
    _Method.ssh => _useSsh.value,
  };

  /// The address below an enabled connection method.
  String _methodSummary(_Method method) {
    if (!_methodOn(method)) return '';
    return switch (method) {
      _Method.monitorHttp => _monitor.addrCtrl.text.selfNotEmptyOrNull ?? '',
      _Method.ssh => _formatSimpleSshSummary(),
    };
  }

  String _formatSimpleSshSummary() {
    final rawHost = _ipController.text.trim();
    if (rawHost.isEmpty) return '';
    final displayHost = _verifiedTailcatAddress(rawHost) != null
        ? TailcatNode.displayHost
        : rawHost;
    return '${_usernameController.text.selfNotEmptyOrNull ?? 'root'}'
        '@$displayHost'
        ':${_portController.text.selfNotEmptyOrNull ?? '22'}';
  }

  /// Connection header with Simple / Advanced mode toggle and body.
  Widget _buildConnectionSection({required bool otherIsLocal}) {
    return ListenableBuilder(
      listenable: Listenable.merge([_advancedMode, _routeDraft, _local]),
      builder: (context, _) {
        final advanced = _advancedMode.value;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: _buildGroupTitle(l10n.connection)),
                if (advanced || !_local.value)
                  Btn.icon(
                    key: const ValueKey('route_guide_btn'),
                    text: l10n.routeGuideTitle,
                    padding: const EdgeInsets.all(6),
                    icon: Icon(
                      Icons.help_outline,
                      size: 18,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    onTap: _openRouteGuide,
                  ),
                Flexible(
                  flex: 0,
                  child: SegmentedTabs<bool>(
                    selected: advanced,
                    onSelected: _switchMode,
                    segments: [
                      SegmentedTab(
                        value: false,
                        label: l10n.routeEditorSimple,
                      ),
                      SegmentedTab(
                        value: true,
                        label: l10n.routeEditorAdvanced,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (advanced) ...[
              _advancedSwitchUndo.listenVal(
                (prev) => prev == null
                    ? UIs.placeholder
                    : _buildAdvancedSwitchUndoBanner(),
              ),
              RouteEditorSection(
                serverId: _serverId,
                draft: _routeDraft.value,
                otherIsLocal: otherIsLocal,
                tailcatAvailable: _tailcatAvailable,
                persistedCredIdsWithPwd: _persistedCredIdsWithPwd,
                onChanged: (next) {
                  _advancedSwitchUndo.value = null;
                  _clearedPendingViaNodeIds.addAll(
                    next.clearedPendingViaNodeIds,
                  );
                  _routeDraft.value = next;
                },
                onPromoted: (promotedNodeIds, promotedCredIds) {
                  _advancedSwitchUndo.value = null;
                  if (_simpleSshNodeId != null &&
                      promotedNodeIds.contains(_simpleSshNodeId)) {
                    _simpleSshNodeId = null;
                  }
                  if (_simpleMonitorNodeId != null &&
                      promotedNodeIds.contains(_simpleMonitorNodeId)) {
                    _simpleMonitorNodeId = null;
                  }
                  if (_simpleSshCredId != null &&
                      promotedCredIds.contains(_simpleSshCredId)) {
                    _simpleSshCredId = null;
                  }
                  if (_simpleMonitorCredId != null &&
                      promotedCredIds.contains(_simpleMonitorCredId)) {
                    _simpleMonitorCredId = null;
                  }
                  // Only strip the promoted closure from draft ownership so
                  // any other unsaved edits in `_routeDraft` stay intact.
                  final cur = _routeDraft.value;
                  _routeDraft.value = cur.copyWith(
                    ownedNodes: {
                      for (final e in cur.ownedNodes.entries)
                        if (!promotedNodeIds.contains(e.key)) e.key: e.value,
                    },
                    ownedCredentials: {
                      for (final e in cur.ownedCredentials.entries)
                        if (!promotedCredIds.contains(e.key)) e.key: e.value,
                    },
                  );
                  if (_initialOwnedNodes case final initNodes?) {
                    _initialOwnedNodes = {
                      for (final e in initNodes.entries)
                        if (!promotedNodeIds.contains(e.key)) e.key: e.value,
                    };
                  }
                  if (_initialOwnedCredentials case final initCreds?) {
                    _initialOwnedCredentials = {
                      for (final e in initCreds.entries)
                        if (!promotedCredIds.contains(e.key)) e.key: e.value,
                    };
                  }
                  final fresh = Stores.server.fetchOne(_serverId);
                  if (fresh != null && (spi == null || fresh == spi!)) {
                    spi = fresh;
                  }
                },
              ),
            ]
            else ...[
              _switchUndo.listenVal(
                (undo) => undo == null
                    ? UIs.placeholder
                    : _buildSwitchUndoBanner(undo),
              ),
              _buildConnectionGroup(otherIsLocal: otherIsLocal),
              ListenableBuilder(
                listenable: Listenable.merge([_preferMonitorHttp, _local]),
                builder: (_, _) => _local.value
                    ? UIs.placeholder
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final method in _methodOrder)
                            _buildMethodSection(method, switch (method) {
                              _Method.monitorHttp => _buildMonitorHttpFields(),
                              _Method.ssh => Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [_buildSshConnFields(), _buildAuth()],
                              ),
                            }),
                        ],
                      ),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildAdvancedSwitchUndoBanner() {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: CardX(
        color: scheme.secondaryContainer.withValues(alpha: 0.65),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          child: Row(
            children: [
              Icon(
                Icons.alt_route,
                size: 18,
                color: scheme.onSecondaryContainer,
              ),
              UIs.width7,
              Expanded(
                child: Text(
                  l10n.routeSwitchAdvancedTitle,
                  style: UIs.text13Bold.copyWith(
                    color: scheme.onSecondaryContainer,
                  ),
                ),
              ),
              Btn.text(
                text: l10n.routeSwitchSimpleUndo,
                onTap: _undoSwitchToAdvanced,
              ),
              Btn.icon(
                text: libL10n.close,
                icon: Icon(
                  Icons.close,
                  size: 18,
                  color: scheme.onSecondaryContainer,
                ),
                onTap: () => _advancedSwitchUndo.value = null,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSimpleViaCard({required bool forMonitor}) {
    final scheme = Theme.of(context).colorScheme;
    final raw = forMonitor ? _monitor.addrCtrl.text : _ipController.text;
    final isPrivate = forMonitor
        ? isPrivateLanMonitorUrl(raw)
        : isPrivateLanHost(raw);
    final isTailscale = forMonitor
        ? detectMonitorUrlHint(raw)?.kind == SimpleHostHintKind.tailscale
        : detectSshHostHint(
                raw,
                tailcatAvailable: _tailcatAvailable,
              )?.kind ==
              SimpleHostHintKind.tailscale;

    Widget quickChip({
      required Key key,
      required IconData icon,
      required String label,
      required RouteQuickAction action,
      bool highlighted = false,
    }) {
      return Material(
        key: key,
        color: highlighted
            ? scheme.primaryContainer
            : scheme.surfaceContainerLowest,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(999),
          side: highlighted
              ? BorderSide.none
              : BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.7)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => _runRouteQuickAction(action, forMonitor: forMonitor),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 13,
                  color: highlighted
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
                    color: highlighted
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return CardX(
      key: ValueKey(forMonitor ? 'simple_via_monitor' : 'simple_via_ssh'),
      color: isPrivate
          ? scheme.secondaryContainer.withValues(alpha: 0.38)
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            leading: Icon(Icons.alt_route, color: scheme.primary),
            title: Text(l10n.routeVia),
            subtitle: isPrivate
                ? Text(l10n.routeViaPrivateTip, style: UIs.text12Grey)
                : null,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(l10n.sshRouteDirect, style: UIs.text12Grey),
                const SizedBox(width: 2),
                const Icon(Icons.keyboard_arrow_right, size: 18),
              ],
            ),
            onTap: () => _runRouteQuickAction(
              RouteQuickAction.via,
              forMonitor: forMonitor,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(52, 0, 12, 10),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                quickChip(
                  key: ValueKey('quick_via_jump_$forMonitor'),
                  icon: Icons.dns_outlined,
                  label: l10n.routeGuideJumpShort,
                  action: RouteQuickAction.jump,
                  highlighted: isPrivate,
                ),
                quickChip(
                  key: ValueKey('quick_via_proxy_$forMonitor'),
                  icon: Icons.alt_route,
                  label: l10n.sshProxy,
                  action: RouteQuickAction.proxy,
                ),
                quickChip(
                  key: ValueKey('quick_via_ts_$forMonitor'),
                  icon: Icons.hub_outlined,
                  label: l10n.tailscaleAccounts,
                  action: RouteQuickAction.tailscale,
                  highlighted: isTailscale,
                ),
                quickChip(
                  key: ValueKey('quick_via_multi_$forMonitor'),
                  icon: Icons.call_split,
                  label: l10n.routeMultiShort,
                  action: RouteQuickAction.multiRoute,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSwitchUndoBanner(_SwitchSimpleUndo undo) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: CardX(
        color: scheme.secondaryContainer.withValues(alpha: 0.65),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          child: Row(
            children: [
              Icon(
                Icons.info_outline,
                size: 18,
                color: scheme.onSecondaryContainer,
              ),
              UIs.width7,
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      undo.title,
                      style: UIs.text13Bold.copyWith(
                        color: scheme.onSecondaryContainer,
                      ),
                    ),
                    if (undo.detail case final detail?) ...[
                      const SizedBox(height: 2),
                      Text(
                        detail,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: UIs.text12Grey.copyWith(
                          color: scheme.onSecondaryContainer.withValues(
                            alpha: 0.85,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Btn.text(
                text: l10n.routeSwitchSimpleUndo,
                onTap: _undoSwitchToSimple,
              ),
              Btn.icon(
                text: libL10n.close,
                icon: Icon(
                  Icons.close,
                  size: 18,
                  color: scheme.onSecondaryContainer,
                ),
                onTap: () => _switchUndo.value = null,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// [otherIsLocal] is whether another server already is this device.
  Widget _buildConnectionGroup({required bool otherIsLocal}) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _useSsh,
        _useMonitorHttp,
        _preferMonitorHttp,
        _local,
      ]),
      builder: (_, _) {
        final localRow =
            (LocalServer.isSupported && !otherIsLocal) || _local.value
            ? _buildLocalRow()
            : null;
        if (_local.value) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ?localRow,
              _buildGroupNote(
                LocalServer.isSupported
                    ? l10n.localServerTip
                    : l10n.localServerUnsupported,
              ),
            ],
          );
        }

        final order = _methodOrder;
        final live = order.where(_methodOn).toList();
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ?localRow,
            ReorderableListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              buildDefaultDragHandles: false,
              onReorderItem: (_, _) =>
                  _preferMonitorHttp.value = !_preferMonitorHttp.value,
              children: [
                for (final (at, method) in order.indexed)
                  _buildMethodRow(method, at: at, live: live),
              ],
            ),
            if (live.isEmpty) _buildGroupNote(l10n.transportNoneOn),
          ],
        );
      },
    );
  }

  /// The switch that makes this server the device the app runs on.
  ///
  /// Above the two methods rather than a third row among them: those are
  /// ordered and this is not, and while it is on they are not dialled at all.
  void _setLocal(bool v) {
    _local.value = v;
    if (v) _cancelSimpleCloudflareProbe();
    if (!v && !_useSsh.value && !_useMonitorHttp.value) {
      if (_ipController.text.trim().isNotEmpty) {
        _useSsh.value = true;
      } else if (_monitor.addrCtrl.text.trim().isNotEmpty) {
        _useMonitorHttp.value = true;
      } else {
        _useSsh.value = true;
      }
    }
  }

  Widget _buildLocalRow() {
    return ListTile(
      leading: const Icon(Icons.computer),
      title: Text(l10n.thisDevice),
      subtitle: Text(
        Platform.localHostname,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: UIs.text12Grey,
      ),
      trailing: SwitchX(
        value: _local.value,
        onChanged: _setLocal,
      ),
      onTap: () => _setLocal(!_local.value),
    ).cardx;
  }

  Widget _buildMethodRow(
    _Method method, {
    required int at,
    required List<_Method> live,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final on = _methodOn(method);
    final ordinal = on ? '${live.indexOf(method) + 1}' : '—';
    final leads = on && live.firstOrNull == method;
    final summaryListenable = switch (method) {
      _Method.monitorHttp => _monitor.addrCtrl,
      _Method.ssh => Listenable.merge([
        _ipController,
        _usernameController,
        _portController,
      ]),
    };

    return CardX(
      key: ValueKey(method),
      child: InkWell(
          // Tapping the row promotes it, so the order is reachable without a
          // drag: two rows are a long press and a short travel, which is a lot
          // of gesture for a choice between two things.
          onTap: () => _preferMonitorHttp.value =
              method == _Method.monitorHttp,
          child: Padding(
            // 5 rather than the design's 9, because Material's switch is not
            // the design's. `shrinkWrap` already dropped its tap target, and
            // what is left — `_kSwitchMinSize`, 40 — is still taller than the
            // two lines of text beside it, so the row's height is the switch's
            // and the padding is the only part of it this page decides.
            padding: const EdgeInsets.fromLTRB(7, 5, 13, 5),
            child: Row(
              children: [
                ReorderableDragStartListener(
                  index: at,
                  child: Icon(
                    Icons.drag_indicator,
                    size: 19,
                    color: UIs.textGrey.color,
                  ),
                ),
                const SizedBox(width: 9),
                Container(
                  width: 19,
                  height: 19,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: leads
                        ? scheme.primary
                        : scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    ordinal,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: leads
                          ? scheme.onPrimary
                          : on
                          ? null
                          : UIs.textGrey.color,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(width: 9),
                Icon(method.icon, size: 19, color: UIs.textGrey.color),
                const SizedBox(width: 13),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              method.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                                color: on ? null : UIs.textGrey.color,
                              ),
                            ),
                          ),
                          if (method.tip case final tip?) ...[
                            const SizedBox(width: 5),
                            TipButton(tip, isMarkdown: true),
                          ],
                        ],
                      ),
                      ListenableBuilder(
                        listenable: summaryListenable,
                        builder: (_, _) {
                          final summary = _methodSummary(method);
                          if (summary.isEmpty) return UIs.placeholder;
                          return Text(
                            summary,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: UIs.text12Grey,
                          );
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 9),
                SwitchX(
                  value: on,
                  onChanged: (val) => switch (method) {
                    _Method.monitorHttp => _useMonitorHttp.value = val,
                    _Method.ssh => () {
                      _useSsh.value = val;
                      if (!val) _cancelSimpleCloudflareProbe();
                    }(),
                  },
                ),
              ],
            ),
          ),
        ),
    );
  }

  /// One method's own fields, under a heading that says what it is for.
  ///
  /// The fields stay on the page when the switch is off — that is what off
  /// means — but a section that showed them with nothing to say about them
  /// would read as a method that is on, so what a switched-off section carries
  /// is one line saying they are kept.
  Widget _buildMethodSection(_Method method, Widget fields) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _useSsh,
        _useMonitorHttp,
        _preferMonitorHttp,
      ]),
      builder: (_, _) {
        final title = method.label;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildGroupTitle(title, tip: method.tip),
            if (!_methodOn(method))
              _buildGroupNote(l10n.transportSectionOff)
            else
              fields,
          ],
        );
      },
    );
  }
}
