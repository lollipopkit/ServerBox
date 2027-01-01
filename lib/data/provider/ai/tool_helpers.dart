import 'package:fl_lib/fl_lib.dart' show LocalVault;
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/local/device.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/app_container.dart';
import 'package:server_box/data/provider/server/all.dart';

final _controlAndBidiChars = RegExp(
  r'[\u0000-\u001F\u007F-\u009F\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]+',
);
final _whitespace = RegExp(r'\s+');

/// Strips C0/C1 control characters and Unicode BiDi overrides from
/// model-supplied or stored labels before displaying them in approval cards.
String sanitizeDisplayLabel(String raw) => raw
    .replaceAll(_controlAndBidiChars, ' ')
    .replaceAll(_whitespace, ' ')
    .trim();

/// Human-readable server name for [id], disambiguated with its id when
/// multiple configured servers share the same display name.
String serverDisplayName(String id) {
  if (id == LocalDevice.id) return l10n.agentThisDevice;
  final servers = AppContainer.maybeContainer?.read(serversProvider).servers;
  final label = sanitizeDisplayLabel(_serverName(servers, id));
  return label.isNotEmpty ? label : sanitizeDisplayLabel(id);
}

/// With its id where another has the same name, or there is none with it.
String _serverName(Map<String, Spi>? servers, String id) {
  final name = servers?[id]?.name;
  if (name == null) return id;
  final shared = servers!.values.where((spi) => spi.name == name).length > 1;
  return shared ? '$name ($id)' : name;
}

/// Throws [LlmException] when the app vault is locked so Agent tools cannot
/// read or mutate protected state while locked.
void requireUnlockedVault() {
  if (LocalVault.isLocked) {
    throw const LlmException('ServerBox is locked.');
  }
}

/// Ends the call when the user stops the reply, not when [run] does: a
/// command the server will not let go of would otherwise hold the reply
/// until it finishes on its own or times out. [run] winds down behind it,
/// stopped by [cancel] itself — handed to it rather than pulled through
/// state shared with the next call, which may have started by then.
Future<T> cancellable<T>(
  LlmCancelToken cancel,
  Future<T> Function() run,
) async {
  if (cancel.isCancelled) throw const LlmException('Cancelled');
  final task = run();
  return Future.any([
    task,
    cancel.whenCancelled.then<T>(
      (_) => throw const LlmException('Cancelled'),
    ),
  ]);
}
