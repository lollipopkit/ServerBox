import 'dart:convert';
import 'dart:io';

import 'package:intl/intl.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/scripts/cmd_types.dart';
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/model/server/status/disk.dart';
import 'package:server_box/data/model/server/system.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/src/rust/frb_generated.dart' show RustLib;

const _kMaxLabelBytes = 64;
const _kMaxTextBytes = 256;
const _kMaxPerCategory = 32;
final _kMaxU64 = (BigInt.one << 64) - BigInt.one;

/// Abstraction over the synchronous Rust `MetricStore` FFI bridge so unit
/// tests can inject an in-memory implementation without loading native libs.
abstract interface class PluginMetricsBackend {
  int publishCore(String targetId, List<ffi.PluginMetricSample> samples);

  List<ffi.PluginMetricSample> queryLatest(String targetId, String prefix);

  List<ffi.PluginSeriesPoint> querySeries(
    String targetId,
    String key, {
    List<(String, String)> labels = const [],
    int windowSecs = 0,
  });

  /// Authoritative `(bucketRevision, {pluginId: pluginRevision})` snapshot
  /// excluding the host-owned `"core"` namespace.
  ({int revision, Map<String, int> byPlugin}) revisionsSnapshot(
    String targetId,
  );

  void removeTarget(String targetId);
}

/// Default [PluginMetricsBackend] backed by the synchronous Rust FFI bridge.
final class FfiPluginMetricsBackend implements PluginMetricsBackend {
  const FfiPluginMetricsBackend();

  @override
  int publishCore(String targetId, List<ffi.PluginMetricSample> samples) {
    if (!RustLib.instance.initialized) return 0;
    return ffi
        .pluginMetricsPublishCore(targetId: targetId, samples: samples)
        .toInt();
  }

  @override
  List<ffi.PluginMetricSample> queryLatest(String targetId, String prefix) {
    if (!RustLib.instance.initialized) return const [];
    return ffi.pluginMetricsQueryLatest(targetId: targetId, prefix: prefix);
  }

  @override
  List<ffi.PluginSeriesPoint> querySeries(
    String targetId,
    String key, {
    List<(String, String)> labels = const [],
    int windowSecs = 0,
  }) {
    if (!RustLib.instance.initialized) return const [];
    return ffi.pluginMetricsQuerySeries(
      targetId: targetId,
      key: key,
      labels: labels,
      windowSecs: windowSecs,
    );
  }

  @override
  ({int revision, Map<String, int> byPlugin}) revisionsSnapshot(
    String targetId,
  ) {
    if (!RustLib.instance.initialized) {
      return (revision: 0, byPlugin: const {});
    }
    final snap = ffi.pluginMetricsRevisions(targetId: targetId);
    return (
      revision: snap.revision.toInt(),
      byPlugin: {
        for (final entry in snap.byPlugin) entry.$1: entry.$2.toInt(),
      },
    );
  }

  @override
  void removeTarget(String targetId) {
    if (!RustLib.instance.initialized) return;
    ffi.pluginMetricsRemoveTarget(targetId: targetId);
  }
}

/// Per-target metric revision counters separating frequent `core.*` host ticks
/// from `plugin.*` probe/action publishes and individual plugins so unrelated
/// plugin updates do not wake every plugin card on the same host.
typedef TargetMetricsRevisions = ({
  int backend,
  int core,
  int plugin,
  int pluginFloor,
  Map<String, int> byPlugin,
});

