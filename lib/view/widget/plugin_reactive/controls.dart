import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/plugin_store.dart';
import 'package:server_box/view/widget/plugin_reactive/scopes.dart';
import 'package:server_box/view/widget/plugin_ui.dart';
import 'package:server_box/view/widget/search_pill.dart';
import 'package:server_box/view/widget/sort_menu_button.dart';

final class BoundButton extends ConsumerWidget {
  final String sessionId;
  final PluginUiButton node;
  final ValueListenable<bool> userBusy;
  final PluginActionDispatcher dispatch;

  const BoundButton({
    super.key,
    required this.sessionId,
    required this.node,
    required this.userBusy,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var disabled = node.disabled;
    if (!disabled && node.disabledKey != null) {
      final raw = ref
          .watch(pluginValueProvider((sessionId, node.disabledKey!)))
          .value;
      disabled = isTruthyValue(raw);
    }
    final action = node.action ?? PluginUiActionRemote(action: node.id);
    final isRemote = action is PluginUiActionRemote;

    Widget buildBtn(bool busy) {
      final onTap = (disabled || (isRemote && busy))
          ? null
          : () => unawaited(dispatch(action));
      final errColor = Theme.of(context).colorScheme.error;
      if (node.primary) {
        final style = node.destructive
            ? FilledButton.styleFrom(
                backgroundColor: errColor,
                foregroundColor: Theme.of(context).colorScheme.onError,
              )
            : null;
        return node.icon != null
            ? FilledButton.icon(
                style: style,
                onPressed: onTap,
                icon: Icon(resolvePluginUiIcon(node.icon!), size: 18),
                label: Text(node.label),
              )
            : FilledButton(
                style: style,
                onPressed: onTap,
                child: Text(node.label),
              );
      }
      if (node.destructive) {
        final style = OutlinedButton.styleFrom(
          foregroundColor: errColor,
          side: BorderSide(color: errColor.withValues(alpha: 0.5)),
        );
        return node.icon != null
            ? OutlinedButton.icon(
                style: style,
                onPressed: onTap,
                icon: Icon(resolvePluginUiIcon(node.icon!), size: 18),
                label: Text(node.label),
              )
            : OutlinedButton(
                style: style,
                onPressed: onTap,
                child: Text(node.label),
              );
      }
      if (node.icon != null) {
        return FilledButton.tonalIcon(
          onPressed: onTap,
          icon: Icon(resolvePluginUiIcon(node.icon!), size: 18),
          label: Text(node.label),
        );
      }
      return FilledButton.tonal(
        onPressed: onTap,
        child: Text(node.label),
      );
    }

    if (!isRemote) return buildBtn(false);
    return userBusy.listenVal(buildBtn);
  }
}

final class BoundInput extends ConsumerStatefulWidget {
  final String sessionId;
  final PluginUiInput node;

  const BoundInput({super.key, required this.sessionId, required this.node});

  @override
  ConsumerState<BoundInput> createState() => _BoundInputState();
}

class _BoundInputState extends ConsumerState<BoundInput> {
  late final TextEditingController _ctrl;
  late final FocusNode _focus;

  String get _key => widget.node.bind ?? widget.node.id;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: _readStoreText());
    _focus = FocusNode();
  }

  String _readStoreText() =>
      ref.read(pluginStoreProvider(widget.sessionId)).valueOf(_key)?.toString() ??
      widget.node.value;

  @override
  void didUpdateWidget(covariant BoundInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldKey = oldWidget.node.bind ?? oldWidget.node.id;
    if (oldWidget.sessionId != widget.sessionId || oldKey != _key) {
      final nextText = _readStoreText();
      if (_ctrl.text != nextText) {
        _ctrl.value = TextEditingValue(
          text: nextText,
          selection: TextSelection.collapsed(offset: nextText.length),
        );
      }
    }
  }

  @override
  void dispose() {
    _ctrl.clear();
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Use Riverpod's side-effect listener instead of mutating controller in build().
    ref.listen<PluginKeySlot>(pluginKeyProvider((widget.sessionId, _key)), (
      _,
      next,
    ) {
      final nextText = next.value?.toString() ?? widget.node.value;
      if (!_focus.hasFocus && _ctrl.text != nextText) {
        _ctrl.value = TextEditingValue(
          text: nextText,
          selection: TextSelection.collapsed(offset: nextText.length),
        );
      }
    });
    final inCard = PluginCardScope.isInsideCard(context);
    final input = Input(
      controller: _ctrl,
      node: _focus,
      label: widget.node.label,
      hint: widget.node.placeholder,
      obscureText: widget.node.obscure,
      noWrap: inCard,
      onChanged: (v) => ref
          .read(pluginStoreProvider(widget.sessionId).notifier)
          .setLocal(_key, v),
    );
    if (!inCard) return input;
    return RecessedFieldFrame(child: input);
  }
}

