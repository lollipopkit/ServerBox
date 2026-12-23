import 'dart:async';
import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/route/dial_cancel.dart';
import 'package:server_box/core/ssh/noninteractive.dart';
import 'package:server_box/core/utils/blake3.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';

/// Thrown when a non-interactive dial reaches an unapproved `ProxyCommand`.
final class ProxyCommandApprovalRequiredException
    extends SshInteractionRequired {
  const ProxyCommandApprovalRequiredException(this.nodeId, this.commandDigest);

  final String nodeId;
  final String commandDigest;

  @override
  String toString() => 'ProxyCommandApprovalRequiredException($nodeId)';
}

/// Thrown when the user refuses execution of an unapproved `ProxyCommand`.
final class ProxyCommandRejectedException implements Exception {
  const ProxyCommandRejectedException();

  @override
  String toString() => 'ProxyCommandRejectedException';
}

/// Information shown to the user before executing an unapproved [CommandNode].
final class ProxyCommandPromptInfo {
  const ProxyCommandPromptInfo({
    required this.spi,
    required this.node,
    required this.command,
    required this.resolvedCommand,
    this.endpoint,
    this.cancel,
  });

  final Spi spi;
  final CommandNode node;
  final String command;
  final String resolvedCommand;
  final String? endpoint;
  final DialCancel? cancel;

  ProxyCommandPromptInfo withCancel(DialCancel? cancel) =>
      ProxyCommandPromptInfo(
        spi: spi,
        node: node,
        command: command,
        resolvedCommand: resolvedCommand,
        endpoint: endpoint,
        cancel: cancel,
      );
}

/// UI hook installed once at launch via `installProxyCommandSheet`.
/// Defaults to fail-closed (`false`) when no UI sheet is installed.
abstract final class ProxyCommandSheet {
  static Future<bool> Function(
    ProxyCommandPromptInfo info,
    BuildContext? context,
  )
  show = (_, _) async => false;
}

/// Device-local approval registry for `CommandNode` (`ProxyCommand`) hops.
///
/// Approvals are stored in [SettingStore.approvedProxyCommands], which is listed
/// in [SettingStore.deviceLocalKeys] and is never backed up or synced across
/// devices. Each approval binds a `CommandNode.id` to the BLAKE3 digest of its
/// trimmed command string, so any edit, import overwrite, backup restore, or
/// sync change invalidates prior approval automatically.
abstract final class ProxyCommandTrust {
  static Future<void> _writeQueue = Future<void>.value();
  static final Map<String, _InFlightPrompt> _inFlightPrompts = {};

  /// Canonical BLAKE3 digest of [command] after trimming surrounding whitespace.
  static String digestOf(String command) =>
      blake3HexDart(utf8.encode(command.trim()));

  /// Reads all device-local approvals (`nodeId -> blake3(command.trim())`).
  static Map<String, String> loadAll() {
    if (!getIt.isRegistered<SettingStore>()) return const {};
    return Map<String, String>.unmodifiable(
      Stores.setting.approvedProxyCommands.get(),
    );
  }

  /// Whether [command] on [nodeId] is approved on this device.
  ///
  /// When [SettingStore] is registered (main isolate), the live store is
  /// authoritative so revoked or replaced approvals cannot be authorized by a
  /// stale snapshot. When [SettingStore] is unavailable (worker isolates),
  /// falls back to [snapshot].
  static bool isApproved(
    String nodeId,
    String command, {
    Map<String, String>? snapshot,
  }) {
    final trimmed = command.trim();
    if (nodeId.isEmpty || trimmed.isEmpty) return false;
    final expected = digestOf(trimmed);
    if (getIt.isRegistered<SettingStore>()) {
      return Stores.setting.approvedProxyCommands.get()[nodeId] == expected;
    }
    return snapshot != null && snapshot[nodeId] == expected;
  }

  /// Whether any [CommandNode] in [nodes] lacks approval on this device.
  static bool hasUnapproved(
    Iterable<Node> nodes, {
    Map<String, String>? snapshot,
  }) {
    for (final node in nodes) {
      if (node is CommandNode &&
          !isApproved(node.id, node.command, snapshot: snapshot)) {
        return true;
      }
    }
    return false;
  }

  /// Records device-local approval for [nodeId] running [command].
  static Future<void> approve(String nodeId, String command) {
    final trimmed = command.trim();
    if (nodeId.isEmpty || trimmed.isEmpty) return Future<void>.value();
    return _enqueueWrite('Approve ProxyCommand', () {
      _writeApprovalSync(nodeId, trimmed);
    });
  }

  /// Synchronously records device-local approval for [nodeId] running [command]
  /// (used on UI save paths that cannot yield across a conflict check).
  static void approveSync(String nodeId, String command) {
    final trimmed = command.trim();
    if (nodeId.isEmpty || trimmed.isEmpty) return;
    try {
      _writeApprovalSync(nodeId, trimmed);
    } catch (e, s) {
      Loggers.app.warning('Approve ProxyCommand', e, s);
    }
  }

  static void _writeApprovalSync(String nodeId, String trimmedCommand) {
    if (!getIt.isRegistered<SettingStore>()) return;
    final prop = Stores.setting.approvedProxyCommands;
    final next = Map<String, String>.from(prop.get());
    final digest = digestOf(trimmedCommand);
    if (next[nodeId] == digest) return;
    next[nodeId] = digest;
    prop.put(next);
  }

