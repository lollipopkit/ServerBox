import 'dart:async';
import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/reactive_ui_store.dart';
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/widget/plugin_reactive/dispatcher.dart';
import 'package:server_box/view/widget/plugin_reactive/scopes.dart';
import 'package:server_box/view/widget/plugin_ui.dart';
import 'package:server_box/view/widget/surface_widgets.dart';

/// Invokes a plugin's remote `ui.action` handler and returns a validated
/// sparse state patch + host side effects. [isPoll] lets the host suppress
/// interactive prompts (e.g. sudo password sheets) during background polling.
typedef PluginRemoteActionExecutor =
    Future<PluginUiActionResult> Function(
      String actionId,
      Map<String, Object?> payload, {
      required bool isPoll,
    });

/// Handle allowing an enclosing scroll view (such as [PluginRunPage]'s outer
/// `RefreshIndicator`) to invoke the reactive spec's `refreshAction` without
/// nesting a second vertical `SingleChildScrollView`.
final class PluginReactiveController {
  Future<void> Function()? _onRefresh;
  Future<void> Function(PluginUiActionSpec action)? _onDispatch;
  final ValueNotifier<bool> _busy = ValueNotifier<bool>(false);
  bool _disposed = false;
  bool _desiredBusy = false;

  ValueListenable<bool> get busyListenable => _busy;

  Future<void> refresh() => _onRefresh?.call() ?? Future<void>.value();

  Future<void> dispatch(PluginUiActionSpec action) =>
      _onDispatch?.call(action) ?? Future<void>.value();

  void _setBusy(bool value, {bool defer = false}) {
    if (_disposed) return;
    _desiredBusy = value;
    final phase = SchedulerBinding.instance.schedulerPhase;
    final mustDefer =
        defer ||
        phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.transientCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks;
    if (mustDefer) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed && _busy.value != _desiredBusy) {
          _busy.value = _desiredBusy;
        }
      });
      return;
    }
    if (_busy.value != value) _busy.value = value;
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _onRefresh = null;
    _onDispatch = null;
    _busy.dispose();
  }
}

/// High-performance Riverpod-backed reactive renderer for [PluginUiSpec].
///
/// - Mounts [spec] into `pluginStoreProvider(sessionId)` once per mount / hot
///   reload, preserving existing user state on Stateful Hot Reload.
/// - Local interactions (search, sort, filter, tabs, switches, inputs, opening
///   sheets/sub-pages) mutate Riverpod keys in 0ms without invoking Wasm.
/// - Every bound widget subscribes only to its own key or derived DAG node via
///   `pluginValueProvider` with O(1) revision equality.
/// - Remote actions slice only `sendKeys`, track in-flight counts accurately,
///   discard stale or cross-session responses, and apply sparse patches +
///   non-blocking host effects (`Toast`, `Sheet`, `Page`, `Copy`, `Trigger`).
typedef PluginRunJobExecutor =
    Future<void> Function(
      String method,
      Map<String, Object?> args,
      String? title,
    );

typedef PluginOpenDepsCallback = Future<void> Function(List<String> tools);

class PluginReactiveView extends ConsumerStatefulWidget {
  final String sessionId;
  final PluginUiSpec spec;
  final String? serverId;
  final String? pluginId;
  final BigInt? pluginGeneration;
  final bool allowNetwork;
  final List<String> httpAllow;
  final PluginRemoteActionExecutor onRemoteAction;
  final PluginRunJobExecutor? onRunJob;
  final PluginOpenDepsCallback? onOpenDeps;
  final PluginReactiveController? controller;
  final bool preserveStateOnSpecUpdate;

  /// When true, renders a full-page [CustomScrollView] where top-level lists
  /// and tables become lazily virtualized slivers without nested scroll boxes.
  final bool scrollable;
  final List<Widget> headerSlivers;
  final EdgeInsetsGeometry? scrollPadding;
  final ScrollPhysics? scrollPhysics;
  final Future<void> Function()? onRefresh;

