import 'dart:async';

import 'package:fl_lib/fl_lib.dart' hide Provider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/monitor/monitor_capabilities.dart';
import 'package:server_box/data/model/server/monitor/monitor_overview.dart';
import 'package:server_box/data/model/server/server_exec.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/monitor_release.dart';
import 'package:server_box/data/provider/server/connections.dart';
import 'package:server_box/data/provider/server/monitor_overview.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/provider/server/try_limiter.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/src/rust/api/script.dart' as rust;
import 'package:server_box/view/page/ssh/page/page.dart';

/// Why an agent is offered an update.
sealed class MonitorUpdateReason {
  const MonitorUpdateReason();
}

/// It wants a user name, so this app cannot sign in to it with the password
/// alone.
final class MonitorTooOld extends MonitorUpdateReason {
  const MonitorTooOld();

  @override
  bool operator ==(Object other) => other is MonitorTooOld;

  @override
  int get hashCode => (MonitorTooOld).hashCode;
}

/// It answers, and a newer release is out.
final class MonitorOutdated extends MonitorUpdateReason {
  const MonitorOutdated({required this.running, required this.latest, this.update});

  final String running;
  final String latest;

  /// The agent's own answer (`GET /api/v1/update`); null for one too old to
  /// give it.
  final MonitorUpdate? update;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MonitorOutdated &&
          other.running == running &&
          other.latest == latest &&
          _sameMonitorUpdate(other.update, update);

  @override
  int get hashCode => Object.hash(running, latest, _monitorUpdateHash(update));
}

bool _sameMonitorUpdate(MonitorUpdate? a, MonitorUpdate? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.version == b.version &&
      a.latest == b.latest &&
      a.outdated == b.outdated &&
      a.install == b.install &&
      a.command == b.command &&
      a.needsPassword == b.needsPassword &&
      a.error == b.error;
}

int _monitorUpdateHash(MonitorUpdate? u) => u == null
    ? 0
    : Object.hash(
        u.version,
        u.latest,
        u.outdated,
        u.install,
        u.command,
        u.needsPassword,
        u.error,
      );

/// Resolved Monitor update prompt for a server, shared by the Monitor tab and
/// the Status detail page so both apply the exact same detection rules.
final class MonitorUpdatePrompt {
  const MonitorUpdatePrompt({
    required this.reason,
    this.access,
    this.agentNodeId,
    this.agentGraph,
  });

  final MonitorUpdateReason reason;
  final MonitorAccess? access;
  final String? agentNodeId;
  final RouteGraph? agentGraph;

  bool get isTooOld => reason is MonitorTooOld;

  /// Launches the shared Monitor update flow for [spi].
  Future<void> open(BuildContext context, Spi spi) => showMonitorUpdate(
    context,
    spi,
    reason,
    access: access,
    agentNodeId: agentNodeId,
    agentGraph: agentGraph,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MonitorUpdatePrompt &&
          other.reason == reason &&
          other.access == access &&
          other.agentNodeId == agentNodeId &&
          identical(other.agentGraph, agentGraph);

  @override
  int get hashCode =>
      Object.hash(reason, access, agentNodeId, identityHashCode(agentGraph));
}

/// Formats a Monitor version string with a single leading `v` for compact UI.
String formatMonitorVersion(String version) {
  final normalized = normalizeMonitorVersion(version);
  if (normalized.isEmpty) return '';
  return 'v$normalized';
}

/// How the update is run, shared by the update sheet and the detail banner so
/// action labels always match what the sheet can execute.
enum MonitorUpdateWay {
  /// The agent starts it (`POST /update/run`).
  agent,

  /// An agent from before one account starts it through `/exec`, signed in
  /// to with the account name it still wants.
  ///
  /// TODO: remove with `MonitorHttpClient.toUpdate`.
  legacy,

  /// A terminal over SSH.
  ssh,

