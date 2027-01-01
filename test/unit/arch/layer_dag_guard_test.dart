import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Architectural guardrails enforcing an acyclic file-level dependency graph
/// (zero SCCs) and directional layer boundaries across `lib/`.
///
/// Allowlists below are strictly shrinking: if a refactor removes a tracked
/// legacy edge, the stale-entry assertion fails until the entry is deleted.
void main() {
  late final ({
    Map<String, Set<String>> edges,
    Map<String, Set<String>> externalPackages,
  })
  graph;

  setUpAll(() {
    graph = _buildImportGraph(_scanLibDartSources());
  });

  group('Tarjan SCC detector', () {
    test('detects cycles and self-loops while accepting acyclic graphs', () {
      expect(
        _findSccs({
          'a': {'b', 'c'},
          'b': {'d'},
          'c': {'d'},
          'd': {},
        }),
        isEmpty,
      );
      expect(
        _findSccs({
          'a': {'b'},
          'b': {'a'},
          'c': {'a'},
        }),
        [
          ['a', 'b'],
        ],
      );
      expect(
        _findSccs({
          'a': {'b'},
          'b': {'c'},
          'c': {'a'},
          'd': {'d'},
        }),
        [
          ['a', 'b', 'c'],
          ['d'],
        ],
      );
    });
  });

  group('cross-layer DAG and cycle guardrails', () {
    test('1. zero file-level SCCs across all non-generated Dart files in lib/', () {
      final sccs = _findSccs(graph.edges);
      expect(
        sccs,
        isEmpty,
        reason:
            'Every non-generated Dart file under lib/ must participate in a '
            'strictly acyclic import/export graph (0 SCCs). Found cycles:\n'
            '${sccs.map((c) => '  - ${c.join(' <-> ')}').join('\n')}',
      );
    });

    test('2a. lib/data/ never imports lib/view/', () {
      final violations = _collectEdges(
        graph.edges,
        (src, dst) => src.startsWith('lib/data/') && dst.startsWith('lib/view/'),
      );
      expect(
        violations,
        isEmpty,
        reason: 'lib/data/ must stay independent of lib/view/.',
      );
    });

    test('2b. lib/core/ never imports lib/view/', () {
      final violations = _collectEdges(
        graph.edges,
        (src, dst) => src.startsWith('lib/core/') && dst.startsWith('lib/view/'),
      );
      expect(
        violations,
        isEmpty,
        reason: 'lib/core/ must stay independent of lib/view/.',
      );
    });

    test('2c. lib/core/ never imports lib/data/provider/', () {
      final violations = _collectEdges(
        graph.edges,
        (src, dst) =>
            src.startsWith('lib/core/') && dst.startsWith('lib/data/provider/'),
      );

      expect(
        violations,
        isEmpty,
        reason:
            'lib/core/ must not import lib/data/provider/. Invert dependencies '
            'via callbacks/hooks registered from the provider layer.',
      );
    });

    test(
      '2d. lib/core/ never imports lib/data/file/ or lib/data/terminal/ (beyond tracked allowlist)',
      () {
        const allowedEdges = <String>{
          'lib/core/service/port_forward_keep_alive.dart -> lib/data/terminal/session_manager.dart',
          'lib/core/sync/backup_restore.dart -> lib/data/file/backend/local.dart',
        };
        final matched = _collectEdges(
          graph.edges,
          (src, dst) =>
              src.startsWith('lib/core/') &&
              (dst.startsWith('lib/data/file/') ||
                  dst.startsWith('lib/data/terminal/')),
        );
        final violations = [
          for (final edge in matched)
            if (!allowedEdges.contains(edge)) edge,
        ];

        expect(
          violations,
          isEmpty,
          reason:
              'lib/core/ must not import upward into lib/data/file/ or '
              'lib/data/terminal/.',
        );
        expect(
          allowedEdges.difference(matched.toSet()),
          isEmpty,
          reason:
              'Remove stale entries from lib/core/ -> lib/data/{file,terminal}/ allowlist.',
        );
      },
    );

    test(
      '2e. lib/data/store/ never imports runtime subsystems under lib/core/',
      () {
        const allowedEdges = <String>{
          'lib/data/store/server.dart -> lib/core/route/route_planner.dart',
        };
        final matched = _collectEdges(
          graph.edges,
          (src, dst) =>
              src.startsWith('lib/data/store/') && dst.startsWith('lib/core/'),
        );
        final violations = [
          for (final edge in matched)
            if (!allowedEdges.contains(edge)) edge,
        ];

        expect(
          violations,
          isEmpty,
          reason:
              'lib/data/store/ must not import runtime lib/core/ subsystems. '
              'Inject post-commit cleanup and cache-invalidation callbacks via '
              'StoreHooks instead.',
        );
        expect(
          allowedEdges.difference(matched.toSet()),
          isEmpty,
          reason:
              'Remove stale entries from lib/data/store/ -> lib/core/ allowlist.',
        );
      },
    );

    test(
      '2f. lib/data/model/ never imports runtime subsystems under lib/core/ or lib/data/store/',
      () {
        const allowedStoreEdges = <String>{
          'lib/data/model/app/bak/backup2.dart -> lib/data/store/schema.dart',
          'lib/data/model/app/bak/backup_reader.dart -> lib/data/store/schema.dart',
          'lib/data/model/app/float_shell.dart -> lib/data/store/setting.dart',
        };
        final matchedStore = _collectEdges(
          graph.edges,
          (src, dst) =>
              src.startsWith('lib/data/model/') &&
              dst.startsWith('lib/data/store/'),
        );
        final storeViolations = [
          for (final edge in matchedStore)
            if (!allowedStoreEdges.contains(edge)) edge,
        ];
        expect(
          storeViolations,
          isEmpty,
          reason:
              'lib/data/model/ must stay pure and must not import lib/data/store/.',
        );
        expect(
          allowedStoreEdges.difference(matchedStore.toSet()),
          isEmpty,
          reason:
              'Remove stale entries from lib/data/model/ -> lib/data/store/ allowlist.',
        );

        // Pure non-runtime leaf helpers allowed from models.
        bool isLeafCoreHelper(String dst) =>
            dst.startsWith('lib/core/extension/') ||
            dst.startsWith('lib/core/color/') ||
            dst == 'lib/core/utils/blake3.dart' ||
            dst == 'lib/core/utils/secure_endpoint.dart';

        const allowedCoreEdges = <String>{
          'lib/data/model/ai/agent_command.dart -> lib/core/local/device.dart',
          'lib/data/model/file/file_issue.dart -> lib/core/cloudflare/errors.dart',
          'lib/data/model/file/file_issue.dart -> lib/core/route/failures.dart',
          'lib/data/model/file/file_issue.dart -> lib/core/tailscale/errors.dart',
          'lib/data/model/server/capabilities.dart -> lib/core/local/server.dart',
        };
        final matchedCore = _collectEdges(
          graph.edges,
          (src, dst) =>
              src.startsWith('lib/data/model/') &&
              dst.startsWith('lib/core/') &&
              !isLeafCoreHelper(dst),
        );
        final coreViolations = [
          for (final edge in matchedCore)
            if (!allowedCoreEdges.contains(edge)) edge,
        ];
        expect(
          coreViolations,
          isEmpty,
          reason:
              'lib/data/model/ must not import runtime subsystems under lib/core/.',
        );
        expect(
          allowedCoreEdges.difference(matchedCore.toSet()),
          isEmpty,
          reason:
              'Remove stale entries from lib/data/model/ -> lib/core/ allowlist.',
        );
      },
    );

    test(
      '3. lib/core/utils/ stays free of upward imports and bounds sibling lib/core/ edges',
      () {
        final upwardViolations = _collectEdges(
          graph.edges,
          (src, dst) =>
              src.startsWith('lib/core/utils/') &&
              (dst.startsWith('lib/view/') ||
                  dst.startsWith('lib/data/provider/') ||
                  dst.startsWith('lib/data/file/') ||
                  dst.startsWith('lib/data/terminal/')),
        );
        expect(
          upwardViolations,
          isEmpty,
          reason:
              'lib/core/utils/ must never import lib/view/, lib/data/provider/, '
              'lib/data/file/, or lib/data/terminal/.',
        );

        const allowedCrossCoreUtils = <String>{
          'lib/core/utils/privileged_exec.dart',
          'lib/core/utils/server_share_codec.dart',
          'lib/core/utils/sudo_password.dart',
          'lib/core/utils/transport_failover.dart',
        };
        final matchedSources = <String>{};
        final siblingViolations = <String>[];
        for (final entry in graph.edges.entries) {
          if (!entry.key.startsWith('lib/core/utils/')) continue;
          for (final dst in entry.value) {
            if (!dst.startsWith('lib/core/') ||
                dst.startsWith('lib/core/utils/') ||
                dst.startsWith('lib/core/extension/')) {
              continue;
            }
            matchedSources.add(entry.key);
            if (!allowedCrossCoreUtils.contains(entry.key)) {
              siblingViolations.add('${entry.key} -> $dst');
            }
          }
        }
        siblingViolations.sort();

        expect(
          siblingViolations,
          isEmpty,
          reason:
              'New helpers in lib/core/utils/ must not depend on sibling '
              'lib/core/ subsystems; place subsystem-specific code inside '
              'that subsystem.',
        );
        expect(
          allowedCrossCoreUtils.difference(matchedSources),
          isEmpty,
          reason:
              'Remove stale entries from lib/core/utils/ cross-core allowlist.',
        );

        // Verify lib/core/ subgraph (including lib/core/utils/) has zero SCCs.
        final coreEdges = <String, Set<String>>{
          for (final entry in graph.edges.entries)
            if (entry.key.startsWith('lib/core/'))
              entry.key: {
                for (final dst in entry.value)
                  if (dst.startsWith('lib/core/')) dst,
              },
        };
        expect(
          _findSccs(coreEdges),
          isEmpty,
          reason: 'Sibling lib/core/ imports must remain strictly acyclic.',
        );
      },
    );

    test('4. zero flutter_riverpod imports in lib/core/', () {
      final violations = <String>[];

      for (final entry in graph.externalPackages.entries) {
        if (!entry.key.startsWith('lib/core/')) continue;
        final usesRiverpod = entry.value.any(
          (pkg) =>
              pkg == 'flutter_riverpod' ||
              pkg == 'riverpod' ||
              pkg == 'riverpod_annotation',
        );
        if (usesRiverpod) {
          violations.add(entry.key);
        }
      }
      violations.sort();

      expect(
        violations,
        isEmpty,
        reason:
            'lib/core/ must not depend on Riverpod. Keep reactive state in '
            'lib/data/provider/ or use plain ValueNotifier/callbacks.',
      );
    });

    test('5. zero lib/view/widget/ imports of lib/view/page/', () {
      final violations = _collectEdges(
        graph.edges,
        (src, dst) =>
            src.startsWith('lib/view/widget/') &&
            dst.startsWith('lib/view/page/'),
      );
      expect(
        violations,
        isEmpty,
        reason:
            'Shared widgets under lib/view/widget/ must never import '
            'page-specific code under lib/view/page/. Move page-coupled '
            'sheets/cards next to their page or invert navigation via callbacks.',
      );
    });

    test(
      '6. zero downstream feature-provider imports in server/all.dart or server/tailscale_account.dart',
      () {
        const guardedFiles = <String>{
          'lib/data/provider/server/all.dart',
          'lib/data/provider/server/single.dart',
          'lib/data/provider/server/tailscale_account.dart',
        };
        bool isDownstreamFeatureImport(String dst) {
          if (dst.startsWith('lib/core/plugin/')) return true;
          if (!dst.startsWith('lib/data/provider/')) return false;
          if (dst.startsWith('lib/data/provider/server/')) return false;
          if (dst == 'lib/data/provider/entity_helpers.dart') return false;
          return true;
        }

        final violations = _collectEdges(
          graph.edges,
          (src, dst) =>
              guardedFiles.contains(src) && isDownstreamFeatureImport(dst),
        );
        expect(
          violations,
          isEmpty,
          reason:
              'Base server providers must stay at the bottom of the provider '
              'DAG. Route downstream reactions through ServerLifecycle hooks.',
        );
      },
    );

    test(
      '7. zero downward-violating imports from core transport/protocol modules into lib/core/route/',
      () {
        const lowerCorePrefixes = <String>[
          'lib/core/ssh/',
          'lib/core/monitor/',
          'lib/core/cloudflare/',
          'lib/core/tailscale/',
          'lib/core/transport/',
        ];
        final violations = _collectEdges(
          graph.edges,
          (src, dst) =>
              lowerCorePrefixes.any(src.startsWith) &&
              dst.startsWith('lib/core/route/'),
        );
        expect(
          violations,
          isEmpty,
          reason:
              'Lower-layer transport/protocol subsystems under lib/core/ '
              '(ssh, monitor, cloudflare, tailscale, transport) must not '
              'import lib/core/route/. Move shared primitives into '
              'lib/core/transport/ or invert via interfaces.',
        );
      },
    );
  });
}

