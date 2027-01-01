import 'package:server_box/core/cloudflare/errors.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/data/model/route/server_route.dart';

/// Thrown when the user explicitly dismisses an interactive SSH authentication
/// prompt (e.g. keyboard-interactive / 2FA), preventing silent failover to
/// another transport.
final class SshAuthCancelled implements Exception {
  const SshAuthCancelled();

  @override
  String toString() => 'SSH authentication cancelled';
}

/// Protocol-level stage at which a hop ran or failed.
enum DialStage {
  config,
  transport,
  verify,
  auth,
}

/// Failure classification table for route dialing (#2107 Failures).
///
/// Every dial failure is classified strictly by typed exception — never by
/// string matching — and attributed to the failing node (destination or hop).
enum DialFailureClass {
  /// Network, timeout, forwardLocal timeout, relay refused, Tailscale signed
  /// out / peer offline, or retryable/unavailable Tailcat error -> try next.
  unreachable,

  /// `SSHHostkeyMismatch` or `MonitorHttpErrType.certChanged` -> exclude this
  /// node (and all candidates traversing it) without sending credentials.
  verificationMismatch,

  /// Unknown host key or `MonitorHttpErrType.certUnconfirmed` -> deferred
  /// until all recorded-key candidates fail, then confirmed one at a time.
  firstContact,

  /// SSH auth failure after a verified host key, `passwordChangeRequired`, or
  /// Monitor `/login` refused -> exclude every remaining candidate presenting
  /// the same credential to avoid lockouts.
  authentication,

  /// SOCKS5 auth failure or HTTP 407 / 403 from a proxy -> exclude every
  /// remaining candidate traversing that proxy node.
  proxyDenial,

  /// A `ProxyCommand` nobody approved on this device, met by a dial that may
  /// not ask -> exclude every remaining candidate that runs it. Not
  /// [userDecision]: nothing was refused, and the next route needs no answer.
  unapprovedCommand,

  /// Explicit user refusal or cancellation (`SSHHostkeyRejected`,
  /// `SshAuthCancelled`, `SshInteractionRequired`, `MonitorHttpErrType.cancelled`,
  /// `DialCancelledException`) -> stop the entire dial immediately.
  userDecision,

  /// Missing/pending reference, `ServerChangedConcurrently`, or incompatible
  /// agent protocol -> stop, never fall back.
  configuration,
}

/// Typed exception thrown when a route has a missing, held, cyclic, or
/// otherwise invalid configuration reference.
final class RouteConfigurationException implements Exception {
  const RouteConfigurationException(
    this.message, {
    this.nodeId,
  });

  final String message;
  final String? nodeId;

  @override
  String toString() => 'RouteConfigurationException: $message';
}

/// Typed failure attributed to a single candidate attempt.
final class RouteAttemptFailure {
  const RouteAttemptFailure({
    required this.route,
    required this.failureClass,
    required this.error,
    required this.stackTrace,
    this.failingNodeId,
  });

  final ServerRoute route;

  /// Node that failed (the destination node or an upstream hop node).
  final String? failingNodeId;
  final DialFailureClass failureClass;
  final Object error;
  final StackTrace stackTrace;

  @override
  String toString() =>
      'RouteAttemptFailure(route=${route.nodeId}, node=$failingNodeId, '
      'class=${failureClass.name}, error=$error)';
}

/// Thrown when every candidate route in a dial attempt fails, carrying the
/// complete per-candidate typed failure list (#2107 Failures).
final class RouteDialException implements Exception {
  RouteDialException(List<RouteAttemptFailure> failures)
    : failures = List.unmodifiable(failures);

  final List<RouteAttemptFailure> failures;

  static const _primaryPriority = <DialFailureClass>[
    DialFailureClass.userDecision,
    DialFailureClass.configuration,
    DialFailureClass.authentication,
    DialFailureClass.verificationMismatch,
    DialFailureClass.proxyDenial,
    DialFailureClass.firstContact,
  ];

  RouteAttemptFailure? get _primaryFailure {
    if (failures.isEmpty) return null;
    for (final cls in _primaryPriority) {
      for (final f in failures) {
        if (f.failureClass == cls) return f;
      }
    }
    final latestByRoute = <String, RouteAttemptFailure>{};
    for (final f in failures) {
      latestByRoute[f.route.nodeId] = f;
    }
    for (final f in latestByRoute.values) {
      if (CloudflareAccessErr.loginRequiredIn(f.error) != null) return f;
    }
    // An unapproved command is why nothing connected only when it is all there
    // was: beside a route that was tried and failed, that one is, and a poll
    // keeps trying it.
    return failures.lastWhere(
      (f) => f.failureClass != DialFailureClass.unapprovedCommand,
      orElse: () => failures.last,
    );
  }

  /// Representative underlying error for callers that surface a single error
  /// (prioritized strictly by tier: userDecision -> configuration ->
  /// authentication -> verificationMismatch -> proxyDenial -> firstContact ->
  /// final attempt error).
  Object get primaryError =>
      _primaryFailure?.error ?? const DialCancelledException();

  StackTrace get primaryStackTrace =>
      _primaryFailure?.stackTrace ?? StackTrace.current;

  @override
  String toString() =>
      'RouteDialException(${failures.length} attempts failed: '
      '${failures.map((f) => '${f.failingNodeId ?? f.route.nodeId}:${f.failureClass.name}').join(', ')})';
}

/// Internal wrapper attributing a failure to the exact hop or destination node
/// that raised it while traversing a candidate chain.
final class NodeDialFailure implements Exception {
  const NodeDialFailure({
    required this.nodeId,
    required this.failureClass,
    required this.error,
    required this.stackTrace,
    this.credentialId,
    this.excludeNode,
    this.stage,
  });

  final String nodeId;
  final DialFailureClass failureClass;
  final Object error;
  final StackTrace stackTrace;
  final String? credentialId;

  /// Explicit node exclusion override for `RouteDialer`:
  /// - `true`: exclude [nodeId] even when [failureClass] is [DialFailureClass.unreachable].
  /// - `false`: do not exclude [nodeId] even when [failureClass] is [DialFailureClass.proxyDenial].
  /// - `null`: follow the default exclusion rule for [failureClass].
  final bool? excludeNode;

  /// Protocol-level stage where this node failed, when known (for example
  /// `verify` or `auth` inside a cold SSH/Monitor bastion hop).
  final DialStage? stage;

  NodeDialFailure copyWith({
    String? nodeId,
    bool? excludeNode,
    DialStage? stage,
  }) => NodeDialFailure(
    nodeId: nodeId ?? this.nodeId,
    failureClass: failureClass,
    error: error,
    stackTrace: stackTrace,
    credentialId: credentialId,
    excludeNode: excludeNode ?? this.excludeNode,
    stage: stage ?? this.stage,
  );

  @override
  String toString() =>
      'NodeDialFailure(node=$nodeId, class=${failureClass.name}, error=$error)';
}
