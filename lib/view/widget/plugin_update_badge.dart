import 'package:fl_lib/fl_lib.dart' show libL10n;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/provider/plugin/catalog.dart';

/// Compact update-count pill shown beside plugin settings entries when newer
/// catalog versions are available.
class PluginUpdateBadge extends ConsumerWidget {
  final bool dotOnly;

  const PluginUpdateBadge({super.key, this.dotOnly = false});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final count = ref.watch(
      pluginCatalogProvider.select((s) => s.updateCount),
    );
    if (count <= 0) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final label = '${libL10n.update}: $count';
    if (dotOnly) {
      return Semantics(
        label: label,
        child: Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(
            color: scheme.primary,
            shape: BoxShape.circle,
          ),
        ),
      );
    }
    return Semantics(
      label: label,
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: scheme.primary,
          shape: const StadiumBorder(),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Text(
                count > 99 ? '99+' : '$count',
                style: TextStyle(
                  fontSize: 10,
                  height: 1.1,
                  fontWeight: FontWeight.w600,
                  color: scheme.onPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
