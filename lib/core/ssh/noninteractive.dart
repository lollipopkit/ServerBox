/// Tracks whether an unattended handshake reached a question only the user
/// can answer. SSH callbacks can report rejection without propagating its cause.
class SshInteractionRequired implements Exception {
  const SshInteractionRequired();
}

/// Thrown when a key's stored material or generation changed while a caller
/// was waiting to unlock an obsolete PEM revision.
final class PrivateKeyChangedException implements Exception {
  const PrivateKeyChangedException(this.cacheKey);

  final String cacheKey;

  @override
  String toString() => 'PrivateKeyChangedException($cacheKey)';
}

class NonInteractiveSsh {
  bool needsUser = false;

  void decline() => needsUser = true;

  /// A handshake authenticated anyway, or a jump candidate was given up for
  /// the next: what was declined is not why anything after it fails.
  void settle() => needsUser = false;
}
