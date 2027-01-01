import 'package:flutter/widgets.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/generated/l10n/l10n_en.dart';

// Temporary re-export while test imports migrate incrementally to
// `locale_delegates.dart` (keeps each PR under the 150-file cap).
export 'package:server_box/core/extension/context/locale_delegates.dart'
    show appLocalizationsDelegates;

AppLocalizations l10n = AppLocalizationsEn();

extension LocaleX on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this)!;
}
