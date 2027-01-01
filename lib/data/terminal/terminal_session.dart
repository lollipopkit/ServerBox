import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_tty/fl_tty.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:server_box/core/app_navigator.dart';
import 'package:server_box/core/diag.dart';
import 'package:server_box/core/local/server.dart';
import 'package:server_box/core/route/connection.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/auth.dart';
import 'package:server_box/core/ssh/disconnect.dart';
import 'package:server_box/core/ssh/mosh.dart';
import 'package:server_box/core/ssh/shell_backend.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/core/utils/transport_failover.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/node.dart' show NodeKind, SshNode;
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/local_vault_service.dart';
import 'package:server_box/data/terminal/monitor_terminal.dart';
import 'package:server_box/data/terminal/redrawing_shell.dart';
import 'package:server_box/data/terminal/shell_pin.dart';
import 'package:server_box/data/terminal/terminal_commands.dart';
import 'package:server_box/data/terminal/terminal_output_buffer.dart';
import 'package:server_box/data/terminal/terminal_platform.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/data/terminal/terminal_status.dart';
import 'package:server_box/data/terminal/terminal_title.dart';
import 'package:server_box/data/terminal/tmux/terminal_tmux_state.dart';
import 'package:server_box/data/terminal/tmux/tmux_control_shell_session.dart';
import 'package:server_box/data/terminal/tmux/tmux_ids.dart';
import 'package:xterm_plus/core.dart';
import 'package:xterm_plus/ui.dart' show TerminalPredictionOverlay;

/// Whether a server's shell comes from its agent rather than over SSH.
///
/// [SpiRouteQuery.primaryTransportOf] is the whole of the decision, because
/// that ordering is what the server editor's route list means. It used to be
/// "only when there is no SSH credential at all", from when a server carried
/// one transport or the other; with both, that made the order a claim about
/// status and commands which the terminal quietly ignored — putting the agent
/// first did not move the terminal onto it.
///
/// A preference the agent will not honour is not honoured into a dead end:
/// with an agent whose access is refused ([MonitorAccess.ok]) this answers false and
/// SSH carries the session, the same way [SpiRouteQuery.primaryTransportOf]
/// ignores a transport that is not configured.
///
/// [granted] is a hint from the status poller. [activeTransport] is the
/// transport currently answering status polls, so a dual-transport server that
/// has failed over to its agent keeps the terminal on the agent as well.
bool serverShellUsesAgent(
  Spi spi,
  MonitorAccess? granted, {
  ServerTransport? activeTransport,
}) {
  if (!SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor)) return false;
  if ((activeTransport ?? SpiRouteQuery.primaryTransportOf(spi)) !=
      ServerTransport.monitorHttp) {
    return false;
  }
  return granted?.ok == true;
}

/// Dials an SSH connection for [TerminalSession.connect].
typedef TerminalSshDialer = Future<SSHClient> Function(
  Spi spi, {
  SSHKeyboardInteractiveHandler? onKeyboardInteractive,
});

/// The monitor answered, but it cannot open a shell for this server.
class TerminalRemoteAccessUnavailable implements Exception {
  const TerminalRemoteAccessUnavailable();
}

/// The session was closed while [TerminalSession.connect] was on its way:
/// the connection it made has been hung up, since nothing else would.
class TerminalSessionClosed implements Exception {
  const TerminalSessionClosed();
}

/// Retry transport failures after launch, but leave permission and auth
/// failures for the user to resolve.
bool isRetryableTerminalConnectionError(Object error) {
  // An `SSHAuthError` by type, but authentication was never reached: the
  // handshake ended first. That is the server turning the connection away —
  // `MaxStartups` drops new connections at random once enough unauthenticated
  // ones are pending, which a server being brute-forced always has, with
  // "Not allowed at this time" in place of its version line. The next attempt
  // may well get in; the user has nothing to resolve.
  if (error is SSHAuthAbortError) {
    final reason = error.reason;
    return reason != null && isRetryableTerminalConnectionError(reason);
  }
  if (error is TerminalRemoteAccessUnavailable ||
      error is TerminalSessionClosed ||
      error is SSHAuthError ||
      error is MoshException) {
    return false;
  }
  // A relayed target not listening yet may be starting, as before it had a
  // type of its own.
  if (error is MonitorHttpErr) {
    return error.type == MonitorHttpErrType.net ||
        error.type == MonitorHttpErrType.targetUnreachable;
  }
  if (error is TerminalConsoleErr) return error.retryable;
  return error is TimeoutException ||
      error is SocketException ||
      isTransientSshError(error);
}

/// A terminal and the shell feeding it, with no page attached.
///
/// This used to be fields on the terminal page, and had to leave it once a
/// shell could start before there was a page to show it: the snippet dialog
/// runs one in place, and "continue in the terminal tab" then hands that same
/// running session to a tab — which is built when first visited, so it does
/// not exist at the moment the connection is made.
///
/// What lives here is what a shell *is*: a terminal, a source of bytes for it,
/// and the plumbing between them. What a particular *view* of one needs — tmux,
/// keep-alive, the virtual keyboard, state restoration — stays on the page.
class TerminalSession {
  TerminalSession({
    required this.source,
    this._backend,
    this._sshDialer,
    bool adopted = false,
  }) : _backendAdopted = _backend != null && adopted {
    terminal.onPrivateOSC = _handlePrivateOSC;
    terminal.onStatus = _handleTerminalStatus;
    terminal.onTitleChange = _handleTitleChange;
    terminal.addInputListener(_handleTerminalInput);
    tmux.activePaneMeta.addListener(_handleTmuxPaneMetaChanged);
    colorScheme.addListener(_syncColorScheme);
    if (_isShell) status.addListener(_tellCommands);
  }

  final TerminalSshDialer? _sshDialer;

  /// The colors every session's terminal reports to the programs in it
  /// (OSC 10/11/4, light or dark), kept on the terminal's look by
  /// `TerminalColorSchemeSync` at the app's root. Not left to the view: a
  /// session answers before one shows it, and while none does.
  static final colorScheme = ValueNotifier(TerminalColorScheme.defaultDark);

  /// How many lines the next session's terminal keeps: the setting, handed in
  /// at launch.
  static int Function() scrollback = () => 10000;

  void _syncColorScheme() => terminal.updateColorScheme(colorScheme.value);

  static int _serials = 0;

  /// Sessions in the order they were made: a larger one was made later. What
  /// tells a shell started before some moment from one started after it —
  /// see `VirtTextConsoles.close`.
  final int serial = _serials++;

  /// The [serial] the next session will have: every session made so far has
  /// a smaller one.
  static int get nextSerial => _serials;

  /// Where this terminal's shell comes from — a server, or this device.
  final TerminalSource source;

  /// The server behind [source], or null when there is none. What genuinely
  /// needs one asks for it here; everything else works from [source].
  Spi? get spi => switch (source) {
    ServerSource(:final spi) => spi,
    LocalSource() || ConsoleSource() => null,
  };

  /// Whether plugins hear of it: a console is a machine's, not a shell.
  bool get _isShell => source is! ConsoleSource;

  /// Optional lifecycle hooks registered by higher-level bridges (such as
  /// plugins) so `TerminalSession` stays acyclic with feature providers.
  static void Function(String? serverId)? onSessionOpened;
  static void Function(String? serverId)? onSessionClosed;
  static void Function({
    required String? serverId,
    required int? exitCode,
    required int durationMs,
  })?
  onCommandFinished;

  /// The server a plugin knows this terminal's shell by; null for an unnamed
  /// local shell (`LocalSource`). Configured local servers keep `spi.id` so
  /// per-server plugin scopes and server lifecycle events match.
  String? get _pluginServerId => spi?.id;

  final _commands = TerminalCommands();

  /// Whether plugins were told of this session, from its first shell on. A
  /// reconnect's shell is the same session.
  bool _told = false;

