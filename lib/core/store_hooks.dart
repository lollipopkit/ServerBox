import 'package:server_box/core/monitor/monitor_login_devices.dart';
import 'package:server_box/core/route/dial_trace.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/core/ssh/identities.dart';
import 'package:server_box/core/ssh/key_passphrase.dart';
import 'package:server_box/core/ssh/key_unlock.dart';
import 'package:server_box/data/res/terminal.dart';
import 'package:server_box/data/store/store_hooks.dart';

/// Wires runtime post-commit cleanup, cache invalidation, and terminal font
/// reload callbacks into [StoreHooks] so `lib/data/store/` never imports
/// runtime `lib/core/` subsystems or `lib/data/res/terminal.dart`.
void installStoreHooks() {
  StoreHooks.forgetHostKeyFingerprints = forgetHostKeyFingerprints;
  StoreHooks.rehomeHostKeys = rehomeHostKeys;
  StoreHooks.dropMonitorDevicesForNode = MonitorLoginDevices.dropForNode;
  StoreHooks.removeDialTraceServer = DialTraceBuffer.shared.removeServer;
  StoreHooks.onKeysInvalidated = ({keysBefore, keysAfter}) {
    PrivateKeyUnlock.forgetAll();
    forgetParsedIdentities();
    if (keysBefore != null && keysAfter != null) {
      KeyPassphrases.forgetGone(keysBefore, keysAfter);
    }
  };
  StoreHooks.loadTerminalFont = TerminalFont.load;
}
