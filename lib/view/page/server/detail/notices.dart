part of 'view.dart';

// --- A machine with nothing to show, and what went wrong ---

extension on _ServerDetailPageState {
  /// A server with nothing to show, and why.
  ///
  /// One shape for every reason — cannot connect, waiting for permission to
  /// use a plaintext address, answered with nothing: a glyph, a sentence, the
  /// machine's own words underneath, and the actions that change the answer.
  /// The row of things to do stays where it is, greyed: it is not that the
  /// entries went away, it is that nothing can be done through a connection
  /// that is not there, and the positions are worth keeping.
  ///
  /// The words are [ServerCardNotice] at the far end of its movement: a card
  /// that failed draws the same block, and grows it into this — see
  /// [ServerNoticeForm.page]. The actions are this page's own, and come in
  /// under it the way the facts come in beside the readings.
  Widget _buildNothingYet(ServerState srv) {
    final linkedBmc = ref.watch(
      bmcTargetsProvider.select((s) => s.forServer(srv.spi.id)),
    );
    final bmcState = linkedBmc != null && linkedBmc.isComplete
        ? ref.watch(bmcProvider(linkedBmc.id))
        : null;
    final bmcPower =
        bmcState != null && bmcState.failure == null && bmcState.hasData
        ? bmcState.powerState
        : null;
    final rawNotice = ServerNotice.of(srv, bmcPower: bmcPower);
    // When the agent is too old, this page offers the update button directly
    // underneath, so don't repeat the tip pointing back to the Monitor tab.
    final notice =
        rawNotice.kind == ServerNoticeKind.failed && _isMonitorTooOld(srv)
        ? ServerNotice(
            kind: rawNotice.kind,
            glyph: Icons.system_update_alt,
            title: srv.status.err?.message ?? rawNotice.title,
            hint: rawNotice.hint,
          )
        : rawNotice;
    final bmcCard = _buildBmc(srv);

    final showTopStrip =
        widget.hostTopFuncStrip && serverDetailFuncBtns(srv).entries.isNotEmpty;
    final topStripH = showTopStrip ? topFuncStripHeightOf(context) : 0.0;
    return _hosted(
      srv,
      Stack(
        children: [
          ListView(
            // The readings page's inset, so the block a card grows into is
            // in the same box whichever page it finds; the notice's own 26
            // is on the block — see [ServerCardSizes.noticeInset].
            padding: EdgeInsets.fromLTRB(
              13,
              topStripH + 4,
              13,
              (widget.bare ? 0 : _kFuncBarInset) +
                  26 +
                  MediaQuery.paddingOf(context).bottom,
            ),
            children: [
              _handed(
                ServerCardNotice(
                  notice: notice,
                  form: ServerNoticeForm.page,
                  openness: 1,
                ),
                byCard: ServerNotice.onCard(srv, bmcPower: bmcPower) != null,
                from: const Offset(0, 24),
              ),
              _entering(
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 13),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      UIs.height13,
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 9,
                        runSpacing: 9,
                        children: _actionsOf(
                          srv,
                          notice,
                          linkedBmc: linkedBmc,
                          bmcState: bmcState,
                        ),
                      ),
                      if (notice.hint.isNotEmpty) ...[
                        UIs.height13,
                        Text(
                          notice.hint,
                          textAlign: TextAlign.center,
                          style: UIs.text11Grey,
                        ),
                      ],
                    ],
                  ),
                ),
                from: const Offset(0, 24),
              ),
              if (bmcCard != null) ...[
                UIs.height13,
                _entering(bmcCard, from: const Offset(0, 24)),
              ],
            ],
          ),
          // Not when the tab is the host: it floats one of its own above
          // this, which is what keeps the row still while the machine on
          // screen changes.
          if (!widget.bare)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: ServerFuncBar(
                spi: srv.spi,
                btns: serverDetailFuncBtns(srv).entries,
                targetOs: knownServerOs(
                  srv.status,
                  isLocal: SpiRouteQuery.isLocalServer(srv.spi),
                ),
                hasShellAccess: ServerCapabilities.ofSpi(
                  srv.spi,
                  granted: srv.agentAccess,
                ).shell,
              ),
            ),
        ],
      ),
    );
  }

  /// What changes the answer, for the state [notice] found the machine in.
  List<Widget> _actionsOf(
    ServerState srv,
    ServerNotice notice, {
    BmcTarget? linkedBmc,
    BmcState? bmcState,
  }) {
    final retry = Btn.elevated(
      text: libL10n.retry,
      icon: const Icon(Icons.refresh, size: 18),
      // The icon variant lays its row out at max size, so without this the
      // button fills whatever it is given and reads as a list row.
      mainAxisSize: MainAxisSize.min,
      gap: 8,
      onTap: () => _reconnect(srv),
    );
    final edit = Btn.text(
      text: libL10n.edit,
      onTap: () => ServerEditPage.route.go(
        context,
        args: ServerEditArgs(srv.spi),
      ),
    );

    final system = bmcState != null && bmcState.failure == null
        ? bmcState.topology?.system
        : null;
    final canPowerOn =
        linkedBmc != null &&
        system != null &&
        bmcPlan(system: system, intent: PowerIntent.on_) != null;

    return switch (notice.kind) {
      ServerNoticeKind.poweredOff => [
        if (canPowerOn)
          Btn.elevated(
            text: l10n.bmcPowerOnAction,
            icon: const Icon(Icons.power_settings_new, size: 18),
            mainAxisSize: MainAxisSize.min,
            gap: 8,
            onTap: bmcState!.isPowering
                ? null
                : () {
                    final expected = ref
                        .read(bmcProvider(linkedBmc.id).notifier)
                        .plan(PowerIntent.on_);
                    if (expected == null) return;
                    unawaited(
                      confirmAndRunBmcPowerOn(
                        context: context,
                        ref: ref,
                        target: linkedBmc,
                        run: () => ref
                            .read(bmcProvider(linkedBmc.id).notifier)
                            .power(PowerIntent.on_, expectedRequest: expected),
                      ),
                    );
                  },
          ),
        retry,
        edit,
      ],
      ServerNoticeKind.plainHttp => [
        Btn.elevated(
          // Says what it does to what: the switch it flips is this server's
          // and not a default, which is the question anyone reading this
          // screen is asking.
          text: l10n.allowForThisServer,
          icon: const Icon(Icons.lock_open, size: 18),
          mainAxisSize: MainAxisSize.min,
          gap: 8,
          onTap: () => _allowInsecure(srv),
        ),
        edit,
      ],
      ServerNoticeKind.failed => [
        if (_isMonitorTooOld(srv)) ...[
          Btn.elevated(
            text: l10n.monitorUpdateAgent,
            icon: const Icon(Icons.system_update_alt, size: 18),
            mainAxisSize: MainAxisSize.min,
            gap: 8,
            onTap: () => unawaited(
              showMonitorUpdate(context, srv.spi, const MonitorTooOld()),
            ),
          ),
          Btn.text(
            text: libL10n.retry,
            onTap: () => _reconnect(srv),
          ),
        ] else if (srv.needsPasswordChange) ...[
          Btn.elevated(
            text: libL10n.terminal,
            icon: const Icon(Icons.terminal, size: 18),
            mainAxisSize: MainAxisSize.min,
            gap: 8,
            onTap: () => _openTerminal(srv),
          ),
          Btn.text(
            text: libL10n.retry,
            onTap: () => _reconnect(srv),
          ),
        ] else if (srv.certRefusal case final err?)
          Btn.elevated(
            text: l10n.remoteDesktopTrustCertificate,
            icon: const Icon(Icons.verified_user, size: 18),
            mainAxisSize: MainAxisSize.min,
            gap: 8,
            onTap: () => trustMonitorCert(context, ref, srv, err),
          )
        else
          retry,
        // The title above is the error's own line; this is everything
        // around it — what the app was doing, and the copy button a bug
        // report needs.
        if (srv.status.err case final err?)
          Btn.text(
            text: l10n.viewError,
            onTap: () => _showErrDetail(srv, err),
          ),
        // A plaintext fallback, unused until allowed — see `ServerNotice.of`.
        if (SpiRouteQuery.insecureMonitorEndpointOf(srv.spi) != null)
          Btn.text(
            text: l10n.allowForThisServer,
            onTap: () => _allowInsecure(srv),
          ),
        if (_failedRouteActionOf(srv, watch: true) case final routeAction?)
          Btn.text(
            key: const ValueKey('failed_notice_route_action'),
            text: _failedRouteActionLabel(routeAction),
            onTap: () => ServerEditPage.route.go(
              context,
              args: ServerEditArgs(
                srv.spi,
                initialRouteAction: routeAction,
              ),
            ),
          ),
        edit,
      ],
      // Nothing to do about a machine that is still on its way.
      ServerNoticeKind.connecting => const [],
      ServerNoticeKind.disconnected => [
        Btn.elevated(
          text: l10n.connect,
          icon: const Icon(MingCute.link_3_line, size: 18),
          mainAxisSize: MainAxisSize.min,
          gap: 8,
          onTap: () => _reconnect(srv),
        ),
        edit,
      ],
      ServerNoticeKind.empty => [retry, edit],
    };
  }

  RouteQuickAction? _failedRouteActionOf(
    ServerState srv, {
    required bool watch,
  }) {
    if (!getIt.isRegistered<NodeStore>()) return null;
    final routeNodes = watch
        ? ref.watch(routeNodesProvider)
        : ref.read(routeNodesProvider);
    final nodesById = {for (final n in routeNodes) n.id: n};
    return suggestRouteActionForFailedConnection(
      err: srv.status.err,
      spi: srv.spi,
      nodesById: nodesById,
    );
  }

  String _failedRouteActionLabel(RouteQuickAction action) => switch (action) {
    RouteQuickAction.tailscale => l10n.routeFailedSetupTailscale,
    RouteQuickAction.multiRoute => l10n.routeFailedAddFallback,
    _ => l10n.routeFailedSetupHop,
  };

  /// The error as markdown: what to do about it, then what was actually said.
  String _errMarkdown(Err err) {
    return '''
${err.solution ?? libL10n.unknown}

```sh
${err.message ?? 'null'}
```
''';
  }

  /// Permits plaintext HTTP on this server's enabled plaintext Monitor routes
  /// and refreshes the connection.
  Future<void> _allowInsecure(ServerState srv) async {
    if (srv.spi.routes.isEmpty || !getIt.isRegistered<NodeStore>()) return;
    final nodesById = {for (final n in Stores.node.fetch()) n.id: n};
    final routeNodes = SpiRouteQuery.enabledMonitorNodesOf(
      srv.spi,
      nodesById: nodesById,
    );
    if (routeNodes.isEmpty) return;
    try {
      final peersByAccount = TailscaleManager.shared.cachedPeerHostsByAccount;
      final insecure = [
        for (final n in routeNodes)
          if (plaintextOptIn(
                n.url,
                allowInsecure: n.allowInsecure,
                firstHop: n.via == null ? null : nodesById[n.via],
                tailscalePeerHostsByAccountId: peersByAccount,
              ) ==
              PlaintextOptIn.needed)
            n,
      ];
      // The snapshot may have changed since the button was drawn; never turn
      // plaintext on for a route the notice no longer names.
      if (insecure.isEmpty) return;
      for (final node in insecure) {
        Stores.node.put(node.copyWith(allowInsecure: true));
      }
      TryLimiter.reset(srv.spi.id);
      await ref.read(serversProvider.notifier).reloadRoutes();
      if (!mounted) return;
      final fresh = ref.read(serversProvider).servers[srv.spi.id] ?? srv.spi;
      unawaited(ref.read(serverConnectionsProvider).refresh(spi: fresh));
    } catch (e, s) {
      if (mounted) context.showErrSheet(e, s);
    }
  }

  /// Clears the retry limiter first: the user asking again *is* the new
  /// information, and without this the request is dropped by the backoff that
  /// the previous failures installed.
  void _reconnect(ServerState srv) {
    TryLimiter.reset(srv.spi.id);
    ref.read(serverConnectionsProvider).refresh(spi: srv.spi);
  }

  void _openTerminal(ServerState srv) {
    ref.read(terminalRequestsProvider.notifier).add(srv.spi);
    ref.read(homeTabRequestProvider.notifier).go(AppTab.ssh);
  }

  /// That every figure on this page was taken a while ago, and the way to ask
  /// again.
  ///
  /// Above the readings, because it is about all of them. Not shown when the
  /// error card is: that card already says why the numbers stopped, and two
  /// cards saying it in different words is one of them too many.
  ///
  /// The line the card in the list draws, at the far end of its movement —
  /// see [ServerCardStale].
  Widget? _buildStaleCard(ServerState srv) {
    if (srv.status.err != null) return null;
    final at = serverStaleSince(srv);
    if (at == null) return null;
    return ServerCardStale(at: at, spi: srv.spi, openness: 1);
  }

  /// Why there is no row of things to do, for a server whose agent refuses
  /// this connection — plaintext HTTP without its `allow_insecure`.
  ///
  /// Only when the agent has answered: `agentAccess` is null before the first
  /// poll, and "we have not asked yet" must not be drawn as "refused".
  ///
  /// Only for a server reached *only* through an agent. One that also has SSH
  /// has the row anyway, so there is nothing to explain — and a server with no
  /// agent at all is not what this is about.
  Widget? _buildNoRemoteAccessCard(ServerState srv) {
    if (!SpiRouteQuery.hasEnabledKind(srv.spi, NodeKind.monitor) ||
        SpiRouteQuery.hasEnabledKind(srv.spi, NodeKind.ssh)) {
      return null;
    }
    if (srv.agentAccess == null) return null;

    return CardX(
      child: ListTile(
        leading: const Icon(MingCute.lock_line, size: 20),
        title: Text(l10n.monitorNoRemoteAccess, style: UIs.text12Grey),
        trailing: const Icon(Icons.open_in_new, size: 17),
        onTap: Urls.monitorAccessDoc.launchUrl,
      ),
    );
  }

  /// Why the status stopped updating. Sits above the readings, which keep
  /// showing the last successful one — stale data with a visible reason
  /// beats a blank page.
  ///
  /// The block the card in the list draws, at the far end of its movement —
  /// see [ServerNoticeForm.card]. Pressing it is the way to the whole error.
  Widget? _buildErrCard(ServerState srv) {
    final err = srv.status.err;
    if (err == null) return null;
    return ServerCardNotice(
      notice: ServerNotice.of(srv),
      form: ServerNoticeForm.card,
      openness: 1,
      onTap: () => _showErrDetail(srv, err),
    );
  }

  /// A server that has reported before shows its failure here rather than on
  /// the empty page, so the same one-tap answer has to be offered in both.
  void _showErrDetail(ServerState srv, Err err) {
    final md = _errMarkdown(err);
    context.showSheet(
      title: libL10n.error,
      child: SingleChildScrollView(child: SimpleMarkdown(data: md)),
      actions: [
        if (err is MonitorHttpErr && err.type == MonitorHttpErrType.agentTooOld)
          Btn.text(
            onTap: () {
              context.popSheet();
              unawaited(
                showMonitorUpdate(context, srv.spi, const MonitorTooOld()),
              );
            },
            text: l10n.monitorUpdateAgent,
          ),
        if (srv.needsPasswordChange)
          Btn.text(
            onTap: () {
              context.popSheet();
              _openTerminal(srv);
            },
            text: libL10n.terminal,
          ),
        if (srv.certRefusal case final certErr?)
          Btn.text(
            onTap: () {
              context.popSheet();
              trustMonitorCert(context, ref, srv, certErr);
            },
            text: l10n.remoteDesktopTrustCertificate,
          ),
        if (SpiRouteQuery.insecureMonitorEndpointOf(srv.spi) != null)
          Btn.text(
            // Closes the dialog itself and leaves the work to the page: an
            // `onTap` replaces the navigator the button would have
            // resolved on its own — see the dialog rules in CLAUDE.md.
            onTap: () {
              context.popSheet();
              _allowInsecure(srv);
            },
            text: l10n.monitorAllowInsecureHttp,
          ),
        if (_failedRouteActionOf(srv, watch: false) case final routeAction?)
          Btn.text(
            onTap: () {
              context.popSheet();
              ServerEditPage.route.go(
                context,
                args: ServerEditArgs(
                  srv.spi,
                  initialRouteAction: routeAction,
                ),
              );
            },
            text: _failedRouteActionLabel(routeAction),
          ),
        Btn.text(
          onTap: () => showConnectionTraceSheet(
            context,
            serverId: srv.spi.id,
            serverName: srv.spi.name,
            fallbackError: err,
          ),
          text: l10n.viewConnectionTrace,
        ),
        Btn.text(
          onTap: () {
            Pfs.copy(
              DialTraceExporter.exportForServer(srv.spi.id, fallbackError: err),
            );
            Toast.success(libL10n.success);
          },
          text: l10n.copyConnectionTrace,
        ),
        Btn.text(onTap: () => Pfs.copy(md), text: libL10n.copy),
        Btn.text(onTap: () => context.popSheet(), text: libL10n.close),
      ],
    );
  }

  bool _isMonitorTooOld(ServerState srv) => switch (srv.status.err) {
    final MonitorHttpErr err => err.type == MonitorHttpErrType.agentTooOld,
    _ => false,
  };
}