  void _tellCommands() {
    for (final end in _commands.take(status)) {
      // Clamp/reject out-of-range OSC 133 codes so a 64-bit value like 2^32
      // cannot silently truncate to 0 across the 32-bit FFI wire type.
      final rawCode = end.exitCode;
      final exitCode =
          rawCode != null && rawCode >= -0x80000000 && rawCode <= 0x7fffffff
          ? rawCode
          : null;
      onCommandFinished?.call(
        serverId: _pluginServerId,
        exitCode: exitCode,
        durationMs: end.ran.inMilliseconds.clamp(0, 0xffffffff),
      );
    }
  }

  final terminal = Terminal(
    maxLines: scrollback().clamp(1000, 1000000),
    platform: hostTerminalPlatform,
    colorScheme: colorScheme.value,
  );

  /// What the programs in this terminal report about themselves. Outlives a
  /// reconnect: a tmux pane's programs are still running behind it.
  final status = TerminalStatus();

  /// Notifies listeners whenever [terminalTitle] (OSC 0/2) or
  /// [workingDirectory] (OSC 7) changes.
  Listenable get titleMeta => _titleMeta;
  final _titleMeta = _TerminalTitleMeta();

  /// The last non-empty title reported by the terminal (OSC 0 / OSC 2 /
  /// `ESC k ... ST`), or null when none has been reported for the active shell.
  String? get terminalTitle => _terminalTitle;
  String? _terminalTitle;
  TmuxPaneId? _lastTmuxPaneId;
  String? _lastTmuxPanePath;
  String? _lastTmuxPaneTitle;
  bool _disposed = false;

  void _handleTitleChange(String raw) {
    if (_disposed) return;
    final cleaned = TerminalTitleFormat.sanitizeText(raw, maxLength: 256);
    final next = cleaned.isEmpty ? null : cleaned;
    if (_terminalTitle == next) return;
    _terminalTitle = next;
    _titleMeta.bump();
  }

  void _handleTmuxPaneMetaChanged() {
    if (_disposed) return;
    final pane = tmux.activePane;
    final paneId = pane?.id;
    final panePath = pane?.currentPath;
    final paneTitle = pane?.title;
    if (paneId != _lastTmuxPaneId) {
      _lastTmuxPaneId = paneId;
      _lastTmuxPanePath = panePath;
      _lastTmuxPaneTitle = paneTitle;
      _workingDirectory = null;
      _terminalTitle = null;
      _osc7Host = null;
    } else {
      if (panePath != _lastTmuxPanePath) {
        _lastTmuxPanePath = panePath;
        if (panePath != null && panePath.isNotEmpty) {
          _workingDirectory = null;
        }
      }
      if (paneTitle != _lastTmuxPaneTitle) {
        _lastTmuxPaneTitle = paneTitle;
        if (paneTitle != null && paneTitle.isNotEmpty) {
          _terminalTitle = null;
        }
      }
    }
    _titleMeta.bump();
  }

  void _clearTitleSignals() {
    if (_disposed) return;
    final changed = _workingDirectory != null || _terminalTitle != null;
    _workingDirectory = null;
    _terminalTitle = null;
    _osc7Host = null;
    if (changed) _titleMeta.bump();
  }

  /// The only connection a shell may be opened on. Until the command it is for
  /// has been typed: a reconnect after that types nothing, and may take any
  /// route.
  ShellPin? pin;

  /// The live tmux control client and restore metadata owned by this session.
  final tmux = TerminalTmuxState();

  /// Typed into every shell a reconnect opens for this session: what makes a
  /// shell this session's. A guest's `virsh console` — without it, the fresh
  /// shell would be one on the host, under a page still showing the guest's
  /// console. Kept here rather than on the page so that a session taken back
  /// from `VirtTextConsoles` has it too.
  String? reenter;

  /// Whether the command that makes a shell this session's — the first one,
  /// and [reenter] — runs sudo, whose prompt comes up at once: answered with
  /// the password typed this session (`SudoPassword.typed`), where there is
  /// one. sudo's timestamp is per terminal, so every new shell asks again.
  bool answersSudo = false;

  /// Where this terminal's shell comes from. Usually SSH; for a server reached
  /// only through its monitor agent it is the agent's own PTY, which answers
  /// strictly less — see [ShellBackend.supportsExec].
  ///
  /// Set only by [adopt] and [connect], which is what keeps [_ownsBackend]
  /// true to the connection it describes.
  ShellBackend? get backend => _backend;
  ShellBackend? _backend;
  final Set<DialCancel> _dialCancels = {};

  /// The [ServerTransport] carried by the currently installed [backend], or
  /// null when disconnected or backed by a non-server source.
  ServerTransport? get backendTransport => switch (_backend) {
    MonitorShellBackend() => ServerTransport.monitorHttp,
    SshShellBackend() || MoshShellBackend() => ServerTransport.ssh,
    LocalShellBackend() => ServerTransport.local,
    _ => null,
  };

  /// Authenticated SSH username of the currently installed [backend], or null
  /// when disconnected or backed by a non-SSH transport.
  String? get connectedSshUser => switch (_backend) {
    SshShellBackend(:final client) => sshClientUsername(client),
    MoshShellBackend(:final client) => sshClientUsername(client),
    _ => null,
  };

  /// Live username reported by the active [backend] (SSH/Mosh account or
  /// Monitor agent OS user), for terminal title formatting.
  String? get connectedUser =>
      connectedSshUser ??
      switch (_backend) {
        MonitorShellBackend(:final connectedUser) => connectedUser,
        _ => null,
      };

  ShellSession? _foreground;

  /// Moves on with every [close], so a [connect] that was on its way does not
  /// install what it made into a session that has ended.
  int _closes = 0;

  /// Whether [close] has ended this session.
  bool get isClosed => _closes > 0;

  /// Whether closing this session should close [backend] with it.
  ///
  /// An adopted connection belongs to the status poller and is shared with the
  /// rest of the app: hanging it up because a terminal went away would stop
  /// the server refreshing.
  bool _ownsBackend = false;

  /// Whether the currently installed [backend] came from [adopt] (either a
  /// borrowed shared SSH client or an unprobed Monitor grant) rather than a
  /// fresh [connect].
  bool _backendAdopted = false;

  /// Whether [backend] was installed via [adopt] rather than a fresh [connect].
  bool get hasAdoptedBackend => _backend != null && _backendAdopted;

  /// The shell the terminal is bound to, if one is running.
  ShellSession? get foreground => _foreground;

  /// Notifies listeners whenever a foreground shell is bound or unbound.
  final _foregroundActive = ValueNotifier<bool>(false);

  ValueListenable<bool> get foregroundListenable => _foregroundActive;

  /// Active Mosh foreground session, or null when running over SSH / local / Monitor.
  MoshShellSession? get moshSession =>
      _foreground is MoshShellSession ? _foreground as MoshShellSession : null;

  /// Speculative local-echo overlay painted above [terminal] while a Mosh
  /// session is active; empty for non-Mosh sessions.
  final predictionOverlay = ValueNotifier<TerminalPredictionOverlay>(
    TerminalPredictionOverlay.empty,
  );

  /// Live UDP link health for an active Mosh session; null when not using Mosh.
  final moshLinkStatus = ValueNotifier<MoshLinkStatus?>(null);

  /// When true, bypasses Mosh for this session instance and uses plain SSH
  /// (set when the user chooses SSH fallback after a Mosh bootstrap/UDP failure).
  bool bypassMosh = false;

  /// Called when a write to an active Mosh session is rejected (for example
  /// when the 1 MiB unacknowledged input buffer is full).
  void Function(MoshException error)? onMoshWriteError;

  /// Called when the foreground shell ends for good, and only for the shell
  /// that is still current — a session replaced by tmux or by a reconnect
  /// finishes too, and that is not the terminal ending.
  void Function(ShellSession session)? onForegroundDone;

  /// Before a redraw of another tmux pane is written: the view follows its
  /// live screen rather than keeping its place in the pane it left.
  VoidCallback? onSwitched;

  /// The SSH connection behind [backend], when there is one: tmux discovery
  /// and the AI helper's probe run on its exec channels, which, unlike a
  /// pseudo-terminal, carry their bytes as is.
  SSHClient? get client => switch (_backend) {
    SshShellBackend(:final client) => client,
    MoshShellBackend(:final client) => client,
    _ => null,
  };

