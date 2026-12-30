import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/server/server_picker_sort.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/stores.dart';

export 'package:server_box/data/model/server/server_picker_sort.dart'
    show ServerPickerSortField;

/// Pair of store properties holding a picker's [ServerPickerSortOrder].
final class ServerPickerSortPref {
  const ServerPickerSortPref({required this.sortBy, required this.sortAsc});

  /// Terminal tab's server picker sort preference.
  static ServerPickerSortPref get ssh => ServerPickerSortPref(
    sortBy: Stores.setting.sshPageSortBy,
    sortAsc: Stores.setting.sshPageSortAsc,
  );

  /// File tab's server picker sort preference.
  static ServerPickerSortPref get file => ServerPickerSortPref(
    sortBy: Stores.setting.filePageSortBy,
    sortAsc: Stores.setting.filePageSortAsc,
  );

  /// Remote desktop tab's server picker sort preference.
  static ServerPickerSortPref get remoteDesktop => ServerPickerSortPref(
    sortBy: Stores.setting.remoteDesktopSortBy,
    sortAsc: Stores.setting.remoteDesktopSortAsc,
  );

  final SqlitePropDefault<String> sortBy;
  final SqlitePropDefault<bool> sortAsc;

  /// Merged listenable notified whenever either stored property changes (from
  /// the sort sheet, sync restore, or MCP).
  Listenable listenable() =>
      Listenable.merge([sortBy.listenable(), sortAsc.listenable()]);

  ServerPickerSortOrder read() {
    final field = ServerPickerSortField.fromStored(sortBy.fetch());
    return ServerPickerSortOrder(
      field,
      ascending: field.directional ? sortAsc.fetch() : true,
    );
  }

  void write(ServerPickerSortOrder order) {
    sortBy.put(order.field.name);
    sortAsc.put(order.field.directional ? order.ascending : true);
  }

  /// Presents the shared server-picker sort sheet for this preference.
  Future<void> showSheet(BuildContext context) =>
      showServerPickerSortSheet(context, this);

  /// Shared toolbar/bar [BarAction] that updates its icon whenever this
  /// preference changes and opens [showSheet] on tap.
  ///
  /// Pass a caller-cached [listenable] when reusing the action across rebuilds.
  BarAction barAction({Key? key, Listenable? listenable}) => BarAction.listen(
    key: key,
    listenable: listenable ?? this.listenable(),
    build: (context) => BarAction(
      icon: read().icon,
      label: libL10n.sort,
      onTap: () => showSheet(context),
    ),
  );
}

/// Compact sort icon button for inline section headers (e.g. a rail's
/// `Servers` heading) that reacts to [pref] changes and opens
/// [showServerPickerSortSheet] on tap.
final class ServerPickerSortButton extends StatefulWidget {
  const ServerPickerSortButton({
    super.key,
    required this.pref,
    this.listenable,
    this.iconSize = 15,
    this.padding = const EdgeInsets.all(4),
  });

  final ServerPickerSortPref pref;
  final Listenable? listenable;
  final double iconSize;
  final EdgeInsetsGeometry padding;

  @override
  State<ServerPickerSortButton> createState() => _ServerPickerSortButtonState();
}

class _ServerPickerSortButtonState extends State<ServerPickerSortButton> {
  late Listenable _effectiveListenable;

  @override
  void initState() {
    super.initState();
    _effectiveListenable = widget.listenable ?? widget.pref.listenable();
  }

  @override
  void didUpdateWidget(ServerPickerSortButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.listenable != oldWidget.listenable ||
        (widget.listenable == null &&
            (widget.pref.sortBy.key != oldWidget.pref.sortBy.key ||
                widget.pref.sortAsc.key != oldWidget.pref.sortAsc.key ||
                !identical(
                  widget.pref.sortBy.store,
                  oldWidget.pref.sortBy.store,
                ) ||
                !identical(
                  widget.pref.sortAsc.store,
                  oldWidget.pref.sortAsc.store,
                )))) {
      _effectiveListenable = widget.listenable ?? widget.pref.listenable();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenBuilder(
      listenable: _effectiveListenable,
      builder: () => Btn.icon(
        text: libL10n.sort,
        padding: widget.padding,
        icon: Icon(
          widget.pref.read().icon,
          size: widget.iconSize,
          color: scheme.onSurfaceVariant,
        ),
        onTap: () => widget.pref.showSheet(context),
      ),
    );
  }
}

