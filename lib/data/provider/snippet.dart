import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:server_box/core/utils/server_dedup.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/data/provider/entity_helpers.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/data/store/stores.dart';

part 'snippet.freezed.dart';
part 'snippet.g.dart';

@freezed
abstract class SnippetState with _$SnippetState {
  const factory SnippetState({
    @Default(<Snippet>[]) List<Snippet> snippets,
    @Default(<String>{}) Set<String> tags,
  }) = _SnippetState;
}

@Riverpod(keepAlive: true)
class SnippetNotifier extends _$SnippetNotifier {
  @override
  SnippetState build() {
    final subscription = Stores.snippet.watch().listen((_) => reload());
    final orderListenable = Stores.setting.snippetOrder.listenable();
    orderListenable.addListener(reload);
    ref.onDispose(() {
      subscription.cancel();
      orderListenable.removeListener(reload);
    });
    return _load();
  }

  void reload() {
    if (!ref.mounted) return;
    Stores.snippet.dropCache();
    final newState = _load();
    if (newState == state) return;
    state = newState;
  }

  SnippetState _load() {
    final snippets = Stores.snippet.fetch();
    final order = Stores.setting.snippetOrder.fetch();

    List<Snippet> orderedSnippets = snippets;
    if (order.isNotEmpty) {
      snippets.reorder(
        order: order,
        finder: (n, name) => n.name == name,
      );
      orderedSnippets = snippets;
    }

    final newTags = _computeTags(orderedSnippets);
    return stateOrNull?.copyWith(snippets: orderedSnippets, tags: newTags) ??
        SnippetState(snippets: orderedSnippets, tags: newTags);
  }

  Set<String> _computeTags(List<Snippet> snippets) {
    final tags = <String>{};
    for (final s in snippets) {
      final t = s.tags;
      if (t != null) {
        tags.addAll(t);
      }
    }
    return tags;
  }

  void add(Snippet snippet) {
    final next = entityAdd(Stores.snippet, state.snippets, snippet);
    state = state.copyWith(snippets: next, tags: _computeTags(next));
  }

  /// Adds [snippets], all of them or none, and replaces nothing: one whose id
  /// or name is taken gets another, and one that is here as it is is left out.
  void addAll(List<Snippet> snippets) {
    final store = Stores.snippet;
    final all = [...store.fetch()];
    runStoreTransaction(() {
      for (final snippet in snippets) {
        // Tags have no order here. Where it runs is not compared: a server it
        // names may not be here.
        if (all.any(
          (e) =>
              e.name == snippet.name &&
              e.script == snippet.script &&
              e.note == snippet.note &&
              setEquals({...?e.tags}, {...?snippet.tags}),
        )) {
          continue;
        }
        final added = snippet.copyWith(
          id: all.any((e) => e.id == snippet.id)
              ? ShortId.generate()
              : snippet.id,
          name: ServerDeduplication.uniqueName(
            snippet.name,
            taken: (name) => all.any((e) => e.name == name),
          ),
        );
        store.put(added);
        all.add(added);
      }
    });
    reload();
  }

  void delete(String id) {
    final next = entityDeleteById(
      Stores.snippet,
      state.snippets,
      id,
      (e) => e.id,
    );
    state = state.copyWith(snippets: next, tags: _computeTags(next));
  }

  /// A rename is an update of columns, not a delete and an insert: the two
  /// carry the same id, and deleting first would tombstone a record that is
  /// still there and take its tags and auto-run targets with it.
  void update(Snippet old, Snippet newOne) {
    final next = entityUpdate(
      Stores.snippet,
      state.snippets,
      old,
      newOne,
      (e) => e.id,
    );
    state = state.copyWith(snippets: next, tags: _computeTags(next));
  }
}
