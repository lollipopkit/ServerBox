import 'package:server_box/core/extension/context/locale.dart';

/// That [plugin] does not let something be done, and why: [reason] in its own
/// words, empty when it gave none and null when it did not answer.
String objectionText(String plugin, String? reason) => switch (reason) {
  null => l10n.pluginGuardSilent(plugin),
  '' => l10n.pluginGuardRefused(plugin),
  final reason => l10n.pluginGuardRefusedWhy(plugin, reason),
};
