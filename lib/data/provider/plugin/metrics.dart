import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';
import 'package:server_box/core/plugin/plugin_metrics.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

export 'package:server_box/core/plugin/plugin_metrics.dart';

final _log = Logger('PluginMetrics');

final pluginMetricsBackendProvider = Provider<PluginMetricsBackend>(
  (ref) => const FfiPluginMetricsBackend(),
);

/// Tracks the latest monotonic metric revisions per target server ID so chart
/// and card widgets can subscribe narrowly to one server, namespace, or plugin.
final class PluginMetricsRevisionsNotifier
    extends Notifier<Map<String, TargetMetricsRevisions>> {
  @override
  Map<String, TargetMetricsRevisions> build() => const {};

  /// Records a `core.*` metric publish without waking `plugin.*`-only subscribers.
  ///
  /// If [revision] jumped by more than 1 past the last observed backend revision,
  /// a concurrent plugin publish or revocation may have occurred in Rust before
  /// [syncFromBackend] ran, so fold the authoritative per-plugin snapshot into
  /// a single atomic state write.
  void recordCoreRevision(String targetId, int revision) {
    if (targetId.isEmpty) return;
    final cur = state[targetId];
    final prevBackend = cur?.backend ?? 0;
    final nextBackend = math.max(prevBackend, revision);
    final nextCore = math.max(cur?.core ?? 0, revision);
    final gap = revision > prevBackend + 1;
    if (gap) {
      final snap = ref
          .read(pluginMetricsBackendProvider)
          .revisionsSnapshot(targetId);
      final merged = _mergeSnapshot(cur, snap);
      final next = (
        backend: math.max(merged?.backend ?? prevBackend, nextBackend),
        core: math.max(merged?.core ?? (cur?.core ?? 0), nextCore),
        plugin: merged?.plugin ?? (cur?.plugin ?? 0),
        pluginFloor: merged?.pluginFloor ?? (cur?.pluginFloor ?? 0),
        byPlugin: merged?.byPlugin ?? (cur?.byPlugin ?? const {}),
      );
      if (cur != null &&
          cur.backend == next.backend &&
          cur.core == next.core &&
          cur.plugin == next.plugin &&
          cur.pluginFloor == next.pluginFloor &&
          identical(cur.byPlugin, next.byPlugin)) {
        return;
      }
      state = {...state, targetId: next};
      return;
    }
    if (cur != null && cur.backend == nextBackend && cur.core == nextCore) {
      return;
    }
    state = {
      ...state,
      targetId: (
        backend: nextBackend,
        core: nextCore,
        plugin: cur?.plugin ?? 0,
        pluginFloor: cur?.pluginFloor ?? 0,
        byPlugin: cur?.byPlugin ?? const {},
      ),
    };
  }

  /// Explicitly records an unscoped plugin revision update, advancing both
  /// [plugin] and [pluginFloor] monotonically for [targetId].
  void setRevision(String targetId, int revision) {
    if (targetId.isEmpty) return;
    final cur = state[targetId];
    final prevBackend = cur?.backend ?? 0;
    final nextBackend = math.max(prevBackend, revision);
    final nextPlugin = math.max(cur?.plugin ?? 0, revision);
    final nextFloor = math.max(cur?.pluginFloor ?? 0, revision);
    if (cur != null &&
        cur.backend == nextBackend &&
        cur.plugin == nextPlugin &&
        cur.pluginFloor == nextFloor) {
      return;
    }
    state = {
      ...state,
      targetId: (
        backend: nextBackend,
        core: cur?.core ?? 0,
        plugin: nextPlugin,
        pluginFloor: nextFloor,
        byPlugin: cur?.byPlugin ?? const {},
      ),
    };
  }

  static TargetMetricsRevisions? _mergeSnapshot(
    TargetMetricsRevisions? cur,
    ({int revision, Map<String, int> byPlugin}) snap,
  ) {
    // Avoid inserting an all-zero placeholder for unknown/evicted targets.
    if (cur == null && snap.revision == 0 && snap.byPlugin.isEmpty) return null;
    final prevBackend = cur?.backend ?? 0;
    // Ignore backend regressions (e.g. uninitialized bridge or reset) so
    // monotonic counters stay consistent across all fields.
    if (cur != null && snap.revision < prevBackend) return null;
    final nextBackend = math.max(prevBackend, snap.revision);
    var nextPlugin = cur?.plugin ?? 0;
    Map<String, int> nextByPlugin = cur?.byPlugin ?? const {};
    var pluginChanged = false;
    if (snap.byPlugin.isNotEmpty) {
      Map<String, int>? copied;
      for (final entry in snap.byPlugin.entries) {
        final prev = nextByPlugin[entry.key] ?? 0;
        if (entry.value > prev) {
          copied ??= Map<String, int>.from(nextByPlugin);
          copied[entry.key] = entry.value;
          pluginChanged = true;
        }
        if (entry.value > nextPlugin) nextPlugin = entry.value;
      }
      if (copied != null) nextByPlugin = copied;
    }
    if (cur != null &&
        cur.backend == nextBackend &&
        cur.plugin == nextPlugin &&
        !pluginChanged) {
      return null;
    }
    return (
      backend: nextBackend,
      core: cur?.core ?? 0,
      plugin: nextPlugin,
      pluginFloor: cur?.pluginFloor ?? 0,
      byPlugin: nextByPlugin,
    );
  }

  /// Syncs authoritative target and per-plugin metric revisions from Rust so
  /// unrelated plugin cards stay asleep even during concurrent publishes.
  void syncFromBackend(String targetId) {
    if (targetId.isEmpty) return;
    final snap = ref
        .read(pluginMetricsBackendProvider)
        .revisionsSnapshot(targetId);
    final merged = _mergeSnapshot(state[targetId], snap);
    if (merged == null) return;
    state = {...state, targetId: merged};
  }

  /// Re-reads authoritative revisions for every tracked target so plugin
  /// disable, removal, or permission revocation propagates without waking
  /// unaffected plugin cards.
  void syncAllFromBackend() {
    if (state.isEmpty) return;
    final backend = ref.read(pluginMetricsBackendProvider);
    Map<String, TargetMetricsRevisions>? updated;
    for (final entry in state.entries) {
      final merged = _mergeSnapshot(
        entry.value,
        backend.revisionsSnapshot(entry.key),
      );
      if (merged != null) {
        updated ??= Map<String, TargetMetricsRevisions>.from(state);
        updated[entry.key] = merged;
      }
    }
    if (updated != null) {
      state = updated;
    }
  }

  void removeTarget(String targetId) {
    if (targetId.isEmpty) return;
    ref.read(pluginMetricsBackendProvider).removeTarget(targetId);
    if (!state.containsKey(targetId)) return;
    final next = Map<String, TargetMetricsRevisions>.from(state)
      ..remove(targetId);
    state = next;
  }
}

