import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Guards iOS background-task Info.plist declarations across all three build
/// configurations so Debug, Profile, and Release never drift apart.
void main() {
  const plists = [
    'ios/Runner/Info-Debug.plist',
    'ios/Runner/Info-Profile.plist',
    'ios/Runner/Info-Release.plist',
  ];

  List<String> arrayOf(String path, String key) {
    final file = File(path);
    expect(file.existsSync(), isTrue, reason: '$path is missing');
    final raw = file.readAsStringSync().replaceAll(
      RegExp(r'<!--.*?-->', dotAll: true),
      '',
    );
    final block = RegExp(
      '<key>${RegExp.escape(key)}</key>\\s*<array>(.*?)</array>',
      dotAll: true,
    ).firstMatch(raw);
    expect(block, isNotNull, reason: '$key is missing from $path');
    return RegExp(r'<string>([^<]+)</string>')
        .allMatches(block!.group(1)!)
        .map((e) => e.group(1)!.trim())
        .toList();
  }

  test('every build enables processing background mode and wildcard portForward task ID', () {
    for (final plist in plists) {
      expect(
        arrayOf(plist, 'UIBackgroundModes'),
        containsAll(['fetch', 'processing']),
        reason: '$plist must declare both fetch and processing background modes',
      );
      expect(
        arrayOf(plist, 'BGTaskSchedulerPermittedIdentifiers'),
        contains(r'$(PRODUCT_BUNDLE_IDENTIFIER).portForward.*'),
        reason: '$plist must permit wildcard portForward BGContinuedProcessingTask IDs',
      );
    }
  });
}
