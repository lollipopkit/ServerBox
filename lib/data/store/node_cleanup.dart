import 'dart:async';

import 'package:fl_lib/fl_lib.dart' show SqliteDb;
import 'package:server_box/core/monitor/monitor_login_devices.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/data/store/locator.dart';
import 'package:server_box/data/store/setting.dart';

/// Whether [nodeId] is currently a live (non-held, non-held-owner) row in `node`.
///
/// Checked inside post-commit cleanup callbacks and queued host-key writes so
/// a node that was promoted or restored later in the same transaction never
/// loses its SSH host keys or Monitor device registration.
bool isNodeLive(String nodeId) {
  if (!SqliteDb.isOpen) return false;
  return SqliteDb.instance
      .select(
        'SELECT 1 FROM node n '
        'LEFT JOIN server s ON s.id = n.owner_server_id '
        'WHERE n.id = ? AND n.held = 0 '
        '  AND (s.id IS NULL OR s.held = 0) '
        'LIMIT 1;',
        [nodeId],
      )
      .isNotEmpty;
}

/// Queues SSH host-key fingerprint removal for [nodeId] only if it is no
/// longer live when the queued write executes.
void forgetHostKeysIfGone(String nodeId, {bool stamp = true}) {
  if (!getIt.isRegistered<SettingStore>()) return;
  unawaited(
    forgetHostKeyFingerprints(
      nodeId,
      stamp: stamp,
      onlyIf: () => !isNodeLive(nodeId),
    ),
  );
}

/// Drops stored Monitor login devices for [nodeId] if it is no longer live.
void dropMonitorDevicesIfGone(String nodeId, {String? oldEndpoint}) {
  if (isNodeLive(nodeId)) return;
  unawaited(
    MonitorLoginDevices.dropForNode(nodeId, oldEndpoint: oldEndpoint),
  );
}
