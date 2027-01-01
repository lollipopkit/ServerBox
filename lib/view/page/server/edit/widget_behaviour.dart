part of 'edit.dart';

extension _BehaviourWidgets on _ServerEditPageState {
  Widget _buildEnvs() {
    return _env.listenVal((val) {
      final subtitle = val.isEmpty
          ? null
          : Text(val.keys.join(','), style: UIs.textGrey);
      return ListTile(
        leading: const Icon(HeroIcons.variable),
        subtitle: subtitle,
        title: Text(l10n.envVars),
        trailing: const Icon(Icons.keyboard_arrow_right),
        onTap: () async {
          final res = await KvEditor.route.go(
            context,
            KvEditorArgs(data: val),
          );
          if (res == null || !mounted) return;
          _env.value = res;
        },
      ).cardx;
    });
  }

  /// What this server does once it is reachable.
  ///
  /// Separate from the connection above because none of it is about getting
  /// there, and separate from `Optional` below because every server has an
  /// answer to all three whether or not anybody set one.
  Widget _buildBehaviourGroup({bool topAligned = false}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        topAligned
            ? GroupTitle(
                l10n.behaviour,
                padding: const EdgeInsets.fromLTRB(3, 4, 3, 7),
              )
            : _buildGroupTitle(l10n.behaviour),
        ListTile(
          leading: const Icon(Icons.bolt),
          title: Text(l10n.autoConnect),
          trailing: _autoConnect.listenVal(
            (val) => SwitchX(
              value: val,
              onChanged: (val) {
                _autoConnect.value = val;
              },
            ),
          ),
        ).cardx,
        _buildSudoPassword(),
        _buildEnvs(),
      ],
    );
  }

  /// Everything a server can have and most do not.
  ///
  /// One `More` held fifteen entries in a flat list, so finding Wake on LAN
  /// meant reading past a logo URL and a coordinate. They are grouped by the
  /// question they answer and each group is folded, which also gives the four
  /// that are whole subsystems — PVE, the BMC, Wake on LAN, what the status
  /// script collects — a name on the page instead of a row in the middle of
  /// one.
  ///
  /// [ExpandTile] rather than a page each: a group's fields belong to the
  /// server being edited, and a page would be a second form with its own save.
  Widget _buildOptionalGroup() {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _advancedMode,
        _routeDraft,
        _local,
        _keepLocalPve,
        _keepLocalBmc,
        _keepLocalWol,
        _systemType,
      ]),
      builder: (_, _) {
        final isLocal = _isLocalSelected;
        final showPve = !isLocal || _localHasPve || _keepLocalPve.value;
        final showBmc = !isLocal || _localSupportsBmc || _keepLocalBmc.value;
        final showWol = !isLocal || _keepLocalWol.value;
        final showLocalPveClear = isLocal && !_localHasPve;
        final showLocalBmcClear = isLocal && !_localSupportsBmc;

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildGroupTitle(l10n.optional),
            if (!isLocal)
              _buildOptionalTile(
                key: const ValueKey('optional_ssh_advanced'),
                icon: Icons.tune,
                title: l10n.sshAdvanced,
                summary: Text(l10n.sshAdvancedTip),
                children: [
                  _buildFileTransport(),
                  _buildMosh(),
                  _buildScriptDir(isLocal: false),
                  _buildSystemType(),
                ],
              ),
            _buildOptionalTile(
              key: const ValueKey('optional_appearance'),
              icon: Icons.image_outlined,
              title: l10n.appearanceAndPlace,
              summary: Text(l10n.appearanceAndPlaceTip),
              children: [
                Input(
                  controller: _logoUrlCtrl,
                  type: TextInputType.url,
                  icon: Icons.image,
                  label: 'Logo URL',
                  hint: 'https://example.com/logo.png',
                  suggestion: false,
                ),
                _buildGeo(),
              ],
            ),
            // Where "remove temperature from the status script" is actually done,
            // which is what the detail page's advice on an unreadable section
            // points at.
            _buildOptionalTile(
              key: const ValueKey('optional_status_collection'),
              icon: MingCute.dashboard_line,
              title: l10n.statusCollection,
              summary: Text(l10n.statusCollectionTip),
              children: [
                _buildDisabledCmdTypes(),
                _buildCustomCmds(),
                _buildStorageCollection(),
                if (isLocal) _buildScriptDir(isLocal: true),
                if (isLocal && _systemType.value != null) _buildSystemType(),
                _buildCustomDev(),
              ],
            ),
            if (showPve)
              _buildOptionalTile(
                key: _pve.key,
                icon: MingCute.server_line,
                title: 'PVE',
                summary: const Text('Proxmox VE'),
                initiallyExpanded:
                    widget.args?.section == ServerEditSection.pve,
                children: [
                  _buildPVEs(),
                  if (showLocalPveClear)
                    _buildClearOptionalTile(
                      key: const ValueKey('clear_local_pve'),
                      onClear: _clearLocalPve,
                    ),
                ],
              ),
            if (showBmc)
              _buildOptionalTile(
                key: const ValueKey('optional_bmc'),
                icon: MingCute.chip_line,
                title: 'BMC (Redfish)',
                // The mark, not the word: a right-aligned summary is a phrase read
                // at a glance, and this one is the same word in every locale. The
                // sentence is under the heading's `?`, first, because what matters
                // about this one is that nothing here is guaranteed and this is
                // where someone decides to turn it on.
                summary: Feature.bmc.mark(),
                tip: _withBetaTip(Feature.bmc, l10n.bmcTip),
                children: [
                  _buildBmc(),
                  if (showLocalBmcClear)
                    _buildClearOptionalTile(
                      key: const ValueKey('clear_local_bmc'),
                      onClear: _clearLocalBmc,
                    ),
                ],
              ),
            if (showWol)
              _buildOptionalTile(
                key: const ValueKey('optional_wol'),
                icon: Icons.power_settings_new,
                title: 'Wake on LAN',
                summary: Feature.wakeOnLan.mark(),
                tip: _withBetaTip(Feature.wakeOnLan, l10n.wolTip),
                children: [
                  _buildWOLs(),
                  if (isLocal)
                    _buildClearOptionalTile(
                      key: const ValueKey('clear_local_wol'),
                      onClear: _clearLocalWol,
                    ),
                ],
              ),
          ],
        );
      },
    );
  }

  Widget _buildClearOptionalTile({
    required Key key,
    required VoidCallback onClear,
  }) {
    final color = Theme.of(context).colorScheme.error;
    return ListTile(
      key: key,
      leading: Icon(Icons.delete_outline, color: color),
      title: Text(libL10n.clear, style: TextStyle(color: color)),
      onTap: onClear,
    ).cardx;
  }

  /// A folded group: what it is on the left, what it amounts to on the right,
  /// and its fields as rows below rather than inside it.
  ///
  /// [ExpandableTile] rather than `ExpandTile`, because an `ExpansionTile`
  /// holds its children inside itself: a card around it put the fields inside
  /// the header's card, and no card left the header the one row on this page
  /// without one. Every other row of this form is a card, and opening a group
  /// should add rows, not grow a box.
  ///
  /// [tip] is what the group used to spend a row of its own explaining. A
  /// whole tile for a paragraph nobody reads twice was the first thing inside
  /// two of these groups, above the fields they describe; on the heading it is
  /// one glyph, and it is there before the group is opened.
  /// [tip] led by the sentence that [feature] is in beta, while it is.
  String _withBetaTip(Feature feature, String tip) =>
      feature.beta ? '${l10n.betaTip}\n\n$tip' : tip;

  Widget _buildOptionalTile({
    required IconData icon,
    required String title,
    required Widget? summary,
    required List<Widget> children,
    String? tip,
    Key? key,
    bool initiallyExpanded = false,
  }) {
    return ExpandableTile(
      key: key,
      initiallyExpanded: initiallyExpanded,
      leading: Icon(icon),
      title: tip == null ? Text(title) : TipText(title, tip),
      summary: summary,
      children: children,
    );
  }

  Widget _buildSudoPassword() {
    return _hasStoredSudoPassword.listenVal((hasValue) {
      final subtitle = switch (hasValue) {
        true => Text(libL10n.configured, style: UIs.textGrey),
        false => Text(libL10n.empty, style: UIs.textGrey),
        null => Text(libL10n.loadingEllipsis, style: UIs.textGrey),
      };
      return ListTile(
        leading: const Icon(Icons.password),
        title: Text(libL10n.sudoPassword),
        subtitle: subtitle,
        trailing: const Icon(Icons.keyboard_arrow_right),
        onTap: _onTapSudoPassword,
      ).cardx;
    });
  }

  Widget _buildScriptDir({required bool isLocal}) {
    final pathLabel = isLocal ? libL10n.path : l10n.remotePath;
    return Input(
      controller: _scriptDirCtrl,
      type: TextInputType.text,
      label: '$pathLabel (Shell ${libL10n.install})',
      icon: Icons.folder,
      hint: '~/.config/server_box',
      suggestion: false,
    );
  }

  /// Where this server is, when the app has no way to find out.
  ///
  /// The tip is its own row because [Input] takes a label rather than a
  /// widget, so there is nowhere in the field itself to say what the numbers
  /// are for — and "Location" on a page full of addresses reads as another
  /// one.
  Widget _buildGeo() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          leading: const Icon(MingCute.question_line),
          title: TipText(libL10n.location, l10n.locationTip),
        ).cardx,
        Input(
          controller: _geoCtrl,
          // The plain text keyboard, not a numeric one. Android's numeric IME
          // offers digits, `-` and `.` and neither a comma nor a space — so
          // with `numberWithOptions` the only thing that could be typed here
          // was `39.9042116.4074`, which does not parse, and saving is now
          // refused rather than silently dropped. The comment that used to sit
          // here said this and the code did the opposite.
          type: TextInputType.text,
          icon: Icons.public,
          label: '${libL10n.location} (lat, lon)',
          hint: '39.9042, 116.4074',
          suggestion: false,
        ),
      ],
    );
  }

  Widget _buildCustomDev() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildGroupTitle(l10n.specifyDev, tip: l10n.specifyDevTip),
        Input(
          controller: _preferTempDevCtrl,
          type: TextInputType.text,
          label: libL10n.temperature,
          icon: MingCute.low_temperature_line,
          hint: 'nvme-pci-0400',
          suggestion: false,
        ),
        _tempIsCelsius.listenVal(
          (v) => ListTile(
            leading: const Icon(Icons.thermostat),
            title: TipText('${libL10n.temperature} (°C)', l10n.tempIsCelsiusTip),
            trailing: SwitchX(
              value: v,
              onChanged: (val) => _tempIsCelsius.value = val,
            ),
            onTap: () => _tempIsCelsius.value = !v,
          ).cardx,
        ),
        Input(
          controller: _netDevCtrl,
          type: TextInputType.text,
          label: libL10n.net,
          icon: ZondIcons.network,
          hint: 'eth0',
          suggestion: false,
        ),
      ],
    );
  }

  Widget _buildSystemType() {
    return _systemType.listenVal((val) {
      return ListTile(
        leading: Icon(MingCute.laptop_2_line),
        title: Text(libL10n.system),
        trailing: ContextMenuButton(
          actions: () => [
            for (final (type, name) in [
              (null, libL10n.auto),
              (SystemType.linux, 'Linux'),
              (SystemType.bsd, 'BSD'),
              (SystemType.windows, 'Windows'),
            ])
              ContextMenuAction(
                text: name,
                checked: type == val,
                onTap: () => _systemType.value = type,
              ),
          ],
          child: ContextMenuButton.value(
            Text(
              val?.name ?? libL10n.auto,
              style: TextStyle(color: val == null ? Colors.grey : null),
            ),
          ),
        ),
      ).cardx;
    });
  }

  Widget _buildFileTransport() {
    return ListenableBuilder(
      listenable: Listenable.merge([_advancedMode, _routeDraft, _useSsh, _local]),
      builder: (_, _) {
        if (!_hasAnySshConfigured) return UIs.placeholder;
        return _buildFileTransportTile();
      },
    );
  }

  Widget _buildFileTransportTile() {
    return _sshUsage.fileTransport.listenVal((val) {
      return ListTile(
        leading: const Icon(MingCute.transfer_2_line),
        title: TipText(libL10n.file, l10n.sshFileTransportTip),
        trailing: ContextMenuButton(
          actions: () => [
            for (final (t, name) in [
              (SshFileTransport.sftp, 'SFTP'),
              (SshFileTransport.scp, 'SCP'),
            ])
              ContextMenuAction(
                text: name,
                checked: t == val,
                onTap: () => _sshUsage.fileTransport.value = t,
              ),
          ],
          child: ContextMenuButton.value(
            Text(val == SshFileTransport.scp ? 'SCP' : 'SFTP'),
          ),
        ),
      ).cardx;
    });
  }

  Widget _buildMosh() {
    return ListenableBuilder(
      listenable: Listenable.merge([
        _advancedMode,
        _routeDraft,
        _useSsh,
        _local,
        _sshUsage.moshEnabled,
        _sshUsage.moshPrediction,
      ]),
      builder: (_, _) {
        if (!_hasAnySshConfigured) return UIs.placeholder;
        final blockedByProxy = _isMoshBlockedByRoute;
        final enabled = _sshUsage.moshEnabled.value && !blockedByProxy;
        final prediction = _sshUsage.moshPrediction.value;
        String predictionLabel(MoshPrediction mode) => switch (mode) {
          MoshPrediction.adaptive => l10n.moshPredictionAdaptive,
          MoshPrediction.always => l10n.moshPredictionAlways,
          MoshPrediction.never => l10n.moshPredictionNever,
        };
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(MingCute.signal_line),
              title: TipText(l10n.mosh, l10n.moshTip),
              subtitle: blockedByProxy
                  ? Text(l10n.moshUnavailableViaProxy, style: UIs.textGrey)
                  : null,
              trailing: SwitchX(
                value: enabled,
                onChanged: blockedByProxy
                    ? null
                    : (v) => _sshUsage.moshEnabled.value = v,
              ),
              onTap: blockedByProxy
                  ? null
                  : () => _sshUsage.moshEnabled.value = !_sshUsage.moshEnabled.value,
            ).cardx,
            if (enabled) ...[
              ListTile(
                leading: const Icon(MingCute.flash_line),
                title: Text(l10n.moshPrediction),
                trailing: ContextMenuButton(
                  actions: () => [
                    for (final mode in MoshPrediction.values)
                      ContextMenuAction(
                        text: predictionLabel(mode),
                        checked: mode == prediction,
                        onTap: () => _sshUsage.moshPrediction.value = mode,
                      ),
                  ],
                  child: ContextMenuButton.value(
                    Text(predictionLabel(prediction)),
                  ),
                ),
              ).cardx,
              Input(
                controller: _sshUsage.moshPortCtrl,
                icon: Icons.cable,
                label: l10n.moshUdpPort,
                hint: '60000:61000',
                suggestion: false,
              ),
              Input(
                controller: _sshUsage.moshServerPathCtrl,
                icon: MingCute.terminal_box_line,
                label: l10n.moshServerPath,
                hint: 'mosh-server',
                suggestion: false,
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildCustomCmds() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildGroupTitle(l10n.customCmd),
        // No count and no preview: the commands are on the server, and this
        // page has not asked it. The editor is what reads them.
        ListTile(
          leading: const Icon(MingCute.command_line),
          title: Text(libL10n.edit),
          trailing: const Icon(Icons.keyboard_arrow_right),
          onTap: _onTapCustomItem,
        ).cardx,
        ListTile(
          leading: const Icon(MingCute.doc_line),
          title: Text(libL10n.doc),
          trailing: const Icon(Icons.open_in_new, size: 17),
          onTap: Urls.customCmdDoc.launchUrl,
        ).cardx,
      ],
    );
  }

  Widget _buildStorageCollection() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildGroupTitle(libL10n.disk),
        _disabledCmdTypes.listenVal((_) {
          final diskInfoEnabled = !_isCmdGroupDisabled(_diskInfoCmdTypes);
          return ListTile(
            leading: const Icon(Icons.storage),
            title: Text(libL10n.disk),
            subtitle: Text(
              _diskInfoCmdTypes.map((e) => e.displayName).join(', '),
              style: UIs.textGrey,
            ),
            trailing: SwitchX(
              value: diskInfoEnabled,
              onChanged: (value) {
                _setCmdGroupDisabled(_diskInfoCmdTypes, !value);
              },
            ),
            onTap: () {
              _setCmdGroupDisabled(_diskInfoCmdTypes, diskInfoEnabled);
            },
          ).cardx;
        }),
        _diskCountsNetwork.listenVal(
          (v) => ListTile(
            leading: const Icon(Icons.lan_outlined),
            title: TipText(l10n.diskCountsNetwork, l10n.diskCountsNetworkTip),
            trailing: SwitchX(
              value: v,
              onChanged: (val) => _diskCountsNetwork.value = val,
            ),
            onTap: () => _diskCountsNetwork.value = !v,
          ).cardx,
        ),
      ],
    );
  }

  Widget _buildDisabledCmdTypes() {
    return _disabledCmdTypes.listenVal((disabled) {
      return ListTile(
        leading: const Icon(Icons.disabled_by_default),
        title: Text('${libL10n.disabled} ${libL10n.cmd}'),
        subtitle: disabled.isEmpty
            ? null
            : Text(disabled.join(', '), style: UIs.textGrey),
        trailing: const Icon(Icons.keyboard_arrow_right),
        onTap: _onTapDisabledCmdTypes,
      );
    }).cardx;
  }

  /// The one button that writes anything.
  ///
  /// A filled button rather than an icon, because it is the page's only
  /// outcome and the two icons beside it are not: `Delete` and the script tip
  /// are recognised by their glyphs, and a third glyph among them would be a
  /// save that looks like a third utility.
  Widget _buildSaveBtn() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 7),
      child: FilledButton(
        onPressed: _onSave,
        style: FilledButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 17),
          visualDensity: VisualDensity.compact,
        ),
        child: Text(libL10n.save),
      ),
    );
  }

  Widget _buildDiscoverBtn() {
    return Btn.icon(
      text: l10n.discoverSshServers,
      onTap: _onTapDiscover,
      icon: const Icon(Icons.radar),
    );
  }

  Widget _buildWriteScriptTip() {
    return ListenableBuilder(
      listenable: Listenable.merge([_advancedMode, _routeDraft, _useSsh, _local]),
      builder: (_, _) {
        if (!_hasAnySshConfigured) return UIs.placeholder;
        return Btn.icon(
          text: libL10n.attention,
          onTap: () {
            context.showSheet(
              title: libL10n.attention,
              child: SimpleMarkdown(data: l10n.writeScriptTip),
              actions: Btnx.oks,
            );
          },
          icon: const Icon(Icons.tips_and_updates),
        );
      },
    );
  }

  Widget _buildDelBtn() {
    return _saving.listenVal(
      (saving) => Btn.icon(
        text: libL10n.delete,
        onTap: saving
            ? null
            : () async {
                if (_saving.value) return;
                final cur = spi;
                if (cur == null) return;
                _saving.value = true;
                try {
                  final deleted = await confirmAndDeleteServers(
                    context,
                    ref,
                    [cur],
                  );
                  if (!deleted || !mounted) return;
                  context.pop(true);
                } finally {
                  if (mounted) _saving.value = false;
                }
              },
        icon: Icon(
          Icons.delete,
          color: saving ? Theme.of(context).disabledColor : null,
        ),
      ),
    );
  }
}

