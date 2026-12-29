import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:server_box/data/model/app/bak/backup2.dart';

final backupV1Logger = Logger('Backup');
final backupV2Logger = Logger('BackupV2');

bool isInternalStoreKey(String key) => BackupV2.isInternalStoreKey(key);

Map<String, int> kvTimestamps(Object? raw, Iterable<String> recordKeys) {
  Object? decoded = raw;
  if (raw is String) {
    try {
      decoded = json.decode(raw);
    } catch (_) {
      decoded = int.tryParse(raw);
    }
  }
  if (decoded is num) {
    final timestamp = decoded.toInt();
    return {for (final key in recordKeys) key: timestamp};
  }
  if (decoded is! Map) return const {};
  return {
    for (final entry in decoded.entries)
      if (entry.key is String && entry.value is num)
        entry.key as String: (entry.value as num).toInt(),
  };
}

Uint8List encodeBackupArchive(({Object? jsonTree, bool compress}) args) {
  final encoded = utf8.encode(json.encode(args.jsonTree));
  if (!args.compress) return encoded;
  return Uint8List.fromList(gzip.encode(encoded));
}
