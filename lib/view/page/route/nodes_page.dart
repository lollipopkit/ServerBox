import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/route_draft.dart';
import 'package:server_box/core/ssh/control_master.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/core/tailscale/tailcat_addr.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/tailscale_account.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/edit_args.dart';
import 'package:server_box/view/page/route/node_kind_ui.dart';
import 'package:server_box/view/page/route/tailcat_qr.dart' as tailcat_qr;
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/widget/cert_sheet.dart';
import 'package:server_box/view/widget/cloudflare_node_fields.dart';
import 'package:server_box/view/widget/edit_guard.dart';
import 'package:server_box/view/widget/embedded_edit_scaffold.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';
import 'package:server_box/view/widget/master_detail_editor_slot.dart';
import 'package:server_box/view/widget/route_delete_confirm.dart';
import 'package:server_box/view/widget/shared_credential_tile.dart';

export 'package:server_box/view/page/route/node_kind_ui.dart';

const _editableSharedNodeKinds = [
  NodeKind.ssh,
  NodeKind.monitor,
  NodeKind.proxy,
  NodeKind.tailcat,
  NodeKind.cloudflare,
  NodeKind.command,
];

/// Settings page listing all shared network nodes (SSH, Monitor, Proxy,
/// Tailcat, Command) (#2107 Credentials & Network).
class SharedNodesPage extends ConsumerStatefulWidget {
  const SharedNodesPage({super.key});

  @override
  ConsumerState<SharedNodesPage> createState() => _SharedNodesPageState();
}

class _SharedNodesPageState extends ConsumerState<SharedNodesPage> {
  final _searchCtrl = TextEditingController();
  final _slot = MasterDetailEditorController();
  String _query = '';
  NodeKind? _kindFilter;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final allNodes = ref.watch(routeNodesProvider);
    ref.watch(serversProvider);
    ref.watch(routeCredentialsProvider);
    ref.listen(routeNodesProvider, (_, next) {
      final selectedId = _slot.selectedId;
      if (selectedId != null &&
          !next.any(
            (n) =>
                n.isShared &&
                n is! TailscaleNode &&
                n is! LocalNode &&
                n.id == selectedId,
          )) {
        setState(() => _slot.select(null));
      }
    });

    // TailscaleNodes are managed via Tailscale Accounts; exclude them here so
    // they don't appear as duplicate editable rows.
    final shared = [
      for (final n in allNodes)
        if (n.isShared && n is! TailscaleNode && n is! LocalNode) n,
    ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? ''));

    final needle = _query.trim().toLowerCase();
    final filtered = [
      for (final n in shared)
        if ((_kindFilter == null || n.kind == _kindFilter) &&
            (needle.isEmpty ||
                (n.name ?? '').toLowerCase().contains(needle) ||
                n.derivedLabel().toLowerCase().contains(needle)))
          n,
    ];

    final usageCount = <String, int>{
      for (final n in shared) n.id: Stores.node.dependantsOf(n.id).length,
    };

    final selectedId = _slot.selectedId;
    final active = selectedId == null
        ? null
        : shared.firstWhereOrNull((n) => n.id == selectedId);

    final Widget? activeEditor;
    if (_slot.isCreating) {
      activeEditor = SharedNodeEditPage(
        key: _slot.keyFor(MasterDetailEditorController.creating),
        args: SharedNodeEditArgs(
          initialKind: _kindFilter ?? NodeKind.ssh,
          embedded: true,
          onDirtyChanged: (dirty) => _slot.markDirty(dirty),
          onSaved: (saved) => setState(() => _slot.select(saved.id)),
          onDeleted: () => setState(() => _slot.select(null)),
        ),
      );
    } else if (active != null) {
      activeEditor = SharedNodeEditPage(
        key: _slot.keyFor(active.id),
        args: SharedNodeEditArgs(
          node: active,
          embedded: true,
          onDirtyChanged: (dirty) {
            if (_slot.markDirty(dirty, pinTarget: active.id)) {
              setState(() {});
            }
          },
          onSaved: (saved) => setState(() => _slot.select(saved.id)),
          onDeleted: () => setState(() => _slot.select(null)),
        ),
      );
    } else {
      _slot.detachEditor();
      activeEditor = null;
    }

    return MasterDetailEditorSlot(
      listWidth: 288,
      preserveOffstage: _slot.hasDraft,
      editor: activeEditor,
      emptyDetail: EmptyPane(
        icon: Icons.hub_outlined,
        title: l10n.sharedNodes,
        action: FilledButton.icon(
          onPressed: () => _onAdd(true),
          icon: const Icon(Icons.add),
          label: Text(libL10n.add),
        ),
      ),
      listBuilder: (context, wide) => _buildListPane(
        context,
        filtered: filtered,
        usageCount: usageCount,
        wide: wide,
        selectedId: _slot.isCreating ? null : active?.id,
      ),
    );
  }

  Widget _buildListPane(
    BuildContext context, {
    required List<Node> filtered,
    required Map<String, int> usageCount,
    required bool wide,
    required String? selectedId,
  }) {
    final trimmedQuery = _query.trim();
    return Column(
      children: [
        MasterDetailSearchHeader(
          controller: _searchCtrl,
          onChanged: (v) => setState(() => _query = v),
          onAdd: () => _onAdd(wide),
          filterBar: EdgeFadeRow(
            child: SegmentedTabs<NodeKind?>(
              selected: _kindFilter,
              onSelected: (v) => setState(() => _kindFilter = v),
              segments: [
                SegmentedTab(value: null, label: libL10n.all),
                for (final kind in _editableSharedNodeKinds)
                  SegmentedTab(value: kind, label: nodeKindLabel(kind)),
              ],
            ),
          ),
        ),
        Expanded(
          child: filtered.isEmpty
              ? (trimmedQuery.isNotEmpty
                    ? MasterDetailSearchEmpty(query: trimmedQuery)
                    : Center(child: Text(libL10n.empty, style: UIs.textGrey)))
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  itemCount: filtered.length,
                  itemBuilder: (context, i) {
                    final node = filtered[i];
                    final count = usageCount[node.id] ?? 0;
                    final title = node.name ?? node.derivedLabel();
                    final sub =
                        '${nodeKindLabel(node.kind)} · ${l10n.routeAffectedServers(count)}';
                    if (wide) {
                      return SideBarTile(
                        title: title,
                        icon: nodeKindIcon(node.kind),
                        selected: node.id == selectedId,
                        trailing: count > 0
                            ? Text('$count', style: UIs.text12Grey)
                            : null,
                        onTap: () => _open(node.id),
                      );
                    }
                    return CardTile(
                      title: title,
                      subtitle: sub,
                      icon: nodeKindIcon(node.kind),
                      onTap: () => unawaited(_openNarrow(node)),
                    );
                  },
                ),
        ),
      ],
    );
  }

  /// Shows [id], a new one for null, in the editor's place, asked first when
  /// that has unsaved edits.
  Future<void> _open(String? id) async {
    final target = id ?? MasterDetailEditorController.creating;
    if (await _slot.open(
      target,
      isMounted: () => mounted,
      stillValid: (t) =>
          t is! String ||
          ref
              .read(routeNodesProvider)
              .any(
                (n) =>
                    n.isShared &&
                    n is! TailscaleNode &&
                    n is! LocalNode &&
                    n.id == t,
              ),
    )) {
      setState(() {});
    }
  }

  Future<void> _openNarrow(Node? node) async {
    final target = node?.id ?? MasterDetailEditorController.creating;
    final ok = await _slot.prepareNarrow(
      target,
      isMounted: () => mounted,
      onCleared: () => setState(() {}),
    );
    if (!ok || !mounted) return;
    await SharedNodeEditPage.route.go(
      context,
      args: node == null
          ? SharedNodeEditArgs(initialKind: _kindFilter ?? NodeKind.ssh)
          : SharedNodeEditArgs(node: node),
    );
  }

  void _onAdd(bool wide) {
    if (wide) {
      unawaited(_open(null));
      return;
    }
    unawaited(_openNarrow(null));
  }
}

