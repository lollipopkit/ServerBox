import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/route_draft.dart';
import 'package:server_box/core/ssh/agent.dart';
import 'package:server_box/core/ssh/control_master.dart';
import 'package:server_box/core/utils/app_auth.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/private_key.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/tailscale_account.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/route/credentials_page.dart';
import 'package:server_box/view/page/server/edit/route_guidance.dart'
    show
        RouteHopPickDirect,
        RouteHopPickMultiRoute,
        RouteHopPickUpdated,
        pickRouteHopForNode;
import 'package:server_box/view/widget/cert_sheet.dart';
import 'package:server_box/view/widget/route_delete_confirm.dart';

export 'package:server_box/view/page/server/edit/route_hop_sheets.dart';

/// Opens a sheet to add ([routeIndex] == null) or edit one route and its hop
/// chain, returning the updated [RouteDraftState] or `null` if cancelled.
Future<RouteDraftState?> showRouteItemEditorSheet(
  BuildContext context, {
  required WidgetRef ref,
  required String serverId,
  required RouteDraftState draft,
  required int? routeIndex,
  NodeKind? initialDestKind,
  String? initialViaNodeId,
  required bool allowLocal,
  required bool tailcatAvailable,
  Set<String> persistedCredIdsWithPwd = const {},
}) {
  return showResizableSheet<RouteDraftState>(
    context,
    restLimit: 0.85,
    builder: (sheetCtx) => _RouteItemEditorBody(
      serverId: serverId,
      initialDraft: draft,
      routeIndex: routeIndex,
      initialDestKind: initialDestKind,
      initialViaNodeId: initialViaNodeId,
      allowLocal: allowLocal,
      tailcatAvailable: tailcatAvailable,
      persistedCredIdsWithPwd: persistedCredIdsWithPwd,
    ),
  );
}

class _RouteItemEditorBody extends ConsumerStatefulWidget {
  const _RouteItemEditorBody({
    required this.serverId,
    required this.initialDraft,
    required this.routeIndex,
    this.initialDestKind,
    this.initialViaNodeId,
    required this.allowLocal,
    required this.tailcatAvailable,
    required this.persistedCredIdsWithPwd,
  });

  final String serverId;
  final RouteDraftState initialDraft;
  final int? routeIndex;
  final NodeKind? initialDestKind;
  final String? initialViaNodeId;
  final bool allowLocal;
  final bool tailcatAvailable;
  final Set<String> persistedCredIdsWithPwd;

  @override
  ConsumerState<_RouteItemEditorBody> createState() =>
      _RouteItemEditorBodyState();
}

class _RouteItemEditorBodyState extends ConsumerState<_RouteItemEditorBody> {
  late RouteDraftState _draft;
  late NodeKind _destKind;
  String? _sharedNodeId;
  String? _ownedNodeId;
  String? _ownedSshAlias;

  // SSH destination fields
  final _hostCtrl = TextEditingController();
  final _portCtrl = TextEditingController(text: '22');
  final _userCtrl = TextEditingController(text: 'root');
  final _pwdCtrl = TextEditingController();
  final _controlPathCtrl = TextEditingController();
  final _agentCtrl = TextEditingController();
  List<String> _keyIds = [];
  List<String> _identityFiles = [];
  bool _forwardAgent = false;
  bool _legacyAlgorithms = false;

  // Monitor destination fields
  final _urlCtrl = TextEditingController();
  final _certCtrl = TextEditingController();
  String? _certPinnedUrl;
  String? _certPinnedHopSnapshot;
  bool _allowInsecure = false;

  // Credential ownership for private destination node
  String? _sharedCredId;
  String? _ownedCredId;
  bool _hasStoredPwd = false;

  // Hop (via) node id (may live in _draft.ownedNodes or store)
  String? _viaNodeId;
  bool _viaEdited = false;

  String? _currentEffectiveVia({Map<String, String> keyRemap = const {}}) {
    if (_viaNodeId != null) return keyRemap[_viaNodeId] ?? _viaNodeId;
    if (!_viaEdited &&
        _ownedNodeId != null &&
        !_draft.clearedPendingViaNodeIds.contains(_ownedNodeId)) {
      return Stores.node.pendingViaOf(_ownedNodeId!);
    }
    return null;
  }

  ({Map<String, Node> nodesById, Map<String, String> keyRemap})
  _liveMergedState() {
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final rekeyed = _draft.rekeyCollidingPendingTailscale(storeNodes);
    final merged = rekeyed.draft.mergedMaps(
      serverId: widget.serverId,
      storeNodes: storeNodes,
      storeCreds: const {},
    );
    return (nodesById: merged.nodesById, keyRemap: rekeyed.keyRemap);
  }

