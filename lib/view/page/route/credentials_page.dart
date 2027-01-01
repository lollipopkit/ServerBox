import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/ssh/agent.dart';
import 'package:server_box/core/utils/app_auth.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/private_key.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/edit_args.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/widget/edit_guard.dart';
import 'package:server_box/view/widget/embedded_edit_scaffold.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';
import 'package:server_box/view/widget/master_detail_editor_slot.dart';
import 'package:server_box/view/widget/route_delete_confirm.dart';

String credentialKindLabel(CredentialKind kind) => switch (kind) {
  CredentialKind.ssh => 'SSH',
  CredentialKind.monitor => l10n.monitorAgent,
  CredentialKind.proxy => l10n.sshProxy,
  CredentialKind.cloudflare => 'Cloudflare',
};

IconData credentialKindIcon(CredentialKind kind) => switch (kind) {
  CredentialKind.ssh => Icons.terminal,
  CredentialKind.monitor => Icons.monitor_heart_outlined,
  CredentialKind.proxy => Icons.alt_route,
  CredentialKind.cloudflare => Icons.cloud_outlined,
};

/// Settings page listing all shared SSH, Monitor, Proxy, and Cloudflare credentials
/// (#2107 Credentials & Network).
class SharedCredentialsPage extends ConsumerStatefulWidget {
  const SharedCredentialsPage({super.key});

  @override
  ConsumerState<SharedCredentialsPage> createState() =>
      _SharedCredentialsPageState();
}

class _SharedCredentialsPageState extends ConsumerState<SharedCredentialsPage> {
  final _searchCtrl = TextEditingController();
  final _slot = MasterDetailEditorController();
  String _query = '';
  CredentialKind? _kindFilter;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final allCreds = ref.watch(routeCredentialsProvider);
    ref.watch(serversProvider);
    ref.watch(routeNodesProvider);
    ref.listen(routeCredentialsProvider, (_, next) {
      final selectedId = _slot.selectedId;
      if (selectedId != null &&
          !next.any((c) => c.isShared && c.id == selectedId)) {
        setState(() => _slot.select(null));
      }
    });