final class SharedNodeEditArgs {
  const SharedNodeEditArgs({
    this.node,
    this.initialKind = NodeKind.ssh,
    this.lockKind = false,
    this.embedded = false,
    this.onDirtyChanged,
    this.onSaved,
    this.onDeleted,
  });

  final Node? node;
  final NodeKind initialKind;
  final bool lockKind;
  final bool embedded;
  final ValueChanged<bool>? onDirtyChanged;
  final ValueChanged<Node>? onSaved;
  final VoidCallback? onDeleted;
}

/// Creates or edits one shared [Node] (SSH, Monitor, Proxy, Tailcat, Command).
class SharedNodeEditPage extends ConsumerStatefulWidget {
  const SharedNodeEditPage({super.key, this.args});

  final SharedNodeEditArgs? args;

  static const route = AppRoute<Node?, SharedNodeEditArgs>(
    page: SharedNodeEditPage.new,
    path: '/route/node/edit',
  );

  @override
  ConsumerState<SharedNodeEditPage> createState() => _SharedNodeEditPageState();
}

class _SharedNodeEditPageState extends ConsumerState<SharedNodeEditPage> {
  late NodeKind _kind;
  final _nameCtrl = TextEditingController();
  final _hostCtrl = TextEditingController();
  final _portCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  final _certCtrl = TextEditingController();
  final _controlPathCtrl = TextEditingController();
  final _tailcatAddrCtrl = TextEditingController();
  final _derpCtrl = TextEditingController();
  final _commandCtrl = TextEditingController();
  final _cfHostnameCtrl = TextEditingController();

  ProxyType _proxyType = ProxyType.socks5;
  String? _credentialId;
  bool _credEdited = false;
  String? _viaNodeId;
  bool _viaEdited = false;
  bool _legacyAlgorithms = false;
  bool _allowInsecure = false;
  String? _certPinnedUrl;
  String? _certPinnedHopSnapshot;
  Node? _loaded;
  String? _loadedPendingVia;
  String? _loadedPendingCred;
  bool _lastReportedDirty = false;
  bool _syncing = false;
  bool _saving = false;

  Node? get _existing => _loaded;
  bool get _embedded => widget.args?.embedded ?? false;

  void _notifyDirty() {
    if (_syncing) return;
    final dirty = !listEquals(_entered, _stored);
    if (dirty == _lastReportedDirty) return;
    _lastReportedDirty = dirty;
    widget.args?.onDirtyChanged?.call(dirty);
  }