  const PluginReactiveView({
    super.key,
    required this.sessionId,
    required this.spec,
    this.serverId,
    this.pluginId,
    this.pluginGeneration,
    this.allowNetwork = false,
    this.httpAllow = const [],
    required this.onRemoteAction,
    this.onRunJob,
    this.onOpenDeps,
    this.controller,
    this.preserveStateOnSpecUpdate = true,
    this.scrollable = false,
    this.headerSlivers = const [],
    this.scrollPadding,
    this.scrollPhysics,
    this.onRefresh,
  });

  @override
  ConsumerState<PluginReactiveView> createState() => _PluginReactiveViewState();
}

/// Who asked for a remote action.
enum _RemoteKind {
  /// The person, by a button, a switch, a row.
  user,

  /// The page: its first load, a refresh.
  load,

  /// The timer.
  poll,
}

/// The place of the action a follow-up belongs to: see `_runRemote`.
typedef _RemoteOwner = ({int seq, int turn});

class _PluginReactiveViewState extends ConsumerState<PluginReactiveView>
    with WidgetsBindingObserver {
  static const _maxTriggerDepth = 3;

  Timer? _pollTimer;

  /// Incremented whenever `sessionId` changes so an in-flight call from an
  /// earlier visit to the same session ID cannot mutate the reopened session.
  int _sessionEpoch = 0;

  /// Counts every remote action started, and those the user started.
  int _actionSeq = 0;
  int _userTurn = 0;

  /// The latest of the user's whose answer was applied.
  int _userAnswered = 0;
  int _initSeq = 0;
  int _inFlightUser = 0;
  bool _pollInFlight = false;
  bool _initInFlight = false;
  bool _initializing = false;
  bool _hasInitialized = false;
  bool _tickersEnabled = true;
  bool _appActive = true;
  final ValueNotifier<bool> _userBusy = ValueNotifier<bool>(false);
  int _sheetTokenSeq = 0;
  final List<({int token, BuildContext ctx, Route<dynamic>? route})>
  _sheetStack = [];
  int _openSheets = 0;
  int _pushedSubPages = 0;
  bool _disposed = false;

  void _disposeUserBusyIfIdle() {
    if (_disposed && _openSheets == 0 && _pushedSubPages == 0) {
      _userBusy.dispose();
    }
  }

  static bool _isAppBackgrounded(AppLifecycleState? state) =>
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.detached;

  @override
  void initState() {
    super.initState();
    _appActive = !_isAppBackgrounded(WidgetsBinding.instance.lifecycleState);
    WidgetsBinding.instance.addObserver(this);
    _attachController(widget.controller);
    _mountSpec(preserve: false, runInit: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tickers = TickerMode.valuesOf(context).enabled;
    if (tickers != _tickersEnabled) {
      _tickersEnabled = tickers;
      _configurePoll();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = !_isAppBackgrounded(state);
    if (active != _appActive) {
      _appActive = active;
      _configurePoll();
    }
  }

  void _attachController(PluginReactiveController? ctrl) {
    if (ctrl == null) return;
    ctrl._onRefresh = _handleManualRefresh;
    ctrl._onDispatch = (action) => _dispatch(action);
    ctrl._setBusy(_userBusy.value, defer: true);
  }

  void _detachController(PluginReactiveController? ctrl) {
    if (ctrl == null) return;
    ctrl._onRefresh = null;
    ctrl._onDispatch = null;
    ctrl._setBusy(false, defer: true);
  }

  @override
  void didUpdateWidget(covariant PluginReactiveView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _detachController(oldWidget.controller);
      _attachController(widget.controller);
    }
    if (oldWidget.sessionId != widget.sessionId) {
      _sessionEpoch++;
      _actionSeq++;
      _userAnswered = ++_userTurn;
      _initSeq++;
      _inFlightUser = 0;
      _pollInFlight = false;
      _initInFlight = false;
      if (_userBusy.value) _userBusy.value = false;
      final toClose = List.of(_sheetStack);
      _sheetStack.clear();
      if (toClose.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _closeSheetEntries(toClose);
        });
      }
      widget.controller?._setBusy(false, defer: true);
      _mountSpec(preserve: false, runInit: true);
    } else if (!identical(oldWidget.spec, widget.spec)) {
      final prevInit = oldWidget.spec.initAction;
      final nextInit = widget.spec.initAction;
      final initChanged =
          prevInit != nextInit && nextInit != null && nextInit.isNotEmpty;
      _mountSpec(
        preserve: widget.preserveStateOnSpecUpdate,
        runInit: initChanged,
      );
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _detachController(widget.controller);
    _pollTimer?.cancel();
    _pollTimer = null;
    _sheetStack.clear();
    _disposeUserBusyIfIdle();
    super.dispose();
  }

  Future<void> _handleManualRefresh() {
    final action = widget.spec.refreshAction ?? widget.spec.initAction;
    if (action == null || action.isEmpty) return Future<void>.value();
    return _runRemote(action, const {}, _RemoteKind.load, depth: 0);
  }

  void _mountSpec({required bool preserve, required bool runInit}) {
    _pollTimer?.cancel();
    _pollTimer = null;
    final targetSession = widget.sessionId;
    final epoch = _sessionEpoch;
    final targetSpec = widget.spec;
    final initAction = targetSpec.initAction;
    final hasInit = initAction != null && initAction.isNotEmpty;
    if (runInit) {
      _initSeq++;
      _initInFlight = false;
      _hasInitialized = false;
      _initializing = hasInit;
    } else if (_initializing && !hasInit) {
      _initSeq++;
      _initInFlight = false;
      _initializing = false;
      _hasInitialized = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _sessionEpoch != epoch ||
          widget.sessionId != targetSession ||
          !identical(widget.spec, targetSpec)) {
        return;
      }
      ref
          .read(pluginStoreProvider(targetSession).notifier)
          .mountSpec(targetSpec, preserveState: preserve);
      _configurePoll();
      final shouldInit =
          (runInit || (!_hasInitialized && !_initInFlight)) && hasInit;
      if (shouldInit) {
        final initSeq = ++_initSeq;
        _initInFlight = true;
        unawaited(_runInitialLoad(initAction, targetSession, initSeq));
      } else if (_initializing && !_initInFlight) {
        _hasInitialized = true;
        setState(() => _initializing = false);
      }
    });
  }

  Future<void> _runInitialLoad(
    String actionId,
    String targetSession,
    int initSeq,
  ) async {
    try {
      await _runRemote(actionId, const {}, _RemoteKind.load, depth: 0);
    } finally {
      if (mounted &&
          widget.sessionId == targetSession &&
          initSeq == _initSeq) {
        _initInFlight = false;
        _hasInitialized = true;
        if (_initializing) {
          setState(() => _initializing = false);
        }
      }
    }
  }

  bool get _pollAllowed =>
      _appActive && (_tickersEnabled || _pushedSubPages > 0);

  void _configurePoll() {
    _pollTimer?.cancel();
    _pollTimer = null;
    if (!_pollAllowed) return;
    final poll = widget.spec.poll;
    if (poll == null || poll.action.isEmpty) return;
    final ms = poll.intervalMs.clamp(1000, 3600000);
    _pollTimer = Timer.periodic(Duration(milliseconds: ms), (_) {
      if (!mounted ||
          !_pollAllowed ||
          _pollInFlight ||
          _inFlightUser > 0) {
        return;
      }
      unawaited(_runRemote(poll.action, const {}, _RemoteKind.poll, depth: 0));
    });
  }

  Future<void> _dispatch(
    PluginUiActionSpec action, {
    Map<String, Object?>? row,
    int depth = 0,
  }) async {
    if (!mounted) return;
    final sid = widget.sessionId;
    final notifier = ref.read(pluginStoreProvider(sid).notifier);
    switch (action) {
      case PluginUiActionSet(:final key, :final value):
        notifier.setLocal(key, value);
      case PluginUiActionToggle(:final key):
        notifier.toggleLocal(key);
      case PluginUiActionOpenSheet(:final sheet, :final set, :final fromRow):
        notifier.applyRowContext(row, fromRow, set);
        unawaited(_openSheet(sheet));
      case PluginUiActionCloseSheet():
        _closeTopSheet();
      case PluginUiActionPushPage(:final page, :final set, :final fromRow):
        notifier.applyRowContext(row, fromRow, set);
        unawaited(_pushPage(page));
      case PluginUiActionPopPage():
        _popSubPage();
      case PluginUiActionCopy(:final text):
        final resolved = interpolatePluginTemplate(ref, sid, text, row: row);
        Pfs.copy(resolved);
        Toast.show(libL10n.copy);
      case PluginUiActionOpenDeps(:final tools):
        final opener = widget.onOpenDeps;
        if (opener != null) {
          unawaited(opener(tools));
        }
      case PluginUiActionRemote(
        :final action,
        :final sendKeys,
        :final args,
        :final fromRow,
        :final confirm,
      ):
        if (confirm != null) {
          final msg = interpolatePluginTemplate(
            ref,
            sid,
            confirm.message,
            row: row,
          );
          final title = interpolatePluginTemplate(
            ref,
            sid,
            confirm.title,
            row: row,
          );
          final epoch = _sessionEpoch;
          final ok = await context.showSheet<bool>(
            title: title,
            child: Text(msg),
            actions: confirm.confirmLabel != null
                ? [
                    Btn.cancel(),
                    Btn.text(
                      text: confirm.confirmLabel!,
                      textStyle: confirm.destructive
                          ? TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            )
                          : null,
                      onTap: () => context.popSheet(true),
                    ),
                  ]
                : (confirm.destructive ? Btnx.cancelRedOk : Btnx.cancelOk),
          );
          if (ok != true ||
              !mounted ||
              _sessionEpoch != epoch ||
              widget.sessionId != sid) {
            return;
          }
        }
        final payload = <String, Object?>{
          ...notifier.sliceKeys(sendKeys),
          ...args,
          if (row != null)
            for (final entry in fromRow.entries) entry.key: row[entry.value],
        };
        await _runRemote(action, payload, _RemoteKind.user, depth: depth);
    }
  }

  /// Runs [actionId] and applies what it answers, if that is still wanted.
  ///
  /// Two can overlap: a refresh pulled while a restart runs. A refresh or a
  /// poll is outdated once anything started after it. What the user asked for
  /// ([_RemoteKind.user]) is outdated only once something they asked for later
  /// has answered; a refresh in between does not take it back. An outdated
  /// answer is dropped whole: its effects show what its patch brought, and a
  /// confirmation opened without it would show the action before. Why a user
  /// action failed is always said.
  Future<void> _runRemote(
    String actionId,
    Map<String, Object?> payload,
    _RemoteKind kind, {
    required int depth,
    _RemoteOwner? owner,
  }) async {
    final targetSession = widget.sessionId;
    final epoch = _sessionEpoch;
    final isPoll = kind == _RemoteKind.poll;
    final byUser = kind == _RemoteKind.user;
    // A follow-up of the user's reads the state again, so a refresh already on
    // its way is the older one. It keeps its owner's turn.
    final seq = byUser || owner == null ? ++_actionSeq : owner.seq;
    final turn = byUser ? owner?.turn ?? ++_userTurn : 0;
    bool current() =>
        mounted && _sessionEpoch == epoch && widget.sessionId == targetSession;
    bool wanted() =>
        current() && (byUser ? turn >= _userAnswered : seq == _actionSeq);
    if (isPoll) {
      _pollInFlight = true;
    } else {
      _inFlightUser++;
      if (!_userBusy.value) {
        _userBusy.value = true;
        widget.controller?._setBusy(true);
      }
    }
    try {
      final result = await widget.onRemoteAction(
        actionId,
        payload,
        isPoll: isPoll,
      );
      if (!wanted()) return;
      if (byUser) {
        _userAnswered = turn;
        // Invalidate any earlier in-flight refresh/poll so it cannot overwrite
        // the patch just applied by this user action.
        _actionSeq++;
      }
      ref
          .read(pluginStoreProvider(targetSession).notifier)
          .applyPatch(result.patch);
      for (final eff in result.effects) {
        if (!wanted()) break;
        await _applyEffect(
          eff,
          kind,
          depth: depth,
          owner: (seq: seq, turn: turn),
        );
      }
    } catch (e, s) {
      if (!isPoll && (byUser ? current() : wanted())) {
        showPluginErrorToast(e, s, 'reactiveAction');
      }
    } finally {
      if (_sessionEpoch == epoch && widget.sessionId == targetSession) {
        if (isPoll) {
          _pollInFlight = false;
        } else {
          _inFlightUser = math.max(0, _inFlightUser - 1);
          if (mounted && _inFlightUser == 0 && _userBusy.value) {
            _userBusy.value = false;
            widget.controller?._setBusy(false);
          }
        }
      }
    }
  }

  Future<void> _applyEffect(
    PluginUiEffect effect,
    _RemoteKind kind, {
    required int depth,
    required _RemoteOwner owner,
  }) async {
    final sid = widget.sessionId;
    switch (effect) {
      case PluginUiEffectToast(:final message, :final tone):
        final text = interpolatePluginTemplate(ref, sid, message);
        switch (tone) {
          case PluginUiTone.success:
            Toast.success(text);
          case PluginUiTone.danger || PluginUiTone.warning:
            Toast.error(text);
          case PluginUiTone.neutral || PluginUiTone.primary || PluginUiTone.info:
            Toast.show(text);
        }
      case PluginUiEffectOpenSheet(:final sheet):
        // Non-blocking so subsequent effects (e.g. Toast) run immediately and
        // `_inFlightUser` is not held open while the user interacts with the sheet.
        unawaited(_openSheet(sheet));
      case PluginUiEffectCloseSheet():
        _closeTopSheet();
      case PluginUiEffectPushPage(:final page):
        unawaited(_pushPage(page));
      case PluginUiEffectPopPage():
        _popSubPage();
      case PluginUiEffectCopy(:final text):
        Pfs.copy(interpolatePluginTemplate(ref, sid, text));
        Toast.show(libL10n.copy);
      case PluginUiEffectTrigger(:final action):
        if (depth < _maxTriggerDepth) {
          await _runRemote(
            action,
            const {},
            // A poll's follow-up is busy like a refresh, as it always was.
            kind == _RemoteKind.poll ? _RemoteKind.load : kind,
            depth: depth + 1,
            owner: owner,
          );
        }
      case PluginUiEffectRunJob(:final method, :final args, :final title):
        final runner = widget.onRunJob;
        if (runner != null) {
          final resolvedTitle = title != null
              ? interpolatePluginTemplate(ref, sid, title)
              : null;
          unawaited(runner(method, args, resolvedTitle));
        }
      case PluginUiEffectOpenDeps(:final tools):
        final opener = widget.onOpenDeps;
        if (opener != null) {
          unawaited(opener(tools));
        }
    }
  }

  void _closeTopSheet() {
    while (_sheetStack.isNotEmpty) {
      final top = _sheetStack.removeLast();
      final route = top.route;
      if (top.ctx.mounted && route != null && route.isActive) {
        Navigator.of(top.ctx, rootNavigator: true).removeRoute(route);
        return;
      }
      if (top.ctx.mounted && route == null) {
        top.ctx.popSheet();
        return;
      }
    }
  }

  static void _closeSheetEntries(
    List<({int token, BuildContext ctx, Route<dynamic>? route})> entries,
  ) {
    for (final entry in entries.reversed) {
      final route = entry.route;
      if (entry.ctx.mounted && route != null && route.isActive) {
        Navigator.of(entry.ctx, rootNavigator: true).removeRoute(route);
      }
    }
  }

  Future<void> _dispatchForSession(
    String expectedSession,
    int expectedEpoch,
    PluginUiActionSpec action, {
    Map<String, Object?>? row,
    int depth = 0,
  }) {
    if (!mounted ||
        _sessionEpoch != expectedEpoch ||
        widget.sessionId != expectedSession) {
      return Future<void>.value();
    }
    return _dispatch(action, row: row, depth: depth);
  }

  void _popSubPage() {
    if (_pushedSubPages <= 0 || !mounted) return;
    Navigator.of(context).maybePop();
  }

  Future<void> _openSheet(String sheetId) async {
    final sheet = widget.spec.sheets[sheetId];
    if (sheet == null || !mounted) return;
    final sid = widget.sessionId;
    final epoch = _sessionEpoch;
    final token = ++_sheetTokenSeq;
    final title = interpolatePluginTemplate(ref, sid, sheet.title);
    Future<void> dispatchScoped(
      PluginUiActionSpec action, {
      Map<String, Object?>? row,
      int depth = 0,
    }) => _dispatchForSession(sid, epoch, action, row: row, depth: depth);
    _openSheets++;
    try {
      await context.showSheet<void>(
        title: title,
        child: Builder(
          builder: (sheetCtx) {
            if (!_disposed &&
                _sessionEpoch == epoch &&
                widget.sessionId == sid &&
                !_sheetStack.any((e) => e.token == token)) {
              _sheetStack.add((
                token: token,
                ctx: sheetCtx,
                route: ModalRoute.of(sheetCtx),
              ));
            }
            return SingleChildScrollView(
              child: PluginTargetScope(
                serverId: widget.serverId,
                pluginId: widget.pluginId,
                pluginGeneration: widget.pluginGeneration,
                allowNetwork: widget.allowNetwork,
                httpAllow: widget.httpAllow,
                child: ReactiveNode(
                  sessionId: sid,
                  node: sheet.body,
                  userBusy: _userBusy,
                  dispatch: dispatchScoped,
                ),
              ),
            );
          },
        ),
        actions: [
          Btn.cancel(),
          if (sheet.submitAction case final submit?)
            _userBusy.listenVal(
              (busy) => Builder(
                builder: (ctx) => Btn.text(
                  text: sheet.submitLabel ?? libL10n.ok,
                  textStyle: sheet.destructive
                      ? TextStyle(color: Theme.of(ctx).colorScheme.error)
                      : null,
                  onTap: busy ? null : () => unawaited(dispatchScoped(submit)),
                ),
              ),
            ),
        ],
      );
    } finally {
      _sheetStack.removeWhere((e) => e.token == token);
      _openSheets = math.max(0, _openSheets - 1);
      _disposeUserBusyIfIdle();
    }
  }

  Future<void> _pushPage(String pageId) async {
    final page = widget.spec.pages[pageId];
    if (page == null || !mounted) return;
    final sid = widget.sessionId;
    final epoch = _sessionEpoch;
    final title = interpolatePluginTemplate(ref, sid, page.title);
    Future<void> dispatchScoped(
      PluginUiActionSpec action, {
      Map<String, Object?>? row,
      int depth = 0,
    }) => _dispatchForSession(sid, epoch, action, row: row, depth: depth);
    _pushedSubPages++;
    _configurePoll();
    try {
      await Navigator.of(context).push<void>(
        AppPageRoute<void>(
          builder: (_) => Scaffold(
            appBar: CustomAppBar(title: Text(title)),
            body: PluginTargetScope(
              serverId: widget.serverId,
              pluginId: widget.pluginId,
              pluginGeneration: widget.pluginGeneration,
              allowNetwork: widget.allowNetwork,
              httpAllow: widget.httpAllow,
              child: _buildCenteredSliverScrollView(
                padding: const EdgeInsets.fromLTRB(13, 12, 13, 24),
                buildSliver: (bottomSpacing) => ReactiveSliverNode(
                  sessionId: sid,
                  node: page.body,
                  userBusy: _userBusy,
                  dispatch: dispatchScoped,
                  bottomSpacing: bottomSpacing,
                ),
              ),
            ),
          ),
        ),
      );
    } finally {
      _pushedSubPages = math.max(0, _pushedSubPages - 1);
      if (_disposed) {
        _disposeUserBusyIfIdle();
      } else {
        _configurePoll();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep the auto-disposed session store alive across the initial `initAction`
    // loading gate (before any reactive child mounts to watch it) without
    // rebuilding on key mutations.
    ref.watch(pluginStoreProvider(widget.sessionId).select((s) => s.specRev));
    final fadeDuration = context.motion(Durations.short3);
    if (!widget.scrollable) {
      final child = _initializing
          ? const Padding(
              key: ValueKey('plugin_reactive_init_loading'),
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: LoadingRing.medium),
            )
          : KeyedSubtree(
              key: const ValueKey('plugin_reactive_content'),
              child: ReactiveNode(
                sessionId: widget.sessionId,
                node: widget.spec.root,
                userBusy: _userBusy,
                dispatch: _dispatch,
              ),
            );
      return PluginTargetScope(
        serverId: widget.serverId,
        pluginId: widget.pluginId,
        pluginGeneration: widget.pluginGeneration,
        allowNetwork: widget.allowNetwork,
        httpAllow: widget.httpAllow,
        child: AnimatedSwitcher(
          duration: fadeDuration,
          layoutBuilder: (currentChild, previousChildren) => Stack(
            alignment: AlignmentDirectional.topStart,
            fit: StackFit.passthrough,
            children: [...previousChildren, ?currentChild],
          ),
          child: child,
        ),
      );
    }
    final padding =
        widget.scrollPadding ?? const EdgeInsets.fromLTRB(13, 12, 13, 24);
    if (widget.headerSlivers.isNotEmpty) {
      // Keep headerSlivers mounted once so cross-fading never duplicates them.
      final scrollView = _buildCenteredSliverScrollView(
        padding: padding,
        physics: _initializing ? null : widget.scrollPhysics,
        headerSlivers: widget.headerSlivers,
        buildSliver: (bottomSpacing) => _initializing
            ? const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: LoadingRing.medium),
              )
            : ReactiveSliverNode(
                sessionId: widget.sessionId,
                node: widget.spec.root,
                userBusy: _userBusy,
                dispatch: _dispatch,
                bottomSpacing: bottomSpacing,
              ),
      );
      return PluginTargetScope(
        serverId: widget.serverId,
        pluginId: widget.pluginId,
        pluginGeneration: widget.pluginGeneration,
        allowNetwork: widget.allowNetwork,
        httpAllow: widget.httpAllow,
        child: widget.onRefresh == null
            ? scrollView
            : RefreshIndicator(
                onRefresh: widget.onRefresh!,
                notificationPredicate: _initializing
                    ? (_) => false
                    : defaultScrollNotificationPredicate,
                child: scrollView,
              ),
      );
    }
    final Widget body;
    if (_initializing) {
      body = const KeyedSubtree(
        key: ValueKey('plugin_reactive_init_loading'),
        child: Center(child: LoadingRing.medium),
      );
    } else {
      final scrollView = _buildCenteredSliverScrollView(
        padding: padding,
        physics: widget.scrollPhysics,
        buildSliver: (bottomSpacing) => ReactiveSliverNode(
          sessionId: widget.sessionId,
          node: widget.spec.root,
          userBusy: _userBusy,
          dispatch: _dispatch,
          bottomSpacing: bottomSpacing,
        ),
      );
      body = KeyedSubtree(
        key: const ValueKey('plugin_reactive_content'),
        child: widget.onRefresh == null
            ? scrollView
            : RefreshIndicator(
                onRefresh: widget.onRefresh!,
                child: scrollView,
              ),
      );
    }
    // Avoid AnimatedSwitcher (Opacity saveLayer) over the whole CustomScrollView.
    return PluginTargetScope(
      serverId: widget.serverId,
      pluginId: widget.pluginId,
      pluginGeneration: widget.pluginGeneration,
      allowNetwork: widget.allowNetwork,
      httpAllow: widget.httpAllow,
      child: body,
    );
  }
}

Widget _buildCenteredSliverScrollView({
  required EdgeInsetsGeometry padding,
  required Widget Function(double bottomSpacing) buildSliver,
  List<Widget> headerSlivers = const [],
  ScrollPhysics? physics,
}) {
  return LayoutBuilder(
    builder: (context, cons) {
      final resolved = padding.resolve(Directionality.of(context));
      final maxW =
          cons.maxWidth.isFinite ? cons.maxWidth : kPluginWorkspaceMaxWidth;
      final extraSide = math.max(0.0, (maxW - kPluginWorkspaceMaxWidth) / 2);
      final left = math.max(resolved.left, extraSide);
      final right = math.max(resolved.right, extraSide);
      return CustomScrollView(
        physics: physics,
        slivers: [
          // Keep bottom padding inside the trailing sliver (not outer
          // SliverPadding) so SliverFillRemaining computes exact viewport height
          // without creating a 24px phantom scroll extent.
          SliverPadding(
            padding: EdgeInsets.fromLTRB(left, resolved.top, right, 0),
            sliver: SliverMainAxisGroup(
              slivers: [
                ...headerSlivers,
                buildSliver(resolved.bottom),
              ],
            ),
          ),
        ],
      );
    },
  );
}
