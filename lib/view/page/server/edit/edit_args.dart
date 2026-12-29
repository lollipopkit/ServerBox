import 'package:server_box/data/model/server/server_private_info.dart';

/// Contextual quick route setup actions triggered from Simple mode,
/// the topology canvas, the routing guide, or a failed server notice.
enum RouteQuickAction { via, jump, proxy, tailscale, multiRoute }

/// A group of the editor to open on arrival, for a page that sent the user
/// here to fill in that group.
enum ServerEditSection {
  /// Proxmox VE, from a server the Virtualization tab found running it.
  /// Gets the local API address when nothing is configured yet.
  pve,
}

/// What a new server's form starts with, from outside the app. Nothing
/// secret: see `AddServerLink`.
typedef ServerDraft = ({String? name, String? host, int? port, String? user});

final class ServerEditArgs {
  /// The server being edited. Null for a new one.
  final Spi? spi;

  /// Filled into a new server's form. Saved only by the user.
  final ServerDraft? draft;

  /// Pre-selects a userspace Tailscale account for SSH when drafting from a peer.
  final String? tailscaleAccountId;

  /// Pre-filled Tailcat peer address (`tc...`), opening the editor in Advanced mode.
  final String? tailcatAddress;

  /// Opened and scrolled to once the page is laid out.
  final ServerEditSection? section;

  /// Optional quick route setup action to launch once the editor opens
  /// (e.g. from a connection-failed server notice).
  final RouteQuickAction? initialRouteAction;

  const ServerEditArgs(
    Spi this.spi, {
    this.section,
    this.initialRouteAction,
  }) : draft = null,
       tailscaleAccountId = null,
       tailcatAddress = null;

  const ServerEditArgs.draft(
    ServerDraft this.draft, {
    this.tailscaleAccountId,
    this.initialRouteAction,
  }) : spi = null,
       tailcatAddress = null,
       section = null;

  const ServerEditArgs.tailcat(String this.tailcatAddress)
    : spi = null,
      draft = null,
      tailscaleAccountId = null,
      section = null,
      initialRouteAction = null;
}
