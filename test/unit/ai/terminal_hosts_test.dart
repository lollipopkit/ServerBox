import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/provider/ai/agent_scope.dart';

TerminalHost _host(String name) => TerminalHost(
  serverName: name,
  run: (_, {cancel}) => throw UnimplementedError(),
  insert: (_) {},
  screen: () => name,
  programStatus: () => '',
);

void main() {
  test('a second terminal of a server does not take the first one away', () {
    final a = _host('a'), b = _host('b');
    final removeA = TerminalHosts.register('srv', a);
    final removeB = TerminalHosts.register('srv', b);
    expect(TerminalHosts.of('srv'), same(b), reason: 'the newest answers');

    removeB();
    expect(TerminalHosts.of('srv'), same(a), reason: 'closing it hands back to the one still open');

    removeB();
    expect(TerminalHosts.of('srv'), same(a), reason: 'removing twice removes nothing else');

    removeA();
    expect(TerminalHosts.of('srv'), isNull);
  });

  test('closing the older one keeps the newer', () {
    final a = _host('a'), b = _host('b');
    final removeA = TerminalHosts.register('srv2', a);
    final removeB = TerminalHosts.register('srv2', b);
    removeA();
    expect(TerminalHosts.of('srv2'), same(b));
    removeB();
  });

  test('the one the Agent was opened from answers, until it closes', () {
    final a = _host('a'), b = _host('b');
    final removeA = TerminalHosts.register('srv3', a);
    final removeB = TerminalHosts.register('srv3', b);

    TerminalHosts.use('srv3', a);
    expect(TerminalHosts.of('srv3'), same(a));
    TerminalHosts.use('srv3', _host('closed'));
    expect(TerminalHosts.of('srv3'), same(a), reason: 'not one of them');

    removeA();
    expect(TerminalHosts.of('srv3'), same(b));
    removeB();
    TerminalHosts.use('srv3', b);
    expect(TerminalHosts.of('srv3'), isNull);
  });
}
