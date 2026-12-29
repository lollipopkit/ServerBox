/// What one serialized Android terminal-service sync should do.
enum AndroidSessionServiceAction { update, stop, none }

/// Chooses a single service transition for the latest terminal state.
///
/// An empty update is deliberately not an action: `updateSessions` starts a
/// foreground service when needed, so using it to say "nothing is running"
/// briefly starts and immediately stops that service. Android 16 can treat
/// that race as an unmet `startForegroundService` contract and kill the app.
///
/// Never stopped while [backgrounded] when [keepInBackground] is true (e.g.,
/// `bgRun` is on for servers), since it could not be started again from there —
/// unless the user [stoodDown] (Stop All). When [keepInBackground] is false
/// (such as when `bgRun` is off and the last port forward has stopped), an
/// idle service stops even in the background so no dead notification lingers.
AndroidSessionServiceAction decideAndroidSessionServiceAction({
  required bool wanted,
  required bool running,
  required bool backgrounded,
  bool stoodDown = false,
  bool keepInBackground = true,
}) {
  if (wanted) return AndroidSessionServiceAction.update;
  if (running && (!backgrounded || stoodDown || !keepInBackground)) {
    return AndroidSessionServiceAction.stop;
  }
  return AndroidSessionServiceAction.none;
}