List<String> _collectEdges(
  Map<String, Set<String>> edges,
  bool Function(String src, String dst) predicate,
) {
  final out = <String>[];
  for (final entry in edges.entries) {
    for (final dst in entry.value) {
      if (predicate(entry.key, dst)) {
        out.add('${entry.key} -> $dst');
      }
    }
  }
  out.sort();
  return out;
}

List<({String relPath, String code})> _scanLibDartSources() {
  final libDir = Directory('lib');
  expect(
    libDir.existsSync(),
    isTrue,
    reason: 'Run tests from the repository root',
  );
  final out = <({String relPath, String code})>[];
  for (final entity in libDir.listSync(recursive: true)) {
    if (entity is! File) continue;
    final rel = entity.path.replaceAll(r'\', '/');
    if (!rel.endsWith('.dart')) continue;
    if (rel.endsWith('.g.dart') ||
        rel.endsWith('.freezed.dart') ||
        rel.endsWith('.pb.dart') ||
        rel.endsWith('.pbenum.dart') ||
        rel.endsWith('.pbjson.dart')) {
      continue;
    }
    if (rel.startsWith('lib/generated/') ||
        rel.startsWith('lib/src/rust/') ||
        rel.startsWith('lib/hive/')) {
      continue;
    }
    final raw = entity.readAsStringSync();
    out.add((relPath: rel, code: _stripComments(raw)));
  }
  out.sort((a, b) => a.relPath.compareTo(b.relPath));
  return out;
}

({Map<String, Set<String>> edges, Map<String, Set<String>> externalPackages})
_buildImportGraph(List<({String relPath, String code})> sources) {
  final knownFiles = {for (final s in sources) s.relPath};
  final edges = <String, Set<String>>{
    for (final s in sources) s.relPath: <String>{},
  };
  final externalPackages = <String, Set<String>>{
    for (final s in sources) s.relPath: <String>{},
  };

  // Matches `import` / `export` directive statements up to `;` (including
  // multi-line directives and conditional `if (...) '...'` URIs).
  final directivePattern = RegExp(
    r'''(?:^|\n)\s*(?:import|export)\s+([^;]+);''',
  );
  final uriLiteralPattern = RegExp(r'''['"]([^'"]+)['"]''');

  for (final file in sources) {
    for (final match in directivePattern.allMatches(file.code)) {
      final body = match.group(1)!;
      for (final uriMatch in uriLiteralPattern.allMatches(body)) {
        final uri = uriMatch.group(1)!;
        if (uri.startsWith('dart:')) continue;
        if (uri.startsWith('package:server_box/')) {
          final target = 'lib/${uri.substring('package:server_box/'.length)}';
          if (knownFiles.contains(target)) {
            edges[file.relPath]!.add(target);
          }
        } else if (uri.startsWith('package:')) {
          final rest = uri.substring('package:'.length);
          final slash = rest.indexOf('/');
          final pkg = slash < 0 ? rest : rest.substring(0, slash);
          externalPackages[file.relPath]!.add(pkg);
        } else {
          final target = _resolveRelativePath(file.relPath, uri);
          if (knownFiles.contains(target)) {
            edges[file.relPath]!.add(target);
          }
        }
      }
    }
  }

  return (edges: edges, externalPackages: externalPackages);
}

String _resolveRelativePath(String fromFile, String relativeUri) {
  final slash = fromFile.lastIndexOf('/');
  final baseParts = slash < 0
      ? <String>[]
      : fromFile.substring(0, slash).split('/');
  for (final segment in relativeUri.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (baseParts.isNotEmpty) baseParts.removeLast();
    } else {
      baseParts.add(segment);
    }
  }
  return baseParts.join('/');
}