  /// Whether a second command can run beside the interactive shell.
  bool get canExec => _backend?.supportsExec ?? false;

  Map<String, String>? get environment => source.environment;

  // — Connecting ————————————————————————————————————————————————————

  /// Reuses the connection the status poller already holds, when there is one.
  ///
  /// A monitor-only server has none — its shell is opened lazily and is the
  /// agent's own PTY — so this is where the two diverge without the caller
  /// having to know which it got.
  /// [viaHop]: the route [client] came over goes through a hop, so Mosh's
  /// UDP has no direct path to the server and the SSH shell is used.
  void adopt(
    SSHClient? client, {
    MonitorAccess? granted,
    MonitorCapabilities? agentCapabilities,
    ServerTransport? activeTransport,
    required bool viaHop,
    String? activeRouteNodeId,
  }) {
    if (_backend != null) return;
    if (pin case final pin?) {
      final (backend, owned) = _pinnedBackend(pin, agentCapabilities);
      _backend = backend;
      _ownsBackend = owned;
      return;
    }
    // A console is opened for itself, by [connect]: nobody else holds one.
    if (source is ConsoleSource) return;
    // Nothing to adopt on this device: there is no connection anybody else
    // could be holding, so the shell this session opens is its own.
    if (source case final LocalSource local) {
      _backend = _localBackend(local);
      _ownsBackend = true;
      return;
    }
    // A server that is this device holds no connection either. Left for
    // [connect] where the platform cannot run one, so the refusal is said.
    if (spi != null && SpiRouteQuery.isLocalServer(spi!)) {
      if (!LocalServer.isSupported) return;
      _backend = LocalShellBackend();
      _ownsBackend = true;
      return;
    }
    if (client != null &&
        !client.isClosed &&
        activeTransport != ServerTransport.monitorHttp) {
      _backend = viaHop
          ? SshShellBackend(client)
          : _sshOrMoshBackend(
              client,
              adoptedDirect: true,
              adoptedRouteNodeId: activeRouteNodeId,
            );
      _ownsBackend = false;
      _backendAdopted = true;
      return;
    }
    _backend = _grantedBackend(
      granted,
      agentCapabilities: agentCapabilities,
      activeTransport: activeTransport,
    );
    _ownsBackend = _backend != null;
    _backendAdopted = _backend != null;
  }

  /// Connects a new source of shells, replacing whatever [backend] held.
  ///
  /// [granted] is a hint if a fresh capabilities request fails on a
  /// monitor-only server. [activeTransport] lets a dual-transport server that
  /// has already failed over to Monitor avoid waiting on an unreachable SSH
  /// primary before trying the agent.
  ///
  /// [context] is only for interactive authentication; the navigator's own is
  /// used when there is no page in front of this session.
  Future<ShellBackend> connect({
    MonitorAccess? granted,
    MonitorCapabilities? agentCapabilities,
    ServerTransport? activeTransport,
    Set<ServerTransport> excludeTransports = const {},
    BuildContext? context,
    void Function(MonitorCapabilities caps)? onAgentCapabilities,
    void Function(ServerTransport transport)? onTransportConnected,
  }) async {
    if (isClosed) throw const TerminalSessionClosed();
    final closes = _closes;
    final session = Redact.id(source.id);

    // Owned from the moment it is installed, and installed only if the
    // session is still open: a close while this was connecting has already
    // let go of the backend, and is not called again for this one.
    ShellBackend install(ShellBackend backend, {bool owned = true}) {
      if (closes != _closes) {
        try {
          backend.close();
        } catch (e, st) {
          Loggers.app.warning('Failed to close shell backend', e, st);
        }
        throw const TerminalSessionClosed();
      }
      final prev = _backend;
      if (prev != null && _ownsBackend && !identical(prev, backend)) {
        try {
          prev.close();
        } catch (e, st) {
          Loggers.app.warning('Failed to close replaced shell backend', e, st);
        }
      }
      _ownsBackend = owned;
      _backendAdopted = false;
      return _backend = backend;
    }

    if (pin case final pin?) {
      final (backend, owned) = _pinnedBackend(pin, agentCapabilities);
      return install(backend, owned: owned);
    }

    if (source case final ConsoleSource console) {
      Diag.crumb(SbDiag.terminal, 'open console', data: {'session': session});
      return install(await console.connect());
    }

    if (source case final LocalSource local) {
      // Which of the three this is, is what a report saying "the terminal
      // crashed" leaves out, and the three fail in entirely different places:
      // an interpreter linked into the app, proot over the platform's shell,
      // and the platform's shell itself.
      final kind = !local.rootfs
          ? 'host'
          : isIOS
          ? 'iul'
          : 'proot';
      Diag.crumb(
        SbDiag.terminal,
        'open local shell',
        data: {'kind': kind, 'session': session},
      );
      return install(_localBackend(local));
    }

    final server = spi!;
    // The host's own shell, never a userland: the machine this server stands
    // for is the one the app runs on.
    if (SpiRouteQuery.isLocalServer(server)) {
      if (!LocalServer.isSupported) {
        throw const LocalServerErr(type: LocalServerErrType.unsupported);
      }
      Diag.crumb(
        SbDiag.terminal,
        'open local server shell',
        data: {'session': session},
      );
      return install(LocalShellBackend());
    }

    final allowed = const {
      ServerTransport.ssh,
      ServerTransport.monitorHttp,
    }.difference(excludeTransports);
    final candidates = SpiRouteQuery.orderedTransportsOf(
      server,
      prefer: activeTransport,
      allowed: allowed,
    );
    if (candidates.isEmpty) throw const TerminalRemoteAccessUnavailable();

    final ServerTransportAttemptResult<ShellBackend> result;
    try {
      result = await tryServerTransports<ShellBackend>(
        candidates,
        logContext: 'Terminal for ${server.name}',
        rethrowFirst: candidates.first == ServerTransport.ssh,
        shouldFallback: (err) {
          if (closes != _closes) throw const TerminalSessionClosed();
          return err is! TerminalSessionClosed;
        },
        run: (transport, {required hasNext}) async {
          if (closes != _closes) throw const TerminalSessionClosed();
          switch (transport) {
            case ServerTransport.monitorHttp:
              final probe = await _probeMonitorAccess(
                server,
                onCapabilities: onAgentCapabilities,
              );
              if (closes != _closes) throw const TerminalSessionClosed();
              final probeErr = probe.err;
              if (probeErr != null && isTransportFailoverBlocked(probeErr)) {
                throw probeErr;
              }
              // The poller's grant stands in for a probe that failed only
              // where the agent is the server's sole way in.
              final monitorOnly = !SpiRouteQuery.hasEnabledKind(
                server,
                NodeKind.ssh,
              );
              final effectiveGrant =
                  probeErr != null && monitorOnly
                  ? granted
                  : probe.access;
              final effectiveCaps =
                  probeErr != null && monitorOnly
                  ? agentCapabilities
                  : probe.caps;
              if (effectiveGrant?.ok == true) {
                Diag.crumb(
                  SbDiag.terminal,
                  'open agent shell',
                  data: {
                    'session': session,
                    if (candidates.first != ServerTransport.monitorHttp)
                      'fallback': 'true',
                  },
                );
                return MonitorShellBackend.forServer(
                  server,
                  onlyNodeId: probe.nodeId,
                  routeGraph: probe.graph,
                  supportsTmux:
                      effectiveCaps?.features.contains(
                        MonitorFeature.tmuxControl,
                      ) ??
                      false,
                );
              }
              if (probe.err case final err?) throw err;
              throw const TerminalRemoteAccessUnavailable();
            case ServerTransport.ssh:
              return _dialSshBackend(
                server,
                session: session,
                context: context,
                closes: closes,
              );
            case ServerTransport.local:
              throw const TerminalRemoteAccessUnavailable();
          }
        },
      );
    } catch (_) {
      if (closes != _closes) throw const TerminalSessionClosed();
      rethrow;
    }
    final installed = install(result.value);
    if (candidates.length > 1 || excludeTransports.isNotEmpty) {
      onTransportConnected?.call(result.transport);
    }
    return installed;
  }

