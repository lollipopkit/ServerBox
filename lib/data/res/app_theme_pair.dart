import 'package:material_ui/material_ui.dart';

/// Ambient light and dark [ThemeData] pair built by the root app widget.
///
/// Allows cross-brightness surfaces (such as burn-in protection or pinned
/// terminal chrome) to reuse the app's prebuilt opposite-brightness theme
/// without mutating static globals during `build`.
final class AppThemePair extends InheritedWidget {
  const AppThemePair({
    super.key,
    required this.light,
    required this.dark,
    required super.child,
  });

  final ThemeData light;
  final ThemeData dark;

  static AppThemePair? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppThemePair>();

  ThemeData ofBrightness(Brightness brightness) =>
      brightness == Brightness.dark ? dark : light;

  @override
  bool updateShouldNotify(AppThemePair oldWidget) =>
      oldWidget.light != light || oldWidget.dark != dark;
}
