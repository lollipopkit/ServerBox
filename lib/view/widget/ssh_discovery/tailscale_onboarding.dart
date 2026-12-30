part of 'view.dart';

/// Optional folded userspace Tailscale sign-in card shown during onboarding
/// when no system Tailscale CLI or saved [TailscaleAccount] exists yet.
extension _TailscaleOnboarding on _SshDiscoveryViewState {
  bool _shouldShowTailscaleOnboarding(_SshDiscoveryState ui) {
    if (!widget.collapseCredentials) return false;
    if (_tsSource != null) return true;
    if (!ui.sourcesLoaded) return false;
    final hasExisting = ui.sources.any(
      (s) => s is TailscaleDiscovery || s is UserspaceTailscaleDiscovery,
    );
    if (hasExisting) return false;
    return widget.offerTailscale ?? TailscaleManager.shared.isAvailable;
  }

  String _nextTailscaleAccountName() {
    final existing = {
      for (final a in ref.read(tailscaleAccountProvider).accounts)
        a.name.toLowerCase(),
    };
    const base = 'personal';
    if (!existing.contains(base)) return base;
    for (var i = 2; i < 1000; i++) {
      final candidate = '$base-$i';
      if (!existing.contains(candidate)) return candidate;
    }
    return '$base-${ShortId.generate()}';
  }

  Widget _buildTailscaleOnboarding(
    BuildContext context,
    _SshDiscoveryState ui,
  ) {
    final source = _tsSource;
    final st = source == null ? null : ui.stateOf(source.id);
    final summary = switch (_tsPhase) {
      _Phase.done when st != null => Text(l10n.discoveryFound(st.hosts.length)),
      _Phase.running => Text(l10n.tailscaleStateConnecting),
      _Phase.failed => Text(_tsError?.message ?? libL10n.fail),
      _ => null,
    };
    return ExpandableTile(
      key: const ValueKey('discovery-collapsed-tailscale'),
      initiallyExpanded: _tsPhase != _Phase.idle,
      leading: const Icon(Icons.hub_outlined),
      title: const Text('Tailscale'),
      summary: summary,
      children: [
        UIs.height7,
        if (_tsPhase == _Phase.done && source != null && st != null)
          ..._buildResults(
            context,
            source,
            st,
            ui,
            onDisconnect: _disconnectTailscaleOnboarding,
          )
        else if (_tsPhase == _Phase.failed)
          _SshDiscoveryViewState._card(context, [
            ListTile(
              leading: const Icon(Icons.hub_outlined),
              title: Text(_tsError?.message ?? libL10n.fail),
              subtitle: _tsError?.tip == null
                  ? null
                  : Text(_tsError!.tip!, style: UIs.textGrey),
              trailing: FilledButton.tonal(
                onPressed: _resetTailscaleOnboarding,
                child: Text(libL10n.retry),
              ),
            ),
          ])
        else
          _buildTailscaleAuthCard(context),
      ],
    );
  }