  void _syncFromNode(
    Node? cur, {
    required NodeKind fallbackKind,
    bool notify = true,
  }) {
    _syncing = true;
    try {
      _loaded = cur;
      _loadedPendingVia = cur == null ? null : Stores.node.pendingViaOf(cur.id);
      _loadedPendingCred = cur != null && cur.kind.credentialOptional
          ? Stores.node.pendingCredOf(cur.id)
          : null;
      _kind = cur?.kind ?? fallbackKind;
      _nameCtrl.clear();
      _hostCtrl.clear();
      _portCtrl.clear();
      _urlCtrl.clear();
      _certCtrl.clear();
      _controlPathCtrl.clear();
      _tailcatAddrCtrl.clear();
      _derpCtrl.clear();
      _commandCtrl.clear();
      _cfHostnameCtrl.clear();
      _proxyType = ProxyType.socks5;
      _credentialId = null;
      _credEdited = false;
      _viaNodeId = null;
      _viaEdited = false;
      _legacyAlgorithms = false;
      _allowInsecure = false;
      _certPinnedUrl = null;
      _certPinnedHopSnapshot = null;

      if (cur != null) {
        _nameCtrl.text = cur.name ?? '';
        switch (cur) {
          case SshNode(
            :final host,
            :final port,
            :final credentialId,
            :final via,
            :final legacyAlgorithms,
            :final controlPath,
          ):
            _hostCtrl.text = host;
            _portCtrl.text = '$port';
            _credentialId = credentialId;
            _viaNodeId = via;
            _legacyAlgorithms = legacyAlgorithms;
            _controlPathCtrl.text = controlPath ?? '';
          case MonitorNode(
            :final url,
            :final credentialId,
            :final certSha256,
            :final allowInsecure,
            :final via,
          ):
            _urlCtrl.text = url.toString();
            _credentialId = credentialId;
            _certCtrl.text = certSha256 ?? '';
            _allowInsecure = allowInsecure;
            _viaNodeId = via;
            if (certSha256 != null && certSha256.isNotEmpty) {
              _certPinnedUrl = url.toString();
              _certPinnedHopSnapshot = _liveHopSnapshot();
            }
          case ProxyNode(
            :final type,
            :final host,
            :final port,
            :final credentialId,
            :final via,
          ):
            _proxyType = type;
            _hostCtrl.text = host;
            _portCtrl.text = '$port';
            _credentialId = credentialId;
            _viaNodeId = via;
          case TailcatNode(:final address, :final derpMapUrl):
            _tailcatAddrCtrl.text = address;
            _derpCtrl.text = derpMapUrl ?? '';
          case CommandNode(:final command):
            _commandCtrl.text = command;
          case CloudflareNode(:final hostname, :final credentialId):
            _cfHostnameCtrl.text = hostname ?? '';
            _credentialId = credentialId;
          case TailscaleNode():
          case LocalNode():
            break;
        }
      } else {
        _portCtrl.text = _kind == NodeKind.proxy ? '1080' : '22';
      }
      _stored = _entered;
    } finally {
      _syncing = false;
    }
    if (notify) _notifyDirty();
  }

  String? _currentEffectiveVia() {
    if (_viaNodeId != null) return _viaNodeId;
    if (!_viaEdited && _existing != null) {
      return Stores.node.pendingViaOf(_existing!.id);
    }
    return null;
  }

  String _liveHopSnapshot() {
    final nodesMap = {for (final n in Stores.node.fetch()) n.id: n};
    return RouteDraftState.hopEndpointSnapshot(
      _currentEffectiveVia(),
      nodesMap,
    );
  }

  /// What the form holds, to compare with what it held when last stored. Not
  /// the kind of a new one: picking it enters nothing.
  List<Object?> get _entered => [
    _nameCtrl.text,
    _hostCtrl.text,
    _portCtrl.text,
    _urlCtrl.text,
    _certCtrl.text,
    _controlPathCtrl.text,
    _tailcatAddrCtrl.text,
    _derpCtrl.text,
    _commandCtrl.text,
    _cfHostnameCtrl.text,
    _proxyType,
    _credentialId,
    _viaNodeId,
    _viaEdited,
    _credEdited,
    _legacyAlgorithms,
    _allowInsecure,
  ];
  late List<Object?> _stored;

  @override
  void initState() {
    super.initState();
    _syncFromNode(
      widget.args?.node,
      fallbackKind: widget.args?.initialKind ?? NodeKind.ssh,
    );
    _fields.addListener(_notifyDirty);
  }

  bool _shouldSyncWidgetUpdate() {
    final next = widget.args?.node;
    final nextPendingVia =
        next == null ? null : Stores.node.pendingViaOf(next.id);
    final nextPendingCred = next != null && next.kind.credentialOptional
        ? Stores.node.pendingCredOf(next.id)
        : null;
    final idChanged = next?.id != _loaded?.id;
    final updatedClean =
        (next != _loaded ||
            nextPendingVia != _loadedPendingVia ||
            nextPendingCred != _loadedPendingCred) &&
        listEquals(_entered, _stored);
    return idChanged || updatedClean;
  }

