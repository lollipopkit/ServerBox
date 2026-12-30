import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:server_box/core/diag.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/snippet.dart';
import 'package:server_box/src/rust/api/snippet.dart' as ffi;
import 'package:xterm_plus/core.dart';

/// Runtime snippet expansion and terminal-typing execution over [Spi] and
/// [Terminal], kept out of the pure [Snippet] model.
extension SnippetRunnerX on Snippet {
  /// The script as one command on [spi], for running rather than typing:
  /// `${sleep}`, `${ctrl+…}` and the other terminal macros stay as written.
  String fmtWithSpi(Spi? spi) =>
      _call(() => ffi.snippetExpand(script: script, context: _context(spi)));

  /// Expands [script] for display preview on [spi] and returns its referenced
  /// substitutions in script appearance order, masking non-empty `${pwd}` once.
  ({String preview, List<({String key, String value})> substitutions})
  previewWithSpi(Spi? spi) {
    final ctx = _context(spi);
    final rawPwd = ctx.pwd;
    final maskedPwd = (rawPwd == null || rawPwd.isEmpty) ? rawPwd : '••••';
    final maskedCtx = maskedPwd == rawPwd
        ? ctx
        : ffi.SnippetContext(
            host: ctx.host,
            port: ctx.port,
            user: ctx.user,
            pwd: maskedPwd,
            id: ctx.id,
            name: ctx.name,
          );
    final preview = _call(
      () => ffi.snippetExpand(script: script, context: maskedCtx),
    );
    final entries = <String, String?>{
      'host': ctx.host,
      'port': ctx.port,
      'user': ctx.user,
      'pwd': maskedPwd,
      'id': ctx.id,
      'name': ctx.name,
    };
    final matches = <({int index, String key, String value})>[];
    for (final e in entries.entries) {
      if (e.value == null) continue;
      final placeholder = '\${${e.key}}';
      final idx = script.indexOf(placeholder);
      if (idx != -1) {
        matches.add((index: idx, key: placeholder, value: e.value!));
      }
    }
    matches.sort((a, b) => a.index.compareTo(b.index));
    return (
      preview: preview,
      substitutions: [for (final m in matches) (key: m.key, value: m.value)],
    );
  }

  /// Types this snippet into [terminal]. A placeholder can wait (`${sleep N}`);
  /// after each wait the rest is typed only while [alive] says the shell it
  /// began in is still the one [terminal] writes to — a reconnect or a switch
  /// to tmux replaces it, and the rest was not written for that one.
  ///
  /// Throws a [SnippetException], before typing anything, for a placeholder
  /// [spi] cannot answer — a password on a key-authenticated server, say.
  ///
  /// Answers whether all of it was typed; nothing is where [alive] already
  /// says no.
  ///
  /// [typeWith] is given each piece to type, for a terminal that has to know
  /// who is typing (`TerminalSession.typeAsApp`).
  Future<bool> runInTerm(
    Terminal terminal,
    Spi? spi, {
    bool autoEnter = false,
    bool Function()? alive,
    void Function(void Function() type)? typeWith,
  }) async {
    void type(void Function() write) =>
        typeWith == null ? write() : typeWith(write);

    final steps = _call(
      () => ffi.snippetPlan(script: script, context: _context(spi)),
    );
    if (alive != null && !alive()) return false;

    // That one ran, and whether it was parameterised — never the script, the
    // name or the server. `interactive` is a snippet typed in pieces, which is
    // a different feature from pasting a fixed command and the one worth
    // knowing is used before it is maintained.
    Diag.crumb(
      SbDiag.snippet,
      'run',
      data: {
        'interactive': steps.every((s) => s is ffi.Step_Text) ? 'no' : 'yes',
      },
    );

    for (final step in steps) {
      switch (step) {
        case ffi.Step_Text(:final text):
          type(() => terminal.textInput(text));
        case ffi.Step_Combo(:final ctrl, :final alt, :final key, :final rest):
          type(() {
            final ok = terminal.charInput(
              key.codeUnitAt(0),
              ctrl: ctrl,
              alt: alt,
            );
            if (!ok) Loggers.app.warning('Failed to input: $key');
            terminal.textInput(rest);
          });
        case ffi.Step_Sleep(:final seconds):
          await Future.delayed(Duration(seconds: seconds.toInt()));
          if (alive != null && !alive()) return false;
        case ffi.Step_Enter(:final times):
          type(() {
            for (var i = 0; i < times; i++) {
              terminal.keyInput(TerminalKey.enter);
            }
          });
      }
    }

    if (autoEnter) type(() => terminal.keyInput(TerminalKey.enter));
    return true;
  }

  /// What [spi] can answer. An absent key is a value the app does not have —
  /// no SSH credential, or one without a password — and a script that asks
  /// for it is refused rather than run with a hole in it.
  static ffi.SnippetContext _context(Spi? spi) {
    if (spi == null) return const ffi.SnippetContext();
    final node = SpiRouteQuery.primarySshNodeOf(spi);
    if (node == null) {
      return ffi.SnippetContext(id: spi.id, name: spi.name);
    }
    final cred = SpiRouteQuery.primarySshCredentialOf(spi);
    return ffi.SnippetContext(
      host: SpiRouteQuery.primarySshHostOf(spi),
      port: node.port.toString(),
      user: cred?.user,
      pwd: cred?.pwd,
      id: spi.id,
      name: spi.name,
    );
  }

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
