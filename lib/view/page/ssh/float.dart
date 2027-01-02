import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/keybinding.dart';
import 'package:server_box/data/model/app/tab.dart';
import 'package:server_box/data/model/terminal/modifier_latch.dart';
import 'package:server_box/data/model/terminal/virtual_key.dart';
import 'package:server_box/data/provider/app/keybindings.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/app/terminal_shell.dart';
import 'package:server_box/data/provider/virtual_keyboard.dart';
import 'package:server_box/data/res/terminal.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/monitor_terminal.dart';
import 'package:server_box/data/terminal/terminal_clipboard_image_paste.dart';
import 'package:server_box/data/terminal/terminal_session.dart';
import 'package:server_box/data/terminal/virtual_key_support.dart';
import 'package:server_box/view/page/ssh/present_server.dart';
import 'package:server_box/view/page/ssh/widget/mosh_status_banner.dart';
import 'package:server_box/view/page/ssh/widget/terminal_header.dart';
import 'package:server_box/view/page/ssh/widget/terminal_shortcuts.dart';
import 'package:server_box/view/page/ssh/widget/virtual_key_metrics.dart';
import 'package:server_box/view/page/ssh/widget/virtual_key_semantics.dart';
import 'package:server_box/view/widget/float_shell.dart';
import 'package:server_box/view/widget/terminal_look_scope.dart';
import 'package:xterm_plus/core.dart';
import 'package:xterm_plus/ui.dart' hide TerminalThemes;

/// A terminal, over whatever else is on screen.
///
/// The same shell the tab has, not a second one on the same server — see
/// [FloatingTerminal], which is also why the tab draws a placeholder while
/// this is up. The window itself is [FloatShell], shared with the Agent's.
class TerminalFloatingShell extends ConsumerWidget {
  const TerminalFloatingShell({super.key, required this.area});

  /// The box this is painted in, measured by the caller.
  final Size area;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final floating = ref.watch(terminalShellProvider);
    final shell = ref.read(terminalShellProvider.notifier);

    return FloatShell(
      area: area,
      visible: floating != null,
      mode: floating.mode,
      geometry: terminalShellGeometry,
      title: floating?.title ?? libL10n.terminal,
      icon: Icons.terminal,
      onExpand: shell.expand,
      onCollapse: shell.collapse,
      // Taken back to where it came from, not merely closed: the shell is
      // still running and the tab is where the rest of what you can do with it
      // lives — snippets, sudo, tmux, the file browser.
      onHide: () {
        shell.hide();
        ref.read(homeTabRequestProvider.notifier).go(AppTab.ssh);
      },
      hideTooltip: context.l10n.floatReturnToTab,
      // Empty the moment the terminal goes back, rather than kept for the two
      // hundred milliseconds the window takes to fade: the tab puts its own
      // view back on this session in the same frame, and two of them on one
      // terminal is exactly what the placeholder exists to prevent.
      builder: (_) => switch (floating) {
        null => const SizedBox.shrink(),
        final it => _FloatTerminal(key: ValueKey(it.session), session: it.session),
      },
    );
  }
}

/// What the window holds: the terminal, and on a phone the keys a terminal
/// needs that a software keyboard has not got.
class _FloatTerminal extends ConsumerStatefulWidget {
  const _FloatTerminal({super.key, required this.session});

  final TerminalSession session;

  @override
  ConsumerState<_FloatTerminal> createState() => _FloatTerminalState();
}

class _FloatTerminalState extends ConsumerState<_FloatTerminal> {
  final _controller = TerminalController();
  final _focusNode = FocusNode();
  final _termKey = GlobalKey<TerminalViewState>();
  final _ctrlACShortcuts = TerminalCtrlACHandler();
  ValueNotifier<double>? _termSizeNoti;
  bool _termSizeBindScheduled = false;

  Terminal get _terminal => widget.session.terminal;

  @override
  void initState() {
    super.initState();
    _scheduleTermSizeBind();
  }