final pluginMetricsRevisionsProvider =
    NotifierProvider<
      PluginMetricsRevisionsNotifier,
      Map<String, TargetMetricsRevisions>
    >(PluginMetricsRevisionsNotifier.new);

/// Monotonic revision counter for all metrics (`core.*` + `plugin.*`) of
/// [targetId] in the shared Rust `MetricStore`.
final pluginMetricsRevisionProvider = Provider.family<int, String>(
  (ref, targetId) => ref.watch(
    pluginMetricsRevisionsProvider.select((m) => m[targetId]?.backend ?? 0),
  ),
);

/// Monotonic revision counter bumped only when plugin-published metrics
/// (`plugin.*` / probes) change for [targetId], ignoring frequent `core.*` ticks.
final pluginOnlyMetricsRevisionProvider = Provider.family<int, String>(
  (ref, targetId) => ref.watch(
    pluginMetricsRevisionsProvider.select((m) => m[targetId]?.plugin ?? 0),
  ),
);

/// Monotonic revision counter scoped to one `(targetId, pluginId)` pair so
/// probes/actions for one plugin do not wake unrelated plugin cards on the same host.
final pluginCardMetricsRevisionProvider =
    Provider.family<int, ({String targetId, String pluginId})>(
      (ref, arg) => ref.watch(
        pluginMetricsRevisionsProvider.select((m) {
          final cur = m[arg.targetId];
          if (cur == null) return 0;
          return math.max(cur.byPlugin[arg.pluginId] ?? 0, cur.pluginFloor);
        }),
      ),
    );