  String _liveHopSnapshot([
    Map<String, Node>? nodesById,
    Map<String, String> keyRemap = const {},
  ]) {
    if (nodesById != null) {
      return RouteDraftState.hopEndpointSnapshot(
        _currentEffectiveVia(keyRemap: keyRemap),
        nodesById,
      );
    }
    final live = _liveMergedState();
    return RouteDraftState.hopEndpointSnapshot(
      _currentEffectiveVia(keyRemap: live.keyRemap),
      live.nodesById,
    );
  }

  @override
  void initState() {
    super.initState();
    final storeNodes = {for (final n in Stores.node.fetch()) n.id: n};
    final storeCreds = {for (final c in Stores.credential.fetch()) c.id: c};
    final rekeyedInit = widget.initialDraft.rekeyCollidingPendingTailscale(
      storeNodes,
    );
    _draft = rekeyedInit.draft;
    final merged = _draft.mergedMaps(
      serverId: widget.serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );

    if (widget.routeIndex case final idx?) {
      final route = _draft.routes[idx];
      final node = merged.nodesById[route.nodeId];
      if (node != null) {
        _destKind = node.kind;
        if (node.isShared) {
          _sharedNodeId = node.id;
        } else {
          _ownedNodeId = node.id;
          _viaNodeId = node.via;
          switch (node) {
            case SshNode(
              :final host,
              :final port,
              :final credentialId,
              :final legacyAlgorithms,
              :final controlPath,
              :final alias,
            ):
              _hostCtrl.text = host;
              _portCtrl.text = '$port';
              _legacyAlgorithms = legacyAlgorithms;
              _controlPathCtrl.text = controlPath ?? '';
              _ownedSshAlias = alias;
              _hydrateCred(merged.credsById[credentialId]);
            case MonitorNode(
              :final url,
              :final credentialId,
              :final certSha256,
              :final allowInsecure,
            ):
              _urlCtrl.text = url.toString();
              _certCtrl.text = certSha256 ?? '';
              if (certSha256 != null && certSha256.isNotEmpty) {
                _certPinnedUrl = url.toString();
                _certPinnedHopSnapshot = _liveHopSnapshot(merged.nodesById);
              }
              _allowInsecure = allowInsecure;
              _hydrateCred(merged.credsById[credentialId]);
            case LocalNode():
              break;
            default:
              break;
          }
        }
      } else {
        _destKind = NodeKind.ssh;
      }
    } else {
      final preferredKind = widget.initialDestKind ?? NodeKind.ssh;
      _destKind = preferredKind;
      if (widget.initialViaNodeId case final initVia?) {
        final resolvedVia = rekeyedInit.keyRemap[initVia] ?? initVia;
        _viaNodeId = resolvedVia;
        _viaEdited = true;
        final viaNode = merged.nodesById[resolvedVia];
        if (viaNode is TailcatNode ||
            viaNode is CommandNode ||
            viaNode is CloudflareNode) {
          _destKind = NodeKind.ssh;
        }
        if (viaNode is TailcatNode) {
          _hostCtrl.text = TailcatNode.displayHost;
        }
      }
    }
  }

  void _hydrateCred(Credential? cred) {
    if (cred == null) return;
    if (cred.isShared) {
      _sharedCredId = cred.id;
      return;
    }
    _ownedCredId = cred.id;
    switch (cred) {
      case SshCredential(
        :final user,
        :final pwd,
        :final keyIds,
        :final identityFiles,
        :final identityAgent,
        :final forwardAgent,
      ):
        _userCtrl.text = user;
        _pwdCtrl.text = pwd ?? '';
        _hasStoredPwd =
            pwd != null &&
            pwd.isNotEmpty &&
            widget.persistedCredIdsWithPwd.contains(cred.id);
        _keyIds = List<String>.from(keyIds);
        _identityFiles = List<String>.from(identityFiles);
        _agentCtrl.text = identityAgent ?? '';
        _forwardAgent = forwardAgent;
      case MonitorCredential(:final pwd):
        _pwdCtrl.text = pwd ?? '';
        _hasStoredPwd =
            pwd != null &&
            pwd.isNotEmpty &&
            widget.persistedCredIdsWithPwd.contains(cred.id);
      case ProxyCredential() || CloudflareCredential():
        break;
    }
  }