  void _scheduleTermSizeBind() {
    if (_termSizeBindScheduled) return;
    _termSizeBindScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _termSizeBindScheduled = false;
      if (!mounted) return;
      final noti = _termKey.currentState?.textSizeNoti;
      if (identical(noti, _termSizeNoti)) return;
      _termSizeNoti = noti;
      setState(() {});
    });
  }

  @override
  void dispose() {
    _termSizeNoti = null;
    _ctrlACShortcuts.dispose();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final appShortcuts = ref.watch(keybindingsProvider).shortcutsFor(const [
      KbScope.global,
    ]);
    return TerminalLookScope(
      builder: (context, look) {
        return ColoredBox(
          color: look.opaqueBackground,
          child: Column(
            children: [
              Expanded(
                child: Stack(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 7),
                      child: TerminalView(
                        _terminal,
                        key: _termKey,
                        controller: _controller,
                        focusNode: _focusNode,
                        textStyle: TerminalLook.styleOf(context),
                        theme: look.theme,
                        backgroundOpacity: 0,
                        keyboardType: TextInputType.text,
                        keyboardAppearance: look.brightness,
                        deleteDetection: isMobile,
                        // The same convention the tab keeps: copy what is selected,
                        // and paste when nothing is.
                        onSecondaryTapUp: (_, _) =>
                            unawaited(_clipboardAction()),
                        onCopied: _onCopied,
                        onCopyFailed: (e, s) {
                          if (mounted) {
                            context.showErrSheet(e, s, libL10n.copy);
                          }
                        },
                        onSelectAll: () => _termKey
                            .currentState
                            ?.laidOutRenderTerminal
                            ?.selectAll(),
                        onPaste: () => unawaited(_paste()),
                        shortcuts: mergeTerminalShortcuts(
                          context,
                          appShortcuts,
                        ),
                        onKeyEvent: (focusNode, event) =>
                            _ctrlACShortcuts.handle(
                              focusNode: focusNode,
                              event: event,
                              controller: _controller,
                              termKey: _termKey,
                              customShortcuts: appShortcuts,
                            ),
                        autofocus: false,
                        hideScrollBar: false,
                        predictionOverlay: widget.session.predictionOverlay,
                      ),
                    ),
                    Positioned(
                      top: 6,
                      left: 8,
                      right: 8,
                      child: MoshStatusBanner(
                        linkStatus: widget.session.moshLinkStatus,
                        onRebind: () => widget.session.moshSession?.rebind(),
                      ),
                    ),
                  ],
                ),
              ),
              if (isMobile) _buildKeys(look.isDark),
            ],
          ),
        );
      },
    );
  }
}

extension _Utils on _FloatTerminalState {
  /// The keys this window can actually serve.
  ///
  /// The tab's strip carries four more — snippets, the file browser, the sudo
  /// password, the tmux switcher — and every one of them opens a page or a
  /// dialog belonging to the terminal *page*, which is not what is in this
  /// window. Left in, they would be buttons that take a tap and do nothing,
  /// which is the failure `VirtualKeySupport.worksOn` exists to avoid; so they are not
  /// drawn here, on the same terms.
  ///
  /// Read on every build rather than cached: this is a short list behind a
  /// widget that rebuilds only when a modifier is armed, and a strip that went
  /// stale the moment the keys were reordered in the settings would be the
  /// more surprising of the two.
  List<VirtualKey> get _keys {
    final disabled = Stores.setting.sshVirtKeysDisabled.fetch().toSet();
    final spi = widget.session.spi;
    // The same answer the strip on the page reaches, from the same field, so
    // the two cannot come to different conclusions about the same button.
    final server = spi == null ? null : ref.readPresentServer(spi.id);
    final shellUsesAgent =
        widget.session.backend is MonitorShellBackend ||
        (spi != null &&
            widget.session.backend == null &&
            serverShellUsesAgent(
              spi,
              server?.agentAccess,
              activeTransport: server?.activeTransport,
            ));
    final supportsTmux = resolveTerminalTmuxSupport(
      backend: widget.session.backend,
      spi: spi,
      shellUsesAgent: shellUsesAgent,
      bypassMosh: widget.session.bypassMosh,
      agentCapabilities: server?.agentCapabilities,
    );
    return Stores.setting.virtualKeys()
        .where((key) => !disabled.contains(key.name))
        .where(
          (key) => key.worksOn(
            widget.session.source,
            shellUsesAgent: shellUsesAgent,
            supportsTmux: supportsTmux,
            connectedUser: widget.session.connectedUser,
          ),
        )
        .where(
          (key) => switch (key.func) {
            null ||
            VirtualKeyFunc.toggleIME => true,
            _ => false,
          },
        )
        .toList();
  }

}

