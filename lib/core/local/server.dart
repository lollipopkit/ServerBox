import 'dart:io';

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/fl_tty.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:server_box/data/model/server/system.dart';

/// The device the app runs on, added as a server — see `Spi.local`.
abstract final class LocalServer {
  /// Whether this build can read this device's status and run its commands.
  ///
  /// Desktop only. Android's shell runs as the app inside its own sandbox,
  /// with a `/proc` the platform increasingly hides, and iOS starts no
  /// processes at all, so neither would be describing the machine.
  ///
  /// [ProcessExec.isSupported] as well: a build that cannot start a process
  /// cannot open a terminal either, and a server whose terminal button fails
  /// is not one to offer.
  static bool get isSupported =>
      (isLinux || isMacOS || isWindows) && ProcessExec.isSupported;

  @visibleForTesting
  static bool? hasPveOverride;

  @visibleForTesting
  static bool? supportsBmcOverride;

  /// Whether this device appears to be a Proxmox VE host.
  ///
  /// Proxmox VE only runs on Debian Linux. Checking the standard binary and
  /// pmxcfs mount point avoids spawning a subprocess on the UI path.
  static bool get hasPve {
    if (hasPveOverride case final override?) return override;
    if (!isLinux || !isSupported) return false;
    try {
      return File('/usr/bin/pveversion').existsSync() ||
          Directory('/etc/pve').existsSync();
    } catch (_) {
      return false;
    }
  }

  /// Whether this device could plausibly have an out-of-band Redfish BMC.
  ///
  /// Linux and Windows workstations/servers may expose a motherboard BMC;
  /// Apple Silicon/Intel Macs and unsupported mobile platforms do not.
  static bool get supportsBmc {
    if (supportsBmcOverride case final override?) return override;
    return isSupported && !isMacOS;
  }

  /// What the status script is generated for on this device.
  ///
  /// Known without running anything, which over SSH takes a round trip:
  /// `SystemDetector` reads `uname`, and this is the answer it would give.
  static SystemType get systemType {
    if (isWindows) return SystemType.windows;
    if (isMacOS) return SystemType.bsd;
    return SystemType.linux;
  }

  /// A fresh [ProcessExec] on the host, never inside a userland: the machine
  /// this server stands for is the host.
  static ProcessExec exec() => const ProcessExec();
}
