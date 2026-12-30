import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/route/credential.dart' as rc;
import 'package:server_box/data/store/stores.dart';

/// Picks or creates the shared [rc.Credential] of [kind] a node uses.
class SharedCredentialTile extends StatelessWidget {
  const SharedCredentialTile({
    super.key,
    required this.kind,
    required this.credentials,
    required this.selectedId,
    required this.onChanged,
    this.required = false,
    this.pendingId,
    this.navTarget,
    this.onCreate,
  });

  /// Delegate registered at startup (`installAppRoutes`) to open the shared
  /// credential editor without creating a `lib/view/widget/` -> `lib/view/page/`
  /// import edge.
  static Future<rc.Credential?> Function(
    BuildContext context,
    rc.CredentialKind kind, {
    NavTarget? target,
  })?
  openCreate;

  final rc.CredentialKind kind;

  /// The shared credentials of [kind] to pick from. [selectedId] may name
  /// another (one owned by a server, as a share installs it).
  final List<rc.Credential> credentials;
  final String? selectedId;
  final ValueChanged<String?> onChanged;
  final bool required;

  /// A credential synced in without its row yet.
  final String? pendingId;

  /// Where the editor opens; [NavTarget.root] from inside a sheet.
  final NavTarget? navTarget;

  /// Optional per-instance override for opening the credential creation flow.
  final Future<rc.Credential?> Function(BuildContext context)? onCreate;

  rc.Credential? get _current {
    final id = selectedId;
    if (id == null) return null;
    final c = credentials.firstWhereOrNull((c) => c.id == id) ??
        Stores.credential.fetchOne(id);
    return c?.kind == kind ? c : null;
  }

  @override
  Widget build(BuildContext context) {
    final current = _current;
    final subtitle = current != null
        ? current.displayName
        : pendingId != null
        ? '?$pendingId'
        : (required ? libL10n.empty : libL10n.none);
    return ListTile(
      leading: const Icon(Icons.key_outlined),
      title: Text(l10n.settingsCredentials),
      subtitle: Text(subtitle, style: current == null ? UIs.text12Grey : null),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Btn.icon(
            icon: const Icon(Icons.add),
            text: libL10n.add,
            onTap: () => _create(context),
          ),
          const Icon(Icons.keyboard_arrow_right),
        ],
      ),
      onTap: () => choose(context),
    ).cardx;
  }

  /// Opens the pick sheet, or the editor when there is nothing to pick.
  Future<void> choose(BuildContext context) async {
    final current = _current;
    final items = [
      ?current,
      for (final c in credentials)
        if (c.id != current?.id) c,
    ];
    if (items.isEmpty) return _create(context);
    final picked = await context.showPickSheet<rc.Credential>(
      title: l10n.sharedCredentials,
      items: items,
      display: (c) => c.displayName,
      initial: current == null ? const [] : [current],
      multi: false,
      clearable: !required,
    );
    if (picked == null || !context.mounted) return;
    onChanged(picked.firstOrNull?.id);
  }

  Future<void> _create(BuildContext context) async {
    final rc.Credential? created;
    if (onCreate case final create?) {
      created = await create(context);
    } else {
      final delegate = openCreate;
      if (delegate == null) {
        throw StateError(
          'SharedCredentialTile.openCreate used before installAppRoutes()',
        );
      }
      created = await delegate(context, kind, target: navTarget);
    }
    if (created == null || created.kind != kind || !context.mounted) return;
    onChanged(created.id);
  }
}
