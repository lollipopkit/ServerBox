import 'package:fl_lib/fl_lib.dart';
import 'package:icons_plus/icons_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/feature.dart';

/// The configurable cards the server detail page can draw.
///
/// Legacy `detailCardDisabled` lists may still contain retired card names from
/// older installs; lookups check `.contains(card.name)` so unknown names are
/// ignored without migration.
enum ServerDetailCards {
  about(Icons.info),
  sensor(MingCute.dashboard_4_line),
  pve(BoxIcons.bxs_dashboard),
  bmc(Icons.developer_board),
  webApps(Icons.apps),
  custom(Icons.code);

  final IconData icon;

  const ServerDetailCards(this.icon);

  String get toStr => switch (this) {
    about => libL10n.about,
    sensor => libL10n.sensors,
    pve => 'PVE',
    bmc => 'BMC',
    webApps => l10n.webApps,
    custom => libL10n.cmd,
  };

  /// The mark that this card's feature is still in beta, where the card is
  /// *listed* rather than drawn.
  ///
  /// Not on the card itself: that one is drawn beside a name the server page
  /// reads in the same breath as the reading, and carries its own mark. This
  /// is for the row that switches the card on and off.
  Widget? get mark => switch (this) {
    bmc => Feature.bmc.mark(),
    webApps => Feature.monitor.mark(),
    _ => null,
  };

  /// [toStr] with [mark], for a row that lists the card rather than drawing it.
  Widget get listTitle {
    final mark_ = mark;
    if (mark_ == null) return Text(toStr);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(toStr, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        const SizedBox(width: 7),
        mark_,
      ],
    );
  }
}
