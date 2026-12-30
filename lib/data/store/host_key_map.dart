/// A stored key read back as the server/node id and the key type it was built
/// from.
///
/// The separator carries the whole of the correctness here, and which one to
/// split on follows from what each half can contain. A key type is an SSH
/// algorithm name — `ssh-ed25519`, `rsa-sha2-512` — and never holds a `::`,
/// while an id can: one restored from a backup is whatever that file said.
/// So the id is everything before the **last** separator.
///
/// A key with no separator at all is its whole self as the id and an empty
/// type — unreadable rather than absent, and a list that dropped it would
/// leave something trusted and invisible.
(String serverId, String keyType) splitHostKeyStorageKey(String storageKey) {
  final at = storageKey.lastIndexOf('::');
  if (at < 0) return (storageKey, '');
  return (storageKey.substring(0, at), storageKey.substring(at + 2));
}

/// [known] without the entries belonging to [serverId].
///
/// Compared as a whole id rather than as a prefix, for the reason
/// [splitHostKeyStorageKey] gives: `startsWith('$serverId::')` also matched
/// every server whose id merely *begins* with this one followed by `::`, so
/// forgetting `a` reached into `a::b`.
Map<String, String> withoutHostKeysFor(
  Map<String, String> known,
  String serverId,
) {
  if (serverId.isEmpty) return known;
  return {
    for (final entry in known.entries)
      if (splitHostKeyStorageKey(entry.key).$1 != serverId)
        entry.key: entry.value,
  };
}

/// [known] with each entry under an id in [homes] filed under that id's homes
/// instead; an entry already under a home wins.
Map<String, String> remapHostKeys({
  required Map<String, String> known,
  required Map<String, List<String>> homes,
}) {
  if (known.isEmpty || homes.isEmpty) return known;
  final out = <String, String>{};
  final moved = <String, String>{};
  for (final entry in known.entries) {
    final (id, keyType) = splitHostKeyStorageKey(entry.key);
    final to = homes[id];
    if (to == null || to.isEmpty || keyType.isEmpty) {
      out[entry.key] = entry.value;
      continue;
    }
    for (final home in to) {
      moved.putIfAbsent('$home::$keyType', () => entry.value);
    }
  }
  for (final e in moved.entries) {
    out.putIfAbsent(e.key, () => e.value);
  }
  return out;
}