  /// The command or instructions, for the operator to run.
  shown,
}

/// Resolves which update execution path [showMonitorUpdate] will offer.
MonitorUpdateWay resolveMonitorUpdateWay({
  required Spi spi,
  required MonitorUpdateReason reason,
  MonitorAccess? access,
  ServerTransport? effectiveTransport,
}) {
  final update = switch (reason) {
    MonitorOutdated(:final update) => update,
    MonitorTooOld() => null,
  };
  final install = update?.install ?? MonitorInstall.other;
  if (install == MonitorInstall.container || install == MonitorInstall.nix) {
    return MonitorUpdateWay.shown;
  }
  final hasMonitor = SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor);
  final hasSsh = SpiRouteQuery.hasEnabledKind(spi, NodeKind.ssh);
  final transport = effectiveTransport ?? SpiRouteQuery.primaryTransportOf(spi);
  final monitorActive = transport == ServerTransport.monitorHttp;
  if (update != null &&
      install == MonitorInstall.script &&
      hasMonitor &&
      (access?.ok == true || (access == null && (!hasSsh || monitorActive)))) {
    return MonitorUpdateWay.agent;
  }
  if (reason is MonitorTooOld &&
      hasMonitor &&
      SpiRouteQuery.directMonitorEndpointsOf(spi).isNotEmpty &&
      (!hasSsh || monitorActive)) {
    return MonitorUpdateWay.legacy;
  }
  if (hasSsh) return MonitorUpdateWay.ssh;
  return MonitorUpdateWay.shown;
}

/// Picks the newer of the capabilities version and `/update` version when an
/// in-place upgrade causes one cache to refresh ahead of the other.
String _effectiveRunningVersion(String capVersion, String? updateVersion) {
  if (updateVersion == null || updateVersion.isEmpty) return capVersion;
  if (normalizeMonitorVersion(capVersion) ==
      normalizeMonitorVersion(updateVersion)) {
    return capVersion;
  }
  return monitorOutdated(capVersion, updateVersion) ? updateVersion : capVersion;
}

/// Whether [serverId]'s Monitor agent should offer an update, and the context
/// needed to run it via [showMonitorUpdate].
///
/// Uses the agent's own `GET /api/v1/update` reading when supported, and falls
/// back to [monitorLatestReleaseProvider] for agents too old to offer `/update`
/// or unable to reach GitHub themselves.
final monitorAgentUpdateProvider = Provider.autoDispose
    .family<MonitorUpdatePrompt?, String>((ref, serverId) {
      final tooOld = ref.watch(
        serverProvider(serverId).select((s) {
          final err = s.status.err;
          return err is MonitorHttpErr &&
              err.type == MonitorHttpErrType.agentTooOld;
        }),
      );
      if (tooOld) {
        return const MonitorUpdatePrompt(reason: MonitorTooOld());
      }

      final agent = ref.watch(
        serverProvider(serverId).select((s) {
          final caps = s.agentCapabilities;
          if (caps == null) return null;
          return (
            version: caps.version ?? s.agentVersion,
            offersUpdate: caps.features.contains(MonitorFeature.update),
            access: caps.access,
          );
        }),
      );
      final version = agent?.version;
      if (agent == null || version == null || version.isEmpty) return null;

      MonitorUpdate? update;
      String? updateNodeId;
      RouteGraph? updateGraph;
      var overviewFailed = false;
      if (agent.offersUpdate) {
        final overview = ref.watch(
          monitorOverviewProvider(serverId).select(
            (s) => (
              update: s.update,
              nodeId: s.updateNodeId,
              graph: s.updateGraph,
              failed: s.error != null,
            ),
          ),
        );
        update = overview.update;
        updateNodeId = overview.nodeId;
        updateGraph = overview.graph;
        overviewFailed = overview.failed;
      }

      final effectiveRunning = _effectiveRunningVersion(
        version,
        update?.version,
      );

      final agentLatest = update?.latest;
      if (agentLatest != null) {
        final sameVersion =
            normalizeMonitorVersion(update!.version) ==
            normalizeMonitorVersion(effectiveRunning);
        final isOutdated = sameVersion
            ? update.outdated
            : monitorOutdated(effectiveRunning, agentLatest);
        if (!isOutdated) return null;
        return MonitorUpdatePrompt(
          reason: MonitorOutdated(
            running: effectiveRunning,
            latest: agentLatest,
            update: update,
          ),
          access: agent.access,
          agentNodeId: updateNodeId,
          agentGraph: updateGraph,
        );
      }

      // Wait for an update-capable agent's first `/update` response instead of
      // hitting GitHub immediately on mount; fall back once that read fails.
      if (agent.offersUpdate && update == null && !overviewFailed) return null;

      final appLatest = ref.watch(monitorLatestReleaseProvider).value;
      if (appLatest == null || !monitorOutdated(effectiveRunning, appLatest)) {
        return null;
      }
      return MonitorUpdatePrompt(
        reason: MonitorOutdated(
          running: effectiveRunning,
          latest: appLatest,
          update: update,
        ),
        access: agent.access,
        agentNodeId: updateNodeId,
        agentGraph: updateGraph,
      );
    });

