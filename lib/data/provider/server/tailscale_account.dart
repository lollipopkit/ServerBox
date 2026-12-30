import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:server_box/core/tailscale/manager.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/provider/entity_helpers.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/lifecycle.dart';
import 'package:server_box/data/provider/server/reconnect.dart';
import 'package:server_box/data/provider/server/try_limiter.dart';
import 'package:server_box/data/store/stores.dart';

part 'tailscale_account.freezed.dart';
part 'tailscale_account.g.dart';

@freezed
abstract class TailscaleAccountState with _$TailscaleAccountState {
  const factory TailscaleAccountState({
    @Default(<TailscaleAccount>[]) List<TailscaleAccount> accounts,
  }) = _TailscaleAccountState;
}

/// Reusable userspace Tailscale / Headscale accounts.
@Riverpod(keepAlive: true)
class TailscaleAccountNotifier extends _$TailscaleAccountNotifier {
  @override
  TailscaleAccountState build() => _load();

  /// Reads the store again; [TailscaleManager.reconcileAccounts] brings the
  /// running nodes in line.
  void reload() {
    Stores.tailscaleAccount.dropCache();
    state = _load();
  }

  TailscaleAccountState _load() {
    final accounts = Stores.tailscaleAccount.fetch();
    return stateOrNull?.copyWith(accounts: accounts) ??
        TailscaleAccountState(accounts: accounts);
  }

  void add(TailscaleAccount account) {
    TailscaleManager.shared.clearAccountDeleted(account.id);
    state = state.copyWith(
      accounts: entityAdd(Stores.tailscaleAccount, state.accounts, account),
    );
  }

  void update(
    TailscaleAccount old,
    TailscaleAccount fresh, {
    bool reconcile = true,
  }) {
    final updatedAccounts = entityUpdate(
      Stores.tailscaleAccount,
      state.accounts,
      old,
      fresh,
      (e) => e.id,
    );
    // Start node reconciliation before notifying Riverpod listeners so
    // `onAccountUpdated` establishes `_authoritativeAccounts` and the close
    // barrier before any open peer sheet refreshes for [fresh].
    if (reconcile && !old.sameConnectionConfigAs(fresh)) {
      unawaited(
        _reconcileAndRefresh(old, fresh).catchError((Object e, StackTrace s) {
          Loggers.app.warning('tailscale update reconcile (${fresh.id})', e, s);
        }),
      );
    }
    state = state.copyWith(accounts: updatedAccounts);
  }

  Future<void> _reconcileAndRefresh(
    TailscaleAccount old,
    TailscaleAccount fresh,
  ) async {
    await TailscaleManager.shared.onAccountUpdated(old, fresh);
    if (!ref.mounted) return;
    refreshAffectedServers(fresh.id);
  }

  void refreshAffectedServers(String accountId) {
    final affected = Stores.tailscaleAccount.serverIdsUsing(accountId);
    affected.forEach(TryLimiter.reset);
    reconnectServers(
      ref.read,
      serversKeptConnected(ref.read, affected),
      why: 'tailscale account',
      drop: false,
    );
  }

  /// Deletes the account with [id] and its device-local `tsnet` node and state
  /// directory.
  ///
  /// Throws `SharedObjectInUseException` if any active `TailscaleNode` or
  /// server still references [id] (clearing the deletion mark and rethrowing
  /// without detaching those routes — callers must handle the exception and ask
  /// the user to remove references before retrying).
  Future<void> delete(String id) async {
    final account =
        state.accounts.firstWhereOrNull((e) => e.id == id) ??
        Stores.tailscaleAccount.fetchOne(id);
    // Block cross-isolate worker dials before tearing down storage; reverse
    // the native + Dart deletion mark if the transaction fails so the account
    // stays usable.
    TailscaleManager.shared.markAccountDeleted(id);

    late final Set<String> affectedIds;
    try {
      affectedIds = Stores.tailscaleAccount.serverIdsUsing(id);
      Stores.tailscaleAccount.deleteById(id, notify: false);
    } catch (_) {
      TailscaleManager.shared.clearAccountDeleted(id);
      rethrow;
    }

    final pendingCommitting = account == null
        ? Future<void>.value()
        : ref
              .read(serverLifecycleProvider)
              .notifyTailscaleAccountDeleted(account);

    Stores.tailscaleAccount.invalidate();
    state = state.copyWith(
      accounts: state.accounts.withoutId(id, (e) => e.id),
    );
    if (account != null) {
      unawaited(
        TailscaleManager.shared
            .onAccountDeleted(account, waitFor: pendingCommitting)
            .catchError((Object e, StackTrace s) {
              Loggers.app.warning('tailscale delete cleanup ($id)', e, s);
            }),
      );
    }
    if (affectedIds.isNotEmpty) {
      for (final serverId in affectedIds) {
        TryLimiter.reset(serverId);
      }
    }
    try {
      Stores.node.dropCache();
      ref.read(serverLifecycleProvider).notifyTopologyChanged();
      await ref
          .read(serversProvider.notifier)
          .reloadRoutes(refreshConnections: false);
    } catch (e, s) {
      Loggers.app.warning(
        'Reload route nodes after deleting Tailscale account $id',
        e,
        s,
      );
    }
  }
}