final class BoundSearchBar extends ConsumerStatefulWidget {
  final String sessionId;
  final PluginUiSearchBar node;

  const BoundSearchBar({
    super.key,
    required this.sessionId,
    required this.node,
  });

  @override
  ConsumerState<BoundSearchBar> createState() => _BoundSearchBarState();
}

class _BoundSearchBarState extends ConsumerState<BoundSearchBar> {
  late final TextEditingController _ctrl;
  late final FocusNode _focus;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: _readStoreText());
    _focus = FocusNode();
  }

  String _readStoreText() =>
      ref
          .read(pluginStoreProvider(widget.sessionId))
          .valueOf(widget.node.bind)
          ?.toString() ??
      '';

  @override
  void didUpdateWidget(covariant BoundSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId != widget.sessionId ||
        oldWidget.node.bind != widget.node.bind) {
      _debounce?.cancel();
      _debounce = null;
      final nextText = _readStoreText();
      if (_ctrl.text != nextText) {
        _ctrl.value = TextEditingValue(
          text: nextText,
          selection: TextSelection.collapsed(offset: nextText.length),
        );
      }
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _handleSearchChanged(String v) {
    _debounce?.cancel();
    if (v.isEmpty) {
      ref
          .read(pluginStoreProvider(widget.sessionId).notifier)
          .setLocal(widget.node.bind, v);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 50), () {
      if (!mounted) return;
      ref
          .read(pluginStoreProvider(widget.sessionId).notifier)
          .setLocal(widget.node.bind, v);
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<PluginKeySlot>(
      pluginKeyProvider((widget.sessionId, widget.node.bind)),
      (_, next) {
        final nextText = next.value?.toString() ?? '';
        if (!_focus.hasFocus && _ctrl.text != nextText) {
          _debounce?.cancel();
          _debounce = null;
          _ctrl.value = TextEditingValue(
            text: nextText,
            selection: TextSelection.collapsed(offset: nextText.length),
          );
        }
      },
    );
    return SearchPill(
      controller: _ctrl,
      focusNode: _focus,
      hint: widget.node.placeholder ?? libL10n.search,
      onChanged: _handleSearchChanged,
    );
  }
}

final class BoundSwitch extends ConsumerWidget {
  final String sessionId;
  final PluginUiSwitch node;
  final PluginActionDispatcher dispatch;

  const BoundSwitch({
    super.key,
    required this.sessionId,
    required this.node,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final key = node.bind ?? node.id;
    final raw = ref.watch(pluginKeyProvider((sessionId, key))).value;
    final value = raw is bool ? raw : node.value;
    void toggle(bool next) {
      ref.read(pluginStoreProvider(sessionId).notifier).setLocal(key, next);
      if (node.action case final act?) {
        unawaited(dispatch(act));
      }
    }

    return ListTile(
      title: Text(node.label),
      subtitle: node.subtitle != null ? Text(node.subtitle!) : null,
      trailing: SwitchX(value: value, onChanged: toggle),
      onTap: () => toggle(!value),
    );
  }
}

final class BoundTabs extends ConsumerWidget {
  final String sessionId;
  final PluginUiTabs node;
  final PluginActionDispatcher dispatch;

  const BoundTabs({
    super.key,
    required this.sessionId,
    required this.node,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unique = dedupePluginUiOptions(node.options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final key = node.bind ?? node.id;
    final raw = ref.watch(pluginKeyProvider((sessionId, key))).value?.toString();
    final selected = unique.any((o) => o.value == raw)
        ? raw!
        : (unique.any((o) => o.value == node.selected)
              ? node.selected
              : unique.first.value);
    return LayoutBuilder(
      builder: (_, cons) => SegmentedTabs<String>(
        expand: cons.hasBoundedWidth,
        segments: [
          for (final o in unique)
            SegmentedTab(value: o.value, label: o.label),
        ],
        selected: selected,
        onSelected: (next) {
          ref.read(pluginStoreProvider(sessionId).notifier).setLocal(key, next);
          if (node.action case final act?) {
            unawaited(dispatch(act));
          }
        },
      ),
    );
  }
}

final class BoundSelect extends ConsumerWidget {
  final String sessionId;
  final PluginUiSelect node;
  final PluginActionDispatcher dispatch;

  const BoundSelect({
    super.key,
    required this.sessionId,
    required this.node,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unique = dedupePluginUiOptions(node.options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final key = node.bind ?? node.id;
    final raw = ref.watch(pluginKeyProvider((sessionId, key))).value?.toString();
    final current = unique.firstWhere(
      (o) => o.value == (raw ?? node.value),
      orElse: () => unique.first,
    );
    final labelByValue = {for (final o in unique) o.value: o.label};
    final inCard = PluginCardScope.isInsideCard(context);
    final dropdown = InputDropdown<String>(
      label: node.label ?? node.id,
      value: current.value,
      items: [for (final o in unique) o.value],
      itemText: (v) => labelByValue[v] ?? v,
      noWrap: inCard,
      onChanged: (picked) {
        if (!context.mounted || picked == current.value) return;
        ref
            .read(pluginStoreProvider(sessionId).notifier)
            .setLocal(key, picked);
        if (node.action case final act?) {
          unawaited(dispatch(act));
        }
      },
    );
    if (!inCard) return dropdown;
    return RecessedFieldFrame(child: dropdown);
  }
}

final class BoundSort extends ConsumerWidget {
  final String sessionId;
  final PluginUiSort node;
  final PluginActionDispatcher dispatch;

  const BoundSort({
    super.key,
    required this.sessionId,
    required this.node,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unique = dedupePluginUiSortOptions(node.options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final key = node.bind ?? node.id;
    final rawField = ref
        .watch(pluginKeyProvider((sessionId, key)))
        .value
        ?.toString();
    final current = unique.firstWhere(
      (o) => o.value == rawField,
      orElse: () => unique.firstWhere(
        (o) => o.value == node.value,
        orElse: () => unique.first,
      ),
    );
    final descKey = node.descBind;
    final rawDesc = descKey != null
        ? ref.watch(pluginKeyProvider((sessionId, descKey))).value
        : null;
    final descending = rawDesc is bool ? rawDesc : node.descending;
    return SortMenuButton<String>(
      value: current.value,
      descending: descending,
      showDirection: descKey != null,
      options: [
        for (final o in unique)
          SortMenuOption<String>(
            value: o.value,
            label: o.label,
            icon: o.icon != null ? resolvePluginUiIcon(o.icon!) : null,
            defaultDescending: o.defaultDesc,
          ),
      ],
      onChanged: (nextField, nextDesc) {
        if (!context.mounted) return;
        final store = ref.read(pluginStoreProvider(sessionId).notifier);
        if (descKey != null) {
          store.applyPatch({key: nextField, descKey: nextDesc});
        } else {
          store.setLocal(key, nextField);
        }
        if (node.action case final act?) {
          unawaited(dispatch(act));
        }
      },
    );
  }
}

final class BoundChipGroup extends ConsumerWidget {
  final String sessionId;
  final PluginUiChipGroup node;
  final PluginActionDispatcher dispatch;

  const BoundChipGroup({
    super.key,
    required this.sessionId,
    required this.node,
    required this.dispatch,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unique = dedupePluginUiOptions(node.options);
    if (unique.isEmpty) return const SizedBox.shrink();
    final key = node.bind ?? node.id;
    final raw = ref.watch(pluginKeyProvider((sessionId, key))).value;
    final selectedSet = <String>{
      if (raw is List<Object?>)
        for (final v in raw) v.toString()
      else if (raw is String && raw.isNotEmpty)
        raw
      else
        ...node.selected,
    };
    final labelByValue = {for (final o in unique) o.value: o.label};
    final items = [for (final o in unique) o.value];
    final validSet = labelByValue.keys.toSet();
    final selected = [
      for (final s in selectedSet)
        if (validSet.contains(s)) s,
    ];
    final currentSingle = selected.isNotEmpty ? selected.first : null;
    if (!node.multi) {
      return Align(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: 1.0,
        child: EdgeFadeRow(
          child: SegmentedTabs<String?>(
            selected: currentSingle,
            segments: [
              for (final o in unique)
                SegmentedTab<String?>(value: o.value, label: o.label),
            ],
            onSelected: (next) {
              if (next == null || next == currentSingle) return;
              ref
                  .read(pluginStoreProvider(sessionId).notifier)
                  .setLocal(key, next);
              if (node.action case final act?) {
                unawaited(dispatch(act));
              }
            },
          ),
        ),
      );
    }
    return ChoiceWidget<String>(
      multi: true,
      clearable: true,
      items: items,
      selected: selected,
      display: (v) => labelByValue[v] ?? v,
      onChanged: (next) {
        ref.read(pluginStoreProvider(sessionId).notifier).setLocal(key, next);
        if (node.action case final act?) {
          unawaited(dispatch(act));
        }
      },
    );
  }
}
