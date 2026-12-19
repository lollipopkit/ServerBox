import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/utils/drop_zones.dart';

void main() {
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    DropZones.takeConsumed(const ['/cache/incoming/a/1.txt']);
  });

  test('tracks consumed drop paths on Android only', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    DropZones.markConsumed(const ['/cache/incoming/a/1.txt']);
    expect(DropZones.takeConsumed(const ['/cache/incoming/a/1.txt']), isFalse);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    DropZones.markConsumed(const ['/cache/incoming/a/1.txt']);
    expect(DropZones.takeConsumed(const ['/cache/incoming/b/2.txt']), isFalse);
    expect(DropZones.takeConsumed(const ['/cache/incoming/a/1.txt']), isTrue);
    expect(DropZones.takeConsumed(const ['/cache/incoming/a/1.txt']), isFalse);
    expect(DropZones.takeConsumed(const []), isFalse);
  });
}