/// How to update [spi]'s agent, and doing it.
///
/// Over the agent the update is the agent's to run (`POST /update/run`, or,
/// for one too old for that, the same starter through its `/exec`:
/// `sbm_parser::monitor_agent::start_update_script`): it runs apart from the
/// agent, so the restart that ends every connection through the agent does
/// not end it, and this dialog follows its log across the restart. Over SSH
/// the command runs in a terminal, which the restart leaves alone. A
/// container or a NixOS module is updated its own way, said instead.
Future<void> showMonitorUpdate(
  BuildContext context,
  Spi spi,
  MonitorUpdateReason reason, {
  MonitorAccess? access,
  String? agentNodeId,
  RouteGraph? agentGraph,
}) {
  return context.showSheet<void>(
    title: '${l10n.monitorUpdateAgent} · ${spi.name}',
    child: _UpdateDialog(
      spi: spi,
      reason: reason,
      access: access,
      agentNodeId: agentNodeId,
      agentGraph: agentGraph,
    ),
  );
}

/// How the update is run (internal alias to [MonitorUpdateWay]).
typedef _Way = MonitorUpdateWay;

enum _Phase { idle, starting, running, ended }

const _unset = Object();

final class _UpdateDialogKey {
  const _UpdateDialogKey({required this.initialAskPassword});
  final bool initialAskPassword;
}

final class _UpdateDialogStateData {
  final bool askPassword;
  final _Phase phase;
  final String? error;
  final MonitorUpdateRun? run;
  final String? version;
  final bool away;

  const _UpdateDialogStateData({
    required this.askPassword,
    this.phase = _Phase.idle,
    this.error,
    this.run,
    this.version,
    this.away = false,
  });

  _UpdateDialogStateData copyWith({
    bool? askPassword,
    _Phase? phase,
    Object? error = _unset,
    Object? run = _unset,
    Object? version = _unset,
    bool? away,
  }) => _UpdateDialogStateData(
    askPassword: askPassword ?? this.askPassword,
    phase: phase ?? this.phase,
    error: identical(error, _unset) ? this.error : error as String?,
    run: identical(run, _unset) ? this.run : run as MonitorUpdateRun?,
    version: identical(version, _unset) ? this.version : version as String?,
    away: away ?? this.away,
  );
}

final _updateDialogProvider = NotifierProvider.autoDispose
    .family<_UpdateDialogNotifier, _UpdateDialogStateData, _UpdateDialogKey>(
      _UpdateDialogNotifier.new,
    );

final class _UpdateDialogNotifier extends Notifier<_UpdateDialogStateData> {
  _UpdateDialogNotifier(this._key);
  final _UpdateDialogKey _key;

  /// How often the agent is asked how the update goes.
  static const _every = Duration(seconds: 2);

  /// When to stop waiting for an agent that does not come back.
  static const _giveUp = Duration(minutes: 15);

  MonitorHttpClient? _legacyClient;
  RouteMonitorHolder? _routeHolder;
  Set<String>? _pinnedAgentNodeIds;
  RouteGraph? _pinnedGraph;
  Timer? _timer;
  DateTime? _since;
  var _polling = false;

