import 'package:material_ui/material_ui.dart';

/// What a card's chip says about the thing the card names.
///
/// A verdict, not a state: the chip exists so that a card of six S.M.A.R.T.
/// devices can be read without reading the six rows. Colour is never the only
/// carrier — the chip always has words in it, and the rows have their own.
enum ReadoutVerdict {
  ok,
  warn,
  bad,

  /// Nothing to say about this one — a RAID set has no SMART data rather than
  /// bad SMART data, and a stopped guest is not a guest with a problem.
  idle;

  Color color(ColorScheme scheme) => switch (this) {
    ok => const Color(0xFF22C55E),
    warn => const Color(0xFFF59E0B),
    bad => scheme.error,
    idle => scheme.outline,
  };
}
