import 'package:fl_lib/fl_lib.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:server_box/src/rust/api/snippet.dart' as ffi;

part 'snippet.g.dart';
part 'snippet.freezed.dart';

@freezed
abstract class Snippet with _$Snippet {
  const factory Snippet({
    /// Generated. A snippet used to be keyed by [name], so renaming one was a
    /// delete and an insert — and `snippetOrder` still pointed at the old name.
    required String id,
    required String name,
    required String script,
    List<String>? tags,
    String? note,

    /// Server ids on which this snippet runs automatically.
    List<String>? autoRunOn,
  }) = _Snippet;

  /// A record written before snippets had ids gets one here.
  ///
  /// Safe to generate rather than derive: nothing references a snippet. Its
  /// `autoRunOn` names *servers*, and `snippetOrder` is a list of names.
  factory Snippet.fromJson(Map<String, dynamic> json) => _$SnippetFromJson({
    ...json,
    if ((json['id'] as String?)?.isNotEmpty != true) 'id': ShortId.generate(),
  });

  static const example = Snippet(
    id: 'example',
    name: 'example',
    script: 'echo hello',
    tags: ['tag'],
    note: 'note',
    autoRunOn: ['server_id'],
  );
}

/// A snippet the server it was run for cannot answer.
final class SnippetException implements Exception {
  const SnippetException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Pure static inspection helpers for [Snippet] macros (`sbm_parser::snippet`).
///
/// Runtime expansion against a server and terminal typing live in
/// `lib/data/terminal/snippet_runner.dart`.
extension SnippetX on Snippet {
  /// Whether this script names something only a server has.
  ///
  /// `${host}`, `${user}` and the rest are answered from a `Spi`. A terminal on
  /// this device has none, so a snippet that asks for one is not a snippet it
  /// can run.
  bool get needsServer => ffi.snippetUsesServerContext(script: script);

  /// Whether this script uses interactive terminal macros (`${ctrl+...}`,
  /// `${alt+...}`, `${sleep N}`, `${enter N}`) rather than plain command text.
  bool get hasControlMacros {
    const probe = ffi.SnippetContext(
      host: 'h',
      port: '22',
      user: 'u',
      pwd: 'p',
      id: 'id',
      name: 'n',
    );
    final steps = _call(() => ffi.snippetPlan(script: script, context: probe));
    return steps.any((s) => s is! ffi.Step_Text);
  }

  /// The six `${…}` a server answers, for the editor's help text.
  static List<String> get serverKeys =>
      [for (final key in ffi.snippetServerKeys()) '\${$key}'];

  static T _call<T>(T Function() run) {
    try {
      return run();
    } on ffi.PlanError catch (e) {
      throw SnippetException(switch (e) {
        ffi.PlanError_Unanswerable(:final key) =>
          'This server has no value for \${$key}',
      });
    }
  }
}
