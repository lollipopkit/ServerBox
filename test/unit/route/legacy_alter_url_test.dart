import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/data/model/route/legacy_spi.dart';

void main() {
  test('an alternate address of an older release is read as that one read it', () {
    ParsedAlterUrl? parse(String raw) => LegacySpi.parseAlterUrlStrict(raw);
    expect(parse('root@alt.example.com:22'), (host: 'alt.example.com', user: 'root', port: 22));
    expect(parse('root@[2001:db8::1]:2222'), (host: '2001:db8::1', user: 'root', port: 2222));
    // It took the last colon for the port's: this worked, with brackets not.
    expect(parse('root@2001:db8::1:22'), (host: '2001:db8::1', user: 'root', port: 22));
    for (final broken in ['root@a:b:22', 'root@[2001:db8::1:22', 'root@2001:db8::1', 'root@:22', 'alt.example.com:22']) {
      expect(parse(broken), isNull, reason: broken);
    }
  });
}
