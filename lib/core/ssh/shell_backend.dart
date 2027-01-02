import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:fl_tty/fl_tty.dart';

/// [ShellBackend] over a real SSH connection.
class SshShellBackend implements ShellBackend {
  SshShellBackend(this.client);

  final SSHClient client;

  @override
  bool get isClosed => client.isClosed;

  @override
  bool get supportsExec => true;

  @override
  bool get supportsTmux => true;

  @override
  Future<ShellSession> openShell({
    required int width,
    required int height,
    Map<String, String>? environment,
  }) async {
    // The user's terminal is where a forwarded agent is for; the app's own
    // channels (status, files, the Agent's commands) never ask for it.
    final session = await client.shell(
      pty: SSHPtyConfig(width: width, height: height),
      environment: environment,
      forwardAgent: true,
    );
    return SshShellSession(session);
  }

  @override
  Future<ShellSession> execute(
    String command, {
    required int width,
    required int height,
    Map<String, String>? environment,
  }) async {
    final session = await client.execute(
      command,
      pty: SSHPtyConfig(width: width, height: height),
      environment: environment,
      forwardAgent: true,
    );
    return SshShellSession(session);
  }

  @override
  Future<void> ping() => client.ping();

  @override
  void close() => client.close();
}

/// [ShellSession] over an SSH channel, whose window closes while paused.
class SshShellSession implements PausableShell {
  SshShellSession(this.session) {
    void ended([Object? _]) => _ended = true;
    session.done.then(ended, onError: ended);
  }

  final SSHSession session;
  bool _closed = false;

  /// The channel is gone: a server may end the connection over a request on it.
  bool _ended = false;

  @override
  Stream<Uint8List>? get stdout => session.stdout;

  @override
  Stream<Uint8List>? get stderr => session.stderr;

  @override
  void write(List<int> data) {
    if (_closed || data.isEmpty) return;
    try {
      session.write(data is Uint8List ? data : Uint8List.fromList(data));
    } on SSHError {
      // Transport closed before `done` was observed; drop trailing input.
    } on StateError {
      // Stdin controller already closed during channel teardown.
    }
  }

  @override
  void resizeTerminal(int width, int height) {
    if (_closed) return;
    try {
      session.resizeTerminal(width, height);
    } on SSHError {
      // The transport closed under the channel. Nothing to tell a session that
      // is gone, and [done] is what reports it.
    }
  }

  @override
  Future<void> get done => session.done;

  /// Process exit status reported by the remote SSH server once [done] completes.
  int? get exitCode => session.exitCode;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    // The connection may outlive this session (the status poll shares it),
    // and EOF alone means nothing to a server's pseudo-terminal: without a
    // hang-up and an immediate channel close, the shell and what it runs can
    // keep one of the connection's `MaxSessions` — especially on servers that
    // ignore channel `signal` requests (OpenSSH before 7.9).
    if (!_ended) {
      try {
        session.kill(SSHSignal.HUP);
      } on SSHError {
        // Transport or channel already closed; still tear down locally below.
      }
    }
    try {
      session.destroy();
    } on SSHError {
      // Transport already closed; nothing left to close.
    }
  }
}