  @override
  _UpdateDialogStateData build() {
    ref.onDispose(() {
      _timer?.cancel();
      _timer = null;
      _legacyClient?.dispose();
      _legacyClient = null;
      _routeHolder?.release();
      _routeHolder = null;
    });
    return _UpdateDialogStateData(askPassword: _key.initialAskPassword);
  }

  Future<void> start({
    required Spi spi,
    required _Way way,
    required String user,
    required String? password,
    String? agentNodeId,
    RouteGraph? agentGraph,
  }) async {
    if (!SpiRouteQuery.hasEnabledKind(spi, NodeKind.monitor)) return;
    final DirectMonitorEndpoint? legacyDirect;
    if (way == _Way.legacy) {
      legacyDirect = SpiRouteQuery.directMonitorEndpointsOf(spi).firstOrNull;
      if (legacyDirect == null) {
        state = state.copyWith(
          phase: _Phase.idle,
          error: l10n.funcUnavailableFmt(l10n.monitorUpdateNow),
        );
        return;
      }
    } else {
      legacyDirect = null;
    }
    state = state.copyWith(phase: _Phase.starting, error: null);
    _legacyClient?.dispose();
    _legacyClient = null;
    _routeHolder?.release();
    _routeHolder = null;
    // Bind the very first update request to the agent shown in the dialog (when
    // supplied from Overview) and freeze its RouteGraph snapshot so neither
    // retries nor mid-restart sync edits under the same node ID can silently
    // switch startUpdate or status polling to a different agent.
    if (way == _Way.agent && _pinnedAgentNodeIds == null && agentNodeId != null) {
      final frozenGraph = agentGraph ?? RouteDialService.snapshotGraph(spi);
      _pinnedGraph ??= frozenGraph;
      _pinnedAgentNodeIds = SpiRouteQuery.equivalentMonitorAgentNodeIds(
        spi,
        agentNodeId,
        graph: frozenGraph,
      );
    }
    final typedPassword = password == null || password.isEmpty ? null : password;
    Future<void> trigger(String? pwd) async {
      _legacyClient?.dispose();
      _legacyClient = null;
      _routeHolder?.release();
      _routeHolder = null;
      if (way == _Way.legacy) {
        final direct = legacyDirect!;
        final client = _legacyClient = MonitorHttpClient.toUpdate(
          direct.node,
          pwd: direct.pwd,
          legacyUser: user.isEmpty ? null : user,
        );
        final out = await client.exec(
          rust.monitorStartUpdateScript(),
          stdin: pwd == null ? null : '$pwd\n',
        );
        if (out.exitCode == rust.monitorUpdateSudoRefusedExit()) {
          throw const MonitorHttpErr(type: MonitorHttpErrType.sudoRefused);
        }
        if (out.exitCode != 0) {
          throw CommandFailed(
            'update',
            ExecResult(
              exitCode: out.exitCode,
              stdout: out.stdout,
              stderr: out.stderr,
            ),
          );
        }
      } else {
        final holder = _routeHolder = RouteMonitorHolder(
          (cancel) => RouteDialService.acquireMonitor(
            spi,
            graph: _pinnedGraph,
            allowedNodeIds: _pinnedAgentNodeIds,
            cancel: cancel,
          ),
        );
        final lease = await holder.current();
        // Bind retries and reconnects during polling to the exact frozen
        // RouteGraph and agent that received this update request (plus its
        // derived legacy fallback URL, if any), never an independent agent or
        // a later sync edit under the same node ID.
        final frozenGraph =
            _pinnedGraph ??
            lease.connection.dialedGraph ??
            RouteDialService.snapshotGraph(spi);
        _pinnedGraph = frozenGraph;
        _pinnedAgentNodeIds ??= SpiRouteQuery.equivalentMonitorAgentNodeIds(
          spi,
          lease.destination.id,
          graph: frozenGraph,
        );
        await holder.run((c) => c.startUpdate(password: pwd));
      }
    }

    String? attemptedPassword;
    var triedKnown = false;
    try {
      if (typedPassword != null) {
        attemptedPassword = typedPassword;
        await trigger(typedPassword);
        SudoPassword.remember(spi.id, typedPassword);
      } else if (state.askPassword) {
        final known = SudoPassword.known(spi.id);
        if (known != null) {
          triedKnown = true;
          attemptedPassword = known;
          await trigger(known);
        } else {
          await trigger(null);
        }
      } else {
        try {
          await trigger(null);
        } on MonitorHttpErr catch (e) {
          if (e.type != MonitorHttpErrType.sudoRefused) rethrow;
          final known = SudoPassword.known(spi.id);
          if (known == null) rethrow;
          triedKnown = true;
          attemptedPassword = known;
          await trigger(known);
        }
      }
    } on MonitorHttpErr catch (e) {
      if (!ref.mounted) return;
      if (e.type == MonitorHttpErrType.sudoRefused) {
        if (attemptedPassword != null) {
          SudoPassword.forget(spi.id, onlyIf: attemptedPassword);
        }
        // Asked for now where it was not known to be needed (an old agent
        // does not say), and wrong where it was given.
        state = state.copyWith(
          phase: _Phase.idle,
          error: (typedPassword != null || (state.askPassword && !triedKnown))
              ? l10n.monitorUpdateSudoRefused
              : null,
          askPassword: true,
        );
      } else {
        state = state.copyWith(phase: _Phase.idle, error: e.message ?? '$e');
      }
      return;
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(phase: _Phase.idle, error: '$e');
      return;
    }
    if (!ref.mounted) return;
    state = state.copyWith(phase: _Phase.running);
    _since = DateTime.now();
    _timer = Timer.periodic(_every, (_) => unawaited(_poll(spi)));
  }