  Future<ShellBackend> _dialSshBackend(
    Spi server, {
    required String session,
    required BuildContext? context,
    required int closes,
  }) async {
    // Before dialing rather than after: a connection that never returns is
    // exactly the one worth having a record of, and it is the case where the
    // next crumb never arrives.
    Diag.crumb(SbDiag.terminal, 'open ssh shell', data: {'session': session});
    var userCancelledKi = false;
    FutureOr<List<String>?> onKi(
      Spi s,
      SSHUserInfoRequest req,
      DialCancel cancel,
    ) {
      if (closes != _closes) return null;
      return KeyboardInteractiveAuth.handle(
        s,
        req,
        context: context ?? AppNavigator.context,
        fallbackPassword: SpiRouteQuery.primarySshCredentialOf(s)?.pwd,
        onCancelled: () {
          if (closes == _closes) userCancelledKi = true;
        },
        cancel: cancel,
      );
    }

    // A dismissed prompt ends the attempt even when another method (a saved
    // password) then gets in: the person said no.
    void checkCancelled(SSHClient client) {
      if (!userCancelledKi) return;
      try {
        client.close();
      } catch (_) {}
      throw const SshAuthCancelled();
    }

    final SSHClient client;
    SshConnection? sshConn;
    if (_sshDialer != null) {
      try {
        client = await _sshDialer(server, onKeyboardInteractive: onKi);
      } catch (e) {
        if (closes != _closes) throw const TerminalSessionClosed();
        if (userCancelledKi) throw const SshAuthCancelled();
        rethrow;
      }
      if (closes != _closes) {
        try {
          client.close();
        } catch (_) {}
        throw const TerminalSessionClosed();
      }
      checkCancelled(client);
    } else {
      final dialCancel = DialCancel();
      _dialCancels.add(dialCancel);
      try {
        sshConn = await RouteDialService.dialSsh(
          server,
          cancel: dialCancel,
          options: RouteDialOptions(onKeyboardInteractive: onKi),
        );
        client = sshConn.client;
      } catch (e) {
        if (closes != _closes) throw const TerminalSessionClosed();
        if (userCancelledKi) throw const SshAuthCancelled();
        rethrow;
      } finally {
        _dialCancels.remove(dialCancel);
      }
      if (closes != _closes) {
        try {
          client.close();
        } catch (_) {}
        sshConn.release();
        throw const TerminalSessionClosed();
      }
      checkCancelled(client);
    }
    Diag.crumb(SbDiag.terminal, 'ssh shell ready', data: {'session': session});
    return _sshOrMoshBackend(client, sshConnection: sshConn);
  }

  Future<
    ({
      MonitorAccess? access,
      MonitorCapabilities? caps,
      String? nodeId,
      RouteGraph? graph,
      Object? err,
    })
  >
  _probeMonitorAccess(
    Spi server, {
    void Function(MonitorCapabilities caps)? onCapabilities,
  }) async {
    final dialCancel = DialCancel();
    _dialCancels.add(dialCancel);
    try {
      final (:caps, :nodeId, :graph) =
          await RouteDialService.probeMonitorCapabilitiesWithNode(
            server,
            cancel: dialCancel,
          );
      onCapabilities?.call(caps);
      return (
        access: caps.access,
        caps: caps,
        nodeId: nodeId,
        graph: graph,
        err: null,
      );
    } catch (e) {
      return (access: null, caps: null, nodeId: null, graph: null, err: e);
    } finally {
      _dialCancels.remove(dialCancel);
    }
  }

  ShellBackend _sshOrMoshBackend(
    SSHClient client, {
    SshConnection? sshConnection,
    bool adoptedDirect = false,
    String? adoptedRouteNodeId,
  }) {
    final server = spi;
    if (server == null || bypassMosh) return SshShellBackend(client);
    final usage = server.sshUsage;
    if (usage == null || !usage.moshEnabled) return SshShellBackend(client);
    if (sshConnection != null) {
      if (sshConnection.canUseMosh) {
        return MoshShellBackend.withUsage(
          sshConnection.client,
          usage: usage,
          fallbackHost: sshConnection.destination.host,
          canUseMosh: sshConnection.canUseMosh,
        );
      }
      return SshShellBackend(client);
    }
    final destinations = SpiRouteQuery.enabledDestinationsOf(server);
    if (destinations.isNotEmpty) {
      SshNode? targetNode;
      if (adoptedRouteNodeId != null) {
        for (final n in destinations) {
          if (n is SshNode && n.id == adoptedRouteNodeId) {
            targetNode = n;
            break;
          }
        }
      }
      if (targetNode == null && adoptedDirect) {
        // The poller confirmed the winning route is direct (`viaHop: false`),
        // so pick the first enabled direct SshNode even if an earlier hop
        // route failed over to it.
        for (final n in destinations) {
          if (n is SshNode && n.via == null) {
            targetNode = n;
            break;
          }
        }
      }
      targetNode ??= SpiRouteQuery.primarySshNodeOf(server);
      if (targetNode != null && targetNode.via == null) {
        return MoshShellBackend.withUsage(
          client,
          usage: usage,
          fallbackHost: targetNode.host,
        );
      }
    }
    return SshShellBackend(client);
  }

  /// A shell on this device, in its Linux userland or on the host.
  ///
  /// Two mechanisms behind one source: Android enters a real rootfs with proot
  /// through the same pty a host shell uses, and iOS has no process to start at
  /// all, so its guest is an interpreter with a console of its own. The page
  /// above knows neither.
  ShellBackend _localBackend(LocalSource local) {
    if (local.rootfs && isIOS) {
      return IulShellBackend(profileId: local.profileId);
    }
    return LocalShellBackend(
      inRootfs: local.rootfs,
      profileId: local.profileId,
    );
  }

  /// The agent's own shell, when [serverShellUsesAgent] says it is the one.
  /// The backend [pin] names, and whether it is this session's to close.
  (ShellBackend, bool) _pinnedBackend(
    ShellPin pin,
    MonitorCapabilities? agentCapabilities,
  ) => switch (pin) {
    SshShellPin(:final client) => (SshShellBackend(client), false),
    MonitorShellPin(:final nodeId, :final graph) => (
      MonitorShellBackend.forServer(
        spi!,
        onlyNodeId: nodeId,
        routeGraph: graph,
        supportsTmux:
            agentCapabilities?.features.contains(MonitorFeature.tmuxControl) ??
            false,
      ),
      true,
    ),
  };

  ShellBackend? _grantedBackend(
    MonitorAccess? granted, {
    MonitorCapabilities? agentCapabilities,
    ServerTransport? activeTransport,
  }) {
    final spi = this.spi;
    if (spi == null ||
        !serverShellUsesAgent(spi, granted, activeTransport: activeTransport)) {
      return null;
    }
    return MonitorShellBackend.forServer(
      spi,
      supportsTmux:
          agentCapabilities?.features.contains(MonitorFeature.tmuxControl) ??
          false,
    );
  }

  // — Shells ————————————————————————————————————————————————————————

  (int, int)? _lastOpenSize;

  Future<ShellSession?> openShell() async {
    final openWidth = terminal.viewWidth;
    final openHeight = terminal.viewHeight;
    final shell = await switch (_backend) {
      final backend? => backend.openShell(
        width: openWidth,
        height: openHeight,
        environment: environment,
      ),
      null => Future<ShellSession?>.value(),
    };
    if (shell != null) {
      _lastOpenSize = (openWidth, openHeight);
      // A new shell: where the last one was says nothing about it.
      _shellOpenedAt = DateTime.now();
      _clearTitleSignals();
    }
    return shell;
  }

  /// Runs [command] on a channel of its own. Only where [canExec] says so.
  Future<ShellSession?> execute(String command) => switch (_backend) {
    final backend? => backend.execute(
      command,
      width: terminal.viewWidth,
      height: terminal.viewHeight,
      environment: environment,
    ),
    null => Future.value(),
  };

  /// The largest clipboard payload OSC 52 may set.
  ///
  /// The sequence is unbounded protocol input, while a phone clipboard is
  /// not. Beyond this bound the request is refused rather than turning one
  /// escape sequence into a memory spike.
  static const _maxOsc52Bytes = 1024 * 1024;

