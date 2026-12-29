import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/widget/plugin_image.dart';

/// Shared visual icon badge mapping a plugin's custom packaged/catalog image or
/// semantic `glyph` + `tone` fallback to native Material styling.
class PluginGlyphBadge extends StatelessWidget {
  final String glyph;
  final String tone;
  final double size;

  /// Installed plugin identity + packaged icon relative path (`manifest.icon`).
  final String? pluginId;
  final BigInt? pluginGeneration;
  final String? iconPath;

  /// Pre-extracted icon bytes + MIME (e.g. `PluginPreview` before install).
  final Uint8List? iconBytes;
  final String? iconMime;

  /// Remote HTTPS icon URL + optional BLAKE3 / legacy SHA-256 digest (e.g. catalog entries).
  final String? iconUrl;
  final String? iconBlake3;
  final String? iconSha256;

  const PluginGlyphBadge({
    super.key,
    required this.glyph,
    required this.tone,
    this.size = 40,
    this.pluginId,
    this.pluginGeneration,
    this.iconPath,
    this.iconBytes,
    this.iconMime,
    this.iconUrl,
    this.iconBlake3,
    this.iconSha256,
  });

  factory PluginGlyphBadge.fromInfo(
    ffi.PluginInfo info, {
    Key? key,
    double size = 40,
  }) => PluginGlyphBadge(
    key: key,
    glyph: info.glyph,
    tone: info.tone,
    size: size,
    pluginId: info.id,
    pluginGeneration: info.generation,
    iconPath: info.icon,
  );

  factory PluginGlyphBadge.fromPreview(
    ffi.PluginPreview preview, {
    Key? key,
    double size = 40,
  }) => PluginGlyphBadge(
    key: key,
    glyph: preview.glyph,
    tone: preview.tone,
    size: size,
    iconBytes: preview.iconBytes,
    iconMime: preview.iconMime,
  );

  factory PluginGlyphBadge.fromCatalog(
    PluginCatalogEntry entry, {
    Key? key,
    double size = 40,
  }) => PluginGlyphBadge(
    key: key,
    glyph: entry.glyph,
    tone: entry.tone,
    size: size,
    iconUrl: entry.iconUrl,
    iconBlake3: entry.iconBlake3,
    iconSha256: entry.iconSha256,
  );

  static IconData resolveGlyph(String glyph) => switch (glyph) {
    'dashboard' => Icons.dashboard_outlined,
    'timer' || 'schedule' || 'cron' || 'clock' => Icons.schedule_rounded,
    'terminal' || 'code' => Icons.terminal_rounded,
    'shield' || 'security' => Icons.shield_outlined,
    'storage' || 'dns' => Icons.dns_outlined,
    'folder' || 'folder_shared' || 'shares' => Icons.folder_shared_outlined,
    'cleaning_services' || 'delete_sweep' => Icons.cleaning_services_outlined,
    'network_check' || 'network' || 'lan' || 'iperf' => Icons.lan_outlined,
    'speed' || 'benchmark' => Icons.speed_rounded,
    'memory' || 'memory_alt' || 'process' || 'activity' => Icons.memory_rounded,
    'list' => Icons.format_list_bulleted_rounded,
    'smart_toy' => Icons.smart_toy_outlined,
    'neurology' => Icons.psychology_outlined,
    'alt_route' => Icons.alt_route_rounded,
    'hub' => Icons.hub_outlined,
    'verified_user' => Icons.verified_user_outlined,
    'people' || 'group' || 'users' => Icons.group_outlined,
    'settings_applications' || 'services' =>
      Icons.settings_applications_outlined,
    'notifications' => Icons.notifications_outlined,
    'battery_full' || 'battery' => Icons.battery_std_rounded,
    'thermostat' || 'sensors' => Icons.thermostat_rounded,
    'sticky_note_2' || 'note' => Icons.sticky_note_2_outlined,
    _ => Icons.extension_outlined,
  };

  static Color resolveTone(BuildContext context, String tone) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return switch (tone) {
      'teal' || 'cyan' => dark ? const Color(0xFF2DD4BF) : const Color(0xFF0F766E),
      'blue' || 'sky' || 'info' => dark ? const Color(0xFF38BDF8) : const Color(0xFF0369A1),
      'amber' || 'orange' || 'warn' =>
        dark ? const Color(0xFFF59E0B) : const Color(0xFFB45309),
      'green' || 'leaf' || 'ok' => dark ? const Color(0xFF22C55E) : const Color(0xFF15803D),
      'purple' || 'violet' => dark ? const Color(0xFFC084FC) : const Color(0xFF7E22CE),
      'red' || 'danger' => scheme.error,
      _ => scheme.primary,
    };
  }

  @override
  Widget build(BuildContext context) {
    final fg = resolveTone(context, tone);
    final radius = size <= 28 ? 8.0 : 12.0;
    final fallbackGlyph = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: fg.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(radius),
      ),
      alignment: Alignment.center,
      child: Icon(resolveGlyph(glyph), size: size * 0.5, color: fg),
    );

    final hasBytes = iconBytes != null && iconBytes!.isNotEmpty;
    final hasPackaged =
        pluginId != null &&
        pluginId!.isNotEmpty &&
        iconPath != null &&
        iconPath!.isNotEmpty;
    final hasRemote = iconUrl != null && iconUrl!.isNotEmpty;

    if (!hasBytes && !hasPackaged && !hasRemote) {
      return fallbackGlyph;
    }

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: fg.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(radius),
      ),
      clipBehavior: Clip.antiAlias,
      child: PluginImageWidget(
        bytes: hasBytes ? iconBytes : null,
        mime: hasBytes ? iconMime : null,
        src: hasBytes
            ? null
            : hasPackaged
            ? 'asset://$iconPath'
            : iconUrl,
        pluginId: hasPackaged ? pluginId : null,
        pluginGeneration: hasPackaged ? pluginGeneration : null,
        expectedBlake3: (!hasBytes && !hasPackaged) ? iconBlake3 : null,
        expectedSha256: (!hasBytes && !hasPackaged) ? iconSha256 : null,
        allowNetwork: !hasBytes && !hasPackaged && hasRemote,
        maxRemoteBytes: kMaxPluginIconBytes,
        width: size,
        height: size,
        fit: BoxFit.cover,
        fallback: Center(
          child: Icon(resolveGlyph(glyph), size: size * 0.5, color: fg),
        ),
      ),
    );
  }
}

/// Resolves a semantic [PluginUiTone] to a theme-aware foreground color.
Color resolvePluginUiTone(BuildContext context, PluginUiTone? tone) =>
    switch (tone) {
      PluginUiTone.primary => Theme.of(context).colorScheme.primary,
      PluginUiTone.success => PluginGlyphBadge.resolveTone(context, 'ok'),
      PluginUiTone.warning => PluginGlyphBadge.resolveTone(context, 'warn'),
      PluginUiTone.danger => PluginGlyphBadge.resolveTone(context, 'danger'),
      PluginUiTone.info => PluginGlyphBadge.resolveTone(context, 'info'),
      PluginUiTone.neutral || null => Theme.of(context).colorScheme.onSurface,
    };