  void _syncIfWidgetUpdated({required bool deferDirtyNotify}) {
    if (!_shouldSyncWidgetUpdate()) return;
    final wasDirty = _lastReportedDirty;
    _syncFromNode(
      widget.args?.node,
      fallbackKind: widget.args?.initialKind ?? NodeKind.ssh,
      notify: !deferDirtyNotify,
    );
    if (deferDirtyNotify && wasDirty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _notifyDirty();
      });
    }
  }

  @override
  void didUpdateWidget(covariant SharedNodeEditPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_saving) return;
    _syncIfWidgetUpdated(deferDirtyNotify: true);
  }

  @override
  void dispose() {
    _fields.removeListener(_notifyDirty);
    _nameCtrl.dispose();
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _urlCtrl.dispose();
    _certCtrl.dispose();
    _controlPathCtrl.dispose();
    _tailcatAddrCtrl.dispose();
    _derpCtrl.dispose();
    _commandCtrl.dispose();
    _cfHostnameCtrl.dispose();
    super.dispose();
  }

  late final _fields = Listenable.merge([_nameCtrl, _hostCtrl, _portCtrl, _urlCtrl, _certCtrl, _controlPathCtrl, _tailcatAddrCtrl, _derpCtrl, _commandCtrl, _cfHostnameCtrl]);

  @override
  Widget build(BuildContext context) => EditGuard(
    listenable: _fields,
    isDirty: () => !listEquals(_entered, _stored),
    child: _buildPage(context),
  );

  Widget _buildPage(BuildContext context) {
    final existing = _existing;
    final allCreds = ref.watch(routeCredentialsProvider);
    final allNodes = ref.watch(routeNodesProvider);
    final tsAccounts = ref.watch(tailscaleAccountProvider).accounts;
    ref.watch(serversProvider);

    final impact = existing == null
        ? null
        : Stores.node.deleteImpact(existing.id);

    final neededCredKind = _kind.credentialKind;
    final sharedCreds = neededCredKind == null
        ? const <Credential>[]
        : ([
            for (final c in allCreds)
              if (c.isShared && c.kind == neededCredKind) c,
          ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? '')));

    final canHaveVia =
        _kind == NodeKind.ssh ||
        _kind == NodeKind.monitor ||
        _kind == NodeKind.proxy;

    final content = SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(17, 12, 17, 32),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (existing != null && impact != null) ...[
                buildAffectedServersCard(
                  context,
                  affectedServerIds: impact.affectedServerIds,
                  referencingNodeIds: impact.referencingNodeIds,
                  onOpenServer: _openServer,
                ),
                UIs.height13,
              ],
              if (existing == null && !(widget.args?.lockKind ?? false)) ...[
                EdgeFadeRow(
                  child: SegmentedTabs<NodeKind>(
                    selected: _kind,
                    onSelected: (v) {
                      _syncing = true;
                      try {
                        setState(() {
                          final untouched = listEquals(_entered, _stored);
                          _kind = v;
                          _credentialId = null;
                          _viaNodeId = null;
                          if (v == NodeKind.ssh) _portCtrl.text = '22';
                          if (v == NodeKind.proxy) {
                            _portCtrl.text =
                                _proxyType == ProxyType.socks5 ? '1080' : '8080';
                          }
                          if (untouched) _stored = _entered;
                        });
                      } finally {
                        _syncing = false;
                      }
                      _notifyDirty();
                    },
                    segments: [
                      for (final k in _editableSharedNodeKinds)
                        SegmentedTab(value: k, label: nodeKindLabel(k)),
                    ],
                  ),
                ),
                UIs.height13,
              ],
              Input(
                controller: _nameCtrl,
                label: libL10n.name,
                icon: Icons.label_outline,
                autoFocus: existing == null && !_embedded,
              ),
              ..._buildKindFields(sharedCreds, neededCredKind, allNodes),
              if (canHaveVia)
                _buildViaTile(
                  allNodes: allNodes,
                  tsAccountNames: {for (final a in tsAccounts) a.id: a.name},
                ),
            ],
          ),
        ),
      ),
    );

    final titleText = existing?.name ?? l10n.sharedNodes;
    return EmbeddedEditScaffold(
      embedded: _embedded,
      title: Text(titleText),
      embeddedTitle: Row(
        children: [
          Icon(nodeKindIcon(_kind), size: 18),
          UIs.width7,
          Expanded(
            child: Text(
              titleText,
              style: UIs.text15Bold,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      onSave: _onSave,
      onDelete: existing == null ? null : () => _onDelete(existing),
      body: content,
    );
  }

  List<Widget> _buildKindFields(
    List<Credential> sharedCreds,
    CredentialKind? neededCredKind,
    List<Node> allNodes,
  ) {
    switch (_kind) {
      case NodeKind.ssh:
        return [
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
          _buildCredentialPicker(sharedCreds, neededCredKind!, required: true),
          ListTile(
            leading: const Icon(Icons.history),
            title: Text(l10n.sshLegacyAlgorithms),
            trailing: SwitchX(
              value: _legacyAlgorithms,
              onChanged: (v) {
                setState(() => _legacyAlgorithms = v);
                _notifyDirty();
              },
            ),
            onTap: () {
              setState(() => _legacyAlgorithms = !_legacyAlgorithms);
              _notifyDirty();
            },
          ).cardx,
          if (controlMasterSupported && _viaNodeId == null)
            Input(
              controller: _controlPathCtrl,
              label: 'ControlPath',
              icon: Icons.cable_outlined,
              hint: '~/.ssh/cm-%r@%h:%p',
            ),
        ];
      case NodeKind.monitor:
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
          _buildCredentialPicker(sharedCreds, neededCredKind!, required: true),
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
                _certPinnedHopSnapshot = _liveHopSnapshot();
              }
            },
          ),
          if (!isHttp)
            ListTile(
              leading: const Icon(Icons.security_outlined),
              title: Text(l10n.bmcCert),
              trailing: const Icon(Icons.keyboard_arrow_right),
              onTap: () => _reviewMonitorCert(allNodes),
            ).cardx,
          if (isHttp || _allowInsecure)
            ListTile(
              leading: const Icon(Icons.warning_amber_rounded),
              title: Text(l10n.monitorAllowInsecureHttp),
              trailing: SwitchX(
                value: _allowInsecure,
                onChanged: (v) {
                  setState(() => _allowInsecure = v);
                  _notifyDirty();
                },
              ),
              onTap: () {
                setState(() => _allowInsecure = !_allowInsecure);
                _notifyDirty();
              },
            ).cardx,
        ];
      case NodeKind.proxy:
        return [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: SegmentedTabs<ProxyType>(
              expand: true,
              selected: _proxyType,
              onSelected: (v) {
                _syncing = true;
                try {
                  setState(() {
                    _proxyType = v;
                    if (_existing == null) {
                      _portCtrl.text = v == ProxyType.socks5 ? '1080' : '8080';
                    }
                  });
                } finally {
                  _syncing = false;
                }
                _notifyDirty();
              },
              segments: const [
                SegmentedTab(value: ProxyType.socks5, label: 'SOCKS5'),
                SegmentedTab(value: ProxyType.http, label: 'HTTP'),
              ],
            ),
          ),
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
          _buildCredentialPicker(sharedCreds, neededCredKind!, required: false),
        ];
      case NodeKind.tailcat:
        final canScan = tailcat_qr.canScanTailcatQr;
        final addrInput = Input(
          controller: _tailcatAddrCtrl,
          label: l10n.tailcatAddress,
          icon: Icons.qr_code_2,
          hint: 'tc...',
          noWrap: canScan,
        );
        return [
          if (canScan)
            CardX(
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 3),
                child: Row(
                  children: [
                    Expanded(child: addrInput),
                    Btn.icon(
                      key: const ValueKey('tailcat_scan_qr'),
                      text: l10n.tailcatScanQr,
                      icon: const Icon(Icons.qr_code_scanner),
                      onTap: _onScanTailcatQr,
                    ),
                  ],
                ),
              ),
            )
          else
            addrInput,
          Input(
            controller: _derpCtrl,
            label: l10n.tailcatDerpMapUrl,
            icon: Icons.map_outlined,
            hint: 'https://...',
          ),
        ];
      case NodeKind.command:
        return [
          Input(
            controller: _commandCtrl,
            label: 'ProxyCommand',
            icon: Icons.code,
            hint: 'nc -X connect -x proxy:8080 %h %p',
            maxLines: 3,
          ),
        ];
      case NodeKind.cloudflare:
        return [
          CloudflareNodeFields(
            hostCtrl: _cfHostnameCtrl,
            credentialId: _credentialId,
            pendingCredentialId: _pendingCredId,
            onCredentialChanged: (id) {
              setState(() {
                _credentialId = id;
                _credEdited = true;
              });
              _notifyDirty();
            },
          ),
        ];
      case NodeKind.tailscale:
      case NodeKind.local:
        return const [];
    }
  }

  Widget _buildCredentialPicker(
    List<Credential> sharedCreds,
    CredentialKind kind, {
    required bool required,
  }) => SharedCredentialTile(
    kind: kind,
    credentials: sharedCreds,
    selectedId: _credentialId,
    pendingId: _pendingCredId,
    required: required,
    onChanged: (id) {
      setState(() {
        _credentialId = id;
        _credEdited = true;
      });
      _notifyDirty();
    },
  );

  Widget _buildViaTile({
    required List<Node> allNodes,
    required Map<String, String> tsAccountNames,
  }) {
    final selfId = _existing?.id;
    final candidates = _validSharedViaCandidates(allNodes, selfId: selfId);
    final pendingViaId = (!_viaEdited && selfId != null && _viaNodeId == null)
        ? Stores.node.pendingViaOf(selfId)
        : null;
    final effectiveViaId = _viaNodeId ?? pendingViaId;
    final current = effectiveViaId == null
        ? null
        : allNodes.firstWhereOrNull((n) => n.id == effectiveViaId);
    final label = effectiveViaId == null
        ? l10n.sshRouteDirect
        : current == null
        ? '?$effectiveViaId'
        : (current.name ??
              current.derivedLabel(
                tailscaleAccountName: switch (current) {
                  TailscaleNode(:final accountId) => tsAccountNames[accountId],
                  _ => null,
                },
              ));

    return ListTile(
      leading: const Icon(Icons.alt_route),
      title: Text(l10n.routeHop),
      subtitle: Text(label),
      trailing: const Icon(Icons.keyboard_arrow_right),
      onTap: () async {
        final tsAccounts = ref.read(tailscaleAccountProvider).accounts;
        final choices = <_ViaOption>[
          const _ViaOption.direct(),
          for (final n in candidates) _ViaOption.node(n),
          for (final acc in tsAccounts) _ViaOption.tailscaleAccount(acc.id, acc.name),
        ];
        final picked = await showRowsSheet<_ViaOption>(
          context,
          title: l10n.routeHop,
          rows: (sheetCtx) => [
            for (final opt in choices)
              SheetChoiceTile(
                icon: opt.icon,
                title: opt.title,
                subtitle: opt.subtitle,
                selected: opt.matches(effectiveViaId, allNodes),
                onTap: () => sheetCtx.popSheet(opt),
              ),
          ],
        );
        if (picked == null || !mounted) return;
        if (picked.isDirect) {
          setState(() {
            _viaNodeId = null;
            _viaEdited = true;
          });
          _notifyDirty();
        } else if (picked.node != null) {
          setState(() {
            _viaNodeId = picked.node!.id;
            _viaEdited = true;
          });
          _notifyDirty();
        } else if (picked.tailscaleAccountId != null) {
          final tsNode = Stores.node.ensureTailscaleNode(
            picked.tailscaleAccountId!,
            accountName: picked.tailscaleAccountName,
          );
          ref.read(routeNodesProvider.notifier).reload();
          setState(() {
            _viaNodeId = tsNode.id;
            _viaEdited = true;
          });
          _notifyDirty();
        }
      },
    ).cardx;
  }

  List<Node> _validSharedViaCandidates(
    List<Node> allNodes, {
    required String? selfId,
  }) {
    final byId = {for (final n in allNodes) n.id: n};
    bool wouldCycle(String candidateId) {
      if (selfId == null) return false;
      var cur = candidateId;
      final seen = <String>{selfId};
      while (true) {
        if (!seen.add(cur)) return true;
        final next = byId[cur]?.via;
        if (next == null) return false;
        cur = next;
      }
    }

    return [
      for (final n in allNodes)
        if (n.isShared &&
            n.id != selfId &&
            n is! LocalNode &&
            n is! TailscaleNode &&
            (_kind == NodeKind.ssh ||
                (n is! TailcatNode &&
                    n is! CommandNode &&
                    n is! CloudflareNode)) &&
            !wouldCycle(n.id))
          n,
    ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? ''));
  }

  Future<void> _onScanTailcatQr() async {
    final parsed = await tailcat_qr.scanTailcatQr(context);
    if (!mounted || parsed == null) return;
    setState(() => _tailcatAddrCtrl.text = parsed);
  }

  Future<void> _reviewMonitorCert(List<Node> allNodes) async {
    final raw = _urlCtrl.text.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty || !uri.isScheme('https')) {
      Toast.error(libL10n.fail, body: l10n.monitorHttpsRequired);
      return;
    }
    final selfId = _existing?.id;
    final pendingViaId = (!_viaEdited && selfId != null && _viaNodeId == null)
        ? Stores.node.pendingViaOf(selfId)
        : null;
    if (pendingViaId != null) {
      Toast.error(l10n.routeErrPendingRef);
      return;
    }
    final capturedViaId = _viaNodeId;
    final nodesMap = {for (final n in allNodes) n.id: n};
    final viaNode = capturedViaId == null ? null : nodesMap[capturedViaId];
    if (capturedViaId != null && viaNode == null) {
      Toast.error(l10n.routeErrMissingNode);
      return;
    }
    final capturedHopSnapshot = RouteDraftState.hopEndpointSnapshot(
      capturedViaId,
      nodesMap,
    );
    final tsId = viaNode is TailscaleNode ? viaNode.accountId : null;
    final useViaHop = capturedViaId != null && viaNode is! TailscaleNode;
    final credsMap = useViaHop
        ? {for (final c in ref.read(routeCredentialsProvider)) c.id: c}
        : const <String, Credential>{};
    bool stale() =>
        !mounted ||
        _urlCtrl.text.trim() != raw ||
        _currentEffectiveVia() != capturedViaId ||
        _liveHopSnapshot() != capturedHopSnapshot;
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
                nodesById: nodesMap,
                credentialsById: credsMap,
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

  void _openServer(Spi spi) {
    AppRoutes.openServerEdit(context, ServerEditArgs(spi));
  }

  /// An optional credential synced in without its row, while untouched here.
  String? get _pendingCredId {
    final existing = _existing;
    if (_credEdited ||
        _credentialId != null ||
        existing == null ||
        !existing.kind.credentialOptional) {
      return null;
    }
    return Stores.node.pendingCredOf(existing.id);
  }

  Future<void> _onDelete(Node existing) async {
    final impact = Stores.node.deleteImpact(existing.id);
    final confirmed = await confirmDeleteSharedObject(
      context,
      label: existing.name ?? existing.derivedLabel(),
      affectedServerIds: impact.affectedServerIds,
      referencingNodeIds: impact.referencingNodeIds,
      onOpenServer: _openServer,
    );
    if (!confirmed || !mounted) return;
    try {
      ref.read(routeNodesProvider.notifier).delete(existing.id);
    } on SharedObjectInUseException catch (e) {
      if (mounted) {
        await confirmDeleteSharedObject(
          context,
          label: existing.name ?? existing.derivedLabel(),
          affectedServerIds: e.affectedServerIds,
          referencingNodeIds: e.referencingNodeIds,
          onOpenServer: _openServer,
        );
      }
      return;
    }
    if (_embedded) {
      widget.args?.onDeleted?.call();
    } else {
      context.pop();
    }
  }

  Future<void> _onSave() async {
    if (_saving) return;
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      Toast.show('${libL10n.empty}: ${libL10n.name}');
      return;
    }
    final id = _existing?.id ?? ShortId.generate();

    final Node built;
    switch (_kind) {
      case NodeKind.ssh:
        final host = _hostCtrl.text.trim();
        final port = int.tryParse(_portCtrl.text.trim());
        if (host.isEmpty) {
          Toast.show('${libL10n.empty}: ${libL10n.host}');
          return;
        }
        if (!ProxyNode.isValidHost(ProxyNode.stripBrackets(host))) {
          Toast.show(l10n.invalidHostFormat);
          return;
        }
        if (port == null || port < 1 || port > 65535) {
          Toast.show('${libL10n.invalid}: ${libL10n.port}');
          return;
        }
        if (_credentialId == null) {
          Toast.show('${libL10n.empty}: ${l10n.settingsCredentials}');
          return;
        }
        final cp = _controlPathCtrl.text.trim();
        final loaded = _loaded;
        built = SshNode(
          id: id,
          name: name,
          host: host,
          port: port,
          credentialId: _credentialId!,
          via: _viaNodeId,
          legacyAlgorithms: _legacyAlgorithms,
          controlPath: _viaNodeId == null && cp.isNotEmpty ? cp : null,
          alias: loaded is SshNode ? loaded.alias : null,
        );
      case NodeKind.monitor:
        final rawUrl = _urlCtrl.text.trim();
        final uri = Uri.tryParse(rawUrl);
        if (uri == null ||
            (uri.scheme != 'http' && uri.scheme != 'https') ||
            uri.host.isEmpty) {
          Toast.show(libL10n.invalidUrl);
          return;
        }
        if (_credentialId == null) {
          Toast.show('${libL10n.empty}: ${l10n.settingsCredentials}');
          return;
        }
        final rawCert = _certCtrl.text.trim();
        final currentHopSnapshot = _liveHopSnapshot();
        final stalePin =
            _certPinnedUrl != null &&
            (_certPinnedUrl != rawUrl ||
                _certPinnedHopSnapshot != currentHopSnapshot);
        if (stalePin) {
          _certCtrl.clear();
          _certPinnedUrl = null;
          _certPinnedHopSnapshot = null;
        }
        final cert = (!stalePin && rawCert.isNotEmpty) ? rawCert : null;
        if (cert != null) {
          _certPinnedUrl = rawUrl;
          _certPinnedHopSnapshot = currentHopSnapshot;
        }
        built = MonitorNode(
          id: id,
          name: name,
          url: uri,
          credentialId: _credentialId!,
          certSha256: cert,
          allowInsecure: _allowInsecure,
          via: _viaNodeId,
        );
      case NodeKind.proxy:
        final host = _hostCtrl.text.trim();
        final port = int.tryParse(_portCtrl.text.trim());
        if (!ProxyNode.isValidHost(ProxyNode.stripBrackets(host))) {
          Toast.show('${libL10n.invalid}: ${libL10n.host}');
          return;
        }
        if (port == null || port < 1 || port > 65535) {
          Toast.show('${libL10n.invalid}: ${libL10n.port}');
          return;
        }
        if (_proxyType == ProxyType.socks5 && _credentialId != null) {
          final cred = Stores.credential.fetchOneRaw(_credentialId!);
          if (cred is ProxyCredential &&
              !ProxyNode.isValidSocks5Auth(cred.user, cred.pwd)) {
            Toast.show('${libL10n.invalid}: ${libL10n.user}/${libL10n.pwd}');
            return;
          }
        }
        built = ProxyNode(
          id: id,
          name: name,
          type: _proxyType,
          host: host,
          port: port,
          credentialId: _credentialId,
          via: _viaNodeId,
        );
      case NodeKind.tailcat:
        final addr = _tailcatAddrCtrl.text.trim();
        if (!TailscaleManager.shared.verifyTailcatAddressIfAvailable(addr)) {
          Toast.show(l10n.tailcatAddressInvalid);
          return;
        }
        final derp = _derpCtrl.text.trim();
        if (derp.isNotEmpty && !TailcatAddress.isValidDerpMapUrl(derp)) {
          Toast.show(l10n.tailcatDerpMapUrlInvalid);
          return;
        }
        built = TailcatNode(
          id: id,
          name: name,
          address: addr,
          derpMapUrl: derp.isEmpty ? null : derp,
        );
      case NodeKind.command:
        final cmd = _commandCtrl.text.trim();
        if (cmd.isEmpty) {
          Toast.show('${libL10n.empty}: ProxyCommand');
          return;
        }
        built = CommandNode(id: id, name: name, command: cmd);
      case NodeKind.cloudflare:
        final cfHost = _cfHostnameCtrl.text.trim();
        built = CloudflareNode(
          id: id,
          name: name,
          hostname: cfHost.isEmpty ? null : cfHost,
          credentialId: _credentialId,
        );
      case NodeKind.tailscale:
      case NodeKind.local:
        return;
    }

    final observedInitial = _existing;
    final observedInitialPendingVia = _loadedPendingVia;
    final observedInitialPendingCred = _loadedPendingCred;
    _saving = true;
    var saved = false;
    try {
      if (!await ensureVaultPersisted(context) || !mounted) return;

      if (observedInitial != null) {
        Node? observedNode = observedInitial;
        var observedPendingVia = observedInitialPendingVia;
        var observedPendingCred = observedInitialPendingCred;
        while (true) {
          final latestNode = Stores.node.fetchOneRaw(observedInitial.id);
          final latestPendingVia = Stores.node.pendingViaOf(observedInitial.id);
          final latestPendingCred =
              latestNode != null && latestNode.kind.credentialOptional
              ? Stores.node.pendingCredOf(observedInitial.id)
              : null;
          if (latestNode == observedNode &&
              latestPendingVia == observedPendingVia &&
              latestPendingCred == observedPendingCred) {
            break;
          }
          final overwrite = await context.showSheet<bool>(
            title: libL10n.attention,
            child: Text(const ServerChangedConcurrently().toString()),
            actions: Btnx.cancelRedOk,
          );
          if (overwrite != true || !mounted) return;
          // Recheck after the confirmation sheet closes: if sync wrote yet
          // another revision (including its `via` or pending refs) while the
          // prompt was open, confirm again.
          final afterNode = Stores.node.fetchOneRaw(observedInitial.id);
          final afterPendingVia = Stores.node.pendingViaOf(observedInitial.id);
          final afterPendingCred =
              afterNode != null && afterNode.kind.credentialOptional
              ? Stores.node.pendingCredOf(observedInitial.id)
              : null;
          if (afterNode == latestNode &&
              afterPendingVia == latestPendingVia &&
              afterPendingCred == latestPendingCred) {
            break;
          }
          observedNode = latestNode;
          observedPendingVia = latestPendingVia;
          observedPendingCred = latestPendingCred;
        }
      }

      // Re-read the selected credential immediately before persisting in case a
      // concurrent sync modified it while the overwrite prompt was open.
      if (built is ProxyNode &&
          built.type == ProxyType.socks5 &&
          built.credentialId != null) {
        final cred = Stores.credential.fetchOneRaw(built.credentialId!);
        if (cred is ProxyCredential &&
            !ProxyNode.isValidSocks5Auth(cred.user, cred.pwd)) {
          Toast.show('${libL10n.invalid}: ${libL10n.user}/${libL10n.pwd}');
          return;
        }
      }

      // Re-check Monitor cert pin against the latest upstream hop endpoint in
      // case sync modified the hop while the overwrite prompt was open.
      var toSave = built;
      if (toSave is MonitorNode && toSave.certSha256 != null) {
        final latestHopSnapshot = _liveHopSnapshot();
        if (_certPinnedUrl != null &&
            (_certPinnedUrl != toSave.url.toString() ||
                _certPinnedHopSnapshot != latestHopSnapshot)) {
          _certCtrl.clear();
          _certPinnedUrl = null;
          _certPinnedHopSnapshot = null;
          toSave = MonitorNode(
            id: toSave.id,
            name: toSave.name,
            url: toSave.url,
            credentialId: toSave.credentialId,
            certSha256: null,
            allowInsecure: toSave.allowInsecure,
            via: toSave.via,
          );
        }
      }

      final loaded = _loaded;
      final commandChanged =
          toSave is CommandNode &&
          (loaded is! CommandNode || loaded.command != toSave.command);
      Map<String, String?> previousCmdApproval = const {};
      if (commandChanged &&
          !ProxyCommandTrust.isApproved(toSave.id, toSave.command)) {
        previousCmdApproval = {
          toSave.id: ProxyCommandTrust.loadAll()[toSave.id],
        };
        ProxyCommandTrust.approveSync(toSave.id, toSave.command);
      }
      try {
        ref
            .read(routeNodesProvider.notifier)
            .save(
              toSave,
              clearPendingVia: _viaEdited,
              clearPendingCred: _credEdited,
            );
      } on DuplicateNameException catch (e) {
        await ProxyCommandTrust.restoreDigests(previousCmdApproval);
        Toast.error(l10n.nameAlreadyExistsFmt(e.name));
        return;
      } on RouteValidationException catch (e) {
        await ProxyCommandTrust.restoreDigests(previousCmdApproval);
        if (e.errors.isNotEmpty) {
          Toast.error(routeValidationErrorMessage(e.errors.first));
        }
        return;
      } catch (e, s) {
        await ProxyCommandTrust.restoreDigests(previousCmdApproval);
        context.showErrSheet(e, s);
        return;
      }
      _loaded = toSave;
      _loadedPendingVia = Stores.node.pendingViaOf(toSave.id);
      _loadedPendingCred = toSave.kind.credentialOptional
          ? Stores.node.pendingCredOf(toSave.id)
          : null;
      _viaEdited = false;
      _credEdited = false;
      _stored = _entered;
      _notifyDirty();
      saved = true;
      if (_embedded) {
        widget.args?.onSaved?.call(toSave);
        Toast.success(libL10n.success);
      } else {
        context.pop(toSave);
      }
    } finally {
      _saving = false;
      if (!saved && mounted && _shouldSyncWidgetUpdate()) {
        setState(() => _syncIfWidgetUpdated(deferDirtyNotify: false));
      }
    }
  }
}

