import 'package:sqlite3/sqlite3.dart';

/// [seeds] and every node whose `via` chain reaches one of them: one recursive
/// query rather than one per node and hop. `UNION` keeps a `via` cycle from
/// looping.
///
/// [includeHeld]: held nodes, and nodes of held servers, too (a deletion's
/// physical closure, whose foreign keys must all be cleared).
Set<String> nodeDependants(
  Database db,
  Iterable<String> seeds, {
  bool includeHeld = false,
}) {
  final out = <String>{...seeds};
  final step = includeHeld
      ? 'SELECT n.id FROM node n JOIN closure c ON n.via = c.id'
      : 'SELECT n.id FROM node n JOIN closure c ON n.via = c.id '
            'LEFT JOIN server s ON s.id = n.owner_server_id '
            'WHERE n.held = 0 AND (s.id IS NULL OR s.held = 0)';
  for (final part in _chunks(out.toList())) {
    final values = List.filled(part.length, '(?)').join(', ');
    for (final row in db.select(
      'WITH RECURSIVE seed(id) AS (VALUES $values), '
      'closure(id) AS (SELECT id FROM seed UNION $step) '
      'SELECT id FROM closure;',
      part,
    )) {
      out.add(row['id'] as String);
    }
  }
  return out;
}

/// Servers not held with a route through any of [nodeIds].
Set<String> serversRoutingThrough(Database db, Iterable<String> nodeIds) {
  final out = <String>{};
  for (final part in _chunks(nodeIds.toList())) {
    final marks = List.filled(part.length, '?').join(', ');
    for (final row in db.select(
      'SELECT DISTINCT sr.server_id FROM server_route sr '
      'JOIN server s ON s.id = sr.server_id '
      'WHERE sr.node_id IN ($marks) AND s.held = 0;',
      part,
    )) {
      out.add(row['server_id'] as String);
    }
  }
  return out;
}

/// Under SQLite's 999 bound parameters.
Iterable<List<String>> _chunks(List<String> all) sync* {
  const size = 500;
  for (var i = 0; i < all.length; i += size) {
    yield all.sublist(i, i + size > all.length ? all.length : i + size);
  }
}
