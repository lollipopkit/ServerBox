import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/provider/server/metric.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/server/detail/metric_model.dart';

/// Whether the detail telemetry area draws one large focused chart or a 2×2
/// multi-chart comparison matrix.
enum DetailChartMode { focus, matrix }

/// Per-server focused metric on [ServerDetailPage], seeded from
/// [ServerPromoted] so card and detail stay aligned.
final detailFocusProvider = NotifierProvider.autoDispose
    .family<DetailFocusNotifier, ServerMetricKind, String>(
      DetailFocusNotifier.new,
    );

final class DetailFocusNotifier extends Notifier<ServerMetricKind> {
  DetailFocusNotifier(this.serverId);

  final String serverId;

  @override
  ServerMetricKind build() {
    final listenable = Stores.setting.serverCardMetric.listenable();
    void onExternalChange() {
      final next = ServerPromoted.of(serverId) ?? ServerMetricKind.cpu;
      if (state != next) state = next;
    }

    listenable.addListener(onExternalChange);
    ref.onDispose(() => listenable.removeListener(onExternalChange));
    return ServerPromoted.of(serverId) ?? ServerMetricKind.cpu;
  }

  void select(ServerMetricKind kind) {
    ServerPromoted.put(serverId, kind);
    state = kind;
  }
}

/// Per-server chart mode (`Focus` vs `2×2` matrix).
final detailChartModeProvider = NotifierProvider.autoDispose
    .family<DetailChartModeNotifier, DetailChartMode, String>(
      DetailChartModeNotifier.new,
    );

final class DetailChartModeNotifier extends Notifier<DetailChartMode> {
  DetailChartModeNotifier(this.serverId);

  final String serverId;

  @override
  DetailChartMode build() => DetailChartMode.focus;

  void setMode(DetailChartMode mode) => state = mode;
}

/// Per-server active history range (`Live`, `1h`, `24h`, `7d`, ...), or `null`
/// when a custom date/time range is active, so the wide top bar and
/// [ServerDetailPage] stay synchronized.
final detailRangeProvider = NotifierProvider.autoDispose
    .family<DetailRangeNotifier, HistoryRange?, String>(
      DetailRangeNotifier.new,
    );

final class DetailRangeNotifier extends Notifier<HistoryRange?> {
  DetailRangeNotifier(this.serverId);

  final String serverId;

  @override
  HistoryRange? build() => HistoryRange.live;

  /// Picking the window already on still notifies: it is how a failed request
  /// is asked again.
  @override
  bool updateShouldNotify(HistoryRange? previous, HistoryRange? next) => true;

  void select(HistoryRange? range) => state = range;
}

/// Request counter incremented by the wide top bar's custom-range calendar
/// button so [ServerDetailPage] opens its range picker sheet.
final detailRangePickerRequestProvider = NotifierProvider.autoDispose
    .family<DetailRangePickerRequestNotifier, int, String>(
      DetailRangePickerRequestNotifier.new,
    );

final class DetailRangePickerRequestNotifier extends Notifier<int> {
  DetailRangePickerRequestNotifier(this.serverId);

  final String serverId;

  @override
  int build() => 0;

  void request() => state = state + 1;
}

/// Whether a window this wide has room in the split pane's top bar for the
/// `Focus | 2×2` and range pills; asked by the tab once for both the bar and
/// [ServerDetailPage.barHostsControls].
bool serverDetailTopBarHasControls(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  final scale = (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
    1.0,
    1.5,
  );
  return width >= 920.0 * scale;
}