/// Presents the shared server-picker sort sheet for [pref].
Future<void> showServerPickerSortSheet(
  BuildContext context,
  ServerPickerSortPref pref,
) async {
  if (!context.mounted) return;
  final current = pref.read();
  await showRowsSheet<void>(
    context,
    rows: (sheetContext) => [
      for (final order in ServerPickerSortOrder.all)
        SheetChoiceTile(
          icon: order.icon,
          title: order.label,
          selected: order == current,
          onTap: () {
            if (order != pref.read()) {
              pref.write(order);
            }
            Navigator.of(sheetContext).pop();
          },
        ),
    ],
  );
}

/// A sort field and direction for server pickers, with its menu label and icon.
@immutable
final class ServerPickerSortOrder {
  const ServerPickerSortOrder(this.field, {required this.ascending});

  final ServerPickerSortField field;
  final bool ascending;

  static const all = [
    ServerPickerSortOrder(ServerPickerSortField.manual, ascending: true),
    ServerPickerSortOrder(ServerPickerSortField.name, ascending: true),
    ServerPickerSortOrder(ServerPickerSortField.name, ascending: false),
    ServerPickerSortOrder(ServerPickerSortField.added, ascending: true),
    ServerPickerSortOrder(ServerPickerSortField.added, ascending: false),
  ];

  IconData get icon => switch ((field, ascending)) {
    (ServerPickerSortField.manual, _) => Icons.format_list_numbered,
    (ServerPickerSortField.name, true) => Icons.sort_by_alpha,
    (ServerPickerSortField.name, false) => Icons.sort,
    (ServerPickerSortField.added, true) => Icons.arrow_upward,
    (ServerPickerSortField.added, false) => Icons.arrow_downward,
  };

  String get label => switch (field) {
    ServerPickerSortField.manual => libL10n.sequence,
    ServerPickerSortField.name =>
      '${libL10n.sortByName} ${ascending ? '(A-Z)' : '(Z-A)'}',
    ServerPickerSortField.added =>
      '${l10n.sortByJoinTime} (${ascending ? libL10n.ascending : libL10n.descending})',
  };

  /// Orders [order] (the user's arranged `serverOrder`) according to [field]
  /// and [ascending]:
  /// - [ServerPickerSortField.manual]: preserves [order].
  /// - [ServerPickerSortField.name]: compares names case-insensitively with
  ///   original rank as tie-breaker.
  /// - [ServerPickerSortField.added]: compares join timestamps
  ///   ([Spi.effectiveCreatedAtMs]); legacy records without a timestamp sort
  ///   before timestamped ones in ascending order (after in descending), with
  ///   original rank as tie-breaker.
  List<String> apply(List<String> order, Map<String, Spi> servers) {
    switch (field) {
      case ServerPickerSortField.manual:
        return order;
      case ServerPickerSortField.name:
        final rank = {for (var i = 0; i < order.length; i++) order[i]: i};
        final sorted = order.toList();
        sorted.sort((a, b) {
          final nameA = (servers[a]?.name ?? '').toLowerCase();
          final nameB = (servers[b]?.name ?? '').toLowerCase();
          final cmp = ascending
              ? nameA.compareTo(nameB)
              : nameB.compareTo(nameA);
          if (cmp != 0) return cmp;
          return (rank[a] ?? 0).compareTo(rank[b] ?? 0);
        });
        return sorted;
      case ServerPickerSortField.added:
        final rank = {for (var i = 0; i < order.length; i++) order[i]: i};
        final ts = {
          for (final id in order) id: servers[id]?.effectiveCreatedAtMs,
        };
        final sorted = order.toList();
        sorted.sort((a, b) {
          final tsA = ts[a];
          final tsB = ts[b];
          final int cmp;
          if (tsA != null && tsB != null) {
            cmp = tsA.compareTo(tsB);
          } else if (tsA == null && tsB == null) {
            cmp = (rank[a] ?? 0).compareTo(rank[b] ?? 0);
          } else {
            // Legacy non-ShortId records predate ShortId/createdAt.
            cmp = tsA == null ? -1 : 1;
          }
          if (cmp != 0) return ascending ? cmp : -cmp;
          final rankCmp = (rank[a] ?? 0).compareTo(rank[b] ?? 0);
          return ascending ? rankCmp : -rankCmp;
        });
        return sorted;
    }
  }

  bool get _effectiveAscending => field.directional ? ascending : true;

  @override
  bool operator ==(Object other) =>
      other is ServerPickerSortOrder &&
      other.field == field &&
      other._effectiveAscending == _effectiveAscending;

  @override
  int get hashCode => Object.hash(field, _effectiveAscending);
}