/// Publishes `core.host.online = "offline"` for [serverId] without recording
/// stale numeric samples.
void publishCoreServerOffline(Ref ref, String serverId) {
  if (serverId.isEmpty) return;
  final samples = [
    ffi.PluginMetricSample(
      key: 'core.host.online',
      labels: const [],
      value: const ffi.PluginMetricValue.state(value: 'offline'),
      tsMs: BigInt.from(DateTime.now().millisecondsSinceEpoch),
    ),
  ];
  try {
    final rev = ref
        .read(pluginMetricsBackendProvider)
        .publishCore(serverId, samples);
    if (rev > 0) {
      ref
          .read(pluginMetricsRevisionsProvider.notifier)
          .recordCoreRevision(serverId, rev);
    }
  } catch (e, s) {
    _log.warning('Failed to publish offline metric for $serverId: $e', e, s);
  }
}

/// Bridges a [ServerStatus] reading into the shared Rust `MetricStore` and
/// bumps [pluginMetricsRevisionProvider] for [serverId].
///
/// Errored readings publish only `core.host.online = "offline"` so subscribers
/// observe the offline transition without recording stale numeric samples.
void publishCoreServerMetrics(
  Ref ref,
  String serverId,
  ServerStatus status, {
  String? serverName,
  bool isLocal = false,
}) {
  if (serverId.isEmpty) return;
  if (status.err != null) {
    publishCoreServerOffline(ref, serverId);
    return;
  }
  final samples = buildCoreServerMetricSamples(
    status,
    serverName: serverName,
    isLocal: isLocal,
  );
  if (samples.isEmpty) return;
  try {
    final rev = ref
        .read(pluginMetricsBackendProvider)
        .publishCore(serverId, samples);
    if (rev > 0) {
      ref
          .read(pluginMetricsRevisionsProvider.notifier)
          .recordCoreRevision(serverId, rev);
    }
  } catch (e, s) {
    _log.warning('Failed to publish core metrics for $serverId: $e', e, s);
  }
}

/// Value-equal projection of `plugin.serverbox.storage.smart_*` for [serverId].
///
/// Watching this provider only notifies dependents when the SMART summary
/// itself changes, avoiding detail-page rebuilds on unrelated metric ticks.
final pluginStorageSmartSummaryProvider =
    Provider.family<PluginStorageSmartSummary?, String>((ref, serverId) {
      if (serverId.isEmpty) return null;
      ref.watch(pluginOnlyMetricsRevisionProvider(serverId));
      final samples = ref
          .read(pluginMetricsBackendProvider)
          .queryLatest(serverId, 'plugin.serverbox.storage.smart_');
      return PluginStorageSmartSummary.fromSamples(samples);
    });

/// Reads the latest `plugin.serverbox.storage.smart_*` summary for [serverId].
PluginStorageSmartSummary? readStorageSmartSummary(
  WidgetRef ref,
  String serverId,
) => ref.watch(pluginStorageSmartSummaryProvider(serverId));

/// Value-equal projection of `plugin.serverbox.process.*` for [serverId].
final pluginProcessSummaryProvider =
    Provider.family<PluginProcessSummary?, String>((ref, serverId) {
      if (serverId.isEmpty) return null;
      ref.watch(pluginOnlyMetricsRevisionProvider(serverId));
      final samples = ref
          .read(pluginMetricsBackendProvider)
          .queryLatest(serverId, 'plugin.serverbox.process.');
      return PluginProcessSummary.fromSamples(samples);
    });

/// Reads the latest `plugin.serverbox.process.*` summary for [serverId].
PluginProcessSummary? readProcessSummary(WidgetRef ref, String serverId) =>
    ref.watch(pluginProcessSummaryProvider(serverId));
