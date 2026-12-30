import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';

/// Animated selection checkbox shown on plugin cards in multi-select mode.
final class PluginSelectionCheck extends StatelessWidget {
  final bool selected;

  const PluginSelectionCheck({super.key, required this.selected});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedContainer(
      duration: Durations.short2,
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        color: selected ? scheme.primary : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: selected ? scheme.primary : scheme.outlineVariant,
          width: 2,
        ),
      ),
      child: selected
          ? Icon(Icons.check, size: 15, color: scheme.onPrimary)
          : null,
    );
  }
}

Widget _buildSelectableCardFrame(
  BuildContext context, {
  required bool selected,
  required Widget child,
}) {
  final scheme = Theme.of(context).colorScheme;
  return CardX(
    color: selected
        ? Color.alphaBlend(
            scheme.primaryContainer.withValues(alpha: 0.24),
            scheme.surfaceContainerLow,
          )
        : null,
    child: DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(13),
        border: selected
            ? Border.all(
                color: scheme.primary.withValues(alpha: 0.55),
                width: 1.2,
              )
            : null,
      ),
      child: child,
    ),
  );
}

/// Card representing an installed plugin in [PluginsPage], including toggle
/// switch, dev/verified badges, off-reason banner, pending permission strip,
/// and available catalog update strip.
final class PluginInstalledCard extends StatelessWidget {
  final ffi.PluginInfo plugin;
  final PluginCatalogEntry? catalogEntry;
  final bool selectMode;
  final bool selected;
  final bool busy;
  final bool opBusy;
  final bool toggling;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback onSecondaryTap;
  final VoidCallback onApprovePending;
  final VoidCallback onUpdate;

