import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/generated/l10n/lib_l10n.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart'
    show LlmL10nX, LlmLocalizations;
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/generated/l10n/l10n.dart';

/// fl_lib's strings, the app's, and material_ui's.
const appLocalizationsDelegates = <LocalizationsDelegate<Object?>>[
  LibLocalizations.delegate,
  // The Agent's chats, tools and provider settings — see fl_pi_llm_ui.
  LlmLocalizations.delegate,
  AppLocalizations.delegate,
  ...GlobalMaterialLocalizations.delegates,
];

/// Syncs global `libL10n`, optional `fl_pi_llm_ui` strings, and `l10n` from
/// [context], returning the resolved [AppLocalizations] if available.
AppLocalizations? syncAppL10n(
  BuildContext context, {
  bool includeLlm = true,
}) {
  context.setLibL10n();
  if (includeLlm) context.setLlmL10n();
  final appL10n = AppLocalizations.of(context);
  if (appL10n != null) l10n = appL10n;
  return appL10n;
}
