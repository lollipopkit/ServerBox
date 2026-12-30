/// Architectural guardrail ensuring every `AppRoute` declared under `lib/` is
/// registered in `checkedPushedPageRoutes` (exercised by
/// `test/widget/pushed_page_way_back_test.dart`) or explicitly excused.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../helpers/pushed_page_routes.dart';

void main() {
  test('every declared AppRoute in lib/ is registered or excused', () {
    final declared = <String>{
      for (final file in Directory('lib').listSync(recursive: true))
        if (file is File && file.path.endsWith('.dart'))
          ..._extractDeclaredRoutePages(file.readAsStringSync()),
    };
    expect(
      declared,
      {...checkedPushedPageRoutes, ...excusedPushedPageRoutes.keys},
    );
    expect(
      checkedPushedPageRoutes.intersection(
        excusedPushedPageRoutes.keys.toSet(),
      ),
      isEmpty,
    );
  });

  test('route scanner handles nested generics, comments, and parameter order', () {
    const sample = '''
      // static const route = AppRouteNoArg(page: CommentedPage.new);
      /*
        static const route = AppRouteArg<int, String>(page: BlockCommentedPage.new);
      */
      class A {
        static const AppRoute<List<Map<String, int>>?, FooArgs> route =
            AppRoute<List<Map<String, int>>?, FooArgs>(
          path: '/a',
          page: NestedGenericPage.new,
        );
      }
      class B {
        static const route = AppRouteNoArg(
          // inline comment before page
          page: ReorderedArgPage.new,
          path: '/b',
        );
      }
    ''';
    expect(
      _extractDeclaredRoutePages(sample),
      {'NestedGenericPage', 'ReorderedArgPage'},
    );
  });
}

final _routeDeclStartRe = RegExp(
  r'\bAppRoute(?:NoArg|Arg)?\s*(?=<|\()',
);
final _pageArgRe = RegExp(r'\bpage\s*:\s*(\w+)\.new\b');

/// Extracts every `page: <PageClass>.new` argument from `AppRoute*` constructor
/// invocations in [source], ignoring comments and handling arbitrarily nested
/// generic type arguments and arbitrary named-parameter ordering.
Set<String> _extractDeclaredRoutePages(String source) {
  final stripped = _stripDartComments(source);
  final pages = <String>{};
  for (final match in _routeDeclStartRe.allMatches(stripped)) {
    var i = match.end;
    while (i < stripped.length && _isWs(stripped.codeUnitAt(i))) {
      i++;
    }
    if (i < stripped.length && stripped[i] == '<') {
      i = _skipBalanced(stripped, i, '<', '>');
      if (i < 0) continue;
      while (i < stripped.length && _isWs(stripped.codeUnitAt(i))) {
        i++;
      }
    }
    if (i >= stripped.length || stripped[i] != '(') continue;
    final argsEnd = _skipBalanced(stripped, i, '(', ')');
    if (argsEnd < 0) continue;
    final argsBody = stripped.substring(i + 1, argsEnd - 1);
    final pageMatch = _pageArgRe.firstMatch(argsBody);
    if (pageMatch != null) {
      pages.add(pageMatch.group(1)!);
    }
  }
  return pages;
}

bool _isWs(int cu) => cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D;

int _skipBalanced(String s, int start, String open, String close) {
  var depth = 0;
  for (var i = start; i < s.length; i++) {
    final ch = s[i];
    if (ch == open) {
      depth++;
    } else if (ch == close) {
      depth--;
      if (depth == 0) return i + 1;
    }
  }
  return -1;
}

String _stripDartComments(String source) {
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
      if (isRaw) i++;
      final quote = source[i];
      final triple = startsWithAt(quote * 3);
      final delim = triple ? quote * 3 : quote;
      out.write("''");
      i += delim.length;
      while (i < len) {
        if (!isRaw && source[i] == r'\' && i + 1 < len) {
          i += 2;
          continue;
        }
        if (startsWithAt(delim)) {
          i += delim.length;
          break;
        }
        if (source[i] == '\n') out.write('\n');
        i++;
      }
      continue;
    }
    out.write(source[i]);
    i++;
  }
  return out.toString();
}
