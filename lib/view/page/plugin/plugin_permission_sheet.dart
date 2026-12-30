import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_permissions.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';

/// Shows a risk-grouped permission review sheet before granting plugin capabilities.
///
/// High-risk capabilities (`root`, `process`) are separated and highlighted
/// above standard capabilities alongside signer verification status.
Future<bool> showPluginPermissionSheet(
  BuildContext context, {
  required String title,
  required String id,
  required String version,
  required List<String> permissions,
  List<String> execAllow = const [],
  List<String> httpAllow = const [],
  String glyph = 'extension',
  String tone = 'teal',
  BigInt? pluginGeneration,
  String? iconPath,
  Uint8List? iconBytes,
  String? iconMime,
  String? iconUrl,
  String? iconBlake3,
  String? iconSha256,
  String? signer,
  String? publisherKey,
  bool isBuiltIn = false,
  bool readOnly = false,
}) async {
  final high = [
    for (final p in permissions)
      if (PluginPermissions.isHighRisk(p)) p,
  ];
  final standard = [
    for (final p in permissions)
      if (!PluginPermissions.isHighRisk(p)) p,
  ];
  final scheme = Theme.of(context).colorScheme;
  final okColor = PluginGlyphBadge.resolveTone(context, 'ok');
  final warnColor = PluginGlyphBadge.resolveTone(context, 'warn');
  final badgeColor = (signer != null || isBuiltIn) ? okColor : warnColor;
  final publisherKeyLabel =
      signer == null && !isBuiltIn && publisherKey != null
      ? l10n.pluginPublisherKey(
          // Enough to compare with the one its publisher shows.
          publisherKey
              .replaceFirst(RegExp('^mldsa87:'), '')
              .characters
              .take(16)
              .string,
        )
      : null;
  final badgeLabel =
      signer ??
      (isBuiltIn
          ? l10n.pluginBuiltIn
          : publisherKeyLabel == null
          ? l10n.pluginUnsigned
          : null);

  String? describePermission(String perm) {
    return switch (perm) {
      PluginPermissions.process => l10n.pluginPermProcess,
      PluginPermissions.execArgv => l10n.pluginPermExecArgv,
      PluginPermissions.root => l10n.pluginPermRoot,
      PluginPermissions.status => l10n.pluginPermStatus,
      PluginPermissions.metrics => l10n.pluginPermMetrics,
      PluginPermissions.network => l10n.pluginPermNetwork,
      PluginPermissions.notifications => l10n.pluginPermNotifications,
      PluginPermissions.background => l10n.pluginPermBackground,
      PluginPermissions.events => l10n.pluginPermEvents,
      PluginPermissions.providers => l10n.pluginPermProviders,
      _ => null,
    };
  }

  Widget permTile(String perm, {required bool elevated}) {
    final fg = elevated ? scheme.onErrorContainer : scheme.onSurface;
    final subFg = elevated
        ? scheme.onErrorContainer.withValues(alpha: 0.85)
        : scheme.onSurfaceVariant;
    final bg = elevated ? scheme.errorContainer : scheme.surfaceContainerHigh;
    final desc = describePermission(perm);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(11),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              elevated ? Icons.gpp_maybe_outlined : Icons.shield_outlined,
              size: 16,
              color: elevated ? scheme.onErrorContainer : scheme.onSurfaceVariant,
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                Text(
                  perm,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (desc != null)
                  Text(
                    desc,
                    style: TextStyle(fontSize: 12, color: subFg),
                  ),
                if (perm == PluginPermissions.execArgv && execAllow.isNotEmpty)
                  Text(
                    execAllow.join(', '),
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: subFg,
                    ),
                  ),
                if (perm == PluginPermissions.network && httpAllow.isNotEmpty)
                  Text(
                    httpAllow.join(', '),
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: subFg,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  final ok = await context.showSheet<bool>(
    title: l10n.pluginPermissions,
    child: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Row(
            spacing: 12,
            children: [
              PluginGlyphBadge(
                glyph: glyph,
                tone: tone,
                size: 40,
                pluginId: iconPath != null ? id : null,
                pluginGeneration: pluginGeneration,
                iconPath: iconPath,
                iconBytes: iconBytes,
                iconMime: iconMime,
                iconUrl: iconUrl,
                iconBlake3: iconBlake3,
                iconSha256: iconSha256,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      '$id · v$version',
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        color: scheme.onSurfaceVariant,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (badgeLabel != null)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 120),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: badgeColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      badgeLabel,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: badgeColor,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
            ],
          ),
          if (publisherKeyLabel != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: badgeColor.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                publisherKeyLabel,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: badgeColor,
                ),
              ),
            ),
          if (permissions.isEmpty)
            Text(libL10n.empty, style: UIs.text13Grey)
          else ...[
            for (final perm in high) permTile(perm, elevated: true),
            for (final perm in standard) permTile(perm, elevated: false),
          ],
        ],
      ),
    ),
    actions: readOnly
        ? Btnx.oks
        : [
            Btn.cancel(),
            Btn.text(
              text: l10n.pluginGrant,
              textStyle: high.isNotEmpty
                  ? TextStyle(color: scheme.error)
                  : null,
              onTap: () => context.popSheet(true),
            ),
          ],
  );
  return !readOnly && ok == true;
}