/// Tarjan's strongly connected components algorithm, returning every SCC with
/// at least 2 nodes or a self-loop, sorted deterministically for diagnostics.
List<List<String>> _findSccs(Map<String, Set<String>> edges) {
  var nextIndex = 0;
  final index = <String, int>{};
  final lowlink = <String, int>{};
  final stack = <String>[];
  final onStack = <String>{};
  final sccs = <List<String>>[];

  void strongConnect(String v) {
    index[v] = lowlink[v] = nextIndex++;
    stack.add(v);
    onStack.add(v);

    final neighbors = (edges[v] ?? const <String>{}).toList()..sort();
    for (final w in neighbors) {
      if (!index.containsKey(w)) {
        strongConnect(w);
        if (lowlink[w]! < lowlink[v]!) lowlink[v] = lowlink[w]!;
      } else if (onStack.contains(w)) {
        if (index[w]! < lowlink[v]!) lowlink[v] = index[w]!;
      }
    }

    if (lowlink[v] == index[v]) {
      final component = <String>[];
      while (true) {
        final w = stack.removeLast();
        onStack.remove(w);
        component.add(w);
        if (w == v) break;
      }
      if (component.length > 1 || (edges[v]?.contains(v) ?? false)) {
        component.sort();
        sccs.add(component);
      }
    }
  }

  final nodes = edges.keys.toList()..sort();
  for (final v in nodes) {
    if (!index.containsKey(v)) {
      strongConnect(v);
    }
  }
  sccs.sort((a, b) => a.first.compareTo(b.first));
  return sccs;
}