  const PluginInstalledCard({
    super.key,
    required this.plugin,
    this.catalogEntry,
    required this.selectMode,
    required this.selected,
    required this.busy,
    required this.opBusy,
    required this.toggling,
    required this.onToggleEnabled,
    required this.onTap,
    this.onLongPress,
    required this.onSecondaryTap,
    required this.onApprovePending,
    required this.onUpdate,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasPending = plugin.pendingPermissions.isNotEmpty;
    final entry = catalogEntry;
    final hasUpdate =
        !plugin.isDev &&
        (!hasPending || plugin.revoked != null) &&
        entry != null &&
        entry.updates(plugin.version);
    final warnColor = PluginGlyphBadge.resolveTone(context, 'warn');
    final okColor = PluginGlyphBadge.resolveTone(context, 'ok');
    final isSelected = selectMode && selected;

    return GestureDetector(
      onSecondaryTap: onSecondaryTap,
      child: _buildSelectableCardFrame(
        context,
        selected: isSelected,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Semantics(
              checked: selectMode ? isSelected : null,
              child: ListTile(
                leading: PluginGlyphBadge.fromInfo(plugin),
                title: Row(
                  spacing: 6,
                  children: [
                    Flexible(
                      child: Text(
                        plugin.title,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (plugin.signer != null)
                      Icon(Icons.verified, size: 14, color: okColor),
                    if (plugin.isDev)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primaryContainer,
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Text(
                          'DEV · gen ${plugin.generation}',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            color: scheme.onPrimaryContainer,
                          ),
                        ),
                      ),
                  ],
                ),
                subtitle: Text(
                  'v${plugin.version} · ${plugin.id}',
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: selectMode
                    ? PluginSelectionCheck(selected: isSelected)
                    : SwitchX(
                        value: plugin.enabled,
                        onChanged:
                            toggling || opBusy || plugin.revoked != null
                            ? null
                            : onToggleEnabled,
                      ),
                onTap: onTap,
                onLongPress: onLongPress,
              ),
            ),
            if (pluginOffReason(plugin) case final reason?)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                color: scheme.errorContainer,
                child: Row(
                  spacing: 8,
                  children: [
                    Icon(
                      Icons.power_off_outlined,
                      size: 16,
                      color: scheme.onErrorContainer,
                    ),
                    Expanded(
                      child: Text(
                        reason,
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (!selectMode && hasPending && plugin.revoked == null)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: warnColor.withValues(alpha: 0.14),
                ),
                child: Row(
                  spacing: 8,
                  children: [
                    Icon(
                      Icons.gpp_maybe_outlined,
                      size: 16,
                      color: warnColor,
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            l10n.pluginPermissionsPending,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: warnColor,
                            ),
                          ),
                          Text(
                            plugin.pendingPermissions.join(', '),
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              color: scheme.onSurfaceVariant,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    Btn.text(
                      text: l10n.pluginGrant,
                      textStyle: TextStyle(
                        color: warnColor,
                        fontWeight: FontWeight.w600,
                      ),
                      onTap: onApprovePending,
                    ),
                  ],
                ),
              )
            else if (!selectMode && hasUpdate)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(
                      width: Hairline.thickness,
                      color: Hairline.color(context),
                    ),
                  ),
                ),
                child: Row(
                  spacing: 8,
                  children: [
                    Icon(
                      Icons.system_update_alt,
                      size: 15,
                      color: scheme.primary,
                    ),
                    Expanded(
                      child: Text(
                        'v${entry.version}',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: scheme.primary,
                        ),
                      ),
                    ),
                    Btn.text(
                      text: libL10n.update,
                      textStyle: TextStyle(
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                      onTap: busy ? null : onUpdate,
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Card representing a catalog plugin entry in [PluginsPage].
final class PluginCatalogCard extends StatelessWidget {
  final PluginCatalogEntry entry;
  final ffi.PluginInfo? installed;
  final bool selectMode;
  final bool selected;
  final bool busy;
  final VoidCallback onInstall;
  final VoidCallback onToggleSelected;
  final VoidCallback onEnterSelectMode;

  const PluginCatalogCard({
    super.key,
    required this.entry,
    this.installed,
    required this.selectMode,
    required this.selected,
    required this.busy,
    required this.onInstall,
    required this.onToggleSelected,
    required this.onEnterSelectMode,
  });

  @override
  Widget build(BuildContext context) {
    final cur = installed;
    final hasUpdate =
        cur != null &&
        !cur.isDev &&
        (cur.pendingPermissions.isEmpty || cur.revoked != null) &&
        entry.updates(cur.version);
    final upToDate = cur != null && !hasUpdate;
    final actionable = !upToDate;
    final isSelected = selectMode && actionable && selected;
    final subtitle = entry.isOfficial
        ? 'v${entry.version} · ${entry.id}'
        : 'v${entry.version} · ${entry.id} · ${entry.sourceHost}';

    final card = _buildSelectableCardFrame(
      context,
      selected: isSelected,
      child: Semantics(
        checked: selectMode && actionable ? isSelected : null,
        child: ListTile(
          leading: PluginGlyphBadge.fromCatalog(entry),
          title: Row(
            spacing: 6,
            children: [
              Flexible(
                child: Text(
                  entry.title,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (entry.isOfficial && entry.hasTrustedFirstPartyClaim)
                Icon(
                  Icons.verified,
                  size: 14,
                  color: PluginGlyphBadge.resolveTone(context, 'ok'),
                ),
            ],
          ),
          subtitle: Text(
            subtitle,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: selectMode
              ? (actionable
                    ? PluginSelectionCheck(selected: isSelected)
                    : Text(
                        'v${cur.version}',
                        style: UIs.text12Grey,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ))
              : upToDate
              ? Text(
                  'v${cur.version}',
                  style: UIs.text12Grey,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                )
              : Btn.text(
                  text: hasUpdate ? libL10n.update : libL10n.install,
                  textStyle: const TextStyle(fontWeight: FontWeight.w600),
                  onTap: busy ? null : onInstall,
                ),
          onTap: selectMode && actionable ? onToggleSelected : null,
          onLongPress: !selectMode && actionable ? onEnterSelectMode : null,
        ),
      ),
    );

    final interactiveCard = GestureDetector(
      onSecondaryTap: actionable
          ? () => selectMode ? onToggleSelected() : onEnterSelectMode()
          : null,
      child: card,
    );
    return selectMode && !actionable
        ? Opacity(opacity: 0.5, child: interactiveCard)
        : interactiveCard;
  }
}