/// Compact Monitor upgrade banner shown at the top of [ServerDetailPage]
/// whenever the shared [monitorAgentUpdateProvider] reports a newer release,
/// launching [showMonitorUpdate].
///
/// Only renders for [MonitorOutdated] so previously-populated pages that turn
/// `agentTooOld` do not stack a second card under [_buildErrCard] (whose detail
/// sheet already offers the update action).
class _MonitorUpdateBanner extends ConsumerStatefulWidget {
  const _MonitorUpdateBanner({required this.spi});

  final Spi spi;

  @override
  ConsumerState<_MonitorUpdateBanner> createState() =>
      _MonitorUpdateBannerState();
}

class _MonitorUpdateBannerState extends ConsumerState<_MonitorUpdateBanner> {
  var _opening = false;

  Future<void> _openUpdate(MonitorUpdatePrompt prompt) async {
    if (_opening) return;
    _opening = true;
    try {
      await prompt.open(context, widget.spi);
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final prompt = ref.watch(monitorAgentUpdateProvider(widget.spi.id));
    final reason = switch (prompt?.reason) {
      final MonitorOutdated r => r,
      _ => null,
    };
    if (prompt == null || reason == null) return UIs.placeholder;

    final effectiveTransport = ref.watch(
      serverProvider(widget.spi.id).select((s) => s.effectiveTransport),
    );
    final way = resolveMonitorUpdateWay(
      spi: widget.spi,
      reason: reason,
      access: prompt.access,
      effectiveTransport: effectiveTransport,
    );
    final scheme = Theme.of(context).colorScheme;
    final label =
        'Monitor ${formatMonitorVersion(reason.running)} → ${formatMonitorVersion(reason.latest)}';
    final actionLabel = way == MonitorUpdateWay.shown
        ? l10n.monitorHowToUpdate
        : l10n.monitorUpdateNow;

    final button = Btn.row(
      icon: Icon(
        way == MonitorUpdateWay.shown
            ? Icons.info_outline
            : Icons.arrow_upward,
        size: 16,
        color: scheme.primary,
      ),
      text: actionLabel,
      gap: 6,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      textStyle: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        color: scheme.primary,
      ),
      mainAxisSize: MainAxisSize.min,
      onTap: () => unawaited(_openUpdate(prompt)),
    );

    final titleRow = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.system_update_alt, size: 17, color: scheme.primary),
        const SizedBox(width: 10),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: scheme.onSurface,
              fontFeatures: kTabularFigures,
            ),
          ),
        ),
      ],
    );

    return KeyedSubtree(
      key: const ValueKey('detail_monitor_update_banner'),
      child: CardX(
        radius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 9, 10, 9),
          child: LayoutBuilder(
            builder: (context, cons) {
              final scale =
                  (MediaQuery.textScalerOf(context).scale(14) / 14).clamp(
                    1.0,
                    2.5,
                  );
              final stack = cons.maxWidth < 340 * scale;
              if (stack) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    titleRow,
                    const SizedBox(height: 8),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: button,
                    ),
                  ],
                );
              }
              return Row(
                children: [
                  Expanded(child: titleRow),
                  const SizedBox(width: 10),
                  button,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
