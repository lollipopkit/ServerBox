import 'package:flutter/widgets.dart';

/// Whether the app is on screen, or has no lifecycle state yet. A window
/// without the focus is (`inactive`): the focus is in the authenticator app, or
/// beside a dashboard somebody is watching.
bool isAppForeground() => switch (WidgetsBinding.instance.lifecycleState) {
  null || AppLifecycleState.resumed || AppLifecycleState.inactive => true,
  AppLifecycleState.hidden ||
  AppLifecycleState.paused ||
  AppLifecycleState.detached => false,
};