  /// The largest base64 payload considered for decoding.
  ///
  /// This is derived from [_maxOsc52Bytes] so a malformed or oversized request
  /// is rejected before `base64.decode` allocates another copy of the payload.
  static final int _maxOsc52EncodedChars = ((_maxOsc52Bytes + 2) ~/ 3) * 4;

  void _handleTerminalStatus(TerminalStatusEvent event) {
    // Under tmux the local terminal shows one pane after another, and every
    // switch replays the pane after a full reset: the panes' own status comes
    // from [TmuxControlShellSession.onPaneStatus] instead.
    if (_foreground is TmuxControlShellSession) return;
    status.shell.apply(event);
  }

  /// The shell's working directory, as its last OSC 7 said (`file://host/path`,
  /// what fish, zsh and VTE's bash hook send on each prompt). Null until one
  /// says, and for a shell that never does.
  String? get workingDirectory => _workingDirectory;
  String? _workingDirectory;

  /// The host the shell's first OSC 7 named. A report from another is a
  /// shell further away (an `ssh` typed into this one), whose paths are not
  /// this server's.
  String? _osc7Host;

  /// When [openShell] last opened one (see [shellAge]).
  DateTime? _shellOpenedAt;

  /// How long ago [openShell] opened the shell on screen: how the system's
  /// list of the account's shells is matched to it
  /// (`sbm_parser::files::terminal_shell_cwd`). Null without one, and under
  /// tmux, whose panes are its server's shells.
  Duration? get shellAge {
    final opened = _shellOpenedAt;
    if (opened == null || _foreground is TmuxControlShellSession) return null;
    return DateTime.now().difference(opened);
  }

  /// The host and path of an OSC 7 report, or null for one that is not a
  /// `file:` URL with an absolute path.
  @visibleForTesting
  static ({String host, String path})? osc7Report(List<String> args) {
    final uri = Uri.tryParse(args.join(';'));
    if (uri == null || uri.scheme != 'file') return null;
    if (!uri.path.startsWith('/')) return null;
    // Decoded: the shells percent-encode what a URL cannot hold (a space).
    // Preserve exact filesystem path for callers like SFTP file browser;
    // display-layer sanitization happens in TerminalTitleFormat.format.
    final String decoded;
    try {
      decoded = Uri.decodeComponent(uri.path);
    } on ArgumentError {
      return null;
    }
    if (!decoded.startsWith('/') || decoded.contains('\x00')) return null;
    return (host: uri.host, path: decoded);
  }

  void _handlePrivateOSC(String code, List<String> args) {
    if (code == '7') {
      final report = osc7Report(args);
      if (report == null) return;
      final host = _osc7Host ??= report.host;
      // Another host: the directory there is not this server's, and where
      // this shell is stays unknown until it reports again.
      final nextDir = report.host == host ? report.path : null;
      if (_workingDirectory != nextDir) {
        _workingDirectory = nextDir;
        _titleMeta.bump();
      }
      return;
    }
    // Selection and payload; base64 has no `;`, so more fields are malformed.
    // xterm bounds the sequence itself (`EscapeParser.maxOscLength`).
    if (code != '52' || args.length != 2) return;
    final data = args[1];
    if (data.length > _maxOsc52EncodedChars) {
      Loggers.app.warning(
        'OSC 52 clipboard request exceeded $_maxOsc52EncodedChars characters',
      );
      return;
    }
    final selection = args[0].isEmpty ? 'c' : args[0];
    unawaited(_handleOsc52(selection, data));
  }

  Future<void> _handleOsc52(String selection, String data) async {
    final targetsClipboard = selection.codeUnits.contains('c'.codeUnitAt(0));
    if (!targetsClipboard) return;

    // A query would hand the local clipboard to whatever runs on the server,
    // without the user seeing it happen. Only writes are honoured.
    if (data == '?') return;

    try {
      final bytes = base64.decode(data);
      if (bytes.length > _maxOsc52Bytes) {
        Loggers.app.warning(
          'OSC 52 clipboard request exceeded $_maxOsc52Bytes bytes',
        );
        return;
      }
      await Clipboard.setData(
        ClipboardData(text: utf8.decode(bytes, allowMalformed: true)),
      );
    } on FormatException catch (error) {
      Loggers.app.warning('Ignoring malformed OSC 52 clipboard data', error);
    } catch (error, stackTrace) {
      Loggers.app.warning(
        'Failed to set clipboard from OSC 52',
        error,
        stackTrace,
      );
    }
  }

  /// Puts [session] on the screen: its bytes into the terminal, the terminal's
  /// keystrokes and size into it.
  void bindForeground(ShellSession session) {
    if (_disposed) return;
    if (_isShell && !_told) {
      _told = true;
      onSessionOpened?.call(_pluginServerId);
    }
    // The new shell starts on a clear main screen, in the terminal's default
    // colors and modes: the last one's, a tmux pane's included, are not its.
    terminal.write('\x1b[?1049l');
    terminal.altBuffer.clear();
    terminal.buffer.clear();
    terminal.buffer.setCursor(0, 0);
    terminal.write('\x1b[!p');
    _cancelOutputSubscriptions();
    // What the last shell printed and is not on screen yet belongs to the
    // screen just cleared: flushed after this, it would land on the new
    // shell's, and the tail would read it as the new shell's.
    _flushTimer?.cancel();
    _flushTimer = null;
    _buffer.clear();
    clearOutputTail();

    // Whatever ran in the terminal before has exited; a tmux pane has not.
    status.shell.processExited();
    _clearTitleSignals();
    _detachMoshCallbacks();
    _detachMonitorCallbacks();
    if (_backend case final MonitorShellBackend monitor) {
      final raw = session is TmuxControlShellSession
          ? session.underlyingSession
          : session;
      monitor
        ..setForegroundSession(raw is MonitorShellSession ? raw : null)
        ..onUserChanged = _handleMonitorUserChanged;
    }
    if (session is TmuxControlShellSession) {
      session
        ..onPaneStatus = status.applyPane
        ..onPanes = status.retainPanes;
    } else {
      status.clearPanes();
    }

    if (session is MoshShellSession) {
      session
        ..onPrediction = (overlay) {
          if (identical(_foreground, session)) {
            predictionOverlay.value = overlay;
          }
        }
        ..onLinkStatus = (link) {
          if (identical(_foreground, session)) {
            moshLinkStatus.value = link;
          }
        };
      predictionOverlay.value = session.currentOverlay;
      moshLinkStatus.value = session.currentLinkStatus;
    }

    _pendingTerminalInputs.clear();
    terminal.onOutput = (data) {
      // Read before drainOutput() so re-entrant output replies cannot clobber
      // it. Match against the pending input stack by identity so nested
      // Terminal._input() calls (e.g. IME composition flush) preserve outer
      // user input while ignoring unsolicited replies from drainOutput().
      final isInput =
          !_writingOutput &&
          _pendingTerminalInputs.isNotEmpty &&
          identical(_pendingTerminalInputs.last, data);
      if (isInput) {
        _pendingTerminalInputs.removeLast();
        if (!_typingAsApp) LocalVaultService.recordUserActivity();
      }
      if (session case final MoshShellSession mosh) {
        if (!_writingOutput) drainOutput();
        _syncMoshCursor(mosh);
      }
      try {
        session.write(utf8.encode(data));
      } on MoshException catch (e) {
        Loggers.app.warning('Mosh write rejected: ${e.message}');
        onMoshWriteError?.call(e);
        return;
      } catch (e) {
        Loggers.app.info('Terminal input not sent: $e');
        return;
      }
      // Only data initiated through Terminal._input() (keys, text, paste, mouse)
      // counts as user/app typing; terminal-generated replies (DA, CPR, ?1004
      // focus reports, ?2031 color scheme reports) bypass _input() and must
      // never be mirrored to other shells.
      if (isInput) {
        // A copy: a listener may add or remove one while being told.
        for (final listener in [..._typedListeners.entries]) {
          final keysOnly = listener.value;
          if (!(keysOnly && _typingAsApp)) listener.key(data);
        }
      }
    };
    terminal.onResize = (width, height, _, _) {
      // A shell whose connection has gone throws here, and it is not the
      // terminal's to fail over: the keyboard coming up resized the view of a
      // dropped SSH session, and the throw escaped the layout. The shell that
      // replaces it is told its size when it is bound.
      try {
        session.resizeTerminal(width, height);
        if (session case final MoshShellSession mosh) {
          _syncMoshCursor(mosh);
        }
      } catch (e) {
        Loggers.app.info('Terminal size not sent: $e');
      }
    };

    if (session case final RedrawingShell shell) {
      _listen(shell.output);
    } else {
      _listen(session.stdout?.map(ShellOutput.new));
      _listen(session.stderr?.map(ShellOutput.new));
    }

    _foreground = session;
    if (!_disposed) _foregroundActive.value = true;
    final currentSize = (terminal.viewWidth, terminal.viewHeight);
    if (_lastOpenSize != null && _lastOpenSize != currentSize) {
      try {
        session.resizeTerminal(currentSize.$1, currentSize.$2);
      } catch (e) {
        Loggers.app.info('Terminal size not synced on bind: $e');
      }
    }
    if (session case final MoshShellSession mosh) {
      _syncMoshCursor(mosh);
    }
    if (connectedUser != null) _titleMeta.bump();
    unawaited(_awaitDone(session));
  }

