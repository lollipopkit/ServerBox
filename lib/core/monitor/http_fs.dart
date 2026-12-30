import 'dart:async';

import 'package:dio/dio.dart';
import 'package:meta/meta.dart';
import 'package:server_box/core/monitor/http_transport.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/monitor/monitor_fs.dart';

/// Filesystem endpoints (`/api/v1/fs/*`) on a Monitor agent.
///
/// The agent serves these only when its operator switched them on and named
/// the directories it may reach. Every path is absolute and is resolved
/// against those roots on the agent's side; nothing here has to sanitise one,
/// and nothing here should try — a second opinion about what a path means is
/// how the two ends stop agreeing.
mixin MonitorFsHttp on MonitorHttpTransport {
  /// The directories this agent will serve at all.
  ///
  /// Asked rather than assumed: the roots are its operator's decision, they are
  /// the only paths any other call here can succeed on, and a browser that does
  /// not know them can only start at `/` and be refused.
  Future<List<String>> fsRoots() async {
    final resp = await getObject('/api/v1/fs/roots');
    final roots = resp['roots'];
    if (roots is! List) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message:
            '/api/v1/fs/roots answered with '
            '${roots.runtimeType}, not a JSON array',
      );
    }
    return roots.whereType<String>().toList();
  }

  /// One directory, as the agent's `EntryView` describes it.
  Future<List<MonitorFsEntry>> fsList(String path) async {
    // A bare JSON array, like `/metrics/history`.
    final resp = await getRaw('/api/v1/fs/list', query: {'path': path});
    final entries = resp.data;
    if (entries is! List) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message:
            '/api/v1/fs/list answered with '
            '${entries.runtimeType}, not a JSON array',
      );
    }
    final out = <MonitorFsEntry>[];
    for (final entry in entries) {
      if (entry is! Map<String, dynamic>) {
        throw MonitorHttpErr(
          type: MonitorHttpErrType.invalidResponse,
          message:
              '/api/v1/fs/list contained '
              '${entry.runtimeType}, not a JSON object',
        );
      }
      out.add(MonitorFsEntry.fromJson(entry));
    }
    return out;
  }

  /// One entry, or null where there is nothing there.
  ///
  /// The agent answers 404 both for absent and for out-of-bounds, on purpose:
  /// telling those apart would let a caller map the filesystem one status code
  /// at a time. Null therefore means "nothing you can have", which is the same
  /// thing from here.
  Future<MonitorFsEntry?> fsStat(String path) async {
    try {
      return MonitorFsEntry.fromJson(
        await getObject('/api/v1/fs/stat', query: {'path': path}),
      );
    } on MonitorHttpErr catch (e) {
      if (e.type == MonitorHttpErrType.notFound) return null;
      rethrow;
    }
  }

  /// The bytes, from [offset].
  ///
  /// Streamed rather than collected: this is the path that has to move a file
  /// bigger than the app is willing to hold.
  Future<Stream<List<int>>> fsRead(
    String path, {
    int offset = 0,
    CancelToken? cancel,
  }) => openByteStream(
    '/api/v1/fs/read',
    query: {'path': path, if (offset > 0) 'offset': offset},
    cancelToken: cancel,
  );

  /// Sends the byte stream opened by [open] to [path]. The agent stages it and
  /// renames, so a write that dies halfway leaves no half-file under the
  /// destination's name.
  ///
  /// Passing [open] as a factory lets the transport open a fresh stream if the
  /// token expires and the PUT has to retry after re-signing in.
  ///
  /// With [ifVersion], the `version` the caller last saw: a file changed
  /// since is left alone and this throws [MonitorHttpErrType.modified].
  /// [noReplace] is as in [fsRename].
  ///
  /// Answers the `version` the write left, or null from an agent that does
  /// not report one.
  Future<String?> fsWrite(
    String path,
    Stream<List<int>> Function() open, {
    int? size,
    String? ifVersion,
    bool noReplace = false,
    CancelToken? cancel,
    @visibleForTesting Duration? idleTimeout,
  }) async {
    final answer = await uploadStream(
      'PUT',
      '/api/v1/fs/write',
      open,
      query: {
        'path': path,
        'if_version': ?ifVersion,
        if (noReplace) 'no_replace': true,
      },
      size: size,
      cancelToken: cancel,
      idleTimeout: idleTimeout,
    );
    if (answer == null || (answer is String && answer.isEmpty)) return null;
    if (answer is! Map) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message:
            '/api/v1/fs/write answered with '
            '${answer.runtimeType}, not a JSON object',
      );
    }
    final version = answer['version'];
    if (version == null) return null;
    if (version is! String) {
      throw MonitorHttpErr(
        type: MonitorHttpErrType.invalidResponse,
        message:
            '/api/v1/fs/write version had '
            '${version.runtimeType}, not a String',
      );
    }
    return version;
  }

  Future<void> fsMkdir(String path) =>
      postVoid('/api/v1/fs/mkdir', data: {'path': path});

  /// With [noReplace], an occupied [to] is refused with
  /// [MonitorHttpErrType.conflict] — by an agent listing `fs_no_replace`; an
  /// older one ignores it.
  Future<void> fsRename(String from, String to, {bool noReplace = false}) =>
      postVoid('/api/v1/fs/rename', data: {
        'from': from,
        'to': to,
        if (noReplace) 'no_replace': true,
      });

  Future<void> fsChmod(String path, int mode) =>
      postVoid('/api/v1/fs/chmod', data: {'path': path, 'mode': mode});

  Future<void> fsRemove(String path, {bool recursive = false}) => delete(
    '/api/v1/fs/remove',
    data: {'path': path, 'recursive': recursive},
  );
}