  /// Records device-local approval for every [CommandNode] in [nodes].
  static Future<void> approveNodes(Iterable<Node> nodes) {
    final cmds = [
      for (final node in nodes)
        if (node is CommandNode &&
            node.id.isNotEmpty &&
            node.command.trim().isNotEmpty)
          node,
    ];
    if (cmds.isEmpty) return Future<void>.value();
    return _enqueueWrite('Approve ProxyCommand nodes', () {
      if (!getIt.isRegistered<SettingStore>()) return;
      final prop = Stores.setting.approvedProxyCommands;
      final next = Map<String, String>.from(prop.get());
      var changed = false;
      for (final node in cmds) {
        final digest = digestOf(node.command);
        if (next[node.id] != digest) {
          next[node.id] = digest;
          changed = true;
        }
      }
      if (changed) prop.put(next);
    });
  }

  /// Removes device-local approval for [nodeId].
  static Future<void> forget(String nodeId) {
    if (nodeId.isEmpty) return Future<void>.value();
    return forgetMany([nodeId]);
  }

  /// Removes device-local approvals for every ID in [nodeIds].
  static Future<void> forgetMany(Iterable<String> nodeIds) {
    final ids = nodeIds.where((id) => id.isNotEmpty).toSet();
    if (ids.isEmpty) return Future<void>.value();
    return _enqueueWrite('Forget ProxyCommand approvals', () {
      if (!getIt.isRegistered<SettingStore>()) return;
      final prop = Stores.setting.approvedProxyCommands;
      final next = Map<String, String>.from(prop.get());
      var changed = false;
      for (final id in ids) {
        if (next.remove(id) != null) changed = true;
      }
      if (changed) prop.put(next);
    });
  }

  /// Restores prior approval digests for [previousByNodeId] (null removes).
  static Future<void> restoreDigests(Map<String, String?> previousByNodeId) {
    if (previousByNodeId.isEmpty) return Future<void>.value();
    return _enqueueWrite('Restore ProxyCommand approvals', () {
      if (!getIt.isRegistered<SettingStore>()) return;
      final prop = Stores.setting.approvedProxyCommands;
      final next = Map<String, String>.from(prop.get());
      var changed = false;
      for (final entry in previousByNodeId.entries) {
        final prev = entry.value;
        if (prev == null) {
          if (next.remove(entry.key) != null) changed = true;
        } else if (next[entry.key] != prev) {
          next[entry.key] = prev;
          changed = true;
        }
      }
      if (changed) prop.put(next);
    });
  }

  /// Prompts the user once per `(node.id, command digest)` at a time.
  ///
  /// Concurrent waiters share one modal sheet; cancelling one waiter resolves
  /// only that waiter without dismissing the sheet while other waiters remain.
  static Future<bool> showPrompt(
    ProxyCommandPromptInfo info, {
    BuildContext? context,
  }) {
    final callerCancel = info.cancel;
    if (callerCancel?.isCancelled == true) return Future<bool>.value(false);

    final key = '${info.node.id}::${digestOf(info.command)}';
    var entry = _inFlightPrompts[key];
    if (entry == null || entry.settled || entry.sheetCancel.isCancelled) {
      final sheetCancel = DialCancel();
      final sheetFuture = Future<bool>.sync(
        () => ProxyCommandSheet.show(info.withCancel(sheetCancel), context),
      );
      final created = _InFlightPrompt(sheetCancel, sheetFuture);
      _inFlightPrompts[key] = created;
      void clear() {
        created.settled = true;
        if (identical(_inFlightPrompts[key], created)) {
          _inFlightPrompts.remove(key);
        }
      }
      unawaited(
        sheetFuture.then<void>((_) => clear(), onError: (Object _) => clear()),
      );
      entry = created;
    }

    final activeEntry = entry;
    activeEntry.activeWaiters++;
    final waiter = Completer<bool>();
    var settled = false;
    void Function()? disposeCancel;

    void onCallerCancel() {
      if (settled) return;
      settled = true;
      disposeCancel?.call();
      activeEntry.activeWaiters--;
      if (activeEntry.activeWaiters <= 0) {
        activeEntry.sheetCancel.cancel();
        if (identical(_inFlightPrompts[key], activeEntry)) {
          _inFlightPrompts.remove(key);
        }
      }
      if (!waiter.isCompleted) waiter.complete(false);
    }

    if (callerCancel != null) {
      disposeCancel = callerCancel.listen(onCallerCancel);
    }

    unawaited(
      activeEntry.future.then(
        (ok) {
          if (settled) return;
          settled = true;
          disposeCancel?.call();
          activeEntry.activeWaiters--;
          if (!waiter.isCompleted) waiter.complete(ok);
        },
        onError: (Object e, StackTrace s) {
          if (settled) return;
          settled = true;
          disposeCancel?.call();
          activeEntry.activeWaiters--;
          if (!waiter.isCompleted) waiter.completeError(e, s);
        },
      ),
    );

    return waiter.future;
  }

  static Future<void> _enqueueWrite(String label, void Function() write) {
    final next = _writeQueue.then((_) {
      try {
        write();
      } catch (e, s) {
        Loggers.app.warning(label, e, s);
      }
    });
    _writeQueue = next.catchError((Object _) {});
    return next;
  }
}

final class _InFlightPrompt {
  _InFlightPrompt(this.sheetCancel, this.future);

  final DialCancel sheetCancel;
  final Future<bool> future;
  int activeWaiters = 0;
  bool settled = false;
}