  void _handleMonitorUserChanged() {
    if (!_disposed) _titleMeta.bump();
  }

  void _detachMonitorCallbacks() {
    if (_backend case final MonitorShellBackend monitor) {
      monitor.setForegroundSession(null);
      if (monitor.onUserChanged == _handleMonitorUserChanged) {
        monitor.onUserChanged = null;
      }
    }
  }

  void _syncMoshCursor(MoshShellSession mosh) {
    mosh.syncCursor(
      row: terminal.buffer.cursorY,
      col: terminal.buffer.cursorX,
      cols: terminal.viewWidth,
      rows: terminal.viewHeight,
      inAltScreen: terminal.isUsingAltBuffer,
    );
  }

  void _detachMoshCallbacks() {
    if (_foreground case final MoshShellSession prev) {
      prev
        ..onPrediction = null
        ..onLinkStatus = null;
    }
    if (!_disposed) {
      predictionOverlay.value = TerminalPredictionOverlay.empty;
      moshLinkStatus.value = null;
    }
  }

  Future<void> _awaitDone(ShellSession session) async {
    await session.done;
    if (!identical(_foreground, session)) return;
    // Held back, the end of what it printed is still on its way.
    if (_outputPaused) {
      _resumeOutput();
      await Future.wait(_outputEnds).timeout(
        _endTimeout,
        onTimeout: () => const [],
      );
      if (!identical(_foreground, session)) return;
    }
    _detachMoshCallbacks();
    _detachMonitorCallbacks();
    terminal.onOutput = null;
    terminal.onResize = null;
    _pendingTerminalInputs.clear();
    _foreground = null;
    if (!_disposed) _foregroundActive.value = false;
    drainOutput();
    status.shell.processExited();
    // Not the panes': a tmux client ends with the link too, and the reconnect
    // that follows finds them running. The next shell bound decides — a tmux
    // refresh keeps the live ones, a plain shell clears them.
    onForegroundDone?.call(session);
  }

  /// Drops the foreground shell without touching the source behind it, which
  /// is what a reconnect and a tmux switch both want.
  void unbindForeground() {
    _detachMoshCallbacks();
    _detachMonitorCallbacks();
    terminal.onOutput = null;
    terminal.onResize = null;
    _pendingTerminalInputs.clear();
    _foreground = null;
    if (!_disposed) _foregroundActive.value = false;
    _cancelOutputSubscriptions();
  }

  /// Drops the shell and the source behind it, whoever it belongs to. For a
  /// source already known to be dead — a failed reconnect, a lost link.
  void closeBackend() {
    unbindForeground();
    final closing = _backend;
    _backend = null;
    _ownsBackend = false;
    _backendAdopted = false;
    try {
      closing?.close();
    } catch (e, st) {
      Loggers.app.warning('Failed to close shell backend', e, st);
    }
  }

  /// Lets go of the shell and the source behind it after a failure: a
  /// failed open or reconnect, or the start of a reconnect.
  ///
  /// The shell always goes, and so does [unbound], one opened for the
  /// foreground but never bound to it. The source is closed when this session
  /// opened it, or when it is borrowed and not [alive]: a dead connection
  /// left open would be adopted again by the next attempt, and closing it is
  /// what makes the status poller dial a new one. A borrowed connection that
  /// still answers keeps serving the poller and other tabs (#1782).
  void dropBackend({required bool alive, ShellSession? unbound}) {
    for (final shell in [_foreground, unbound]) {
      if (shell is TmuxControlShellSession && identical(tmux.client, shell.client)) {
        tmux.detach();
      }
      try {
        shell?.close();
      } catch (e, st) {
        Loggers.app.warning('Failed to close shell', e, st);
      }
    }
    unbindForeground();
    if (_ownsBackend || !alive) {
      closeBackend();
    } else {
      _backend = null;
      _backendAdopted = false;
    }
  }