/// Single-pass Dart lexer that strips `//` line comments and nested
/// `/* ... */` block comments while preserving string literals (single,
/// double, triple-quoted, and raw `r'...'`/`r"..."`) and newlines.
String _stripComments(String source) {
  final out = StringBuffer();
  final len = source.length;
  var i = 0;

  bool startsWithAt(String s) =>
      i + s.length <= len && source.startsWith(s, i);

  while (i < len) {
    if (startsWithAt('//')) {
      i += 2;
      while (i < len && source[i] != '\n') {
        i++;
      }
      continue;
    }

    if (startsWithAt('/*')) {
      var depth = 1;
      i += 2;
      while (i < len && depth > 0) {
        if (startsWithAt('/*')) {
          depth++;
          i += 2;
        } else if (startsWithAt('*/')) {
          depth--;
          i += 2;
        } else {
          if (source[i] == '\n') out.write('\n');
          i++;
        }
      }
      continue;
    }

    final isRaw =
        source[i] == 'r' &&
        i + 1 < len &&
        (source[i + 1] == "'" || source[i + 1] == '"') &&
        (i == 0 || !RegExp(r'[A-Za-z0-9_$]').hasMatch(source[i - 1]));
    if (isRaw || source[i] == "'" || source[i] == '"') {
      if (isRaw) {
        i++;
      }
      final quote = source[i];
      final triple = startsWithAt(quote * 3);
      final delim = triple ? quote * 3 : quote;
      // Preserve single-line string literals (needed for import/export URIs)
      // while collapsing triple-quoted string bodies so embedded code snippets
      // never mimic top-level import/export directives.
      if (!triple) {
        if (isRaw) out.write('r');
        out.write(delim);
      } else {
        out.write("''");
      }
      i += delim.length;
      while (i < len) {
        if (!isRaw && source[i] == r'\' && i + 1 < len) {
          if (!triple) out.write(source.substring(i, i + 2));
          i += 2;
          continue;
        }
        if (startsWithAt(delim)) {
          if (!triple) out.write(delim);
          i += delim.length;
          break;
        }
        if (!triple) {
          out.write(source[i]);
        } else if (source[i] == '\n') {
          out.write('\n');
        }
        i++;
      }
      continue;
    }

    out.write(source[i]);
    i++;
  }

  return out.toString();
}