  Future<void> _poll(Spi spi) async {
    final legacyClient = _legacyClient;
    final routeHolder = _routeHolder;
    if ((legacyClient == null && routeHolder == null) ||
        _polling ||
        !ref.mounted ||
        state.phase != _Phase.running) {
      return;
    }
    _polling = true;
    try {
      final update = routeHolder != null
          ? await routeHolder.run((c) => c.updateStatus())
          : await legacyClient!.updateStatus();
      if (!ref.mounted) return;
      final run = update.run;
      state = state.copyWith(
        away: false,
        run: run ?? state.run,
        version: update.version,
      );
      if (run != null && run.state != MonitorUpdateRunState.running) _end(spi, null);
    } on MonitorHttpErr catch (e) {
      // An agent too old to have `/update` answers 404 until the new one is
      // up; anything else is an agent not answering, mid-restart.
      if (ref.mounted) state = state.copyWith(away: e.type != MonitorHttpErrType.notFound);
    } catch (_) {
      if (ref.mounted) state = state.copyWith(away: true);
    } finally {
      _polling = false;
    }
    final since = _since;
    if (ref.mounted && state.phase == _Phase.running && since != null && DateTime.now().difference(since) > _giveUp) {
      _end(spi, l10n.monitorUpdateNoAnswer);
    }
  }

  void _end(Spi spi, String? error) {
    _timer?.cancel();
    _timer = null;
    state = state.copyWith(phase: _Phase.ended, error: error);
    // The server reconnects now rather than when its back-off allows: its
    // agent is a new one. Clear cached `/capabilities` throttle first so the
    // immediate refresh picks up the upgraded version and features right away.
    if (ref.read(serverProvider(spi.id).exists)) {
      ref.read(serverProvider(spi.id).notifier).invalidateAgentCapabilities();
    }
    TryLimiter.reset(spi.id);
    unawaited(ref.read(serverConnectionsProvider).refresh(spi: spi));
    if (ref.read(monitorOverviewProvider(spi.id).exists)) {
      ref.invalidate(monitorOverviewProvider(spi.id));
    }
  }
}

class _UpdateDialog extends ConsumerStatefulWidget {
  const _UpdateDialog({
    required this.spi,
    required this.reason,
    required this.access,
    this.agentNodeId,
    this.agentGraph,
  });

  final Spi spi;
  final MonitorUpdateReason reason;
  final MonitorAccess? access;
  final String? agentNodeId;
  final RouteGraph? agentGraph;