  /// Probes whether the currently installed [backend] answers a keep-alive ping.
  Future<bool> probeBackendAlive({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final current = backend;
    if (current == null || current.isClosed) return false;
    try {
      await current.ping().timeout(timeout);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Ensures a healthy [backend] is connected and executes [action] (such as
  /// opening a shell, attaching tmux, or opening an exec channel), handling:
  /// - Optional health probing of an adopted backend before dispatching [action].
  /// - Liveness probing and [dropBackend] (`alive:`) on failure so a healthy
  ///   shared SSH client stays alive while a dead one is closed.
  /// - Single-pass recovery from a failed adopted backend onto a fresh
  ///   connection, and pre-shell transport-exclusion failover across configured
  ///   transports when permitted.
  Future<T> runWithBackendFailover<T>({
    required Future<T> Function() action,
    Future<ShellBackend?> Function(
      Set<ServerTransport> excludeTransports, {
      required bool allowAdoptMonitor,
      required bool allowAdoptShared,
    })?
    connectBackend,
    MonitorAccess? granted,
    MonitorCapabilities? agentCapabilities,
    ServerTransport? activeTransport,
    BuildContext? Function()? context,
    void Function(MonitorCapabilities caps)? onAgentCapabilities,
    void Function(
      ServerTransport transport, {
      Set<ServerTransport> excluded,
    })?
    onTransportConnected,
    void Function()? onConnecting,
    void Function()? onBackendReady,
    bool Function()? isActive,
    bool checkAdoptedHealth = false,
    bool allowTransportFailover = true,
    bool Function(Object error)? canRetryActionError,
    bool dropOnError = true,
    Duration pingTimeout = const Duration(seconds: 2),
    void Function(Object error, StackTrace stackTrace)? onAttemptError,
  }) async {
    bool active() => !isClosed && (isActive?.call() ?? true);

    final excluded = <ServerTransport>{};
    var allowAdoptMonitor = true;
    var allowAdoptShared = true;
    var recoveredAdopted = false;
    final server = spi;
    final hasFallback =
        server != null &&
        pin == null &&
        SpiRouteQuery.fallbackTransportOf(server) != null;

    while (true) {
      if (!active()) throw const TerminalSessionClosed();

      var inAction = false;
      var pingFailedOnAdopted = false;
      var wasAdopted = hasAdoptedBackend;
      try {
        final current = backend;
        if (current != null && current.isClosed) {
          dropBackend(alive: false);
          wasAdopted = false;
        }
        if (backend == null) {
          wasAdopted = false;
          onConnecting?.call();
          if (connectBackend != null) {
            await connectBackend(
              Set<ServerTransport>.unmodifiable(excluded),
              allowAdoptMonitor: allowAdoptMonitor,
              allowAdoptShared: allowAdoptShared,
            );
          } else {
            await connect(
              granted: granted,
              agentCapabilities: agentCapabilities,
              activeTransport: activeTransport,
              excludeTransports: excluded,
              context: context?.call(),
              onAgentCapabilities: onAgentCapabilities,
              onTransportConnected: onTransportConnected == null
                  ? null
                  : (t) => onTransportConnected(
                      t,
                      excluded: Set<ServerTransport>.unmodifiable(excluded),
                    ),
            );
          }
          if (!active()) throw const TerminalSessionClosed();
          wasAdopted = hasAdoptedBackend;
        } else if (checkAdoptedHealth && wasAdopted) {
          try {
            await backend!.ping().timeout(pingTimeout);
          } catch (_) {
            pingFailedOnAdopted = true;
            rethrow;
          }
          if (!active()) throw const TerminalSessionClosed();
        }

        onBackendReady?.call();
        inAction = true;
        return await action();
      } catch (error, stackTrace) {
        onAttemptError?.call(error, stackTrace);
        if (!active()) {
          if (isClosed) throw const TerminalSessionClosed();
          rethrow;
        }

        final failedTransport = backendTransport;
        final blocked =
            isTransportFailoverBlocked(error) ||
            error is TerminalSessionClosed ||
            pin != null;

        var shouldRetry = false;
        if (!blocked) {
          if (!inAction) {
            // Connect or adopted-health-probe failure.
            if (pingFailedOnAdopted && wasAdopted && !recoveredAdopted) {
              recoveredAdopted = true;
              allowAdoptShared = false;
              allowAdoptMonitor = false;
              shouldRetry = true;
            } else if (error is! TimeoutException &&
                !(error is MonitorHttpErr &&
                    error.type == MonitorHttpErrType.invalidResponse)) {
              if (wasAdopted && !recoveredAdopted) {
                recoveredAdopted = true;
                allowAdoptShared = false;
                allowAdoptMonitor = false;
                shouldRetry = true;
              } else if (allowTransportFailover &&
                  hasFallback &&
                  failedTransport != null &&
                  !excluded.contains(failedTransport)) {
                final nextExcluded = {...excluded, failedTransport};
                final remaining = SpiRouteQuery.orderedTransportsOf(
                  server,
                  allowed: const {
                    ServerTransport.ssh,
                    ServerTransport.monitorHttp,
                  }.difference(nextExcluded),
                );
                if (remaining.isNotEmpty) {
                  excluded.add(failedTransport);
                  allowAdoptShared = false;
                  allowAdoptMonitor = false;
                  shouldRetry = true;
                }
              }
            }
          } else if (canRetryActionError == null || canRetryActionError(error)) {
            // Pre-shell / channel-open action failure.
            final preferExcludeMonitor =
                wasAdopted &&
                failedTransport == ServerTransport.monitorHttp &&
                allowTransportFailover &&
                hasFallback;
            if (wasAdopted && !recoveredAdopted && !preferExcludeMonitor) {
              recoveredAdopted = true;
              allowAdoptShared = false;
              allowAdoptMonitor = false;
              shouldRetry = true;
            } else if (allowTransportFailover &&
                hasFallback &&
                failedTransport != null &&
                !excluded.contains(failedTransport)) {
              final nextExcluded = {...excluded, failedTransport};
              final remaining = SpiRouteQuery.orderedTransportsOf(
                server,
                allowed: const {
                  ServerTransport.ssh,
                  ServerTransport.monitorHttp,
                }.difference(nextExcluded),
              );
              if (remaining.isNotEmpty) {
                excluded.add(failedTransport);
                allowAdoptShared = false;
                allowAdoptMonitor = false;
                shouldRetry = true;
              }
            }
          }
        }

        if (shouldRetry && !allowTransportFailover && failedTransport != null) {
          // When transport failover is disabled (e.g. retrying an SSH `execute`
          // call after adopted-channel exhaustion), restrict reconnection to
          // `failedTransport` so `connect` never falls back to a different
          // backend type such as `MonitorShellBackend`.
          for (final t in const {
            ServerTransport.ssh,
            ServerTransport.monitorHttp,
          }) {
            if (t != failedTransport) excluded.add(t);
          }
        }

        if (shouldRetry || dropOnError) {
          final alive = pingFailedOnAdopted
              ? false
              : await probeBackendAlive(timeout: pingTimeout);
          if (!active()) {
            if (isClosed) throw const TerminalSessionClosed();
            rethrow;
          }
          dropBackend(alive: alive);
        }

        if (shouldRetry) continue;
        rethrow;
      }
    }
  }

  /// Ends the session: the shell goes, and the connection with it when this
  /// session is the one that opened it. See [_ownsBackend].
  void close() {
    // Teardown is where one of the open reports puts the crash: a swipe back,
    // a white terminal, and then the app going. A crumb on the way in tells a
    // later stack trace whether that had started.
    Diag.crumb(
      SbDiag.terminal,
      'close',
      data: {'session': Redact.id(source.id), 'owns': '$_ownsBackend'},
    );
    _closes++;
    if (_dialCancels.isNotEmpty) {
      final cancels = List<DialCancel>.of(_dialCancels);
      _dialCancels.clear();
      for (final c in cancels) {
        c.cancel();
      }
    }
    final foreground = _foreground;
    if (foreground != null) {
      try {
        foreground.close();
      } catch (e, st) {
        Loggers.app.warning('Failed to close foreground shell', e, st);
      }
    }
    if (_ownsBackend) {
      closeBackend();
    } else {
      unbindForeground();
    }
    dispose();
  }

  /// Releases what this object holds without touching the connection. Only
  /// for the end of the session ([close]): a page showing a session its tab
  /// holds leaves it running, output and tmux client included.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final wasTold = _told;
    terminal.onTitleChange = null;
    terminal.onPrivateOSC = null;
    terminal.onStatus = null;
    terminal.removeInputListener(_handleTerminalInput);
    _pendingTerminalInputs.clear();
    tmux.activePaneMeta.removeListener(_handleTmuxPaneMetaChanged);
    colorScheme.removeListener(_syncColorScheme);
    _flushTimer?.cancel();
    _flushTimer = null;
    _cancelOutputSubscriptions();
    status.dispose();
    _titleMeta.dispose();
    _foregroundActive.dispose();
    _outputListeners.clear();
    _typedListeners.clear();
    // A Mosh session still running would write to them after this.
    _detachMoshCallbacks();
    predictionOverlay.dispose();
    moshLinkStatus.dispose();
    unawaited(tmux.disposeClient());
    if (wasTold) {
      onSessionClosed?.call(_pluginServerId);
    }
  }

  // — Output ————————————————————————————————————————————————————————

  static const _flushInterval = Duration(milliseconds: 16);
  static const _flushCharLimit = 32768;

  /// How long one flush may keep writing, out of a frame's 16 ms.
  static const _flushBudget = Duration(milliseconds: 6);

  /// Output waiting to be written at which a [PausableShell] is paused, and
  /// that at which it goes on. An SSH channel's window, 2 MiB, may arrive on
  /// top of it: together what is still drawn after Ctrl+C.
  static const _pauseAt = 256 * 1024;
  static const _resumeAt = 64 * 1024;
  static const _endTimeout = Duration(seconds: 5);
  static const _tailCharLimit = 8192;
  static const _screenTextLineLimit = 256;

  final _buffer = TerminalOutputBuffer();
  Timer? _flushTimer;
  final List<StreamSubscription<ShellOutput>> _subscriptions = [];

  /// One for each of [_subscriptions], done when its stream is.
  final List<Future<void>> _outputEnds = [];
  bool _outputPaused = false;
  final _tailChunks = ListQueue<String>();
  int _tailLength = 0;

  /// The last of what the shell printed, as text.
  ///
  /// Read rather than the terminal's own buffer where the *raw* bytes matter:
  /// a prompt that ends without a newline has not been laid out yet.
  String get outputTail {
    if (_tailChunks.isEmpty) return '';
    if (_tailChunks.length == 1) {
      final only = _tailChunks.first;
      return only.length <= _tailCharLimit
          ? only
          : only.substring(only.length - _tailCharLimit);
    }
    final joined = _tailChunks.join();
    final trimmed = joined.length <= _tailCharLimit
        ? joined
        : joined.substring(joined.length - _tailCharLimit);
    _tailChunks
      ..clear()
      ..add(trimmed);
    _tailLength = trimmed.length;
    return trimmed;
  }

  void clearOutputTail() {
    _tailChunks.clear();
    _tailLength = 0;
  }

  /// The end of what the terminal shows, as the emulator laid it out.
  ///
  /// For a reader that wants what the user is looking at, such as the Agent.
  /// [outputTail] is the bytes as the shell sent them: colours, window titles
  /// and cursor moves arrive as escape sequences, a prompt that redraws itself
  /// is there once per redraw, and an autosuggestion printed and then erased
  /// reads as typed. Behind [outputTail] by at most one flush.
  String get screenText {
    final buffer = terminal.buffer;
    if (buffer.height == 0) return '';
    final last = buffer.height - 1;
    final text = buffer
        .getText(
          BufferRangeLine(
            CellOffset(0, math.max(0, last - _screenTextLineLimit)),
            // One past the last column: the end of a line range is exclusive.
            CellOffset(buffer.viewWidth, last),
          ),
        )
        .trim();
    if (text.length <= _tailCharLimit) return text;
    // Cut on a line boundary, so what is kept does not start mid-line.
    final cut = text.indexOf('\n', text.length - _tailCharLimit);
    return cut < 0
        ? text.substring(text.length - _tailCharLimit)
        : text.substring(cut + 1);
  }

  void writeLn(String line) => terminal.write('$line\r\n');

  /// Told what is typed into this terminal — keys, pastes — and nothing the
  /// terminal sends by itself. For a host mirroring one terminal's input into
  /// others (a workspace's synchronized input).
  ///
  /// Keyed by the listener rather than one callback: whoever listens takes
  /// back only its own, so two of them never undo each other. The value is
  /// whether it leaves out what the app types — see [typeAsApp].
  final _typedListeners = <void Function(String data), bool>{};

  /// [keysOnly]: not told of what the app types by itself ([typeAsApp]).
  void addTypedListener(
    void Function(String data) listener, {
    bool keysOnly = false,
  }) => _typedListeners[listener] = keysOnly;

  void removeTypedListener(void Function(String data) listener) =>
      _typedListeners.remove(listener);

  final _outputListeners = <void Function(String data)>{};

  void addOutputListener(void Function(String data) listener) =>
      _outputListeners.add(listener);

  void removeOutputListener(void Function(String data) listener) =>
      _outputListeners.remove(listener);

  /// Whether [terminal] is being given the shell's output (used by Mosh
  /// prediction flush).
  bool _writingOutput = false;

  /// Pending payloads pushed by [Terminal.addInputListener] right before
  /// `Terminal._input()` invokes `terminal.onOutput`. Using a stack preserves
  /// outer input across re-entrant `Terminal._input()` calls (e.g. IME
  /// composition flush) while filtering unsolicited replies (`?1004`, `?2031`,
  /// DA/CPR).
  final _pendingTerminalInputs = <String>[];

  void _handleTerminalInput(String data) {
    if (terminal.onOutput != null) _pendingTerminalInputs.add(data);
  }

  /// Whether [typeAsApp] is typing.
  bool _typingAsApp = false;

  /// Runs [type], which types into [terminal] something that is for this
  /// shell alone and that no key was pressed for: a saved password, a snippet
  /// that runs on connect. A mirror of the input (`keysOnly`) is not told, so
  /// it never reaches another server. [type] does not wait for anything: a
  /// key pressed meanwhile would be left out too.
  void typeAsApp(void Function() type) {
    final outer = _typingAsApp;
    _typingAsApp = true;
    try {
      type();
    } finally {
      _typingAsApp = outer;
    }
  }

  /// [data] to the shell as if typed here, without telling the typed
  /// listeners: the other end of a mirror, which must not echo it back.
  void sendTyped(String data) {
    final shell = _foreground;
    if (shell == null) return;
    try {
      if (shell is MoshShellSession) {
        drainOutput();
        _syncMoshCursor(shell);
      }
      shell.write(utf8.encode(data));
    } on MoshException catch (e) {
      Loggers.app.warning('Mirrored Mosh input rejected: ${e.message}');
      onMoshWriteError?.call(e);
    } catch (e) {
      Loggers.app.info('Mirrored input not sent: $e');
    }
  }

  void _listen(Stream<ShellOutput>? stream) {
    if (stream == null) return;
    final decoded = StringBuffer();
    ByteConversionSink decoder() => const Utf8Decoder(
      allowMalformed: true,
    ).startChunkedConversion(StringConversionSink.fromStringSink(decoded));
    var utf8Sink = decoder();
    String take() {
      final text = decoded.toString();
      decoded.clear();
      return text;
    }

    final ended = Completer<void>();
    final subscription = stream.listen(
      (chunk) {
        // A character left unfinished before a redraw is one it erases.
        if (chunk.redraw) utf8Sink = decoder();
        utf8Sink.add(chunk.data);
        final text = take();
        if (chunk.redraw) {
          if (chunk.switched) onSwitched?.call();
          _buffer.addRedraw(text);
          _appendTail(text);
          _scheduleFlush();
        } else if (text.isNotEmpty) {
          _queue(text);
        }
      },
      onError: (Object error, StackTrace stack) {
        Loggers.root.warning('Error in shell stream', error, stack);
      },
      onDone: () {
        utf8Sink.close();
        final text = take();
        if (text.isNotEmpty) _queue(text);
        ended.complete();
      },
      cancelOnError: false,
    );
    _subscriptions.add(subscription);
    _outputEnds.add(ended.future);
  }

  void _cancelOutputSubscriptions() {
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    _subscriptions.clear();
    _outputEnds.clear();
    _outputPaused = false;
  }

  void _pauseOutput() {
    if (_outputPaused || _foreground is! PausableShell) return;
    _outputPaused = true;
    for (final subscription in _subscriptions) {
      subscription.pause();
    }
  }

  void _resumeOutput() {
    if (!_outputPaused) return;
    _outputPaused = false;
    for (final subscription in _subscriptions) {
      subscription.resume();
    }
  }

  void _queue(String data) {
    _buffer.add(data);
    _appendTail(data);
    if (_buffer.pendingChars >= _pauseAt) _pauseOutput();
    _scheduleFlush();
  }

  void _appendTail(String data) {
    if (data.isEmpty) return;
    if (_outputListeners.isNotEmpty) {
      for (final listener in [..._outputListeners]) {
        listener(data);
      }
    }
    if (data.length >= _tailCharLimit) {
      _tailChunks
        ..clear()
        ..add(data.substring(data.length - _tailCharLimit));
      _tailLength = _tailCharLimit;
      return;
    }
    _tailChunks.addLast(data);
    _tailLength += data.length;
    while (_tailChunks.length > 1 &&
        _tailLength - _tailChunks.first.length >= _tailCharLimit) {
      _tailLength -= _tailChunks.removeFirst().length;
    }
  }

  void _scheduleFlush() {
    _flushTimer ??= Timer(_flushInterval, _flush);
  }

  void _flush({bool scheduleNext = true}) {
    _flushTimer = null;
    if (!_buffer.hasPending) return;
    final spent = Stopwatch()..start();
    _writingOutput = true;
    try {
      do {
        terminal.write(_buffer.take(_flushCharLimit));
      } while (_buffer.hasPending && spent.elapsed < _flushBudget);
    } finally {
      _writingOutput = false;
      // Whatever a write threw: paused with no flush to come, the terminal
      // would never show anything again.
      if (_buffer.pendingChars <= _resumeAt) _resumeOutput();
      if (scheduleNext && _buffer.hasPending) _scheduleFlush();
    }
    if (_foreground case final MoshShellSession mosh) {
      _syncMoshCursor(mosh);
    }
  }

  /// Writes everything buffered right now, for a reader that cannot wait for
  /// the next frame — the sudo prompt detector, and the end of a shell.
  void drainOutput() {
    _flushTimer?.cancel();
    _flushTimer = null;
    try {
      while (_buffer.hasPending) {
        _flush(scheduleNext: false);
      }
    } finally {
      // Left by a write that threw.
      if (_buffer.hasPending) _scheduleFlush();
    }
  }
}

final class _TerminalTitleMeta extends ChangeNotifier {
  void bump() => notifyListeners();
}
