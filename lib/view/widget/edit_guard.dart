import 'dart:async';

import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';
import 'package:server_box/core/extension/context/locale.dart';

/// An editor's unsaved edits, asked about before they go: with the page it is
/// on, or with another record opened in its place ([mayReplace]).
class EditGuard extends StatelessWidget {
  const EditGuard({
    super.key,
    required this.listenable,
    required this.isDirty,
    this.ownRoute = true,
    required this.child,
  });

  /// What changes with a keystroke. The rest is seen when the editor builds.
  final Listenable listenable;
  final bool Function() isDirty;

  /// Whether the editor is a page of its own, or a pane's. One that a tab shows
  /// in place of its other content is not: the route around it is the home's,
  /// and holding that back would hold back every tab.
  final bool ownRoute;
  final Widget child;

  @override
  Widget build(BuildContext context) => ownRoute
      ? ListenBuilder(
          listenable: listenable,
          builder: () => PopGuard(
            enabled: isDirty(),
            confirm: () => _confirm(context),
            child: child,
          ),
        )
      : child;

  /// Whether the editor under [context], in a pane beside its list, may give way
  /// to another: it has nothing unsaved, or the user lets go of it.
  static Future<bool> mayReplace(BuildContext? context) async {
    final guard = _of(context);
    if (guard == null || !guard.widget.isDirty()) return true;
    return _confirm(guard.context);
  }

  static bool _confirming = false;

  static ({EditGuard widget, BuildContext context})? _of(BuildContext? within) {
    if (within == null) return null;
    ({EditGuard widget, BuildContext context})? found;
    void visit(Element element) {
      if (found != null) return;
      if (element.widget case final EditGuard guard) {
        found = (widget: guard, context: element);
      } else {
        element.visitChildElements(visit);
      }
    }

    if (within is Element) {
      visit(within);
    } else {
      within.visitChildElements(visit);
    }
    return found;
  }

  static Future<bool> _confirm(BuildContext context) async {
    if (_confirming) return false;
    _confirming = true;
    try {
      return await context.showSheet<bool>(
            title: libL10n.attention,
            child: Text(l10n.discardUnsaved),
            actions: Btnx.cancelRedOk,
          ) ==
          true;
    } finally {
      _confirming = false;
    }
  }
}

/// What the fields of an editor hold, against what they held when it was
/// filled in.
final class EditBaseline {
  EditBaseline(this._read);

  /// Every value the user can change, always in the same order.
  final List<Object?> Function() _read;
  List<Object?>? _filled;

  /// Takes the fields as they are for the ones to compare with. Until the first
  /// call nothing counts as edited. Collections are deep-copied so subsequent
  /// in-place mutations cannot alias the recorded baseline.
  void mark() => _filled = [for (final v in _read()) _snapshot(v)];

  static Object? _snapshot(Object? value) => switch (value) {
    final List<Object?> l => [for (final e in l) _snapshot(e)],
    final Set<Object?> s => {for (final e in s) _snapshot(e)},
    final Map<Object?, Object?> m => {
      for (final e in m.entries) _snapshot(e.key): _snapshot(e.value),
    },
    _ => value,
  };

  bool get isDirty => switch (_filled) {
    final filled? => !const DeepCollectionEquality().equals(filled, _read()),
    null => false,
  };

  /// Runs [change], one of the app's own — a tag renamed, a default that has
  /// arrived — which on its own is no edit of the user's.
  void unlessEdited(void Function() change) {
    final edited = isDirty;
    change();
    if (!edited && _filled != null) mark();
  }
}

/// The values of [fields]: text, or what a notifier holds.
List<Object?> fieldValues(Iterable<Listenable> fields) => [
  for (final field in fields)
    switch (field) {
      TextEditingController(:final text) => text,
      ValueListenable<Object?>(:final value) => value,
      _ => null,
    },
];