String _truncateLabel(String value) {
  final encoded = utf8.encode(value);
  if (encoded.length <= _kMaxLabelBytes) return value;
  // Deterministic 32-bit FNV-1a suffix (`~xxxxxxxx`, 9 bytes) matching Monitor
  // so distinct long paths sharing a 64-byte prefix remain distinguishable.
  var hash = 0x811c9dc5;
  for (final b in encoded) {
    hash ^= b;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  final suffix = '~${hash.toRadixString(16).padLeft(8, '0')}';
  var end = _kMaxLabelBytes - suffix.length;
  while (end > 0 && (encoded[end] & 0xC0) == 0x80) {
    end--;
  }
  return '${utf8.decode(encoded.sublist(0, end), allowMalformed: false)}$suffix';
}

Iterable<Disk> _flattenDisks(List<Disk> disks) sync* {
  for (final disk in disks) {
    yield disk;
    if (disk.children.isNotEmpty) {
      yield* _flattenDisks(disk.children);
    }
  }
}

String _truncateUtf8Bytes(String value, int maxBytes) {
  final encoded = utf8.encode(value);
  if (encoded.length <= maxBytes) return value;
  var end = maxBytes;
  while (end > 0 && (encoded[end] & 0xC0) == 0x80) {
    end--;
  }
  return utf8.decode(encoded.sublist(0, end), allowMalformed: false);
}

/// Resolves a canonical OS identifier (`linux`, `macos`, `freebsd`, `windows`,
/// or `bsd`) matching Monitor's `std::env::consts::OS` and `TargetOs::from_str_lossy`.
/// [resolveCanonicalServerOs] once a status has actually reported the OS
/// (or for the local device); null while unknown so plugin OS filters stay
/// permissive instead of matching the default [SystemType].
String? knownServerOs(ServerStatus status, {bool isLocal = false}) {
  if (!isLocal &&
      status.system != SystemType.windows &&
      status.more.isEmpty &&
      status.kernel == null) {
    return null;
  }
  return resolveCanonicalServerOs(status, isLocal: isLocal);
}

String resolveCanonicalServerOs(ServerStatus status, {bool isLocal = false}) {
  if (isLocal) {
    return switch (Platform.operatingSystem) {
      'macos' => 'macos',
      'linux' => 'linux',
      'windows' => 'windows',
      'freebsd' => 'freebsd',
      final other => other,
    };
  }
  return switch (status.system) {
    SystemType.linux => 'linux',
    SystemType.windows => 'windows',
    SystemType.bsd => () {
      final sys = (status.more[StatusCmdType.sys] ?? '').toLowerCase();
      final kernel = (status.kernel ?? '').toLowerCase();
      if (sys.contains('darwin') ||
          sys.contains('macos') ||
          sys.contains('mac os') ||
          kernel.contains('darwin')) {
        return 'macos';
      }
      if (sys.contains('freebsd') || kernel.contains('freebsd')) {
        return 'freebsd';
      }
      return 'bsd';
    }(),
  };
}

/// Converts a [ServerStatus] snapshot into normalized `core.*` metric samples
/// matching ServerBox Monitor's schema and units.
List<ffi.PluginMetricSample> buildCoreServerMetricSamples(
  ServerStatus status, {
  int? tsMs,
  String? serverName,
  bool isLocal = false,
}) {
  final timestamp = BigInt.from(
    tsMs ?? DateTime.now().millisecondsSinceEpoch,
  );
  final samples = <ffi.PluginMetricSample>[];

  void addText(String key, String value) {
    if (value.isEmpty) return;
    final bounded = _truncateUtf8Bytes(value, _kMaxTextBytes);
    if (bounded.isEmpty) return;
    samples.add(
      ffi.PluginMetricSample(
        key: key,
        labels: const [],
        value: ffi.PluginMetricValue.text(value: bounded),
        tsMs: timestamp,
      ),
    );
  }

  void addState(String key, String value) {
    if (value.isEmpty) return;
    samples.add(
      ffi.PluginMetricSample(
        key: key,
        labels: const [],
        value: ffi.PluginMetricValue.state(value: value),
        tsMs: timestamp,
      ),
    );
  }

  if (serverName != null && serverName.isNotEmpty) {
    addText('core.host.name', serverName);
  }
  addText('core.host.os', resolveCanonicalServerOs(status, isLocal: isLocal));
  if (status.more[StatusCmdType.sys] case final sys? when sys.isNotEmpty) {
    addText('core.host.sys', sys);
  }
  if (status.kernel case final k? when k.isNotEmpty) {
    addText('core.host.kernel', k);
  }
  if (status.more[StatusCmdType.uptime] case final up? when up.isNotEmpty) {
    addText('core.host.uptime', up);
  }
  addState('core.host.online', status.err == null ? 'online' : 'offline');

  void addGauge(
    String key,
    double value, {
    List<(String, String)> labels = const [],
    String? unit,
  }) {
    if (!value.isFinite) return;
    samples.add(
      ffi.PluginMetricSample(
        key: key,
        labels: labels,
        value: ffi.PluginMetricValue.gauge(value: value),
        tsMs: timestamp,
        unit: unit,
      ),
    );
  }

  void addRatio(
    String key,
    double ratio, {
    List<(String, String)> labels = const [],
  }) {
    if (!ratio.isFinite) return;
    samples.add(
      ffi.PluginMetricSample(
        key: key,
        labels: labels,
        value: ffi.PluginMetricValue.ratio(value: ratio.clamp(0.0, 1.0)),
        tsMs: timestamp,
      ),
    );
  }

  void addCounter(
    String key,
    BigInt value, {
    List<(String, String)> labels = const [],
    String? unit,
  }) {
    if (value < BigInt.zero || value > _kMaxU64) return;
    samples.add(
      ffi.PluginMetricSample(
        key: key,
        labels: labels,
        value: ffi.PluginMetricValue.counter(value: value),
        tsMs: timestamp,
        unit: unit,
      ),
    );
  }

  final cpuPct = status.cpu.usedPercent();
  if (cpuPct != null) {
    addGauge('core.cpu.total', cpuPct, unit: '%');
  }
  if (status.cpuFreqMhz case final freq?) {
    addGauge('core.cpu.freq_mhz', freq, unit: 'MHz');
  }
  if (status.loadAvg case final load? when load.length >= 3) {
    addGauge('core.load.1m', load[0]);
    addGauge('core.load.5m', load[1]);
    addGauge('core.load.15m', load[2]);
  }

  if (status.mem.total > 0) {
    final memUsedKib = status.mem.used.clamp(0, status.mem.total);
    addGauge('core.mem.used_bytes', memUsedKib * 1024.0, unit: 'B');
    addGauge('core.mem.total_bytes', status.mem.total * 1024.0, unit: 'B');
    if (status.mem.usedPercent case final ratio?) {
      addRatio('core.mem.usage', ratio);
    }
  }

  if (status.swap.total > 0) {
    final swapUsedKib = (status.swap.total - status.swap.free).clamp(
      0,
      status.swap.total,
    );
    addGauge('core.swap.used_bytes', swapUsedKib * 1024.0, unit: 'B');
    addGauge('core.swap.total_bytes', status.swap.total * 1024.0, unit: 'B');
    addRatio('core.swap.usage', status.swap.usedPercent);
  }

  if (status.diskUsage case final usage? when usage.size > BigInt.zero) {
    addGauge(
      'core.disk.used_bytes',
      usage.used.toDouble() * 1024.0,
      unit: 'B',
    );
    addGauge(
      'core.disk.total_bytes',
      usage.size.toDouble() * 1024.0,
      unit: 'B',
    );
    addRatio('core.disk.usage', usage.usedPercent / 100.0);
  }

  if (status.netSpeed.sizeInBytesOf() case final rxBytes?) {
    addCounter('core.net.rx_bytes', rxBytes, unit: 'B');
  }
  if (status.netSpeed.sizeOutBytesOf() case final txBytes?) {
    addCounter('core.net.tx_bytes', txBytes, unit: 'B');
  }
  if (status.netSpeed.speedInBytesOf() case final rxBps?) {
    addGauge('core.net.rx_bps', rxBps, unit: 'B/s');
  }
  if (status.netSpeed.speedOutBytesOf() case final txBps?) {
    addGauge('core.net.tx_bps', txBps, unit: 'B/s');
  }

  if (status.temps.first case final temp?) {
    addGauge('core.temp.cpu', temp, unit: 'C');
  }

  final seenMounts = <String>{};
  for (final disk in _flattenDisks(status.disk)) {
    if (seenMounts.length >= _kMaxPerCategory) break;
    if (disk.mount.isEmpty) continue;
    final mount = _truncateLabel(disk.mount);
    if (!seenMounts.add(mount)) continue;
    final labels = [('mount', mount)];
    addRatio('core.disk.usage', disk.usedPercent / 100.0, labels: labels);
    addGauge(
      'core.disk.used_bytes',
      disk.used.toDouble() * 1024.0,
      labels: labels,
      unit: 'B',
    );
  }

  final seenIo = <String>{};
  for (final dev in status.diskIO.devices) {
    if (seenIo.length >= _kMaxPerCategory) break;
    if (dev.isEmpty) continue;
    final (read, write) = status.diskIO.speedBytes(dev);
    if (read == null && write == null) continue;
    final devLabel = _truncateLabel(dev);
    if (!seenIo.add(devLabel)) continue;
    final labels = [('dev', devLabel)];
    if (read != null) {
      addGauge('core.disk.read_bps', read, labels: labels, unit: 'B/s');
    }
    if (write != null) {
      addGauge('core.disk.write_bps', write, labels: labels, unit: 'B/s');
    }
  }

  return samples;
}

/// Compact SMART health summary published by storage plugins into [MetricStore].
final class PluginStorageSmartSummary {
  final int healthy;
  final int warning;
  final int failed;
  final double? maxTempC;

  const PluginStorageSmartSummary({
    required this.healthy,
    required this.warning,
    required this.failed,
    this.maxTempC,
  });

  static PluginStorageSmartSummary? fromSamples(
    List<ffi.PluginMetricSample> samples,
  ) {
    if (samples.isEmpty) return null;
    var healthy = 0;
    var warning = 0;
    var failed = 0;
    BigInt batchTs = BigInt.zero;
    double? maxTempC;
    BigInt maxTempTs = BigInt.zero;
    for (final s in samples) {
      final val = s.value.whenOrNull(gauge: (v) => v);
      if (val == null || !val.isFinite) continue;
      switch (s.key) {
        case 'plugin.serverbox.storage.smart_healthy':
          healthy = val.max0Round();
          if (s.tsMs > batchTs) batchTs = s.tsMs;
        case 'plugin.serverbox.storage.smart_warning':
          warning = val.max0Round();
          if (s.tsMs > batchTs) batchTs = s.tsMs;
        case 'plugin.serverbox.storage.smart_failed':
          failed = val.max0Round();
          if (s.tsMs > batchTs) batchTs = s.tsMs;
        case 'plugin.serverbox.storage.smart_max_temp':
          maxTempC = val;
          maxTempTs = s.tsMs;
      }
    }
    if (healthy + warning + failed == 0) return null;
    final freshTemp =
        maxTempC != null && maxTempTs >= batchTs ? maxTempC : null;
    return PluginStorageSmartSummary(
      healthy: healthy,
      warning: warning,
      failed: failed,
      maxTempC: freshTemp,
    );
  }

  int get total => healthy + warning + failed;

  bool get hasIssues => failed > 0 || warning > 0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PluginStorageSmartSummary &&
          healthy == other.healthy &&
          warning == other.warning &&
          failed == other.failed &&
          maxTempC == other.maxTempC;

  @override
  int get hashCode => Object.hash(healthy, warning, failed, maxTempC);

  String badgeText([AppLocalizations? strings]) {
    final s = strings ?? l10n;
    final status = failed > 0
        ? s.pluginSmartFailCount(failed)
        : warning > 0
        ? s.pluginSmartWarnCount(warning)
        : s.pluginSmartOk;
    final temp = maxTempC;
    if (temp != null && temp.isFinite && temp > 0) {
      return '$status · ${temp.round()}°C';
    }
    return status;
  }
}

/// Compact process/load summary published into [MetricStore].
final class PluginProcessSummary {
  final int totalTasks;
  final int? runningTasks;
  final double? load1m;

  const PluginProcessSummary({
    required this.totalTasks,
    this.runningTasks,
    this.load1m,
  });

  static PluginProcessSummary? fromSamples(
    List<ffi.PluginMetricSample> samples,
  ) {
    if (samples.isEmpty) return null;
    int? total;
    int? running;
    double? load1m;
    for (final s in samples) {
      final val = s.value.whenOrNull(gauge: (v) => v);
      if (val == null || !val.isFinite) continue;
      switch (s.key) {
        case 'plugin.serverbox.process.tasks_total':
          total = val.max0Round();
        case 'plugin.serverbox.process.tasks_running':
          running = val.max0Round();
        case 'plugin.serverbox.process.load_1m':
          load1m = val;
      }
    }
    if (total == null || total <= 0) return null;
    return PluginProcessSummary(
      totalTasks: total,
      runningTasks: running,
      load1m: load1m,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PluginProcessSummary &&
          totalTasks == other.totalTasks &&
          runningTasks == other.runningTasks &&
          load1m == other.load1m;

  @override
  int get hashCode => Object.hash(totalTasks, runningTasks, load1m);

  String badgeText([AppLocalizations? strings]) {
    final s = strings ?? l10n;
    final countLabel = s.processCount(totalTasks);
    final load = load1m;
    if (load != null && load.isFinite) {
      final fmt = NumberFormat.decimalPatternDigits(
        locale: s.localeName,
        decimalDigits: 2,
      ).format(load);
      return '$countLabel · ${s.pluginLoadFmt(fmt)}';
    }
    return countLabel;
  }
}

extension on double {
  int max0Round() => this <= 0 ? 0 : round();
}
