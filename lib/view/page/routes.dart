import 'package:flutter/widgets.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/view/page/edit_args.dart';
import 'package:server_box/view/page/file/args.dart';
import 'package:server_box/view/page/ssh/page/args.dart';

/// Shared argument wrapper for routes that require a single [Spi].
final class SpiRequiredArgs {
  /// The only required argument for this class.
  final Spi spi;

  const SpiRequiredArgs(this.spi);
}

/// Argument wrapper for launching a plugin's interactive page (`PluginRunPage`).
final class PluginRunArgs {
  final String pluginId;
  final String? initialServerId;

  const PluginRunArgs(this.pluginId, {this.initialServerId});
}

/// Peer-page navigation delegates registered at app startup (`installAppRoutes`).
///
/// Keeps mutual page transitions (`SFTP <-> SSH`, `TransferList -> LocalFile`,
/// `sendTo -> LocalFile/ServerFile`, `Route/Tailscale -> ServerEdit`,
/// `ServerOverview -> ServerDetail`, `ServerDetail -> PluginRun`) acyclic
/// without losing `AppRoute.go` behavior or predictive-back transitions.
abstract final class AppRoutes {
  static Future<void> Function(BuildContext context, SshPageArgs args)?
  _openSsh;
  static Future<String?> Function(BuildContext context, LocalFilePageArgs args)?
  _openLocalFiles;
  static Future<String?> Function(BuildContext context, ServerFilePageArgs args)?
  _openServerFiles;
  static Future<bool?> Function(BuildContext context, ServerEditArgs? args)?
  _openServerEdit;
  static Future<void> Function(BuildContext context, SpiRequiredArgs args)?
  _openServerDetail;
  static Future<void> Function(BuildContext context, PluginRunArgs args)?
  _openPluginRun;

  static void register({
    required Future<void> Function(BuildContext context, SshPageArgs args)
    openSsh,
    required Future<String?> Function(
      BuildContext context,
      LocalFilePageArgs args,
    )
    openLocalFiles,
    required Future<String?> Function(BuildContext context, ServerFilePageArgs args)
    openServerFiles,
    required Future<bool?> Function(BuildContext context, ServerEditArgs? args)
    openServerEdit,
    required Future<void> Function(BuildContext context, SpiRequiredArgs args)
    openServerDetail,
    required Future<void> Function(BuildContext context, PluginRunArgs args)
    openPluginRun,
  }) {
    _openSsh = openSsh;
    _openLocalFiles = openLocalFiles;
    _openServerFiles = openServerFiles;
    _openServerEdit = openServerEdit;
    _openServerDetail = openServerDetail;
    _openPluginRun = openPluginRun;
  }

  static Future<void> openSsh(BuildContext context, SshPageArgs args) {
    final fn = _openSsh;
    if (fn == null) {
      throw StateError('AppRoutes.openSsh used before installAppRoutes()');
    }
    return fn(context, args);
  }

  static Future<String?> openLocalFiles(
    BuildContext context,
    LocalFilePageArgs args,
  ) {
    final fn = _openLocalFiles;
    if (fn == null) {
      throw StateError(
        'AppRoutes.openLocalFiles used before installAppRoutes()',
      );
    }
    return fn(context, args);
  }

  static Future<String?> openServerFiles(
    BuildContext context,
    ServerFilePageArgs args,
  ) {
    final fn = _openServerFiles;
    if (fn == null) {
      throw StateError(
        'AppRoutes.openServerFiles used before installAppRoutes()',
      );
    }
    return fn(context, args);
  }

  static Future<bool?> openServerEdit(
    BuildContext context, [
    ServerEditArgs? args,
  ]) {
    final fn = _openServerEdit;
    if (fn == null) {
      throw StateError(
        'AppRoutes.openServerEdit used before installAppRoutes()',
      );
    }
    return fn(context, args);
  }

  static Future<void> openServerDetail(
    BuildContext context,
    SpiRequiredArgs args,
  ) {
    final fn = _openServerDetail;
    if (fn == null) {
      throw StateError(
        'AppRoutes.openServerDetail used before installAppRoutes()',
      );
    }
    return fn(context, args);
  }

  static Future<void> openPluginRun(BuildContext context, PluginRunArgs args) {
    final fn = _openPluginRun;
    if (fn == null) {
      throw StateError(
        'AppRoutes.openPluginRun used before installAppRoutes()',
      );
    }
    return fn(context, args);
  }
}