  @override
  void dispose() {
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _userCtrl.dispose();
    _pwdCtrl.dispose();
    _controlPathCtrl.dispose();
    _agentCtrl.dispose();
    _urlCtrl.dispose();
    _certCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final storeNodes = {
      for (final n in ref.watch(routeNodesProvider)) n.id: n,
    };
    final storeCreds = {
      for (final c in ref.watch(routeCredentialsProvider)) c.id: c,
    };
    final tsAccounts = {
      for (final a in ref.watch(tailscaleAccountProvider).accounts) a.id: a,
    };
    final serversById = ref.watch(serversProvider).servers;
    final pkis = ref.watch(privateKeyProvider).keys;
    final rekeyed = _draft.rekeyCollidingPendingTailscale(storeNodes);
    final merged = rekeyed.draft.mergedMaps(
      serverId: widget.serverId,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
    );

    final activeVia = _currentEffectiveVia(keyRemap: rekeyed.keyRemap);
    final sharedDestNodes = [
      for (final n in storeNodes.values)
        if (n.isShared &&
            n.kind == _destKind &&
            (activeVia == null || n.via == activeVia))
          n,
    ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? ''));

    final neededCredKind = _destKind.credentialKind;
    final sharedCreds = neededCredKind == null
        ? const <Credential>[]
        : ([
            for (final c in storeCreds.values)
              if (c.isShared && c.kind == neededCredKind) c,
          ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? '')));

    return Padding(
      padding: const EdgeInsets.fromLTRB(17, 4, 17, 17),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.routeIndex == null ? l10n.routeAddRoute : libL10n.edit,
                  style: UIs.text18,
                ),
              ),
              Btn.cancel(),
              UIs.width7,
              FilledButton(
                onPressed: () => _onConfirm(storeNodes),
                child: Text(libL10n.ok),
              ),
            ],
          ),
          UIs.height13,
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.routeIndex == null) ...[
                    Builder(
                      builder: (_) {
                        final activeVia = _currentEffectiveVia(
                          keyRemap: rekeyed.keyRemap,
                        );
                        final viaNode = activeVia == null
                            ? null
                            : merged.nodesById[activeVia];
                        final sshOnlyVia =
                            viaNode is TailcatNode ||
                            viaNode is CommandNode ||
                            viaNode is CloudflareNode;
                        final segments = [
                          const SegmentedTab(
                            value: NodeKind.ssh,
                            label: 'SSH',
                          ),
                          if (!sshOnlyVia)
                            SegmentedTab(
                              value: NodeKind.monitor,
                              label: l10n.monitorAgent,
                            ),
                          if (widget.allowLocal && activeVia == null)
                            SegmentedTab(
                              value: NodeKind.local,
                              label: l10n.thisDevice,
                            ),
                        ];
                        if (segments.length <= 1) return UIs.placeholder;
                        return SegmentedTabs<NodeKind>(
                          expand: true,
                          selected: _destKind,
                          onSelected: (v) => setState(() {
                            _destKind = v;
                            _sharedNodeId = null;
                            _sharedCredId = null;
                            if (v == NodeKind.local) _viaNodeId = null;
                          }),
                          segments: segments,
                        );
                      },
                    ),
                    UIs.height13,
                  ],
                  if (_destKind != NodeKind.local &&
                      (sharedDestNodes.isNotEmpty || _sharedNodeId != null)) ...[
                    _buildSharedNodePicker(sharedDestNodes),
                    UIs.height7,
                  ],
                  if (_sharedNodeId == null && _destKind != NodeKind.local) ...[
                    ..._buildPrivateDestFields(
                      sharedCreds,
                      pkis,
                      merged.nodesById,
                      merged.credsById,
                      rekeyed.keyRemap,
                    ),
                    UIs.height7,
                    _buildHopTile(
                      mergedNodes: merged.nodesById,
                      mergedCreds: merged.credsById,
                      tsAccounts: tsAccounts,
                      serversById: serversById,
                      keyRemap: rekeyed.keyRemap,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSharedNodePicker(List<Node> sharedNodes) {
    final current = _sharedNodeId == null
        ? null
        : sharedNodes.firstWhereOrNull((n) => n.id == _sharedNodeId);
    final staleShared = _sharedNodeId != null && current == null;
    final subtitleText = current != null
        ? (current.name ?? current.derivedLabel())
        : staleShared
        ? '?$_sharedNodeId'
        : l10n.routePrivateBadge;
    return ListTile(
      leading: const Icon(Icons.hub_outlined),
      title: Text(l10n.routeUseSharedNode),
      subtitle: Text(
        subtitleText,
        style: staleShared
            ? UIs.text12.copyWith(color: Theme.of(context).colorScheme.error)
            : current == null
            ? UIs.text12Grey
            : null,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (staleShared)
            Btn.icon(
              text: libL10n.clear,
              icon: const Icon(Icons.close, size: 18),
              onTap: () => setState(() => _sharedNodeId = null),
            ),
          if (sharedNodes.isNotEmpty) const Icon(Icons.keyboard_arrow_right),
        ],
      ),
      onTap: sharedNodes.isEmpty
          ? (staleShared ? () => setState(() => _sharedNodeId = null) : null)
          : () async {
              final picked = await context.showPickSheet<Node>(
                title: l10n.sharedNodes,
                items: sharedNodes,
                display: (n) => n.name ?? n.derivedLabel(),
                initial: current == null ? const [] : [current],
                multi: false,
                clearable: true,
              );
              if (picked == null || !mounted) return;
              setState(() => _sharedNodeId = picked.firstOrNull?.id);
            },
    ).cardx;
  }

  List<Widget> _buildPrivateDestFields(
    List<Credential> sharedCreds,
    List<PrivateKeyInfo> pkis,
    Map<String, Node> mergedNodes,
    Map<String, Credential> mergedCreds,
    Map<String, String> keyRemap,
  ) {
    final credPicker = ListTile(
      leading: const Icon(Icons.key_outlined),
      title: Text(l10n.routeUseSharedCredential),
      subtitle: Text(
        sharedCreds.firstWhereOrNull((c) => c.id == _sharedCredId)?.name ??
            l10n.routePrivateBadge,
        style: _sharedCredId == null ? UIs.text12Grey : null,
      ),
      trailing: const Icon(Icons.keyboard_arrow_right),
      onTap: () async {
        final expectedKind = _destKind.credentialKind!;
        if (sharedCreds.isEmpty) {
          final created = await SharedCredentialEditPage.route.go(
            context,
            args: SharedCredentialEditArgs(
              initialKind: expectedKind,
              lockKind: true,
            ),
          );
          if (created != null && created.kind == expectedKind && mounted) {
            setState(() => _sharedCredId = created.id);
          }
          return;
        }
        final currentCred = sharedCreds.firstWhereOrNull(
          (c) => c.id == _sharedCredId,
        );
        final picked = await context.showPickSheet<Credential>(
          title: l10n.sharedCredentials,
          items: sharedCreds,
          display: (c) => c.name ?? c.derivedLabel,
          initial: currentCred == null ? const [] : [currentCred],
          multi: false,
          clearable: true,
        );
        if (picked == null || !mounted) return;
        setState(() => _sharedCredId = picked.firstOrNull?.id);
      },
    ).cardx;

    if (_destKind == NodeKind.ssh) {
      final effectiveVia = _currentEffectiveVia(keyRemap: keyRemap);
      final isTailcatVia =
          effectiveVia != null && mergedNodes[effectiveVia] is TailcatNode;
      return [
        if (!isTailcatVia)
          Input(
            controller: _hostCtrl,
            label: libL10n.host,
            icon: Icons.dns_outlined,
          ),
        Input(
          controller: _portCtrl,
          label: libL10n.port,
          icon: Icons.numbers,
          type: TextInputType.number,
        ),
        credPicker,
        if (_sharedCredId == null) ...[
          Input(
            controller: _userCtrl,
            label: libL10n.user,
            icon: Icons.person_outline,
            hint: 'root',
          ),
          Input(
            controller: _pwdCtrl,
            label: libL10n.pwd,
            icon: Icons.lock_outline,
            obscureText: true,
            onReveal: _hasStoredPwd ? AppAuth.confirm : null,
          ),
          ListTile(
            leading: const Icon(Icons.vpn_key_outlined),
            title: Text(l10n.privateKey),
            subtitle: _keyIds.isEmpty
                ? null
                : Text(
                    [
                      for (final id in _keyIds)
                        pkis.firstWhereOrNull((k) => k.id == id)?.name ?? id,
                    ].join(', '),
                  ),
            trailing: const Icon(Icons.keyboard_arrow_right),
            onTap: () async {
              if (pkis.isEmpty) {
                Toast.show(l10n.noPrivateKeyTip);
                return;
              }
              final picked = await context.showPickSheet<PrivateKeyInfo>(
                title: l10n.privateKey,
                items: pkis,
                display: (k) => k.name,
                initial: [
                  for (final id in _keyIds)
                    ?pkis.firstWhereOrNull((k) => k.id == id),
                ],
                multi: true,
                clearable: true,
              );
              if (picked != null && mounted) {
                setState(() => _keyIds = [for (final k in picked) k.id]);
              }
            },
          ).cardx,
          if (sshAgentSupported) ...[
            Input(
              controller: _agentCtrl,
              label: 'IdentityAgent',
              icon: Icons.badge_outlined,
              hint: 'SSH_AUTH_SOCK',
            ),
            ListTile(
              leading: const Icon(Icons.forward_outlined),
              title: const Text('ForwardAgent'),
              trailing: SwitchX(
                value: _forwardAgent,
                onChanged: (v) => setState(() => _forwardAgent = v),
              ),
              onTap: () => setState(() => _forwardAgent = !_forwardAgent),
            ).cardx,
          ],
        ],
        ListTile(
          leading: const Icon(Icons.history),
          title: Text(l10n.sshLegacyAlgorithms),
          trailing: SwitchX(
            value: _legacyAlgorithms,
            onChanged: (v) => setState(() => _legacyAlgorithms = v),
          ),
          onTap: () => setState(() => _legacyAlgorithms = !_legacyAlgorithms),
        ).cardx,
        if (controlMasterSupported && _viaNodeId == null)
          Input(
            controller: _controlPathCtrl,
            label: 'ControlPath',
            icon: Icons.cable_outlined,
            hint: '~/.ssh/cm-%r@%h:%p',
          ),
      ];
    }

    // Monitor destination
    final isHttp = _urlCtrl.text.trim().toLowerCase().startsWith('http://');
    return [
      Input(
        controller: _urlCtrl,
        label: 'URL',
        icon: Icons.link,
        hint: 'https://host:3770',
        onChanged: (v) => setState(() {
          if (_certPinnedUrl != null && v.trim() != _certPinnedUrl) {
            _certCtrl.clear();
            _certPinnedUrl = null;
            _certPinnedHopSnapshot = null;
          }
        }),
      ),
      credPicker,
      if (_sharedCredId == null)
        Input(
          controller: _pwdCtrl,
          label: libL10n.pwd,
          icon: Icons.lock_outline,
          obscureText: true,
          onReveal: _hasStoredPwd ? AppAuth.confirm : null,
        ),
      Input(
        controller: _certCtrl,
        label: 'TLS SHA-256',
        icon: Icons.verified_user_outlined,
        onChanged: (v) {
          final url = _urlCtrl.text.trim();
          if (v.trim().isEmpty || url.isEmpty) {
            _certPinnedUrl = null;
            _certPinnedHopSnapshot = null;
          } else {
            _certPinnedUrl = url;
            _certPinnedHopSnapshot = _liveHopSnapshot(mergedNodes, keyRemap);
          }
        },
      ),
      if (!isHttp)
        ListTile(
          leading: const Icon(Icons.security_outlined),
          title: Text(l10n.bmcCert),
          trailing: const Icon(Icons.keyboard_arrow_right),
          onTap: () => _reviewMonitorCert(mergedNodes, mergedCreds, keyRemap),
        ).cardx,
      if (isHttp || _allowInsecure)
        ListTile(
          leading: const Icon(Icons.warning_amber_rounded),
          title: Text(l10n.monitorAllowInsecureHttp),
          trailing: SwitchX(
            value: _allowInsecure,
            onChanged: (v) => setState(() => _allowInsecure = v),
          ),
          onTap: () => setState(() => _allowInsecure = !_allowInsecure),
        ).cardx,
    ];
  }

  Future<void> _reviewMonitorCert(
    Map<String, Node> mergedNodes,
    Map<String, Credential> mergedCreds,
    Map<String, String> keyRemap,
  ) async {
    final raw = _urlCtrl.text.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty || !uri.isScheme('https')) {
      Toast.error(libL10n.fail, body: l10n.monitorHttpsRequired);
      return;
    }
    final pendingViaId =
        (!_viaEdited &&
            _ownedNodeId != null &&
            _viaNodeId == null &&
            !_draft.clearedPendingViaNodeIds.contains(_ownedNodeId))
        ? Stores.node.pendingViaOf(_ownedNodeId!)
        : null;
    if (pendingViaId != null) {
      Toast.error(l10n.routeErrPendingRef);
      return;
    }
    final capturedViaId = _viaNodeId == null
        ? null
        : (keyRemap[_viaNodeId] ?? _viaNodeId);
    final viaNode = capturedViaId == null ? null : mergedNodes[capturedViaId];
    if (capturedViaId != null && viaNode == null) {
      Toast.error(l10n.routeErrMissingNode);
      return;
    }
    final capturedHopSnapshot = RouteDraftState.hopEndpointSnapshot(
      capturedViaId,
      mergedNodes,
    );
    final tsId = viaNode is TailscaleNode ? viaNode.accountId : null;
    final useViaHop = capturedViaId != null && viaNode is! TailscaleNode;
    bool stale() {
      if (!mounted || _urlCtrl.text.trim() != raw) return true;
      final live = _liveMergedState();
      return _currentEffectiveVia(keyRemap: live.keyRemap) != capturedViaId ||
          _liveHopSnapshot(live.nodesById, live.keyRemap) !=
              capturedHopSnapshot;
    }
    final pinMatchesScope =
        _certPinnedUrl == null ||
        (_certPinnedUrl == raw &&
            _certPinnedHopSnapshot == capturedHopSnapshot);
    final pin = await reviewServerTlsCert(
      context,
      host: uri.host,
      port: uri.port,
      pinned: pinMatchesScope
          ? _certCtrl.text.trim().selfNotEmptyOrNull
          : null,
      tailscaleAccountId: tsId,
      connectSocket: useViaHop
          ? () => RouteDialService.openTcpViaHop(
                host: uri.host,
                port: uri.port,
                viaNodeId: capturedViaId,
                nodesById: mergedNodes,
                credentialsById: mergedCreds,
              )
          : null,
      isStale: stale,
    );
    if (pin == null || stale()) return;
    setState(() {
      _certCtrl.text = pin;
      _certPinnedUrl = raw;
      _certPinnedHopSnapshot = capturedHopSnapshot;
    });
  }

  Widget _buildHopTile({
    required Map<String, Node> mergedNodes,
    required Map<String, Credential> mergedCreds,
    required Map<String, TailscaleAccount> tsAccounts,
    required Map<String, Spi> serversById,
    required Map<String, String> keyRemap,
  }) {
    final effectiveViaId = _currentEffectiveVia(keyRemap: keyRemap);
    final hopNode = effectiveViaId == null ? null : mergedNodes[effectiveViaId];
    final summary = effectiveViaId == null
        ? l10n.sshRouteDirect
        : hopNode == null
        ? '?$effectiveViaId'
        : [
            RouteDraftState.describeNode(
              hopNode,
              allCreds: mergedCreds,
              tsAccounts: tsAccounts,
              serversById: serversById,
            ),
            ?RouteDraftState.hopChainSummary(
              hopNode,
              allNodes: mergedNodes,
              allCreds: mergedCreds,
              tsAccounts: tsAccounts,
              serversById: serversById,
            ),
          ].join(' → ');

    return ListTile(
      leading: const Icon(Icons.alt_route),
      title: Text(l10n.routeHop),
      subtitle: Text(summary),
      trailing: const Icon(Icons.keyboard_arrow_right),
      onTap: _onTapHopTile,
    ).cardx;
  }

  Future<void> _onTapHopTile() async {
    final workingDraft =
        _viaEdited &&
            _ownedNodeId != null &&
            !_draft.clearedPendingViaNodeIds.contains(_ownedNodeId)
        ? _draft.copyWith(
            clearedPendingViaNodeIds: {
              ..._draft.clearedPendingViaNodeIds,
              _ownedNodeId!,
            },
          )
        : _draft;
    final picked = await pickRouteHopForNode(
      context,
      ref: ref,
      serverId: widget.serverId,
      draft: workingDraft,
      destKind: _destKind,
      targetNodeId: _ownedNodeId,
      targetHost: _destKind == NodeKind.ssh ? _hostCtrl.text : _urlCtrl.text,
      currentViaId: _viaEdited ? _viaNodeId : _currentEffectiveVia(),
      tailcatAvailable: widget.tailcatAvailable,
    );
    if (picked == null || !mounted) return;
    switch (picked) {
      case RouteHopPickDirect():
        setState(() {
          _viaNodeId = null;
          _viaEdited = true;
        });
      case RouteHopPickUpdated(
        :final draft,
        :final viaNodeId,
        :final overrideSshHost,
      ):
        setState(() {
          _draft = draft;
          _viaNodeId = viaNodeId;
          _viaEdited = true;
          if (overrideSshHost != null && _hostCtrl.text.trim().isEmpty) {
            _hostCtrl.text = overrideSshHost;
          }
        });
      case RouteHopPickMultiRoute():
        break;
    }
  }

  bool _buildSshDestination({
    required String nodeId,
    required String? effectiveVia,
    required RouteDraftState workingDraft,
    required Map<String, Node> storeNodes,
    required Map<String, Node> ownedNodes,
    required Map<String, Credential> ownedCreds,
  }) {
    final viaNode = effectiveVia == null
        ? null
        : (ownedNodes[effectiveVia] ??
              workingDraft.pendingTailscaleNodes[effectiveVia] ??
              storeNodes[effectiveVia]);
    final isTailcatVia = viaNode is TailcatNode;
    final host = isTailcatVia ? TailcatNode.displayHost : _hostCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim());
    if (!isTailcatVia &&
        (host.isEmpty ||
            !ProxyNode.isValidHost(ProxyNode.stripBrackets(host)))) {
      Toast.show(l10n.invalidHostFormat);
      return false;
    }
    if (port == null || port < 1 || port > 65535) {
      Toast.show('${libL10n.invalid}: ${libL10n.port}');
      return false;
    }
    final String credId;
    if (_sharedCredId != null) {
      credId = _sharedCredId!;
    } else {
      final user = _userCtrl.text.trim();
      if (user.isEmpty) {
        Toast.show('${libL10n.empty}: ${libL10n.user}');
        return false;
      }
      credId = _ownedCredId ?? RouteDraftState.newId();
      final agent = _agentCtrl.text.trim();
      ownedCreds[credId] = SshCredential(
        id: credId,
        ownerServerId: widget.serverId,
        user: user,
        pwd: _pwdCtrl.text.isEmpty ? null : _pwdCtrl.text,
        keyIds: _keyIds,
        identityFiles: _identityFiles,
        identityAgent: agent.isEmpty ? null : agent,
        forwardAgent: _forwardAgent,
      );
    }
    final cp = _controlPathCtrl.text.trim();
    ownedNodes[nodeId] = SshNode(
      id: nodeId,
      ownerServerId: widget.serverId,
      host: host,
      port: port,
      credentialId: credId,
      via: effectiveVia,
      legacyAlgorithms: _legacyAlgorithms,
      controlPath: effectiveVia == null && cp.isNotEmpty ? cp : null,
      alias: _ownedSshAlias,
    );
    return true;
  }

  bool _buildMonitorDestination({
    required String nodeId,
    required String? effectiveVia,
    required RouteDraftState workingDraft,
    required Map<String, Node> storeNodes,
    required Map<String, Node> ownedNodes,
    required Map<String, Credential> ownedCreds,
  }) {
    final rawUrl = _urlCtrl.text.trim();
    final uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      Toast.show(libL10n.invalidUrl);
      return false;
    }
    final String credId;
    if (_sharedCredId != null) {
      credId = _sharedCredId!;
    } else {
      credId = _ownedCredId ?? RouteDraftState.newId();
      ownedCreds[credId] = MonitorCredential(
        id: credId,
        ownerServerId: widget.serverId,
        pwd: _pwdCtrl.text.isEmpty ? null : _pwdCtrl.text,
      );
    }
    final rawCert = _certCtrl.text.trim();
    final currentHopSnapshot = RouteDraftState.hopEndpointSnapshot(
      effectiveVia ?? _currentEffectiveVia(),
      workingDraft
          .mergedMaps(
            serverId: widget.serverId,
            storeNodes: storeNodes,
            storeCreds: const {},
          )
          .nodesById,
    );
    final stalePin =
        _certPinnedUrl != null &&
        (_certPinnedUrl != rawUrl ||
            _certPinnedHopSnapshot != currentHopSnapshot);
    final cert = (!stalePin && rawCert.isNotEmpty) ? rawCert : null;
    ownedNodes[nodeId] = MonitorNode(
      id: nodeId,
      ownerServerId: widget.serverId,
      url: uri,
      credentialId: credId,
      certSha256: cert,
      allowInsecure: _allowInsecure,
      via: effectiveVia,
    );
    return true;
  }

  void _onConfirm(Map<String, Node> storeNodes) {
    final rekeyed = _draft.rekeyCollidingPendingTailscale(storeNodes);
    final workingDraft = rekeyed.draft;
    final effectiveVia = _viaNodeId == null
        ? null
        : (rekeyed.keyRemap[_viaNodeId] ?? _viaNodeId);
    final ownedNodes = Map<String, Node>.from(workingDraft.ownedNodes);
    final ownedCreds = Map<String, Credential>.from(
      workingDraft.ownedCredentials,
    );

    final activeVia = _currentEffectiveVia(keyRemap: rekeyed.keyRemap);
    final String nodeId;
    if (_sharedNodeId != null) {
      final existingShared = storeNodes[_sharedNodeId];
      if (existingShared == null ||
          !existingShared.isShared ||
          existingShared.kind != _destKind ||
          (activeVia != null && existingShared.via != activeVia)) {
        Toast.error(l10n.routeErrMissingNode);
        return;
      }
      nodeId = _sharedNodeId!;
    } else {
      nodeId = _ownedNodeId ?? RouteDraftState.newId();
      switch (_destKind) {
        case NodeKind.local:
          ownedNodes[nodeId] = LocalNode(
            id: nodeId,
            ownerServerId: widget.serverId,
          );
        case NodeKind.ssh:
          if (!_buildSshDestination(
            nodeId: nodeId,
            effectiveVia: effectiveVia,
            workingDraft: workingDraft,
            storeNodes: storeNodes,
            ownedNodes: ownedNodes,
            ownedCreds: ownedCreds,
          )) {
            return;
          }
        case NodeKind.monitor:
          if (!_buildMonitorDestination(
            nodeId: nodeId,
            effectiveVia: effectiveVia,
            workingDraft: workingDraft,
            storeNodes: storeNodes,
            ownedNodes: ownedNodes,
            ownedCreds: ownedCreds,
          )) {
            return;
          }
        default:
          return;
      }
    }

    final nextRoutes = List<ServerRoute>.from(workingDraft.routes);
    if (widget.routeIndex case final idx?) {
      nextRoutes[idx] = ServerRoute(
        nodeId: nodeId,
        enabled: nextRoutes[idx].enabled,
      );
    } else {
      nextRoutes.add(ServerRoute(nodeId: nodeId, enabled: true));
    }

    final nextClearedPending = Set<String>.from(
      workingDraft.clearedPendingViaNodeIds,
    );
    if (_sharedNodeId == null && (_viaEdited || effectiveVia != null)) {
      nextClearedPending.add(nodeId);
    }

    final result = workingDraft
        .copyWith(
          routes: nextRoutes,
          ownedNodes: ownedNodes,
          ownedCredentials: ownedCreds,
          clearedPendingViaNodeIds: nextClearedPending,
        )
        .pruned(storeNodes);
    context.popSheet(result);
  }
}

