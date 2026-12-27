import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:server_box/data/model/server/server.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/provider/server/single.dart';

typedef ReadProvider = T Function<T>(ProviderListenable<T> provider);

/// Those of the servers [ids] the app keeps connected, for [reconnectServers]
/// once what they are reached by has changed.
///
/// One the person disconnected is theirs to connect again, and one that is not
/// connected and not to be by itself stays as it is: dialled here, it would be
/// woken and polled from then on. Asked before the change is applied, which may
/// itself end a connection.
List<String> serversKeptConnected(ReadProvider read, Iterable<String> ids) {
  final servers = read(serversProvider);
  return [
    for (final id in ids)
      if (servers.servers[id] case final spi?
          when !servers.manualDisconnectedIds.contains(id) &&
              (spi.autoConnect ||
                  read(serverProvider(id)).conn != ServerConn.disconnected))
        id,
  ];
}

/// Connects the servers [ids] anew; [why] is for the log. [drop] ends the
/// connection there is, and without it one that still works is kept.
void reconnectServers(
  ReadProvider read,
  Iterable<String> ids, {
  required String why,
  bool drop = true,
}) {
  final servers = read(serversProvider);
  for (final id in ids) {
    // Gone, or disconnected by the person meanwhile.
    if (!servers.servers.containsKey(id)) continue;
    if (servers.manualDisconnectedIds.contains(id)) continue;
    final server = read(serverProvider(id).notifier);
    if (drop) server.closeConnection();
    unawaited(
      server.refresh().catchError((Object e, StackTrace s) {
        Loggers.app.warning('$why: refresh server ($id)', e, s);
      }),
    );
  }
}
