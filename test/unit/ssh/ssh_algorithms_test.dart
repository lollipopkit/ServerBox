/// The algorithm sets a server is offered, and the switch that picks one.
///
/// The failure this exists for is a handshake that dies at host-key
/// negotiation with `No matching host key algorithm`, because the daemon on the
/// other end only knows the SHA-1 `ssh-rsa` spelling. What is asserted here is
/// that a server which has not asked for the retired algorithms is proposed
/// exactly dartssh2's default, and that opting in appends them rather than
/// replacing anything — the order being the whole reason a current host never
/// falls through to them.
library;

import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/ssh/algorithms.dart';
import 'package:server_box/data/model/route/node.dart';

void main() {
  const modern = SSHAlgorithms();
  const plain = SshNode(id: 'n', host: '10.0.0.1', credentialId: 'c');
  const optedIn = SshNode(
    id: 'n',
    host: '10.0.0.1',
    credentialId: 'c',
    legacyAlgorithms: true,
  );

  List<String> names(Iterable<Object?> algorithms) =>
      [for (final a in algorithms) (a as dynamic).name as String];
  bool mlDsa(String n) =>
      n == 'ssh-mldsa44-ed25519' ||
      n == 'ssh-mldsa44-ed25519-cert' ||
      n == 'ssh-mldsa87-p384' ||
      n == 'ssh-mldsa87-p384-cert';

  // Every test says which backend it runs with: whether ML-DSA host keys are
  // proposed depends on it.
  final savedBackend = sshCryptoBackend;
  setUp(() => sshCryptoBackend = const _FakeMlDsaBackend());
  tearDown(() => sshCryptoBackend = savedBackend);

  test('a server without the switch is proposed the default set', () {
    final offered = SshAlgorithms.of(plain);
    expect(names(offered.kex), names(modern.kex));
    expect(names(offered.hostkey), names(modern.hostkey));
    expect(names(offered.pubkey), names(modern.pubkey));
    expect(names(offered.cipher), names(modern.cipher));
    expect(names(offered.mac), names(modern.mac));
  });

  test('ML-DSA host keys are left out where they cannot be verified', () {
    sshCryptoBackend = null;
    for (final ssh in [plain, optedIn]) {
      for (final ca in [false, true]) {
        for (final pinned in [
          const <String>{},
          const {'ssh-ed25519'},
          const {'ssh-mldsa44-ed25519'},
        ]) {
          final offered = SshAlgorithms.of(
            ssh,
            preferCertificates: ca,
            pinnedKeyTypes: pinned,
          );
          expect(
            names(offered.hostkey).where(mlDsa),
            isEmpty,
            reason: 'legacy: ${ssh.legacyAlgorithms}, ca: $ca, '
                'pinned: $pinned',
          );
          final base = ssh.legacyAlgorithms
              ? SshAlgorithms.legacy
              : modern;
          expect(names(offered.kex), names(base.kex));
          expect(names(offered.pubkey), names(base.pubkey));
          expect(names(offered.cipher), names(base.cipher));
          expect(names(offered.mac), names(base.mac));
        }
      }
    }
  });

  test('which no longer contains the retired spellings', () {
    expect(names(modern.hostkey), isNot(contains('ssh-rsa')));
    expect(names(modern.hostkey), isNot(contains('ssh-rsa-cert-v01@openssh.com')));
    expect(names(modern.pubkey), isNot(contains('ssh-rsa')));
    expect(names(modern.pubkey), isNot(contains('ssh-rsa-cert-v01@openssh.com')));
    expect(
      names(modern.pubkey),
      containsAll(const [
        'sk-ssh-ed25519@openssh.com',
        'sk-ecdsa-sha2-nistp256@openssh.com',
      ]),
    );
    expect(
      names(modern.kex),
      isNot(contains('diffie-hellman-group14-sha1')),
    );
    expect(names(modern.cipher), isNot(contains('aes256-cbc')));
    expect(names(modern.mac), isNot(contains('hmac-sha1')));
  });

  test('ML-DSA-44 and ML-DSA-87 host keys are gated independently', () {
    sshCryptoBackend = const _FakeMlDsaBackend(mlDsa44: true, mlDsa87: false);
    final only44 = names(SshAlgorithms.of(plain).hostkey);
    expect(only44, containsAll(['ssh-mldsa44-ed25519-cert', 'ssh-mldsa44-ed25519']));
    expect(only44, isNot(contains('ssh-mldsa87-p384')));
    expect(only44, isNot(contains('ssh-mldsa87-p384-cert')));

    sshCryptoBackend = const _FakeMlDsaBackend(mlDsa44: false, mlDsa87: true);
    final only87 = names(SshAlgorithms.of(plain).hostkey);
    expect(only87, containsAll(['ssh-mldsa87-p384-cert', 'ssh-mldsa87-p384']));
    expect(only87, isNot(contains('ssh-mldsa44-ed25519')));
    expect(only87, isNot(contains('ssh-mldsa44-ed25519-cert')));
  });

  test('default order follows OpenSSH 10.7 (PQ, then P-384/P-521, then 256-bit)', () {
    final kex = names(modern.kex);
    expect(
      kex,
      containsAll(const [
        'ecdh-sha2-nistp384',
        'ecdh-sha2-nistp521',
        'curve25519-sha256',
      ]),
    );
    expect(
      kex.indexOf('ecdh-sha2-nistp384'),
      lessThan(kex.indexOf('curve25519-sha256')),
    );
    expect(
      kex.indexOf('ecdh-sha2-nistp521'),
      lessThan(kex.indexOf('curve25519-sha256')),
    );

    final hostkey = names(modern.hostkey);
    expect(
      hostkey,
      containsAll(const [
        'ssh-mldsa87-p384',
        'ecdsa-sha2-nistp384-cert-v01@openssh.com',
        'ecdsa-sha2-nistp384',
        'ecdsa-sha2-nistp521',
        'ssh-ed25519-cert-v01@openssh.com',
      ]),
    );
    expect(
      hostkey.indexOf('ssh-mldsa87-p384'),
      lessThan(hostkey.indexOf('ecdsa-sha2-nistp384-cert-v01@openssh.com')),
    );
    expect(
      hostkey.indexOf('ecdsa-sha2-nistp384'),
      lessThan(hostkey.indexOf('ssh-ed25519-cert-v01@openssh.com')),
    );
    expect(
      hostkey.indexOf('ecdsa-sha2-nistp521'),
      lessThan(hostkey.indexOf('ssh-ed25519-cert-v01@openssh.com')),
    );
  });

  // #1783: a server whose only host key is a certificate.
  test('host certificates are offered, before the keys they certify', () {
    final hostkey = names(modern.hostkey);
    expect(
      hostkey,
      containsAll(const [
        'ssh-mldsa44-ed25519-cert',
        'ssh-mldsa87-p384-cert',
        'ecdsa-sha2-nistp384-cert-v01@openssh.com',
        'ssh-ed25519-cert-v01@openssh.com',
        'ecdsa-sha2-nistp256-cert-v01@openssh.com',
        'rsa-sha2-512-cert-v01@openssh.com',
      ]),
    );
    expect(
      hostkey.indexOf('ssh-mldsa44-ed25519-cert'),
      lessThan(hostkey.indexOf('ssh-mldsa44-ed25519')),
    );
    expect(
      hostkey.indexOf('ssh-mldsa87-p384-cert'),
      lessThan(hostkey.indexOf('ssh-mldsa87-p384')),
    );
    expect(
      hostkey.indexOf('ssh-ed25519-cert-v01@openssh.com'),
      lessThan(hostkey.indexOf('ssh-ed25519')),
    );
  });

  // OpenSSH's `order_hostkeyalgs`: what can be relied on goes first, unless
  // the first choice's key is already the one pinned.
  group('ordered by what is trusted for the host', () {
    bool cert(String n) =>
        n.endsWith('-cert-v01@openssh.com') ||
        n == 'ssh-mldsa44-ed25519-cert' ||
        n == 'ssh-mldsa87-p384-cert';
    List<String> hostkey({bool ca = false, Set<String> pinned = const {}}) =>
        names(SshAlgorithms.of(
          plain,
          preferCertificates: ca,
          pinnedKeyTypes: pinned,
        ).hostkey);
    final base = names(modern.hostkey);
    final baseWithoutMlDsa = [
      for (final n in base)
        if (!mlDsa(n)) n,
    ];

    test('nothing trusted: as it is', () {
      expect(hostkey(), base);
      sshCryptoBackend = null;
      expect(hostkey(), baseWithoutMlDsa);
    });

    test('the first choice pinned: as it is, authority or not', () {
      sshCryptoBackend = null;
      expect(hostkey(pinned: {'ecdsa-sha2-nistp384'}), baseWithoutMlDsa);
      expect(
        hostkey(ca: true, pinned: {'ecdsa-sha2-nistp384'}),
        baseWithoutMlDsa,
      );

      sshCryptoBackend = const _FakeMlDsaBackend();
      expect(hostkey(pinned: {'ssh-mldsa44-ed25519'}), base);
      expect(hostkey(ca: true, pinned: {'ssh-mldsa44-ed25519'}), base);
    });

    test('without ML-DSA backend, pinning ML-DSA + RSA still promotes RSA', () {
      sshCryptoBackend = null;
      final ordered = hostkey(pinned: {'ssh-mldsa44-ed25519', 'rsa-sha2-512'});
      expect(ordered.take(2), [
        'rsa-sha2-512-cert-v01@openssh.com',
        'rsa-sha2-512',
      ]);
      expect(ordered, isNot(contains('ssh-mldsa44-ed25519')));
    });

    test('another key pinned: it, and its certificate, first', () {
      sshCryptoBackend = const _FakeMlDsaBackend();
      final ordered = hostkey(pinned: {'rsa-sha2-512'});
      expect(ordered.take(2), [
        'rsa-sha2-512-cert-v01@openssh.com',
        'rsa-sha2-512',
      ]);
      expect(ordered.skip(2), [
        for (final n in base)
          if (n != 'rsa-sha2-512' && n != 'rsa-sha2-512-cert-v01@openssh.com') n,
      ]);
    });

    test('an authority: every certificate first, each half in its order', () {
      sshCryptoBackend = const _FakeMlDsaBackend();
      final ordered = hostkey(ca: true);
      final firstKey = ordered.indexWhere((n) => !cert(n));
      expect(firstKey, greaterThan(0));
      expect(ordered.take(firstKey), base.where(cert));
      expect(ordered.skip(firstKey), base.where((n) => !cert(n)));

      sshCryptoBackend = null;
      final orderedNoMlDsa = hostkey(ca: true);
      final firstKeyNoMlDsa = orderedNoMlDsa.indexWhere((n) => !cert(n));
      expect(orderedNoMlDsa.take(firstKeyNoMlDsa), baseWithoutMlDsa.where(cert));
      expect(
        orderedNoMlDsa.skip(firstKeyNoMlDsa),
        baseWithoutMlDsa.where((n) => !cert(n)),
      );
    });

    test('only the host keys move', () {
      final ordered = SshAlgorithms.of(plain, preferCertificates: true);
      expect(names(ordered.kex), names(modern.kex));
      expect(names(ordered.pubkey), names(modern.pubkey));
      expect(names(ordered.cipher), names(modern.cipher));
      expect(names(ordered.mac), names(modern.mac));

      final optedOrdered = SshAlgorithms.of(
        optedIn,
        preferCertificates: true,
        pinnedKeyTypes: const {'ssh-rsa'},
      );
      expect(names(optedOrdered.pubkey), names(SshAlgorithms.legacy.pubkey));
    });
  });

  test('AES-GCM goes first where it is native, and the rest keep their order', () {
    bool gcm(String n) => n.contains('-gcm');
    for (final node in [plain, optedIn]) {
      sshCryptoBackend = null;
      final without = names(SshAlgorithms.of(node).cipher);
      expect(gcm(without.first), isFalse);

      sshCryptoBackend = const _FakeGcmBackend();
      final cipher = names(SshAlgorithms.of(node).cipher);
      expect(cipher.take(2), ['aes256-gcm@openssh.com', 'aes128-gcm@openssh.com']);
      expect(cipher.skip(2), without.whereNot(gcm));
    }
  });

  test('opting in appends them after the modern ones', () {
    final offered = SshAlgorithms.of(optedIn);

    // Every modern algorithm is still there, and still first, so a host that
    // offers one negotiates it and never reaches the tail.
    expect(
      names(offered.kex).take(modern.kex.length),
      names(modern.kex),
    );
    expect(
      names(offered.hostkey).take(modern.hostkey.length),
      names(modern.hostkey),
    );
    expect(
      names(offered.pubkey).take(modern.pubkey.length),
      names(modern.pubkey),
    );
    expect(
      names(offered.cipher).take(modern.cipher.length),
      names(modern.cipher),
    );
    expect(names(offered.mac).take(modern.mac.length), names(modern.mac));

    // The host key and pubkey that motivated this are last, so they are only
    // reached when the server offers/accepts nothing newer.
    expect(names(offered.hostkey).last, 'ssh-rsa');
    expect(names(offered.hostkey), contains('ssh-rsa-cert-v01@openssh.com'));
    expect(names(offered.pubkey).last, 'ssh-rsa');
    expect(names(offered.pubkey), contains('ssh-rsa-cert-v01@openssh.com'));
    expect(
      names(offered.kex),
      containsAll(const [
        'diffie-hellman-group14-sha1',
        'diffie-hellman-group-exchange-sha1',
        'diffie-hellman-group1-sha1',
      ]),
    );
    expect(names(offered.cipher), containsAll(const ['aes256-cbc', 'aes128-cbc']));
    expect(
      names(offered.mac),
      containsAll(const [
        'hmac-sha1',
        'hmac-md5',
        'hmac-sha2-256-96',
        'hmac-sha2-512-96',
      ]),
    );
  });

  test('the two switches are different sets, not the same list twice', () {
    expect(
      names(SshAlgorithms.of(plain).hostkey),
      isNot(names(SshAlgorithms.of(optedIn).hostkey)),
    );
  });
}

final class _FakeMlDsaBackend extends SSHCryptoBackend {
  const _FakeMlDsaBackend({this.mlDsa44 = true, this.mlDsa87 = true});

  final bool mlDsa44;
  final bool mlDsa87;

  @override
  bool get supportsMlDsa44 => mlDsa44;

  @override
  bool get supportsMlDsa87 => mlDsa87;
}

/// A library that has AES-GCM.
final class _FakeGcmBackend extends SSHCryptoBackend {
  const _FakeGcmBackend();

  @override
  SSHAeadCipher? createAead(String algorithm, Uint8List key) => _FakeAead();
}

final class _FakeAead implements SSHAeadCipher {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
