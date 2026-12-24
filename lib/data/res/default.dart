abstract final class Defaults {
  static const updateInterval = 3;

  static const editorTheme = 'a11y-light';
  static const editorDarkTheme = 'monokai';
}

/// How long each step of reaching a server (connect, handshake, sign in) may
/// take where the user set nothing. Signing in may wait for a password to be
/// typed (keyboard-interactive).
const kConnectTimeout = Duration(seconds: 60);

/// [seconds] of the `timeOut` setting, or [kConnectTimeout] when not positive.
Duration connectTimeoutOf(int seconds) =>
    seconds > 0 ? Duration(seconds: seconds) : kConnectTimeout;