/// Whether [startNodeId] and every owned node/credential along its `via` chain
/// matches what is already persisted in `Stores.{node,credential}`.
bool isOwnedRouteClosureSyncedWithStore(
  String startNodeId, {
  required Map<String, Node> allNodes,
  required Map<String, Credential> allCreds,
  required Map<String, Node> storeNodes,
  required Map<String, Credential> storeCreds,
}) {
  final seen = <String>{};
  String? cur = startNodeId;
  while (cur != null && seen.add(cur)) {
    final draftNode = allNodes[cur];
    if (draftNode == null) return false;
    if (draftNode.isOwned) {
      final storedNode = storeNodes[cur];
      if (storedNode == null || storedNode != draftNode) return false;
    }
    if (draftNode.credentialId case final cid?) {
      final draftCred = allCreds[cid];
      if (draftCred == null) return false;
      if (draftCred.isOwned) {
        final storedCred = storeCreds[cid];
        if (storedCred == null || storedCred != draftCred) return false;
      }
    }
    cur = draftNode.via;
  }
  return true;
}

/// Shows the promote-to-shared sheet for [nodeId], executes the promotion via
/// [routeNodesProvider], and notifies [onPromoted] with the promoted IDs.
Future<void> promoteRouteNodeWithSheet(
  BuildContext context,
  WidgetRef ref,
  String nodeId, {
  required void Function(Set<String> nodeIds, Set<String> credIds) onPromoted,
}) async {
  final preview = Stores.node.promotePreview(nodeId);
  final names = await showPromoteToSharedSheet(context, nodeId: nodeId);
  if (names == null || !context.mounted) return;
  try {
    ref.read(routeNodesProvider.notifier).promote(nodeId, names: names);
    final promotedNodeIds = {
      for (final item in preview)
        if (!item.isCredential) item.id,
    };
    final promotedCredIds = {
      for (final item in preview)
        if (item.isCredential) item.id,
    };
    onPromoted(promotedNodeIds, promotedCredIds);
    Toast.success(libL10n.success);
  } catch (e, s) {
    if (context.mounted) context.showErrSheet(e, s);
  }
}