extension _Widgets on _FloatTerminalState {
  /// One row that scrolls sideways, rather than the tab's grid of seven per
  /// row: this window is as wide as it was dragged to, and a row that reflowed
  /// as it was resized would move every key under the thumb reaching for one.
  Widget _buildKeys(bool isDark) {
    final sizeNoti = _termKey.currentState?.textSizeNoti ?? _termSizeNoti;
    if (sizeNoti == null) _scheduleTermSizeBind();
    return ListenBuilder(
      listenable: Listenable.merge([
        Stores.setting.termFontSize.listenable(),
        ?sizeNoti,
      ]),
      builder: () {
        final termFontSize =
            sizeNoti?.value ?? Stores.setting.termFontSize.fetch();
        final metrics = VirtKeyMetrics.fromFontSize(termFontSize);
        return Consumer(
          builder: (context, ref, _) {
            final state = ref.watch(virtualKeyboardProvider);
            final notifier = ref.read(virtualKeyboardProvider.notifier);
            // The modifiers are the terminal's, not the strip's, and while this
            // window is up the tab is drawing a placeholder — so nothing else is
            // setting this.
            notifier.attach(_terminal);

            final keys = _keys;
            if (keys.isEmpty) return const SizedBox.shrink();

            return Padding(
              padding: metrics.outerPadding,
              child: SizedBox(
                height: metrics.rowHeight,
                child: EdgeFadeScroll(
                  builder: (_, controller) => ListView.builder(
                    controller: controller,
                    scrollDirection: Axis.horizontal,
                    itemCount: keys.length,
                    itemBuilder: (_, at) =>
                        _buildKey(keys[at], state, notifier, isDark, metrics),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildKey(
    VirtualKey item,
    VirtKeyState state,
    VirtualKeyboard notifier,
    bool isDark,
    VirtKeyMetrics metrics,
  ) {
    final latch = state.of(item.key) ?? ModifierLatch.off;
    final color = isDark ? Colors.white : Colors.black;

    return VirtualKeySemantics(
      item: item,
      latch: latch,
      child: InkWell(
        onTap: () => _press(item, notifier),
        child: SizedBox(
          width: metrics.floatKeyWidth,
          height: metrics.rowHeight,
          child: Center(
            child: ExcludeSemantics(
              child: item.icon != null
                  ? Icon(item.icon, size: metrics.iconSize, color: color)
                  : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        item.text,
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: metrics.fontSize,
                          color: latch.isOn ? UIs.primaryColor : color,
                          decoration: latch.decoration,
                          decorationThickness: 2,
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }

}

extension _Actions on _FloatTerminalState {
  void _press(VirtualKey item, VirtualKeyboard notifier) {
    switch (item.func) {
      case VirtualKeyFunc.toggleIME:
        HapticFeedback.mediumImpact();
        _termKey.currentState?.toggleFocus();
        return;
      // Filtered out by [_keys], and stated rather than defaulted so a key
      // added to `VirtualKeyFunc` has to be thought about here too.
      case VirtualKeyFunc.backspace:
      case VirtualKeyFunc.snippet:
      case VirtualKeyFunc.file:
      case VirtualKeyFunc.sudoPassword:
      case VirtualKeyFunc.tmuxSwitch:
        return;
      case null:
        break;
    }

    if (item.key case final key?) {
      HapticFeedback.mediumImpact();
      if (!notifier.tap(key)) _terminal.keyInput(key);
    }
    if (item.inputRaw case final raw?) {
      HapticFeedback.mediumImpact();
      _terminal.textInput(raw);
    }
  }

  void _onCopied() {
    if (mounted) _controller.clearSelection();
  }

  Future<void> _paste() => pasteIntoTerminal(
    termKey: _termKey,
    isLocal: isLocalHostTerminalSource(widget.session.source),
    shellPath: resolveTerminalFallbackShellPath(
      widget.session.source,
      session: widget.session,
    ),
    session: widget.session,
  );

  Future<void> _clipboardAction() async {
    if (_controller.selection != null) {
      final selected = _termKey.currentState?.renderTerminal.selectedText;
      if (selected != null && selected.isNotEmpty) {
        _termKey.currentState?.copySelection();
      }
      return;
    }
    await _paste();
  }
}