  Widget _buildTailscaleAuthCard(BuildContext context) {
    final running = _tsPhase == _Phase.running;
    return _SshDiscoveryViewState._card(
      context,
      [
        Padding(
          padding: const EdgeInsets.fromLTRB(13, 12, 13, 0),
          child: IgnorePointer(
            ignoring: running,
            child: ExcludeFocus(
              excluding: running,
              child: Semantics(
                container: true,
                enabled: !running,
                label: running
                    ? _tsMode == TailscaleAuthMode.interactive
                          ? l10n.tailscaleAuthInteractive
                          : l10n.tailscaleAuthKey
                    : null,
                child: ExcludeSemantics(
                  excluding: running,
                  child: Opacity(
                    opacity: running ? 0.5 : 1,
                    child: SegmentedTabs<TailscaleAuthMode>(
                      expand: true,
                      trackColor: Theme.of(
                        context,
                      ).colorScheme.surfaceContainerHigh,
                      selected: _tsMode,
                      onSelected: (mode) {
                        if (running || mode == _tsMode) return;
                        _setTsState(() {
                          _tsMode = mode;
                          _tsInlineError = null;
                        });
                      },
                      segments: [
                        SegmentedTab(
                          value: TailscaleAuthMode.interactive,
                          label: l10n.tailscaleAuthInteractive,
                        ),
                        SegmentedTab(
                          value: TailscaleAuthMode.authKey,
                          label: l10n.tailscaleAuthKey,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_tsMode == TailscaleAuthMode.interactive)
          if (running)
            ListTile(
              leading: const Icon(Icons.login_outlined),
              title: Text(l10n.tailscaleStateConnecting),
              trailing: Btn.text(
                onTap: _cancelTailscaleOnboarding,
                text: libL10n.cancel,
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 13, 13),
              child: Align(
                alignment: Alignment.centerRight,
                child: Btn.elevated(
                  onTap: _connectTailscaleOnboarding,
                  icon: const Icon(Icons.login_outlined, size: 18),
                  text: l10n.tailscaleSignIn,
                  mainAxisSize: MainAxisSize.min,
                  gap: 8,
                ),
              ),
            )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(
              _SshDiscoveryViewState._minPad,
              12,
              13,
              13,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Input(
                        controller: _tsKeyCtrl,
                        label: l10n.tailscaleAuthKey,
                        hint: 'tskey-auth-...',
                        obscureText: true,
                        enabled: !running,
                        autoCorrect: false,
                        suggestion: false,
                        noWrap: true,
                        onChanged: (_) {
                          if (_tsInlineError != null) {
                            _setTsState(() => _tsInlineError = null);
                          }
                        },
                        onSubmitted: (_) => _connectTailscaleOnboarding(),
                      ),
                    ),
                    UIs.width13,
                    if (running)
                      Btn.text(
                        onTap: _cancelTailscaleOnboarding,
                        text: libL10n.cancel,
                      )
                    else
                      FilledButton.tonal(
                        onPressed: _connectTailscaleOnboarding,
                        child: Text(l10n.connect),
                      ),
                  ],
                ),
                if (_tsInlineError case final msg?)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      msg,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
      footer: running ? const _Progress() : null,
    );
  }

  Future<void> _connectTailscaleOnboarding() async {
    if (!mounted || _tsPhase == _Phase.running) return;
    if (!TailscaleManager.shared.isAvailable) {
      _setTsState(() {
        _tsPhase = _Phase.failed;
        _tsError = SshDiscoveryException(l10n.tailscaleUnavailable);
      });
      return;
    }
    final mode = _tsMode;
    final authKey = _tsKeyCtrl.text.trim();
    if (mode == TailscaleAuthMode.authKey && authKey.isEmpty) {
      _setTsState(
        () => _tsInlineError = '${libL10n.empty}: ${l10n.tailscaleAuthKey}',
      );
      return;
    }

    final gen = ++_tsGen;
    final TailscaleAccountNotifier tsNotifier;
    if (_tsNotifier case final existing?) {
      tsNotifier = existing;
    } else {
      tsNotifier = ref.read(tailscaleAccountProvider.notifier);
      _tsNotifier = tsNotifier;
    }
    _setTsState(() {
      _tsPhase = _Phase.running;
      _tsError = null;
      _tsInlineError = null;
    });

    final previous = _tsAccount;
    final createdFresh = previous == null;
    final account = previous == null
        ? TailscaleAccount(
            id: ShortId.generate(),
            name: _nextTailscaleAccountName(),
            authMode: mode,
            authKey: mode == TailscaleAuthMode.authKey ? authKey : null,
          )
        : TailscaleAccount(
            id: previous.id,
            name: previous.name,
            controlUrl: previous.controlUrl,
            hostname: previous.hostname,
            authMode: mode,
            authKey: mode == TailscaleAuthMode.authKey ? authKey : null,
            ephemeral: previous.ephemeral,
          );

    try {
      if (createdFresh) {
        tsNotifier.add(account);
        _tsAccountOwned = true;
      } else if (account != previous) {
        tsNotifier.update(previous, account, reconcile: false);
        await TailscaleManager.shared.onAccountUpdated(previous, account);
        if (!mounted || gen != _tsGen) return;
      }
      _tsAccount = account;

      if (mode == TailscaleAuthMode.interactive) {
        final nodeState = await TailscaleManager.shared.startInteractiveLogin(
          account,
        );
        if (!mounted || gen != _tsGen) return;
        if (nodeState.isRunning) {
          await _discoverTailscaleAccount(account, gen: gen);
        } else if (nodeState.state == TailscaleBackendState.needsMachineAuth) {
          if (!mounted || gen != _tsGen) return;
          _setTsState(() {
            _tsPhase = _Phase.failed;
            _tsError = SshDiscoveryException(l10n.tailscaleStateNeedsApproval);
          });
        } else if (nodeState.authUrl case final url?) {
          _watchTailscaleAccount(account, gen: gen);
          await openOrCopyTailscaleAuthUrl(
            url,
            controlUrl: account.controlUrl,
            isMounted: () => mounted && gen == _tsGen,
          );
        } else {
          _cleanupUnusedOnboardingAccount(account, disconnect: true);
          if (!mounted || gen != _tsGen) return;
          _setTsState(() {
            _tsPhase = _Phase.failed;
            _tsError = SshDiscoveryException(
              nodeState.lastError ?? l10n.tailscaleStateNeedsLogin,
            );
          });
        }
      } else {
        await TailscaleManager.shared.ensureRunning(account);
        if (!mounted || gen != _tsGen) return;
        await _discoverTailscaleAccount(account, gen: gen);
      }
    } on TailscaleErr catch (e) {
      if (!mounted || gen != _tsGen) return;
      _handleConnectFailure(
        account,
        createdFresh: createdFresh,
        error: SshDiscoveryException(e.message),
      );
    } catch (e, s) {
      Loggers.app.warning('Tailscale onboarding connect', e, s);
      if (!mounted || gen != _tsGen) return;
      _handleConnectFailure(
        account,
        createdFresh: createdFresh,
        error: SshDiscoveryException(l10n.discoveryFailed, tip: '$e'),
      );
    }
  }

  void _handleConnectFailure(
    TailscaleAccount account, {
    required bool createdFresh,
    required SshDiscoveryException error,
  }) {
    final needsApproval =
        TailscaleManager.shared.stateOf(account.id).state ==
        TailscaleBackendState.needsMachineAuth;
    // Keep the registered account when manual approval is pending so the user
    // can approve it and retry without re-enrolling.
    if (!needsApproval && createdFresh && _tsAccount?.id == account.id) {
      _cleanupUnusedOnboardingAccount(account, disconnect: true);
    }
    _setTsState(() {
      _tsPhase = _Phase.failed;
      _tsError = needsApproval
          ? SshDiscoveryException(l10n.tailscaleStateNeedsApproval)
          : error;
    });
  }

  void _watchTailscaleAccount(TailscaleAccount account, {required int gen}) {
    final old = _tsStateSub;
    _tsStateSub = null;
    if (old != null) unawaited(old.cancel());
    _tsStateSub = TailscaleManager.shared.stateChanges
        .where((event) => event.$1 == account.id)
        .listen((event) {
          if (!mounted || gen != _tsGen || _tsAccount?.id != account.id) return;
          if (_tsPhase != _Phase.running) return;
          final st = event.$2;
          if (st.isRunning) {
            unawaited(_discoverTailscaleAccount(account, gen: gen));
          } else if (st.state == TailscaleBackendState.needsMachineAuth) {
            _failWatch(SshDiscoveryException(l10n.tailscaleStateNeedsApproval));
          } else if (st.state == TailscaleBackendState.stopped) {
            _failWatch(
              SshDiscoveryException(
                st.lastError ?? l10n.tailscaleStateDisconnected,
              ),
            );
          }
        });
  }

  void _failWatch(SshDiscoveryException error) {
    final sub = _tsStateSub;
    _tsStateSub = null;
    if (sub != null) unawaited(sub.cancel());
    _setTsState(() {
      _tsPhase = _Phase.failed;
      _tsError = error;
    });
  }

  Future<void> _discoverTailscaleAccount(
    TailscaleAccount account, {
    required int gen,
  }) async {
    final sub = _tsStateSub;
    _tsStateSub = null;
    await sub?.cancel();
    if (!mounted || gen != _tsGen) return;
    final source = UserspaceTailscaleDiscovery(account);
    try {
      final run = await source.discover();
      if (!mounted || gen != _tsGen) return;
      final found = {
        for (final h in run.hosts) _SshDiscoveryViewState._keyOf(source, h): h,
      };
      _tsSource = source;
      _notifier.upsertOnboardingSource(source);
      _notifier.markDone(
        source.id,
        hosts: run.hosts,
        scope: run.scope,
        foundHosts: found,
      );
      _setTsState(() {
        _tsPhase = _Phase.done;
        _tsError = null;
      });
    } on SshDiscoveryException catch (e) {
      if (!mounted || gen != _tsGen) return;
      _handleDiscoverFailure(account, e);
    } catch (e, s) {
      Loggers.app.warning('Tailscale onboarding discover', e, s);
      if (!mounted || gen != _tsGen) return;
      _handleDiscoverFailure(
        account,
        SshDiscoveryException(l10n.discoveryFailed, tip: '$e'),
      );
    }
  }

  void _handleDiscoverFailure(
    TailscaleAccount account,
    SshDiscoveryException error,
  ) {
    // In auth-key mode the node is already registered and any one-off key is
    // spent, so keep the account for retries; cancel/disconnect/dispose still
    // delete unused accounts.
    if (account.authMode != TailscaleAuthMode.authKey) {
      _cleanupUnusedOnboardingAccount(account, disconnect: true);
    }
    _setTsState(() {
      _tsPhase = _Phase.failed;
      _tsError = error;
    });
  }

  void _cleanupUnusedOnboardingAccount(
    TailscaleAccount account, {
    required bool disconnect,
  }) {
    if (!_tsAccountOwned) {
      if (disconnect) unawaited(_disconnectQuietly(account.id));
      return;
    }
    try {
      if (Stores.tailscaleAccount.serverIdsUsing(account.id).isEmpty) {
        final notifier = _tsNotifier;
        if (notifier != null) {
          unawaited(
            notifier.delete(account.id).catchError((Object e, StackTrace s) {
              Loggers.app.warning('Tailscale onboarding cleanup', e, s);
            }),
          );
        }
        if (_tsAccount?.id == account.id) {
          _tsAccount = null;
          _tsAccountOwned = false;
        }
        return;
      }
    } catch (e, s) {
      Loggers.app.warning('Tailscale onboarding cleanup', e, s);
    }
    if (disconnect) unawaited(_disconnectQuietly(account.id));
  }

  Future<void> _disconnectQuietly(String accountId) async {
    try {
      await TailscaleManager.shared.disconnect(accountId);
    } catch (e, s) {
      Loggers.app.warning('Tailscale onboarding disconnect', e, s);
    }
  }

  void _cancelTailscaleOnboarding() {
    _tsGen++;
    unawaited(_tsStateSub?.cancel());
    _tsStateSub = null;
    final account = _tsAccount;
    _setTsState(() {
      _tsPhase = _Phase.idle;
      _tsError = null;
      _tsInlineError = null;
    });
    if (account != null) {
      _cleanupUnusedOnboardingAccount(account, disconnect: true);
    }
  }

  Future<void> _disconnectTailscaleOnboarding() async {
    final gen = ++_tsGen;
    final sub = _tsStateSub;
    _tsStateSub = null;
    await sub?.cancel();
    if (!mounted || gen != _tsGen) return;
    final source = _tsSource;
    final account = _tsAccount;
    if (source != null) {
      _notifier.removeOnboardingSource(source.id);
    }
    _tsKeyCtrl.clear();
    _setTsState(() {
      _tsPhase = _Phase.idle;
      _tsError = null;
      _tsInlineError = null;
      _tsSource = null;
    });
    if (account != null) {
      _cleanupUnusedOnboardingAccount(account, disconnect: true);
    }
  }

  void _resetTailscaleOnboarding() {
    _tsGen++;
    unawaited(_tsStateSub?.cancel());
    _tsStateSub = null;
    _setTsState(() {
      _tsPhase = _Phase.idle;
      _tsError = null;
      _tsInlineError = null;
    });
  }

  void _disposeTailscaleOnboarding() {
    _tsGen++;
    unawaited(_tsStateSub?.cancel());
    _tsStateSub = null;
    final account = _tsAccount;
    final notifier = _tsNotifier;
    if (account != null && _tsAccountOwned && notifier != null) {
      _tsAccount = null;
      _tsAccountOwned = false;
      // Defer provider mutations out of State.dispose().
      scheduleMicrotask(() {
        try {
          if (Stores.tailscaleAccount.serverIdsUsing(account.id).isEmpty) {
            unawaited(
              notifier.delete(account.id).catchError((Object e, StackTrace s) {
                Loggers.app.warning(
                  'Tailscale onboarding dispose cleanup',
                  e,
                  s,
                );
              }),
            );
          }
        } catch (e, s) {
          Loggers.app.warning('Tailscale onboarding dispose cleanup', e, s);
        }
      });
    }
  }
}
