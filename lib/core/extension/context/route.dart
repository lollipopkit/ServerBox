import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';

extension RouteVisibilityX on BuildContext {
  /// Whether this context sits inside the top-most present route and enabled
  /// [BackScope] of every enclosing navigator up to the root, without
  /// registering inherited dependencies on callers or ancestor navigators.
  bool get isOnScreen {
    if (!mounted) return false;
    var current = this;
    var navigator = Navigator.maybeOf(current);
    if (navigator == null) return false;
    while (navigator != null) {
      if (!BackScope.enabledAt(current)) return false;
      final top = _topPresentRoute(navigator);
      if (top == null) return false;
      if (top is ModalRoute<dynamic>) {
        final topContext = top.subtreeContext;
        if (topContext == null || !_containsElement(topContext, current)) {
          return false;
        }
      }
      current = navigator.context;
      if (!BackScope.enabledAt(current)) return false;
      navigator = current.findAncestorStateOfType<NavigatorState>();
    }
    return true;
  }
}

Route<dynamic>? _topPresentRoute(NavigatorState navigator) {
  Route<dynamic>? top;
  // Returning true on the first iteration reads the top present route without
  // mutating the navigator stack or adding an inherited dependency.
  navigator.popUntil((route) {
    top = route;
    return true;
  });
  return top;
}

bool _containsElement(BuildContext ancestor, BuildContext target) {
  if (identical(ancestor, target)) return true;
  var found = false;
  target.visitAncestorElements((element) {
    if (identical(element, ancestor)) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}