  @override
  ConsumerState<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends ConsumerState<_UpdateDialog> {
  late final MonitorUpdate? _update = switch (widget.reason) {
    MonitorOutdated(:final update) => update,
    MonitorTooOld() => null,
  };
  late final MonitorInstall _install = _update?.install ?? MonitorInstall.other;
  late final String? _command = switch (_install) {
    MonitorInstall.container || MonitorInstall.nix => null,
    _ => _update?.command ?? rust.monitorUpgradeCommand(),
  };
  late final _Way _way = _pickWay();

  late final _user = TextEditingController(text: 'admin');
  final _password = TextEditingController();
  late final _stateKey = _UpdateDialogKey(initialAskPassword: _update?.needsPassword ?? false);

  ServerState? _readServerState() {
    try {
      return ref.read(serverProvider(widget.spi.id));
    } catch (_) {
      return null;
    }
  }

  _Way _pickWay() {
    final server = _readServerState();
    return resolveMonitorUpdateWay(
      spi: widget.spi,
      reason: widget.reason,
      access: widget.access ?? server?.agentAccess,
      effectiveTransport: server?.effectiveTransport,
    );
  }

  @override
  void dispose() {
    _user.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = ref.watch(_updateDialogProvider(_stateKey));
    final (why, doc) = switch (widget.reason) {
      MonitorTooOld() => (l10n.monitorAgentTooOldBody, Urls.monitorUpgradeDoc),
      MonitorOutdated(:final running, :final latest) => (l10n.monitorAgentOutdatedBody(latest, running), Urls.monitorInstallDoc),
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(why),
                UIs.height13,
                ...switch (s.phase) {
                  _Phase.idle || _Phase.starting => _buildHow(s),
                  _Phase.running || _Phase.ended => _buildProgress(s),
                },
              ],
            ),
          ),
        ),
        UIs.height13,
        OverflowBar(
          alignment: MainAxisAlignment.end,
          spacing: 7,
          children: [
            Btn.text(text: libL10n.doc, onTap: () => doc.launchUrl()),
            Btn.text(text: libL10n.close, onTap: context.popSheet),
            ?_buildAction(s),
          ],
        ),
      ],
    );
  }

  List<Widget> _buildHow(_UpdateDialogStateData s) {
    final command = _command;
    if (command == null) {
      return [Text(_install == MonitorInstall.nix ? l10n.monitorUpdateNix : l10n.monitorUpdateDocker)];
    }
    final error = s.error;
    return [
      if (_way == _Way.agent || _way == _Way.legacy) ...[
        Text(l10n.monitorUpdateAgentHint, style: UIs.text12Grey),
        if (_way == _Way.legacy) ...[
          UIs.height7,
          Input(
            controller: _user,
            type: TextInputType.text,
            label: l10n.monitorUpdateLegacyUser,
            icon: Icons.person,
            suggestion: false,
            noWrap: true,
          ),
          Text(l10n.monitorUpdateLegacyHint, style: UIs.text12Grey),
        ],
        if (s.askPassword) ...[
          UIs.height7,
          Input(
            controller: _password,
            type: TextInputType.visiblePassword,
            obscureText: true,
            label: l10n.monitorUpdateSudoPassword,
            icon: Icons.password,
            suggestion: false,
            noWrap: true,
          ),
          Text(l10n.monitorUpdateSudoHint, style: UIs.text12Grey),
        ],
      ] else ...[
        Text(l10n.monitorUpdateRunHint, style: UIs.text12Grey),
        UIs.height7,
        _CommandBox(command),
        UIs.height13,
        Text(_way == _Way.ssh ? l10n.monitorUpdateSshHint : l10n.monitorUpdateNoSsh, style: UIs.text12Grey),
      ],
      if (_install == MonitorInstall.other && _way != _Way.agent) ...[
        UIs.height7,
        Text(l10n.monitorUpdateDocker, style: UIs.text12Grey),
      ],
      if (error != null) ...[
        UIs.height7,
        Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12)),
      ],
    ];
  }

  bool _canOfferManualFallback(_UpdateDialogStateData s) =>
      s.phase == _Phase.ended &&
      (s.run?.state == MonitorUpdateRunState.failed ||
          s.run?.state == MonitorUpdateRunState.interrupted);

  List<Widget> _buildProgress(_UpdateDialogStateData s) {
    final scheme = Theme.of(context).colorScheme;
    final run = s.run;
    final canFallback = _canOfferManualFallback(s);
    final (Widget icon, String text) = switch ((s.phase, run?.state)) {
      (_Phase.ended, MonitorUpdateRunState.done) => (
        const Icon(Icons.check_circle_outline, color: Colors.green, size: 20),
        l10n.monitorUpdateDone(s.version ?? ''),
      ),
      (_Phase.ended, _) => (Icon(Icons.error_outline, color: scheme.error, size: 20), s.error ?? l10n.monitorUpdateFailed),
      _ => (
        const SizedLoading(18, padding: 0, builder: SizedLoading.circularBuilder),
        s.away ? l10n.monitorUpdateRestarting : l10n.monitorUpdating,
      ),
    };
    final lines = run?.lines ?? const <String>[];
    final command = _command;
    return [
      if (lines.isNotEmpty) ...[
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 220),
          decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(9)),
          padding: const EdgeInsets.all(9),
          child: SingleChildScrollView(
            reverse: true,
            child: SelectableText(lines.join('\n'), style: const TextStyle(fontFamily: 'monospace', fontSize: 11)),
          ),
        ),
        UIs.height13,
      ],
      Row(children: [icon, UIs.width7, Expanded(child: Text(text))]),
      if (canFallback && command != null) ...[
        UIs.height13,
        Text(l10n.monitorUpdateRunHint, style: UIs.text12Grey),
        UIs.height7,
        _CommandBox(command),
      ] else if (s.phase == _Phase.running) ...[
        UIs.height7,
        Text(l10n.monitorUpdateAfter, style: UIs.text12Grey),
      ],
    ];
  }

  Widget _openInTerminalButton(String command) => FilledButton.icon(
    icon: const Icon(Icons.terminal, size: 18),
    label: Text(l10n.monitorUpdateInTerminal),
    onPressed: () {
      final page = context;
      context.popSheet();
      SSHPage.route.go(
        page,
        SshPageArgs(
          source: ServerSource(widget.spi),
          initCmd: command,
          initCmdSudo: command.contains('sudo '),
        ),
      );
    },
  );

  Widget? _buildAction(_UpdateDialogStateData s) {
    final command = _command;
    if (command == null) return null;
    if (s.phase == _Phase.ended) {
      if (_canOfferManualFallback(s) &&
          SpiRouteQuery.hasEnabledKind(widget.spi, NodeKind.ssh)) {
        return _openInTerminalButton(command);
      }
      return null;
    }
    if (s.phase != _Phase.idle && s.phase != _Phase.starting) return null;
    return switch (_way) {
      _Way.agent || _Way.legacy => FilledButton.icon(
        icon: s.phase == _Phase.starting
            ? const SizedLoading(16, padding: 0, builder: SizedLoading.circularBuilder)
            : const Icon(Icons.system_update_alt, size: 18),
        label: Text(l10n.monitorUpdateNow),
        onPressed: s.phase == _Phase.starting
            ? null
            : () => unawaited(
                ref.read(_updateDialogProvider(_stateKey).notifier).start(
                  spi: widget.spi,
                  way: _way,
                  user: _user.text.trim(),
                  password: s.askPassword ? _password.text : null,
                  agentNodeId: widget.agentNodeId,
                  agentGraph: widget.agentGraph,
                ),
              ),
      ),
      _Way.ssh => _openInTerminalButton(command),
      _Way.shown => null,
    };
  }
}

class _CommandBox extends StatelessWidget {
  const _CommandBox(this.command);

  final String command;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(9),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(13, 9, 5, 9),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: SelectableText(
                command,
                maxLines: 6,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
            Btn.icon(
              icon: const Icon(Icons.copy, size: 18),
              text: libL10n.copy,
              onTap: () => Pfs.copy(command),
            ),
          ],
        ),
      ),
    );
  }
}
