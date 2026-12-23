import 'package:dartssh2/dartssh2.dart';
import 'package:server_box/data/model/route/route_graph.dart';

/// The one connection of a server's a terminal may open its shell on.
///
/// For a command about what a connection showed, such as unpacking an archive
/// a file page listed: a server's other routes need not reach the same files
/// (a Monitor in a container beside the host's sshd). A pinned terminal that
/// cannot open there fails; it does not try the next transport.
sealed class ShellPin {
  const ShellPin();
}

/// A connection that is already up, and stays its owner's to close.
final class SshShellPin extends ShellPin {
  const SshShellPin(this.client);

  final SSHClient client;
}

/// A Monitor: the one at [nodeId] in [graph], or any of the server's when the
/// listing did not say which answered.
final class MonitorShellPin extends ShellPin {
  const MonitorShellPin({this.nodeId, this.graph});

  final String? nodeId;
  final RouteGraph? graph;
}
