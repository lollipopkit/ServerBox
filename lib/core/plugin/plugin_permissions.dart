/// Canonical permission identifiers matching `KNOWN_PERMISSIONS` in
/// `crates/sbm_app_runtime/src/package.rs`.
abstract final class PluginPermissions {
  static const notifications = 'notifications';
  static const background = 'background';
  static const status = 'status';
  static const process = 'process';
  static const execArgv = 'exec-argv';
  static const root = 'root';
  static const providers = 'providers';
  static const network = 'network';
  static const metrics = 'metrics';
  static const events = 'events';

  /// All allowlisted permissions in Rust `KNOWN_PERMISSIONS` order.
  static const known = <String>[
    notifications,
    background,
    status,
    process,
    execArgv,
    root,
    providers,
    network,
    metrics,
    events,
  ];

  /// High-risk capabilities requiring explicit individual review.
  static const highRisk = <String>{root, process};

  /// Capabilities that execute remote shell/process commands on a server.
  static const shellExec = <String>{process, execArgv, root};

  static bool isHighRisk(String permission) => highRisk.contains(permission);

  static bool hasHighRisk(Iterable<String> permissions) =>
      permissions.any(highRisk.contains);

  static bool requiresShellExec(Iterable<String> permissions) =>
      permissions.any(shellExec.contains);
}