    final shared = [
      for (final c in allCreds)
        if (c.isShared) c,
    ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? ''));

    final needle = _query.trim().toLowerCase();
    final filtered = [
      for (final c in shared)
        if ((_kindFilter == null || c.kind == _kindFilter) &&
            (needle.isEmpty ||
                (c.name ?? '').toLowerCase().contains(needle) ||
                c.derivedLabel.toLowerCase().contains(needle)))
          c,
    ];

    final usageCount = <String, int>{
      for (final c in shared) c.id: Stores.credential.dependantsOf(c.id).length,
    };

    final selectedId = _slot.selectedId;
    final active = selectedId == null
        ? null
        : shared.firstWhereOrNull((c) => c.id == selectedId);

    final Widget? activeEditor;
    if (_slot.isCreating) {
      activeEditor = SharedCredentialEditPage(
        key: _slot.keyFor(MasterDetailEditorController.creating),
        args: SharedCredentialEditArgs(
          initialKind: _kindFilter ?? CredentialKind.ssh,
          embedded: true,
          onDirtyChanged: (dirty) => _slot.markDirty(dirty),
          onSaved: (saved) => setState(() => _slot.select(saved.id)),
          onDeleted: () => setState(() => _slot.select(null)),
        ),
      );
    } else if (active != null) {
      activeEditor = SharedCredentialEditPage(
        key: _slot.keyFor(active.id),
        args: SharedCredentialEditArgs(
          credential: active,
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
        icon: Icons.key_outlined,
        title: l10n.sharedCredentials,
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
    required List<Credential> filtered,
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
            child: SegmentedTabs<CredentialKind?>(
              selected: _kindFilter,
              onSelected: (v) => setState(() => _kindFilter = v),
              segments: [
                SegmentedTab(value: null, label: libL10n.all),
                for (final kind in CredentialKind.values)
                  SegmentedTab(value: kind, label: credentialKindLabel(kind)),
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
                    final cred = filtered[i];
                    final count = usageCount[cred.id] ?? 0;
                    final title = cred.name ?? cred.derivedLabel;
                    final sub =
                        '${credentialKindLabel(cred.kind)} · ${l10n.routeAffectedServers(count)}';
                    if (wide) {
                      return SideBarTile(
                        title: title,
                        icon: credentialKindIcon(cred.kind),
                        selected: cred.id == selectedId,
                        trailing: count > 0
                            ? Text('$count', style: UIs.text12Grey)
                            : null,
                        onTap: () => _open(cred.id),
                      );
                    }
                    return CardTile(
                      title: title,
                      subtitle: sub,
                      icon: credentialKindIcon(cred.kind),
                      onTap: () => unawaited(_openNarrow(cred)),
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
          ref.read(routeCredentialsProvider).any((c) => c.isShared && c.id == t),
    )) {
      setState(() {});
    }
  }

  Future<void> _openNarrow(Credential? cred) async {
    final target = cred?.id ?? MasterDetailEditorController.creating;
    final ok = await _slot.prepareNarrow(
      target,
      isMounted: () => mounted,
      onCleared: () => setState(() {}),
    );
    if (!ok || !mounted) return;
    await SharedCredentialEditPage.route.go(
      context,
      args: cred == null
          ? SharedCredentialEditArgs(
              initialKind: _kindFilter ?? CredentialKind.ssh,
            )
          : SharedCredentialEditArgs(credential: cred),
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

final class SharedCredentialEditArgs {
  const SharedCredentialEditArgs({
    this.credential,
    this.initialKind = CredentialKind.ssh,
    this.lockKind = false,
    this.embedded = false,
    this.onDirtyChanged,
    this.onSaved,
    this.onDeleted,
  });

  final Credential? credential;
  final CredentialKind initialKind;
  final bool lockKind;
  final bool embedded;
  final ValueChanged<bool>? onDirtyChanged;
  final ValueChanged<Credential>? onSaved;
  final VoidCallback? onDeleted;
}

/// Creates or edits one shared [Credential] (SSH, Monitor, Proxy, or
/// Cloudflare service token).
class SharedCredentialEditPage extends ConsumerStatefulWidget {
  const SharedCredentialEditPage({super.key, this.args});

  final SharedCredentialEditArgs? args;

  static const route = AppRoute<Credential?, SharedCredentialEditArgs>(
    page: SharedCredentialEditPage.new,
    path: '/route/credential/edit',
  );

  @override
  ConsumerState<SharedCredentialEditPage> createState() =>
      _SharedCredentialEditPageState();
}

class _SharedCredentialEditPageState
    extends ConsumerState<SharedCredentialEditPage> {
  late CredentialKind _kind;
  final _nameCtrl = TextEditingController();
  final _userCtrl = TextEditingController();
  final _pwdCtrl = TextEditingController();
  final _agentCtrl = TextEditingController();
  List<String> _keyIds = [];
  bool _forwardAgent = false;
  Credential? _loaded;
  bool _lastReportedDirty = false;
  bool _syncing = false;
  bool _saving = false;

  Credential? get _existing => _loaded;
  bool get _embedded => widget.args?.embedded ?? false;

  /// What the form holds, to compare with what it held when last stored. Not
  /// the kind of a new one: picking it enters nothing.
  List<Object?> get _entered => [
    _nameCtrl.text,
    _userCtrl.text,
    _pwdCtrl.text,
    _agentCtrl.text,
    _forwardAgent,
    ..._keyIds,
  ];
  late List<Object?> _stored;

  void _notifyDirty() {
    if (_syncing) return;
    final dirty = !listEquals(_entered, _stored);
    if (dirty == _lastReportedDirty) return;
    _lastReportedDirty = dirty;
    widget.args?.onDirtyChanged?.call(dirty);
  }

  void _syncFromCredential(
    Credential? cur, {
    required CredentialKind fallbackKind,
    bool notify = true,
  }) {
    _syncing = true;
    try {
      _loaded = cur;
      _kind = cur?.kind ?? fallbackKind;
      _nameCtrl.clear();
      _userCtrl.clear();
      _pwdCtrl.clear();
      _agentCtrl.clear();
      _keyIds = [];
      _forwardAgent = false;
      if (cur != null) {
        _nameCtrl.text = cur.name ?? '';
        switch (cur) {
          case SshCredential(
            :final user,
            :final pwd,
            :final keyIds,
            :final identityAgent,
            :final forwardAgent,
          ):
            _userCtrl.text = user;
            _pwdCtrl.text = pwd ?? '';
            _keyIds = List<String>.from(keyIds);
            _agentCtrl.text = identityAgent ?? '';
            _forwardAgent = forwardAgent;
          case MonitorCredential(:final pwd):
            _pwdCtrl.text = pwd ?? '';
          case ProxyCredential(:final user, :final pwd):
            _userCtrl.text = user ?? '';
            _pwdCtrl.text = pwd ?? '';
          case CloudflareCredential(:final clientId, :final clientSecret):
            _userCtrl.text = clientId;
            _pwdCtrl.text = clientSecret;
        }
      } else if (_kind == CredentialKind.ssh) {
        _userCtrl.text = 'root';
      }
      _stored = _entered;
    } finally {
      _syncing = false;
    }
    if (notify) _notifyDirty();
  }

  @override
  void initState() {
    super.initState();
    _syncFromCredential(
      widget.args?.credential,
      fallbackKind: widget.args?.initialKind ?? CredentialKind.ssh,
    );
    _fields.addListener(_notifyDirty);
  }

  bool _shouldSyncWidgetUpdate() {
    final next = widget.args?.credential;
    final idChanged = next?.id != _loaded?.id;
    final updatedClean = next != _loaded && listEquals(_entered, _stored);
    return idChanged || updatedClean;
  }

  void _syncIfWidgetUpdated({required bool deferDirtyNotify}) {
    if (!_shouldSyncWidgetUpdate()) return;
    final wasDirty = _lastReportedDirty;
    _syncFromCredential(
      widget.args?.credential,
      fallbackKind: widget.args?.initialKind ?? CredentialKind.ssh,
      notify: !deferDirtyNotify,
    );
    if (deferDirtyNotify && wasDirty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _notifyDirty();
      });
    }
  }

  @override
  void didUpdateWidget(covariant SharedCredentialEditPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_saving) return;
    _syncIfWidgetUpdated(deferDirtyNotify: true);
  }

  @override
  void dispose() {
    _fields.removeListener(_notifyDirty);
    _nameCtrl.dispose();
    _userCtrl.dispose();
    _pwdCtrl.dispose();
    _agentCtrl.dispose();
    super.dispose();
  }

  late final _fields = Listenable.merge([_nameCtrl, _userCtrl, _pwdCtrl, _agentCtrl]);

  @override
  Widget build(BuildContext context) => EditGuard(
    listenable: _fields,
    isDirty: () => !listEquals(_entered, _stored),
    child: _buildPage(context),
  );

  Widget _buildPage(BuildContext context) {
    final existing = _existing;
    final pkis = ref.watch(privateKeyProvider).keys;
    ref.watch(serversProvider);
    ref.watch(routeNodesProvider);

    final impact = existing == null
        ? null
        : Stores.credential.deleteImpact(existing.id);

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
                SegmentedTabs<CredentialKind>(
                  expand: true,
                  selected: _kind,
                  onSelected: (v) {
                    _syncing = true;
                    try {
                      setState(() {
                        final untouched = listEquals(_entered, _stored);
                        _kind = v;
                        if (v == CredentialKind.ssh &&
                            _userCtrl.text.trim().isEmpty) {
                          _userCtrl.text = 'root';
                        }
                        if (untouched) _stored = _entered;
                      });
                    } finally {
                      _syncing = false;
                    }
                    _notifyDirty();
                  },
                  segments: [
                    for (final k in CredentialKind.values)
                      SegmentedTab(value: k, label: credentialKindLabel(k)),
                  ],
                ),
                UIs.height13,
              ],
              Input(
                controller: _nameCtrl,
                label: libL10n.name,
                icon: Icons.label_outline,
                autoFocus: existing == null && !_embedded,
              ),
              if (_kind != CredentialKind.monitor)
                Input(
                  controller: _userCtrl,
                  label: _kind == CredentialKind.cloudflare
                      ? l10n.cloudflareServiceTokenId
                      : libL10n.user,
                  icon: _kind == CredentialKind.cloudflare
                      ? Icons.badge_outlined
                      : Icons.person_outline,
                  hint: _kind == CredentialKind.ssh ? 'root' : null,
                ),
              Input(
                controller: _pwdCtrl,
                label: _kind == CredentialKind.cloudflare
                    ? l10n.cloudflareServiceTokenSecret
                    : libL10n.pwd,
                icon: Icons.lock_outline,
                obscureText: true,
                onReveal: _hasStoredSecret ? AppAuth.confirm : null,
              ),
              if (_kind == CredentialKind.ssh) ...[
                _buildKeysTile(pkis),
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
                      onChanged: (v) {
                        setState(() => _forwardAgent = v);
                        _notifyDirty();
                      },
                    ),
                    onTap: () {
                      setState(() => _forwardAgent = !_forwardAgent);
                      _notifyDirty();
                    },
                  ).cardx,
                ],
              ],
            ],
          ),
        ),
      ),
    );

    final titleText = existing?.name ?? l10n.sharedCredentials;
    return EmbeddedEditScaffold(
      embedded: _embedded,
      title: Text(titleText),
      embeddedTitle: Row(
        children: [
          Icon(credentialKindIcon(_kind), size: 18),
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

  bool get _hasStoredSecret => switch (_existing) {
    SshCredential(:final pwd) => pwd != null && pwd.isNotEmpty,
    MonitorCredential(:final pwd) => pwd != null && pwd.isNotEmpty,
    ProxyCredential(:final pwd) => pwd != null && pwd.isNotEmpty,
    CloudflareCredential() => true,
    null => false,
  };

  Widget _buildKeysTile(List<PrivateKeyInfo> pkis) {
    final names = [
      for (final id in _keyIds)
        pkis.firstWhereOrNull((k) => k.id == id)?.name ?? id,
    ];
    return ListTile(
      leading: const Icon(Icons.vpn_key_outlined),
      title: Text(l10n.privateKey),
      subtitle: names.isEmpty ? null : Text(names.join(', ')),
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
            for (final id in _keyIds) ?pkis.firstWhereOrNull((k) => k.id == id),
          ],
          multi: true,
          clearable: true,
        );
        if (picked == null || !mounted) return;
        setState(() => _keyIds = [for (final k in picked) k.id]);
        _notifyDirty();
      },
    ).cardx;
  }

  void _openServer(Spi spi) {
    AppRoutes.openServerEdit(context, ServerEditArgs(spi));
  }

  Future<void> _onDelete(Credential existing) async {
    final impact = Stores.credential.deleteImpact(existing.id);
    final confirmed = await confirmDeleteSharedObject(
      context,
      label: existing.name ?? existing.derivedLabel,
      affectedServerIds: impact.affectedServerIds,
      referencingNodeIds: impact.referencingNodeIds,
      onOpenServer: _openServer,
    );
    if (!confirmed || !mounted) return;
    try {
      ref.read(routeCredentialsProvider.notifier).delete(existing.id);
    } on SharedObjectInUseException catch (e) {
      if (mounted) {
        await confirmDeleteSharedObject(
          context,
          label: existing.name ?? existing.derivedLabel,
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
    final pwd = _pwdCtrl.text.isEmpty ? null : _pwdCtrl.text;

    final Credential built;
    switch (_kind) {
      case CredentialKind.ssh:
        final user = _userCtrl.text.trim();
        if (user.isEmpty) {
          Toast.show('${libL10n.empty}: ${libL10n.user}');
          return;
        }
        final agent = _agentCtrl.text.trim();
        final existingFiles = _existing is SshCredential
            ? (_existing as SshCredential).identityFiles
            : const <String>[];
        built = SshCredential(
          id: id,
          name: name,
          user: user,
          pwd: pwd,
          keyIds: _keyIds,
          identityFiles: existingFiles,
          identityAgent: agent.isEmpty ? null : agent,
          forwardAgent: _forwardAgent,
        );
      case CredentialKind.monitor:
        built = MonitorCredential(
          id: id,
          name: name,
          pwd: pwd,
        );
      case CredentialKind.proxy:
        final user = _userCtrl.text.trim();
        final resolvedUser = user.isEmpty ? null : user;
        if (!_isValidProxyAuth(resolvedUser, pwd)) {
          Toast.show('${libL10n.invalid}: ${libL10n.user}/${libL10n.pwd}');
          return;
        }
        built = ProxyCredential(
          id: id,
          name: name,
          user: resolvedUser,
          pwd: pwd,
        );
      case CredentialKind.cloudflare:
        final clientId = _userCtrl.text.trim();
        final clientSecret = _pwdCtrl.text.trim();
        if (clientId.isEmpty || clientSecret.isEmpty) {
          Toast.show(l10n.cloudflareServiceTokenIncomplete);
          return;
        }
        built = CloudflareCredential(
          id: id,
          name: name,
          clientId: clientId,
          clientSecret: clientSecret,
        );
    }

    final observedInitial = _existing;
    _saving = true;
    var saved = false;
    try {
      if (!await ensureVaultPersisted(context) || !mounted) return;

      if (observedInitial != null) {
        Credential? observed = observedInitial;
        while (true) {
          final latest = Stores.credential.fetchOneRaw(observedInitial.id);
          if (latest == observed) break;
          final overwrite = await context.showSheet<bool>(
            title: libL10n.attention,
            child: Text(const ServerChangedConcurrently().toString()),
            actions: Btnx.cancelRedOk,
          );
          if (overwrite != true || !mounted) return;
          // Recheck after the confirmation sheet closes: if sync wrote yet
          // another revision while the prompt was open, confirm again.
          final afterPrompt = Stores.credential.fetchOneRaw(observedInitial.id);
          if (afterPrompt == latest) break;
          observed = latest;
        }
      }

      // Re-check SOCKS5 references right before persisting in case a concurrent
      // sync attached a SOCKS5 ProxyNode while the overwrite prompt was open.
      if (built is ProxyCredential &&
          !_isValidProxyAuth(built.user, built.pwd)) {
        Toast.show('${libL10n.invalid}: ${libL10n.user}/${libL10n.pwd}');
        return;
      }

      try {
        ref.read(routeCredentialsProvider.notifier).save(built);
      } on DuplicateNameException catch (e) {
        Toast.error(l10n.nameAlreadyExistsFmt(e.name));
        return;
      } catch (e, s) {
        context.showErrSheet(e, s);
        return;
      }
      _loaded = built;
      _stored = _entered;
      _notifyDirty();
      saved = true;
      if (_embedded) {
        widget.args?.onSaved?.call(built);
        Toast.success(libL10n.success);
      } else {
        context.pop(built);
      }
    } finally {
      _saving = false;
      if (!saved && mounted && _shouldSyncWidgetUpdate()) {
        setState(() => _syncIfWidgetUpdated(deferDirtyNotify: false));
      }
    }
  }

  bool _isValidProxyAuth(String? user, String? pwd) {
    final existing = _existing;
    if (existing == null) return true;
    final usedBySocks5 = Stores.node.fetch().any(
      (n) =>
          n is ProxyNode &&
          n.credentialId == existing.id &&
          n.type == ProxyType.socks5,
    );
    return !usedBySocks5 || ProxyNode.isValidSocks5Auth(user, pwd);
  }
}
