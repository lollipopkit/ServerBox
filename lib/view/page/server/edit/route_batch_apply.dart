import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/route_batch_planner.dart';
import 'package:server_box/core/route/route_draft.dart';
import 'package:server_box/core/ssh/proxy_command_trust.dart';
import 'package:server_box/data/model/route/credential.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/route/topology.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/tailscale_account.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/widget/route_delete_confirm.dart';

export 'package:server_box/core/route/route_batch_planner.dart';

/// Opens the batch-apply sheet so the user can apply the current canvas routes
/// to other servers in one action (#2107 Scenario S3).
Future<void> showRouteBatchApplySheet(
  BuildContext context, {
  required WidgetRef ref,
  required String sourceServerId,
  required RouteDraftState sourceDraft,
}) async {
  final servers = ref.read(serversProvider).servers;
  final hasOther = servers.keys.any((id) => id != sourceServerId);
  if (!hasOther) {
    Toast.show(libL10n.empty);
    return;
  }

  await showResizableSheet<void>(
    context,
    restLimit: 0.85,
    builder: (sheetCtx) => _RouteBatchApplySheetBody(
      sourceServerId: sourceServerId,
      sourceDraft: sourceDraft,
    ),
  );
}

class _RouteBatchApplySheetBody extends ConsumerStatefulWidget {
  const _RouteBatchApplySheetBody({
    required this.sourceServerId,
    required this.sourceDraft,
  });

  final String sourceServerId;
  final RouteDraftState sourceDraft;

  @override
  ConsumerState<_RouteBatchApplySheetBody> createState() =>
      _RouteBatchApplySheetBodyState();
}