final class _ViaOption {
  const _ViaOption.direct()
    : isDirect = true,
      node = null,
      tailscaleAccountId = null,
      tailscaleAccountName = null;

  const _ViaOption.node(Node this.node)
    : isDirect = false,
      tailscaleAccountId = null,
      tailscaleAccountName = null;

  const _ViaOption.tailscaleAccount(
    String this.tailscaleAccountId,
    String this.tailscaleAccountName,
  ) : isDirect = false,
      node = null;

  final bool isDirect;
  final Node? node;
  final String? tailscaleAccountId;
  final String? tailscaleAccountName;

  IconData get icon {
    if (isDirect) return Icons.near_me_outlined;
    if (node != null) return nodeKindIcon(node!.kind);
    return Icons.hub_outlined;
  }

  String get title {
    if (isDirect) return l10n.sshRouteDirect;
    if (node != null) return node!.name ?? node!.derivedLabel();
    return tailscaleAccountName ?? tailscaleAccountId ?? '';
  }

  String? get subtitle {
    if (isDirect) return null;
    if (node != null) return nodeKindLabel(node!.kind);
    return l10n.routeHopThisDeviceTailscale;
  }

  bool matches(String? viaNodeId, List<Node> allNodes) {
    if (isDirect) return viaNodeId == null;
    if (node != null) return viaNodeId == node!.id;
    if (viaNodeId == null) return false;
    final current = allNodes.firstWhereOrNull((n) => n.id == viaNodeId);
    return current is TailscaleNode && current.accountId == tailscaleAccountId;
  }
}