/// Unfolds and fades a [SimpleHostHint] callout via [Reveal], caching the last
/// non-null hint across the closing fold so the card collapses smoothly rather
/// than popping out on frame 1.
final class _HostHintReveal extends StatefulWidget {
  const _HostHintReveal({
    required this.hint,
    required this.builder,
  });

  final SimpleHostHint? hint;
  final Widget Function(BuildContext context, SimpleHostHint hint) builder;

  @override
  State<_HostHintReveal> createState() => _HostHintRevealState();
}

final class _HostHintRevealState extends State<_HostHintReveal> {
  SimpleHostHint? _cachedHint;

  @override
  void initState() {
    super.initState();
    _cachedHint = widget.hint;
  }

  @override
  void didUpdateWidget(_HostHintReveal old) {
    super.didUpdateWidget(old);
    if (widget.hint != null) {
      _cachedHint = widget.hint;
    }
  }

  @override
  Widget build(BuildContext context) {
    final open = widget.hint != null;
    final active = widget.hint ?? _cachedHint;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : Durations.short4;
    return Reveal(
      open: open,
      duration: Durations.short4,
      children: [
        if (active != null)
          IgnorePointer(
            ignoring: !open,
            child: AnimatedOpacity(
              opacity: open ? 1 : 0,
              duration: duration,
              curve: Curves.easeOutCubic,
              child: AnimatedSwitcher(
                duration: duration,
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                layoutBuilder: _nonInteractiveOutgoingLayout(
                  Alignment.topCenter,
                ),
                child: KeyedSubtree(
                  key: ValueKey(active.key),
                  child: widget.builder(context, active),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// `AnimatedSwitcher` layout builder that keeps outgoing children non-tappable
/// and unfocusable while they animate out, leaving [currentChild] interactive.
AnimatedSwitcherLayoutBuilder _nonInteractiveOutgoingLayout(
  AlignmentGeometry alignment,
) {
  return (Widget? currentChild, List<Widget> previousChildren) => Stack(
    alignment: alignment,
    children: [
      for (final prev in previousChildren)
        IgnorePointer(child: ExcludeFocus(child: prev)),
      ?currentChild,
    ],
  );
}

/// Places two related form inputs side by side when the column is wide enough
/// (`>= 480px`) and stacks them vertically on narrower widths.
final class _FieldPair extends StatelessWidget {
  const _FieldPair({
    required this.first,
    required this.second,
    this.firstFlex = 1,
    this.secondFlex = 1,
  });

  final Widget first;
  final Widget second;
  final int firstFlex;
  final int secondFlex;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (_, cons) {
        if (cons.maxWidth < 480) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [first, second],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: firstFlex, child: first),
            const SizedBox(width: 2),
            Expanded(flex: secondFlex, child: second),
          ],
        );
      },
    );
  }
}