class _RouteBatchApplySheetBodyState
    extends ConsumerState<_RouteBatchApplySheetBody> {
  final _selectedIds = <String>{};
  RouteBatchApplyMode _mode = RouteBatchApplyMode.replace;
  bool _preserveEndpoints = true;
  bool _applying = false;
  bool _cancelRequested = false;

  @override
  void dispose() {
    _cancelRequested = true;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final storeNodes = {
      for (final n in ref.watch(routeNodesProvider)) n.id: n,
    };
    final storeCreds = {
      for (final c in ref.watch(routeCredentialsProvider)) c.id: c,
    };
    final tsAccounts = {
      for (final a in ref.watch(tailscaleAccountProvider).accounts) a.id: a,
    };
    final serversById = ref.watch(serversProvider).servers;
    final liveCandidates = serversById.values
        .where((s) => s.id != widget.sourceServerId)
        .toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    final basePlanner = Stores.server.routePlanner();
    final plans = buildRouteBatchPlans(
      sourceServerId: widget.sourceServerId,
      sourceServerName: serversById[widget.sourceServerId]?.name,
      sourceDraft: widget.sourceDraft,
      targetServers: liveCandidates,
      storeNodes: storeNodes,
      storeCreds: storeCreds,
      basePlanner: basePlanner,
      mode: _mode,
      preserveTargetEndpoints: _preserveEndpoints,
    );
    final planById = {for (final p in plans) p.target.id: p};
    final eligibleIds = {
      for (final p in plans)
        if (p.canApply) p.target.id,
    };
    final selectedEligible = _selectedIds.intersection(eligibleIds);
    final allSelected =
        eligibleIds.isNotEmpty && selectedEligible.length == eligibleIds.length;

    return PopScope(
      canPop: !_applying,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _applying) {
          setState(() => _cancelRequested = true);
        }
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(17, 4, 17, 17),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(l10n.routeBatchApply, style: UIs.text18),
                ),
                Btn.cancel(
                  onTap: _applying
                      ? () => setState(() => _cancelRequested = true)
                      : () => context.popSheet(),
                ),
                UIs.width7,
                FilledButton(
                  onPressed: (_applying || selectedEligible.isEmpty)
                      ? null
                      : () => _apply(
                            [
                              for (final id in selectedEligible) planById[id]!,
                            ],
                          ),
                  child: _applying
                      ? SizedLoading.small
                      : Text(
                          selectedEligible.isEmpty
                              ? libL10n.ok
                              : '${libL10n.ok} (${selectedEligible.length})',
                        ),
                ),
              ],
            ),
            UIs.height13,
            IgnorePointer(
              ignoring: _applying,
              child: Opacity(
                opacity: _applying ? 0.55 : 1.0,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SegmentedTabs<RouteBatchApplyMode>(
                      expand: true,
                      selected: _mode,
                      onSelected: (v) => setState(() => _mode = v),
                      segments: [
                        SegmentedTab(
                          value: RouteBatchApplyMode.replace,
                          label: l10n.routeBatchApplyReplace,
                        ),
                        SegmentedTab(
                          value: RouteBatchApplyMode.append,
                          label: l10n.routeBatchApplyAppend,
                        ),
                      ],
                    ),
                    UIs.height7,
                    ListTile(
                      leading: const Icon(Icons.dns_outlined),
                      title: Text(l10n.routeBatchKeepEndpoints),
                      trailing: SwitchX(
                        value: _preserveEndpoints,
                        onChanged: (v) =>
                            setState(() => _preserveEndpoints = v),
                      ),
                      onTap: () => setState(
                        () => _preserveEndpoints = !_preserveEndpoints,
                      ),
                    ).cardx,
                    UIs.height7,
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${selectedEligible.length} / ${eligibleIds.length}',
                            style: UIs.text12Grey,
                          ),
                        ),
                        Btn.text(
                          text: allSelected ? libL10n.clear : libL10n.all,
                          onTap: eligibleIds.isEmpty
                              ? null
                              : () => setState(() {
                                  if (allSelected) {
                                    _selectedIds.clear();
                                  } else {
                                    _selectedIds
                                      ..clear()
                                      ..addAll(eligibleIds);
                                  }
                                }),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            Flexible(
              child: IgnorePointer(
                ignoring: _applying,
                child: ListView.builder(
              shrinkWrap: true,
              itemCount: plans.length,
              itemBuilder: (ctx, index) {
                final plan = plans[index];
                final srv = plan.target;
                final canApply = plan.canApply;
                final checked = canApply && _selectedIds.contains(srv.id);
                final reasonText = switch (plan.skipReason) {
                  RouteBatchSkipReason.selfCycle => l10n.routeErrViaCycle,
                  RouteBatchSkipReason.pendingReference =>
                    l10n.routeErrPendingRef,
                  RouteBatchSkipReason.noMatchingEndpoint =>
                    l10n.routeErrMissingNode,
                  RouteBatchSkipReason.invalidAfterApply =>
                    plan.validationErrors.isNotEmpty
                        ? routeValidationErrorMessage(
                            plan.validationErrors.first,
                          )
                        : l10n.routeErrNoEnabled,
                  null => null,
                };
                final previewText = canApply
                    ? _previewRoutesText(
                        plan,
                        storeNodes: storeNodes,
                        storeCreds: storeCreds,
                        tsAccounts: tsAccounts,
                        serversById: serversById,
                      )
                    : reasonText;
                return ListTile(
                  enabled: canApply,
                  leading: Checkbox(
                    value: checked,
                    onChanged: canApply
                        ? (v) => setState(() {
                            if (v == true) {
                              _selectedIds.add(srv.id);
                            } else {
                              _selectedIds.remove(srv.id);
                            }
                          })
                        : null,
                  ),
                  title: Text(
                    srv.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: previewText == null || previewText.isEmpty
                      ? null
                      : Text(
                          previewText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: UIs.text12Grey,
                        ),
                  onTap: canApply
                      ? () => setState(() {
                          if (checked) {
                            _selectedIds.remove(srv.id);
                          } else {
                            _selectedIds.add(srv.id);
                          }
                        })
                      : null,
                ).cardx;
              },
            ),
          ),
        ),
        ],
      ),
      ),
    );
  }

  String _previewRoutesText(
    RouteBatchTargetPlan plan, {
    required Map<String, Node> storeNodes,
    required Map<String, Credential> storeCreds,
    required Map<String, TailscaleAccount> tsAccounts,
    required Map<String, Spi> serversById,
  }) {
    final next = plan.nextSpi;
    if (next == null) return '';
    final mergedNodes = <String, Node>{
      ...storeNodes,
      ...plan.pendingTailscaleNodes,
      for (final n in plan.ownedNodes) n.id: n,
    };
    final mergedCreds = <String, Credential>{
      ...storeCreds,
      for (final c in plan.ownedCredentials) c.id: c,
    };
    final parts = <String>[];
    for (final r in next.routes) {
      final n = mergedNodes[r.nodeId];
      if (n == null) continue;
      final endpoint = switch (n) {
        SshNode(:final host, :final port) => '$host:$port',
        MonitorNode(:final url) => url.toString(),
        _ => n.derivedLabel(),
      };
      final hop = RouteDraftState.hopChainSummary(
        n,
        allNodes: mergedNodes,
        allCreds: mergedCreds,
        tsAccounts: tsAccounts,
        serversById: serversById,
      );
      parts.add(hop == null ? endpoint : '$endpoint → $hop');
    }
    return parts.join(' · ');
  }

  Future<void> _apply(List<RouteBatchTargetPlan> selectedPlans) async {
    setState(() {
      _applying = true;
      _cancelRequested = false;
    });
    var applied = 0;
    var skipped = 0;
    final notifier = ref.read(serversProvider.notifier);
    try {
      for (var i = 0; i < selectedPlans.length; i++) {
        // Yield to the event queue so Cancel / back taps are processed between
        // same-ID saves whose continuations otherwise complete as microtasks.
        await Future<void>.delayed(Duration.zero);
        if (_cancelRequested) {
          skipped += selectedPlans.length - i;
          break;
        }
        final plan = selectedPlans[i];
        final next = plan.nextSpi;
        if (next == null) {
          skipped++;
          continue;
        }
        try {
          // Only propagate device-local ProxyCommand trust to cloned CommandNodes
          // whose command was already approved on the source server.
          final approvedSourceDigests = {
            for (final n in widget.sourceDraft.ownedNodes.values)
              if (n is CommandNode &&
                  (widget.sourceDraft.authoredProxyCommands[n.id] ==
                          n.command ||
                      ProxyCommandTrust.isApproved(n.id, n.command)))
                ProxyCommandTrust.digestOf(n.command),
          };
          final clonedToApprove = [
            for (final n in plan.ownedNodes)
              if (n is CommandNode &&
                  approvedSourceDigests.contains(
                    ProxyCommandTrust.digestOf(n.command),
                  ) &&
                  !ProxyCommandTrust.isApproved(n.id, n.command))
                n,
          ];
          if (clonedToApprove.isNotEmpty) {
            await ProxyCommandTrust.approveNodes(clonedToApprove);
          }
          try {
            await notifier.save(
              plan.target,
              next,
              routes: OwnedRouteCommit(
                expectedCredentials: plan.expectedOwnedCredentials,
                expectedNodes: plan.expectedOwnedNodes,
                credentials: plan.ownedCredentials,
                nodes: plan.ownedNodes,
                pendingTailscaleNodes: plan.pendingTailscaleNodes,
                clearedPendingViaNodeIds: plan.clearedPendingViaNodeIds,
              ),
            );
          } catch (_) {
            if (clonedToApprove.isNotEmpty) {
              await ProxyCommandTrust.forgetMany(
                clonedToApprove.map((n) => n.id),
              );
            }
            rethrow;
          }
          applied++;
        } catch (e, s) {
          Loggers.app.warning(
            'Batch route apply failed for server ${plan.target.id}',
            e,
            s,
          );
          skipped++;
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _applying = false;
          _cancelRequested = false;
        });
      }
    }

    if (applied > 0 && mounted) {
      ref.read(routeNodesProvider.notifier).reload();
      ref.read(routeCredentialsProvider.notifier).reload();
    }
    if (applied > 0 && skipped == 0) {
      Toast.success(l10n.routeBatchAppliedCount(applied));
    } else if (applied > 0) {
      Toast.warn(
        l10n.routeBatchAppliedCount(applied),
        body: l10n.routeBatchSkippedCount(skipped),
      );
    } else if (skipped > 0) {
      Toast.error(l10n.routeBatchSkippedCount(skipped));
    }
    if (!mounted) return;
    context.popSheet();
  }
}
