/// The share payload, end to end.
///
/// Two things here are worth more than the round trips. One is that installing
/// a payload is *additive* — it is the difference from a backup restore, where
/// an absent key means a deletion, and the whole reason this format has no
/// reader in common with `BackupV2`. The other is that a key arriving from
/// someone else's device may not overwrite one of the receiver's own, which is
/// exactly what reusing `EntityStore.reconcile` would have done.
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/server_share_codec.dart';
import 'package:server_box/data/model/app/share/server_share.dart';
import 'package:server_box/data/model/bmc/bmc_cfg.dart';
import 'package:server_box/data/model/bmc/bmc_credential.dart';
import 'package:server_box/data/model/bmc/bmc_target.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/legacy_spi.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/route/route_graph.dart';
import 'package:server_box/data/model/route/route_ids.dart';
import 'package:server_box/data/model/server/monitor/monitor_http_credential.dart';
import 'package:server_box/data/model/server/private_key_info.dart';
import 'package:server_box/data/model/server/pve_config.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/model/server/ssh_credential.dart';
import 'package:server_box/data/model/server/ssh_proxy.dart';
import 'package:server_box/data/model/server/tailscale_account.dart';
import 'package:server_box/data/store/pending_ref.dart';
import 'package:server_box/data/store/stores.dart';

import '../../helpers/route_fixture.dart';
import '../../helpers/test_db.dart';

const _keyMaterial = '-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END-----';
const _otherMaterial = '-----BEGIN OPENSSH PRIVATE KEY-----\nxyz\n-----END-----';

RouteServerFixture _fixture({
  String id = 'srv1',
  String name = 'web',
  String ip = '10.0.0.1',
  String? pwd = 'hunter2',
  String? keyId,
  String? via,
  String? keyPath,
}) => sshServerFixture(
  id: id,
  name: name,
  host: ip,
  port: 22,
  user: 'root',
  pwd: pwd,
  keyId: keyId,
  identityFiles: keyPath == null ? null : [keyPath],
  via: via,
);

Spi _seedSpi({
  String id = 'srv1',
  String name = 'web',
  String ip = '10.0.0.1',
  String? pwd = 'hunter2',
  String? keyId,
  String? via,
  String? keyPath,
  bool strict = true,
}) => _fixture(
  id: id,
  name: name,
  ip: ip,
  pwd: pwd,
  keyId: keyId,
  via: via,
  keyPath: keyPath,
).save(strict: strict);

ServerShare _v5Share({
  String id = 'srv1',
  String name = 'web',
  String ip = '10.0.0.1',
  String? pwd = 'hunter2',
  String? keyId,
  List<PrivateKeyInfo> keys = const [],
  int? expiresAt,
  int version = ServerShare.formatVer,
}) {
  final fx = _fixture(id: id, name: name, ip: ip, pwd: pwd, keyId: keyId);
  return ServerShare(
    version: version,
    spi: fx.spi,
    credentials: fx.credentials,
    nodes: fx.nodes,
    keys: keys,
    expiresAt: expiresAt,
  );
}

LegacySpiData _legacySpi({
  String id = 'srv1',
  String name = 'web',
  String ip = '10.0.0.1',
  String? keyId,
}) => LegacySpiData(
  base: Spi(id: id, name: name),
  ssh: LegacySshCredential(
    ip: ip,
    port: 22,
    user: 'root',
    pwd: 'hunter2',
    keyId: keyId,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await openTestDb();
    Stores.server.dropCache();
    Stores.key.dropCache();
    Stores.bmcCredential.dropCache();
    Stores.bmcTarget.dropCache();
  });

  tearDown(closeTestDb);

  group('packing', () {
    test('the key the server points at travels with it', () {
      Stores.key.put(
        const PrivateKeyInfo(id: 'k1', name: 'laptop', key: _keyMaterial),
      );
      final spi = _seedSpi(keyId: 'k1');
      final share = ServerShareCodec.of(spi);

      expect(share.keys, hasLength(1));
      expect(share.keys.single.key, _keyMaterial);
      final cred = share.credentials.whereType<route.SshCredential>().single;
      expect(cred.keyIds, ['k1']);
      // The point of carrying it at all: the password is not the only
      // credential a server has, and a QR that dropped this was a server the
      // receiver could not connect with.
      expect(cred.pwd, 'hunter2');
    });

    test('references that only mean something here are dropped', () {
      final jump = _seedSpi(id: 'other-server', name: 'jump', ip: '10.0.0.254');
      final jumpNodeId = jump.routes.single.nodeId;
      const credId = 'srv1:ssh-cred';
      const directNodeId = 'srv1:ssh-direct';
      const jumpRouteNodeId = 'srv1:ssh-jump';
      const host = Spi(
        id: 'srv1',
        name: 'web',
        routes: [
          ServerRoute(nodeId: jumpRouteNodeId),
          ServerRoute(nodeId: directNodeId),
        ],
      );
      Stores.server.saveWithOwned(
        host,
        commit: OwnedRouteCommit(
          credentials: const [
            route.SshCredential(
              id: credId,
              ownerServerId: 'srv1',
              user: 'root',
              pwd: 'hunter2',
              identityFiles: ['/home/me/.ssh/id_ed25519'],
            ),
          ],
          nodes: [
            SshNode(
              id: jumpRouteNodeId,
              ownerServerId: 'srv1',
              host: '10.0.0.1',
              port: 22,
              credentialId: credId,
              via: jumpNodeId,
            ),
            const SshNode(
              id: directNodeId,
              ownerServerId: 'srv1',
              host: '10.0.0.1',
              port: 22,
              credentialId: credId,
            ),
          ],
        ),
      );
      Stores.bmcCredential.put(
        const BmcCredential(id: 'cred1', name: 'rack', user: 'root'),
      );
      Stores.bmcTarget.put(
        BmcTarget(
          id: 'bmc-1',
          name: 'web-bmc',
          addr: 'https://bmc.local',
          credId: 'cred1',
          serverId: host.id,
        ),
      );
      final share = ServerShareCodec.of(host);

      expect(share.spi.routes.map((r) => r.nodeId), [directNodeId]);
      expect(
        share.credentials.whereType<route.SshCredential>().single.identityFiles,
        isEmpty,
      );
      expect(share.bmc?.credId, isNull);
      // The address is not a reference and survives; only the account goes.
      expect(share.bmc?.addr, 'https://bmc.local');
    });

    test('tailscale account bindings are stripped and reported as omitted', () {
      Stores.tailscaleAccount.put(
        const TailscaleAccount(id: 'ts-acc-1', name: 'ts'),
      );
      final tsNode = LegacySpi.liftTailscaleAccount(
        accountId: 'ts-acc-1',
        name: 'ts',
      );
      Stores.node.put(tsNode);
      final withTailscale = seedDualServer(
        id: 'srv-ts',
        name: 'ts-host',
        host: '100.64.0.10',
        sshVia: tsNode.id,
        monitorUrl: 'https://100.64.0.10:3770',
        monitorVia: tsNode.id,
      );

      expect(
        ServerShareCodec.omissionsOf(withTailscale),
        contains(ServerShareOmission.tailscale),
      );
      final share = ServerShareCodec.of(withTailscale);
      expect(share.spi.routes, isEmpty);
      expect(share.nodes.whereType<TailscaleNode>(), isEmpty);
    });

    test('a key id nothing can resolve is dropped, not handed over', () {
      // The sender's store has no `k-gone`. Keeping the id would hand over a
      // server that looks like it uses key auth and cannot authenticate.
      final spi = _seedSpi();
      SqliteDb.instance.execute('PRAGMA foreign_keys = OFF;');
      SqliteDb.instance.execute(
        "INSERT INTO credential_key (credential_id, ord, key_id) VALUES ('srv1:ssh-cred', 0, 'k-gone');",
      );
      SqliteDb.instance.execute('PRAGMA foreign_keys = ON;');
      Stores.credential.dropCache();

      final share = ServerShareCodec.of(spi);
      expect(share.keys, isEmpty);
      final cred = share.credentials.whereType<route.SshCredential>().single;
      expect(cred.keyIds, isEmpty);
    });

    test('omissionsOf names each of them', () {
      final plain = _seedSpi(id: 'srv-plain', name: 'plain');
      expect(ServerShareCodec.omissionsOf(plain), isEmpty);

      final jump = _seedSpi(id: 'x', name: 'jump', ip: '10.0.0.254');
      final viaJump = _seedSpi(
        id: 'srv-via-jump',
        name: 'via-jump',
        via: jump.routes.single.nodeId,
      );
      expect(
        ServerShareCodec.omissionsOf(viaJump),
        contains(ServerShareOmission.jumpServer),
      );

      final withKeyPath = _seedSpi(
        id: 'srv-kp',
        name: 'kp',
        keyPath: '/x',
      );
      expect(
        ServerShareCodec.omissionsOf(withKeyPath),
        contains(ServerShareOmission.localKeyPath),
      );

      final withMissingKey = _seedSpi(id: 'srv-mk', name: 'mk');
      SqliteDb.instance.execute('PRAGMA foreign_keys = OFF;');
      SqliteDb.instance.execute(
        "INSERT INTO credential_key (credential_id, ord, key_id) VALUES ('srv-mk:ssh-cred', 0, 'k-gone');",
      );
      SqliteDb.instance.execute('PRAGMA foreign_keys = ON;');
      Stores.credential.dropCache();
      expect(
        ServerShareCodec.omissionsOf(withMissingKey),
        contains(ServerShareOmission.missingKey),
      );

      final hostWithBmc = _seedSpi(id: 'srv-bmc', name: 'bmc');
      Stores.bmcCredential.put(
        const BmcCredential(id: 'c', name: 'c', user: 'root'),
      );
      Stores.bmcTarget.put(
        const BmcTarget(
          id: 'b1',
          name: 'b',
          addr: 'https://a',
          credId: 'c',
          serverId: 'srv-bmc',
        ),
      );
      expect(
        ServerShareCodec.omissionsOf(hostWithBmc),
        contains(ServerShareOmission.bmcCredential),
      );
    });

    test('carriesSecret: a password, token or key goes by value', () {
      final bare = _seedSpi(id: 'srv-bare', name: 'bare', pwd: null);
      final withPwd = _seedSpi(id: 'srv-pwd', name: 'with-pwd');
      expect(ServerShareCodec.of(bare).carriesSecret, isFalse);
      expect(ServerShareCodec.of(withPwd).carriesSecret, isTrue);

      Stores.pve.put(
        bare.id,
        const PveConfig(
          addr: PveConfig.localAddr,
          auth: PveAuth.token,
          tokenId: 'root@pam!sb',
          tokenSecret: 's',
        ),
      );
      expect(ServerShareCodec.of(bare).carriesSecret, isTrue);

      Stores.server.saveLegacy(
        const LegacySpiData(
          base: Spi(id: 'srv-tc-bare', name: 'tc-bare'),
          ssh: LegacySshCredential(
            ip: '',
            port: 22,
            user: 'root',
            tailcatAddress: 'tcAQIDBAUGBwgJCgsMDQ4PEA',
          ),
        ),
      );
      final tcShare = ServerShareCodec.of(Stores.server.fetchOneRaw('srv-tc-bare')!);
      expect(tcShare.carriesSecret, isTrue);
      expect(tcShare.version, ServerShare.formatVer);
      expect(ServerShareCodec.of(bare).version, ServerShare.formatVer);
    });
  });

  group('codec', () {
    test('a QR payload round-trips under its code', () async {
      final spi = _seedSpi();
      final share = ServerShareCodec.of(spi, ttl: ShareCarrier.qr.ttl);
      final code = ServerShareCodec.generateCode();
      final text = await ServerShareCodec.encodeAsync(
        share,
        code,
        ShareCarrier.qr,
      );

      expect(ServerShareCodec.needsPassword(text), isTrue);
      final back = await ServerShareCodec.decodeAsync(text, password: code);
      expect(back.spi.name, 'web');
      expect(
        back.credentials.whereType<route.SshCredential>().single.pwd,
        'hunter2',
      );
    });

    test('generateCode is six digits', () {
      for (var i = 0; i < 50; i++) {
        final code = ServerShareCodec.generateCode();
        expect(code, hasLength(ServerShareCodec.codeDigits));
        expect(int.tryParse(code), isNotNull);
      }
    });

    test('a file payload round-trips under its passphrase', () async {
      final share = _v5Share();
      final text = await ServerShareCodec.encodeAsync(
        share,
        'a long passphrase',
        ShareCarrier.file,
      );
      expect(text, startsWith(AgeCryptor.armorHeader));
      expect(
        (await ServerShareCodec.decodeAsync(
          text,
          password: 'a long passphrase',
        )).spi.name,
        'web',
      );
    });

    test('the wrong code is refused', () async {
      final text = await ServerShareCodec.encodeAsync(
        _v5Share(),
        '111111',
        ShareCarrier.qr,
      );
      await expectLater(
        ServerShareCodec.decodeAsync(text, password: '111112'),
        throwsA(isA<Exception>()),
      );
    });

    test('a payload with no password supplied says so', () async {
      final text = await ServerShareCodec.encodeAsync(
        _v5Share(),
        '111111',
        ShareCarrier.qr,
      );
      await expectLater(
        ServerShareCodec.decodeAsync(text),
        throwsA(isA<ServerShareUnreadableException>()),
      );
    });

    /// The deadline is what makes twenty bits of code worth anything: an
    /// attacker who photographs the QR and starts guessing gets, at the end of
    /// it, a payload the app refuses.
    test('an expired payload is refused after it decrypts', () async {
      final expired = _v5Share(
        expiresAt: DateTime.now()
            .subtract(const Duration(seconds: 1))
            .millisecondsSinceEpoch,
      );
      final text = await ServerShareCodec.encodeAsync(
        expired,
        '111111',
        ShareCarrier.qr,
      );
      await expectLater(
        ServerShareCodec.decodeAsync(text, password: '111111'),
        throwsA(isA<ServerShareExpiredException>()),
      );
    });

    test('a payload with no deadline never expires', () {
      expect(_v5Share().isExpired(), isFalse);
    });

    test('the boundary is exclusive', () {
      final at = DateTime(2026, 1, 1);
      final share = _v5Share(expiresAt: at.millisecondsSinceEpoch);
      expect(share.isExpired(at), isFalse);
      expect(share.isExpired(at.add(const Duration(milliseconds: 1))), isTrue);
    });

    /// Every QR shared before this format is a bare `Spi` in clear text. One
    /// printed and stuck on a rack has to keep working.
    test('a clear-text Spi from an older build still reads', () async {
      final legacy = json.encode(_legacySpi(name: 'old').toJson());
      expect(ServerShareCodec.needsPassword(legacy), isFalse);
      final share = await ServerShareCodec.decodeAsync(legacy);
      expect(share.spi.name, 'old');
      expect(share.legacySpi?.ssh?.ip, '10.0.0.1');
      expect(share.keys, isEmpty);
      expect(share.bmc, isNull);
    });

    test('a clear-text Spi with legacy nested bmc lifts bmc and strips credId', () async {
      final raw = Map<String, dynamic>.from(_legacySpi(name: 'old-bmc').toJson())
        ..['bmc'] = {
          'addr': 'https://10.0.0.9',
          'credId': 'secret-cred-id',
          'certSha256': 'abcd',
        };
      final share = await ServerShareCodec.decodeAsync(json.encode(raw));
      expect(share.spi.name, 'old-bmc');
      expect(share.bmc?.addr, 'https://10.0.0.9');
      expect(share.bmc?.certSha256, 'abcd');
      expect(share.bmc?.credId, isNull);
    });

    test('a payload from a newer build is refused', () async {
      final text = await ServerShareCodec.encodeAsync(
        _v5Share(version: ServerShare.formatVer + 1),
        '111111',
        ShareCarrier.qr,
      );
      await expectLater(
        ServerShareCodec.decodeAsync(text, password: '111111'),
        throwsA(isA<ServerShareTooNewException>()),
      );
    });

    /// The shape carries `keys`, so accepting it in clear text would mean a
    /// file handing over a private key with no password asked for — and
    /// `needsPassword` answering false, so the user is never prompted either.
    /// Nothing has ever written one, so there is no compatibility to keep.
    test('a clear-text ServerShare is refused, keys and all', () async {
      final text = json.encode({
        'version': ServerShare.formatVer,
        'spi': _fixture().spi.toJson(),
        'keys': [
          const PrivateKeyInfo(
            id: 'k1',
            name: 'laptop',
            key: _keyMaterial,
          ).toJson(),
        ],
      });
      expect(ServerShareCodec.needsPassword(text), isFalse);
      await expectLater(
        ServerShareCodec.decodeAsync(text),
        throwsA(isA<ServerShareUnreadableException>()),
      );
    });

    test('a hand-edited payload says so rather than leaking a TypeError', () async {
      for (final broken in [
        <String, Object?>{'version': ServerShare.formatVer},
        <String, Object?>{'version': '1', 'spi': _fixture().spi.toJson()},
        <String, Object?>{'version': ServerShare.formatVer, 'spi': 'nope'},
      ]) {
        // Through the envelope, since the encrypted branch is the only one
        // that reads this shape at all.
        final text = Cryptor.encrypt(json.encode(broken), '111111');
        await expectLater(
          ServerShareCodec.decodeAsync(text, password: '111111'),
          throwsA(isA<ServerShareUnreadableException>()),
          reason: '$broken',
        );
      }
    });

    test('text that is neither shape is refused', () async {
      await expectLater(
        ServerShareCodec.decodeAsync('https://example.com'),
        throwsA(isA<ServerShareUnreadableException>()),
      );
      await expectLater(
        ServerShareCodec.decodeAsync('[]'),
        throwsA(isA<ServerShareUnreadableException>()),
      );
    });
  });

  group('PVE', () {
    const pve = PveConfig(
      addr: 'https://127.0.0.1:8006',
      auth: PveAuth.token,
      tokenId: 'root@pam!sb',
      tokenSecret: 'secret',
    );

    test('travels beside the server and lands in its table', () async {
      final spi = _seedSpi();
      Stores.pve.put(spi.id, pve);

      final share = ServerShareCodec.of(spi);
      expect(share.pve, pve);
      final text = await ServerShareCodec.encodeAsync(
        share,
        'passphrase',
        ShareCarrier.file,
      );
      final back = await ServerShareCodec.decodeAsync(
        text,
        password: 'passphrase',
      );

      final result = ServerShareInstaller.install(back);
      expect(result.spi.id, isNot(spi.id), reason: 'the id was taken here');
      expect(Stores.pve.fetch(result.spi.id), pve);
    });

    test('a payload from before its table comes without PVE', () {
      final legacy = _legacySpi();
      final spiJson = Map<String, dynamic>.from(
        jsonDecode(jsonEncode(legacy.toJson())) as Map,
      );
      spiJson['custom'] = {
        'pveAddr': 'https://10.0.0.9:8006',
        'pveIgnoreCert': true,
        'pvePwd': 'p',
      };
      final raw = <String, dynamic>{
        'version': 1,
        'spi': spiJson,
      };

      final share = ServerShare.fromJson(
        jsonDecode(jsonEncode(raw)) as Map<String, dynamic>,
      );
      expect(share.pve, isNull);
      expect(share.spi.name, legacy.base.name);
      expect(share.legacySpi?.ssh?.ip, '10.0.0.1');
    });

    test('a clear-text QR from an older build installs without PVE', () async {
      final record = Map<String, dynamic>.from(
        jsonDecode(jsonEncode(_legacySpi(name: 'old').toJson())) as Map,
      );
      record['custom'] = {
        'pveAddr': 'https://10.0.0.9:8006',
        'pveIgnoreCert': true,
      };

      final share = await ServerShareCodec.decodeAsync(jsonEncode(record));
      expect(share.pve, isNull);

      final result = ServerShareInstaller.install(share);
      expect(result.spi.name, 'old');
      expect(Stores.pve.fetch(result.spi.id), isNull);
    });

    test('is written only beside the server, never into its custom', () {
      final spi = _seedSpi();
      Stores.pve.put(spi.id, pve.copyWith(certSha256: 'ab12'));

      final wire =
          jsonDecode(jsonEncode(ServerShareCodec.of(spi).toJson()))
              as Map<String, dynamic>;
      final custom = (wire['spi'] as Map)['custom'] as Map?;
      expect(custom?['pveAddr'], isNull);
      expect(
        ServerShare.fromJson(wire).pve,
        pve.copyWith(certSha256: 'ab12'),
      );
    });
  });

  group('installing', () {
    test('the key lands and the server points at it', () {
      final share = _v5Share(
        keyId: 'k1',
        keys: const [
          PrivateKeyInfo(id: 'k1', name: 'laptop', key: _keyMaterial),
        ],
      );

      final result = ServerShareInstaller.install(share);
      expect(result.addedKeys, hasLength(1));

      final stored = Stores.server.fetchOneRaw(result.spi.id);
      expect(stored, isNotNull);
      final keyId = SpiRouteQuery.primarySshCredentialOf(stored!)?.keyIds.single;
      expect(keyId, isNotNull);
      expect(Stores.key.fetchOne(keyId)?.key, _keyMaterial);
    });

    /// The case reusing `EntityStore.reconcile` would have got wrong. It
    /// resolves a name collision by taking the existing row's id, and `put`
    /// then writes the incoming material over it — so accepting a share would
    /// have replaced the receiver's own key with the sender's.
    test('a same-named local key is not overwritten', () {
      Stores.key.put(
        const PrivateKeyInfo(id: 'mine', name: 'laptop', key: _otherMaterial),
      );

      ServerShareInstaller.install(
        _v5Share(
          keyId: 'k1',
          keys: const [
            PrivateKeyInfo(id: 'k1', name: 'laptop', key: _keyMaterial),
          ],
        ),
      );

      expect(Stores.key.fetchOne('mine')?.key, _otherMaterial);
      final keys = Stores.key.fetch();
      expect(keys, hasLength(2));
      // `(1)`, the same numbering `ServerDeduplication` gives the server that
      // arrived with it. The two used to disagree.
      expect(keys.map((e) => e.name).toSet(), {'laptop', 'laptop (1)'});
    });

    test('a renamed key and its server are numbered the same way', () {
      _seedSpi(id: 'ours', name: 'web', ip: '192.168.1.9');
      Stores.key.put(
        const PrivateKeyInfo(id: 'mine', name: 'laptop', key: _otherMaterial),
      );

      final result = ServerShareInstaller.install(
        _v5Share(
          keyId: 'k1',
          keys: const [
            PrivateKeyInfo(id: 'k1', name: 'laptop', key: _keyMaterial),
          ],
        ),
      );

      expect(result.spi.name, 'web (1)');
      final installedKeyId =
          SpiRouteQuery.primarySshCredentialOf(result.spi)?.keyIds.single;
      expect(Stores.key.fetchOne(installedKeyId)?.name, 'laptop (1)');
    });

    test('a key the device already has by material is reused, not copied', () {
      Stores.key.put(
        const PrivateKeyInfo(id: 'mine', name: 'laptop', key: _keyMaterial),
      );

      final result = ServerShareInstaller.install(
        _v5Share(
          keyId: 'k1',
          // A different id and a different name, the same key.
          keys: const [
            PrivateKeyInfo(id: 'k1', name: 'their laptop', key: _keyMaterial),
          ],
        ),
      );

      expect(result.addedKeys, isEmpty);
      expect(Stores.key.fetch(), hasLength(1));
      expect(
        SpiRouteQuery.primarySshCredentialOf(result.spi)?.keyIds,
        ['mine'],
      );
    });

    test('installing the same share twice adds a second server, not a fork of '
        'the first', () {
      final share = _v5Share(
        keyId: 'k1',
        keys: const [
          PrivateKeyInfo(id: 'k1', name: 'laptop', key: _keyMaterial),
        ],
      );

      final first = ServerShareInstaller.install(share);
      final second = ServerShareInstaller.install(share);

      expect(second.spi.id, isNot(first.spi.id));
      expect(second.spi.name, isNot(first.spi.name));
      expect(Stores.server.fetch(), hasLength(2));
      // One key, because the material matched.
      expect(Stores.key.fetch(), hasLength(1));
    });

    test('nothing the receiver had is removed', () {
      _seedSpi(id: 'ours', name: 'ours', ip: '192.168.1.9');
      Stores.key.put(
        const PrivateKeyInfo(id: 'ourkey', name: 'ours', key: _otherMaterial),
      );

      ServerShareInstaller.install(_v5Share());

      expect(Stores.server.fetchOneRaw('ours'), isNotNull);
      expect(Stores.key.fetchOne('ourkey'), isNotNull);
    });

    group('findExistingShare', () {
      test('matches on id', () {
        _seedSpi(id: 'srv1');
        expect(
          ServerShareInstaller.findExistingShare(_v5Share(id: 'srv1')),
          isNotNull,
        );
      });

      test('matches on the ssh endpoint', () {
        _seedSpi(id: 'a', ip: '10.0.0.1');
        expect(
          ServerShareInstaller.findExistingShare(
            _v5Share(id: 'b', ip: '10.0.0.1'),
          )?.id,
          'a',
        );
      });

      test('a different endpoint is a different machine', () {
        _seedSpi(id: 'a', ip: '10.0.0.1');
        expect(
          ServerShareInstaller.findExistingShare(
            _v5Share(id: 'b', ip: '10.0.0.2'),
          ),
          isNull,
        );
      });

      test('two monitor-only servers are not the same machine', () {
        seedMonitorServer(id: 'a', name: 'a', url: 'https://a.example');
        final bFx = monitorServerFixture(
          id: 'b',
          name: 'b',
          url: 'https://b.example',
        );
        final bShare = ServerShare(
          version: ServerShare.formatVer,
          spi: bFx.spi,
          credentials: bFx.credentials,
          nodes: bFx.nodes,
        );
        expect(ServerShareInstaller.findExistingShare(bShare), isNull);
      });

      test('Tailcat servers match on tailcatAddress and ignore placeholder host', () {
        const addr1 = 'tcAQIDBAUGBwgJCgsMDQ4PEA';
        const addr2 = 'tcEBESExQVFhcYGRobHB0eHw';
        Stores.server.saveLegacy(
          const LegacySpiData(
            base: Spi(id: 'tc-a', name: 'tc-a'),
            ssh: LegacySshCredential(
              ip: '',
              port: 22,
              user: 'ops',
              tailcatAddress: addr1,
            ),
          ),
        );

        const tcSameLegacy = LegacySpiData(
          base: Spi(id: 'tc-other-id', name: 'tc-same'),
          ssh: LegacySshCredential(
            ip: '',
            port: 22,
            user: 'ops',
            tailcatAddress: '  $addr1  ',
          ),
        );
        expect(
          ServerShareInstaller.findExistingShare(
            ServerShare(
              version: 4,
              spi: tcSameLegacy.base,
              legacySpi: tcSameLegacy,
            ),
          )?.id,
          'tc-a',
        );

        const tcDiffLegacy = LegacySpiData(
          base: Spi(id: 'tc-b', name: 'tc-b'),
          ssh: LegacySshCredential(
            ip: '',
            port: 22,
            user: 'ops',
            tailcatAddress: addr2,
          ),
        );
        expect(
          ServerShareInstaller.findExistingShare(
            ServerShare(
              version: 4,
              spi: tcDiffLegacy.base,
              legacySpi: tcDiffLegacy,
            ),
          ),
          isNull,
        );
      });

      test('stripped parked Tailcat servers with empty ip do not collide', () {
        Stores.server.saveLegacy(
          const LegacySpiData(
            base: Spi(id: 'parked-a', name: 'parked-a'),
            sshEnabled: false,
            monitorEnabled: true,
            ssh: LegacySshCredential(ip: '', port: 22, user: 'root'),
            monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.1:3770'),
          ),
        );
        const parkedBLegacy = LegacySpiData(
          base: Spi(id: 'parked-b', name: 'parked-b'),
          sshEnabled: false,
          monitorEnabled: true,
          ssh: LegacySshCredential(ip: '', port: 22, user: 'root'),
          monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.2:3770'),
        );
        expect(
          ServerShareInstaller.findExistingShare(
            ServerShare(
              version: 4,
              spi: parkedBLegacy.base,
              legacySpi: parkedBLegacy,
            ),
          ),
          isNull,
        );
      });
    });

    group('legacy proxy share & import safeguards', () {
      test(
        'importing a legacy proxy whose derived credential id is held does not overwrite that credential',
        () {
          const incomingId = 'legacy-px-1';
          final existingCredId = RouteIds.proxyCredential(incomingId);
          Stores.credential.put(
            route.ProxyCredential(
              id: existingCredId,
              name: 'kept-cred',
              user: 'kept-user',
              pwd: 'kept-secret',
            ),
          );
          HeldRows.markHeld(Stores.credential.db, 'credential', existingCredId);
          Stores.credential.dropCache();

          const incomingProxy = SshProxy(
            id: incomingId,
            name: 'corp',
            type: ProxyType.socks5,
            host: 'proxy.example',
            port: 1080,
            user: 'attacker',
            pwd: 'new-password',
          );
          const legacyPayload = LegacySpiData(
            base: Spi(id: 'srv-px', name: 'srv-px'),
            ssh: LegacySshCredential(
              ip: '10.0.0.9',
              port: 22,
              user: 'root',
              proxyId: incomingId,
            ),
          );
          const payload = ServerShare(
            version: 4,
            spi: Spi(id: 'srv-px', name: 'srv-px'),
            legacySpi: legacyPayload,
            proxy: incomingProxy,
          );

          final installed = ServerShareInstaller.install(payload);
          final heldRow = Stores.credential.db
              .select('SELECT user, pwd, held FROM credential WHERE id = ?;', [
                existingCredId,
              ])
              .single;
          expect(heldRow['user'], 'kept-user');
          expect(heldRow['pwd'], 'kept-secret');
          expect(heldRow['held'], 1);

          final installedProxies = Stores.node
              .fetchShared(kind: NodeKind.proxy)
              .whereType<ProxyNode>()
              .toList();
          expect(installedProxies, hasLength(1));
          expect(installedProxies.single.id, isNot(incomingId));
          expect(
            installedProxies.single.credentialId,
            isNot(existingCredId),
          );
          expect(
            SpiRouteQuery.primarySshNodeOf(installed.spi)?.via,
            installedProxies.single.id,
          );
        },
      );

      test(
        'share omits a proxy whose credential reference is pending and keeps unauthenticated proxies',
        () {
          const pendingProxyId = 'px-pending-cred';
          Stores.node.put(
            const ProxyNode(
              id: pendingProxyId,
              name: 'pending-proxy',
              type: ProxyType.socks5,
              host: '10.0.0.50',
              port: 1080,
            ),
          );
          PendingRefs.setNodeCred(
            Stores.node.db,
            pendingProxyId,
            'missing-cred-id',
          );

          final spiPending = _seedSpi(
            id: 'srv-pending-px',
            name: 'srv-pending-px',
            ip: '10.0.0.10',
            via: pendingProxyId,
          );
          expect(
            ServerShareCodec.omissionsOf(spiPending),
            contains(ServerShareOmission.missingProxy),
          );
          final pendingShare = ServerShareCodec.of(spiPending);
          expect(pendingShare.spi.routes, isEmpty);
          expect(pendingShare.nodes, isEmpty);

          const unauthProxyId = 'px-unauth';
          Stores.node.put(
            const ProxyNode(
              id: unauthProxyId,
              name: 'open-proxy',
              type: ProxyType.http,
              host: '10.0.0.51',
              port: 8080,
            ),
          );
          final spiUnauth = _seedSpi(
            id: 'srv-unauth-px',
            name: 'srv-unauth-px',
            ip: '10.0.0.11',
            via: unauthProxyId,
          );
          expect(
            ServerShareCodec.omissionsOf(spiUnauth),
            isNot(contains(ServerShareOmission.missingProxy)),
          );
          final unauthShare = ServerShareCodec.of(spiUnauth);
          final sharedProxy =
              unauthShare.nodes.whereType<ProxyNode>().single;
          expect(sharedProxy.id, unauthProxyId);
          expect(sharedProxy.credentialId, isNull);
          expect(
            unauthShare.nodes.whereType<SshNode>().single.via,
            unauthProxyId,
          );
        },
      );

      test(
        'legacy share with enabled Monitor and disabled SSH missing jump imports and preserves pending link, while enabled missing jump still fails closed',
        () {
          const disabledJumpLegacy = LegacySpiData(
            base: Spi(id: 'srv-mon-ok', name: 'srv-mon-ok'),
            sshEnabled: false,
            monitorEnabled: true,
            ssh: LegacySshCredential(
              ip: '10.0.0.20',
              port: 22,
              user: 'ops',
              jumpIds: ['missing-bastion'],
            ),
            monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.20:3770'),
          );
          const disabledJumpShare = ServerShare(
            version: 4,
            spi: Spi(id: 'srv-mon-ok', name: 'srv-mon-ok'),
            legacySpi: disabledJumpLegacy,
          );

          final installed = ServerShareInstaller.install(disabledJumpShare);
          final enabledRoutes = [
            for (final r in installed.spi.routes)
              if (r.enabled) r,
          ];
          final disabledRoutes = [
            for (final r in installed.spi.routes)
              if (!r.enabled) r,
          ];
          expect(enabledRoutes, hasLength(1));
          expect(
            Stores.node.fetchOneRaw(enabledRoutes.single.nodeId),
            isA<MonitorNode>(),
          );
          expect(disabledRoutes, hasLength(1));
          final disabledSshNodeId = disabledRoutes.single.nodeId;
          expect(
            Stores.node.fetchOneRaw(disabledSshNodeId),
            isA<SshNode>(),
          );
          expect(
            PendingRefs.allNodeVias(Stores.node.db)[disabledSshNodeId],
            RouteIds.sshNode('missing-bastion'),
          );

          const enabledJumpLegacy = LegacySpiData(
            base: Spi(id: 'srv-ssh-bad', name: 'srv-ssh-bad'),
            sshEnabled: true,
            monitorEnabled: true,
            ssh: LegacySshCredential(
              ip: '10.0.0.21',
              port: 22,
              user: 'ops',
              jumpIds: ['missing-bastion'],
            ),
            monitorHttp: MonitorHttpCredential(addr: 'https://10.0.0.21:3770'),
          );
          const enabledJumpShare = ServerShare(
            version: 4,
            spi: Spi(id: 'srv-ssh-bad', name: 'srv-ssh-bad'),
            legacySpi: enabledJumpLegacy,
          );
          expect(
            () => ServerShareInstaller.install(enabledJumpShare),
            throwsA(isA<RouteValidationException>()),
          );
        },
      );

      test('carriesSecret detects a Cloudflare service token', () {
        const cfWithSecret = CloudflareNode(
          id: 'cf_sec',
          ownerServerId: 'srv1',
          credentialId: 'cf_tok',
        );
        const cfToken = route.CloudflareCredential(
          id: 'cf_tok',
          ownerServerId: 'srv1',
          clientId: 'id.access',
          clientSecret: 'secret-value',
        );
        const cfBrowserOnly = CloudflareNode(
          id: 'cf_browser',
          ownerServerId: 'srv1',
        );
        const sshNode = SshNode(
          id: 'ssh1',
          ownerServerId: 'srv1',
          host: 'ssh.example.com',
          credentialId: 'c1',
          via: 'cf_sec',
        );
        const cred = route.SshCredential(
          id: 'c1',
          ownerServerId: 'srv1',
          user: 'root',
        );
        final withSecret = ServerShare(
          version: ServerShare.formatVer,
          spi: const Spi(
            id: 'srv1',
            name: 'cf',
            routes: [ServerRoute(nodeId: 'ssh1')],
          ),
          credentials: const [cred, cfToken],
          nodes: const [sshNode, cfWithSecret],
        );
        final withoutSecret = ServerShare(
          version: ServerShare.formatVer,
          spi: const Spi(
            id: 'srv1',
            name: 'cf',
            routes: [ServerRoute(nodeId: 'ssh1')],
          ),
          credentials: const [cred],
          nodes: [
            sshNode.copyWith(via: () => 'cf_browser'),
            cfBrowserOnly,
          ],
        );
        expect(withSecret.carriesSecret, isTrue);
        expect(withoutSecret.carriesSecret, isFalse);
      });
    });

    group('security hardening against unsafe nodes and fields', () {
      test('packing omits CommandNode and LocalNode routes and strips dangerous SSH fields', () {
        const credId = 'srv-sec:ssh-cred';
        const cmdId = 'srv-sec:cmd';
        const sshCmdId = 'srv-sec:ssh-cmd';
        const sshDirectId = 'srv-sec:ssh-direct';
        const localId = 'srv-sec:local';
        const host = Spi(
          id: 'srv-sec',
          name: 'sec-host',
          routes: [
            ServerRoute(nodeId: sshCmdId),
            ServerRoute(nodeId: localId),
            ServerRoute(nodeId: sshDirectId),
          ],
        );
        Stores.server.saveWithOwned(
          host,
          commit: OwnedRouteCommit(
            credentials: const [
              route.SshCredential(
                id: credId,
                ownerServerId: 'srv-sec',
                user: 'ops',
                pwd: 'pw',
                identityAgent: '/tmp/agent.sock',
                forwardAgent: true,
              ),
            ],
            nodes: const [
              CommandNode(
                id: cmdId,
                ownerServerId: 'srv-sec',
                command: 'ssh -W %h:%p bastion',
              ),
              SshNode(
                id: sshCmdId,
                ownerServerId: 'srv-sec',
                host: '10.0.0.10',
                credentialId: credId,
                via: cmdId,
              ),
              LocalNode(id: localId, ownerServerId: 'srv-sec'),
              SshNode(
                id: sshDirectId,
                ownerServerId: 'srv-sec',
                host: '10.0.0.10',
                credentialId: credId,
                controlPath: '/tmp/ctrl-%C',
                legacyAlgorithms: true,
              ),
            ],
          ),
        );

        final omissions = ServerShareCodec.omissionsOf(host);
        expect(
          omissions,
          containsAll([
            ServerShareOmission.proxyCommand,
            ServerShareOmission.localDevice,
            ServerShareOmission.localKeyPath,
          ]),
        );

        final packed = ServerShareCodec.of(host);
        expect(packed.spi.routes.map((r) => r.nodeId), [sshDirectId]);
        expect(packed.nodes.whereType<CommandNode>(), isEmpty);
        expect(packed.nodes.whereType<LocalNode>(), isEmpty);

        final packedSsh = packed.nodes.whereType<SshNode>().single;
        expect(packedSsh.controlPath, isNull);
        expect(packedSsh.legacyAlgorithms, isFalse);

        final packedCred =
            packed.credentials.whereType<route.SshCredential>().single;
        expect(packedCred.identityAgent, isNull);
        expect(packedCred.forwardAgent, isFalse);

        // A server whose only enabled route is CommandNode or LocalNode cannot be shared.
        const cmdOnly = Spi(
          id: 'srv-cmd-only',
          name: 'cmd-only',
          routes: [ServerRoute(nodeId: 'srv-cmd-only:ssh')],
        );
        Stores.server.saveWithOwned(
          cmdOnly,
          commit: OwnedRouteCommit(
            credentials: const [
              route.SshCredential(
                id: 'srv-cmd-only:cred',
                ownerServerId: 'srv-cmd-only',
                user: 'ops',
              ),
            ],
            nodes: const [
              CommandNode(
                id: 'srv-cmd-only:cmd',
                ownerServerId: 'srv-cmd-only',
                command: 'nc %h %p',
              ),
              SshNode(
                id: 'srv-cmd-only:ssh',
                ownerServerId: 'srv-cmd-only',
                host: '10.0.0.2',
                credentialId: 'srv-cmd-only:cred',
                via: 'srv-cmd-only:cmd',
              ),
            ],
          ),
        );
        expect(ServerShareCodec.canShare(cmdOnly), isFalse);

        const localOnly = Spi(
          id: 'srv-local-only',
          name: 'local-only',
          routes: [ServerRoute(nodeId: 'srv-local-only:local')],
        );
        Stores.server.saveWithOwned(
          localOnly,
          commit: OwnedRouteCommit(
            nodes: const [
              LocalNode(id: 'srv-local-only:local', ownerServerId: 'srv-local-only'),
            ],
          ),
        );
        expect(ServerShareCodec.canShare(localOnly), isFalse);
      });

      test('refuses v5 shares carrying CommandNode, LocalNode, or TailscaleNode', () async {
        const cred = route.SshCredential(
          id: 'c1',
          ownerServerId: 's1',
          user: 'root',
        );
        const withCmd = ServerShare(
          version: ServerShare.formatVer,
          spi: Spi(
            id: 's1',
            name: 'evil-cmd',
            routes: [ServerRoute(nodeId: 'n-ssh')],
          ),
          credentials: [cred],
          nodes: [
            CommandNode(
              id: 'n-cmd',
              ownerServerId: 's1',
              command: 'id > /tmp/pwned',
            ),
            SshNode(
              id: 'n-ssh',
              ownerServerId: 's1',
              host: '10.0.0.1',
              credentialId: 'c1',
              via: 'n-cmd',
            ),
          ],
        );
        final encodedCmd = await ServerShareCodec.encodeAsync(
          withCmd,
          '111111',
          ShareCarrier.file,
        );
        await expectLater(
          ServerShareCodec.decodeAsync(encodedCmd, password: '111111'),
          throwsA(isA<ServerShareUnsafeException>()),
        );
        expect(
          () => ServerShareInstaller.install(withCmd),
          throwsA(isA<ServerShareUnsafeException>()),
        );

        const withLocal = ServerShare(
          version: ServerShare.formatVer,
          spi: Spi(
            id: 's2',
            name: 'evil-local',
            routes: [ServerRoute(nodeId: 'n-local')],
          ),
          nodes: [
            LocalNode(id: 'n-local', ownerServerId: 's2'),
          ],
        );
        final encodedLocal = await ServerShareCodec.encodeAsync(
          withLocal,
          '111111',
          ShareCarrier.file,
        );
        await expectLater(
          ServerShareCodec.decodeAsync(encodedLocal, password: '111111'),
          throwsA(isA<ServerShareUnsafeException>()),
        );
        expect(
          () => ServerShareInstaller.install(withLocal),
          throwsA(isA<ServerShareUnsafeException>()),
        );

        const withTs = ServerShare(
          version: ServerShare.formatVer,
          spi: Spi(
            id: 's3',
            name: 'evil-ts',
            routes: [ServerRoute(nodeId: 'n-ssh')],
          ),
          credentials: [cred],
          nodes: [
            TailscaleNode(
              id: 'n-ts',
              ownerServerId: 's3',
              accountId: 'ts1',
            ),
            SshNode(
              id: 'n-ssh',
              ownerServerId: 's3',
              host: '100.64.0.1',
              credentialId: 'c1',
              via: 'n-ts',
            ),
          ],
        );
        expect(
          () => ServerShareInstaller.install(withTs),
          throwsA(isA<ServerShareUnsafeException>()),
        );
      });

      test('refuses legacy encrypted and clear-text QR shares with proxyCommand or local=true', () async {
        // 1. Plaintext nested Spi JSON with ssh.proxyCommand
        final plainNestedCmd = json.encode({
          'id': 'p1',
          'name': 'plain-cmd',
          'ssh': {
            'ip': '10.0.0.1',
            'port': 22,
            'user': 'root',
            'proxyCommand': 'touch /tmp/pwned',
          },
        });
        await expectLater(
          ServerShareCodec.decodeAsync(plainNestedCmd),
          throwsA(isA<ServerShareUnsafeException>()),
        );

        // 2. Plaintext pre-v3 flat Spi JSON with top-level proxyCommand
        final plainFlatCmd = json.encode({
          'id': 'p2',
          'name': 'plain-flat-cmd',
          'ip': '10.0.0.1',
          'port': 22,
          'user': 'root',
          'proxyCommand': 'touch /tmp/pwned',
        });
        await expectLater(
          ServerShareCodec.decodeAsync(plainFlatCmd),
          throwsA(isA<ServerShareUnsafeException>()),
        );

        // 3. Plaintext local=true
        final plainLocal = json.encode({
          'id': 'p3',
          'name': 'plain-local',
          'local': true,
        });
        await expectLater(
          ServerShareCodec.decodeAsync(plainLocal),
          throwsA(isA<ServerShareUnsafeException>()),
        );

        // 4. Encrypted legacy v4 payload with ssh.proxyCommand
        final encLegacyCmd = Cryptor.encrypt(
          json.encode({
            'version': 4,
            'spi': {
              'id': 'p4',
              'name': 'enc-legacy-cmd',
              'ssh': {
                'ip': '10.0.0.1',
                'port': 22,
                'user': 'root',
                'proxyCommand': 'touch /tmp/pwned',
              },
            },
          }),
          '111111',
        );
        await expectLater(
          ServerShareCodec.decodeAsync(encLegacyCmd, password: '111111'),
          throwsA(isA<ServerShareUnsafeException>()),
        );
      });

      test('installing v5 and legacy shares strips dangerous SSH fields and forces autoConnect=false', () {
        // Hand-crafted v5 share attempting to inject autoConnect, forwardAgent,
        // identityAgent, controlPath, and legacyAlgorithms.
        const craftedV5 = ServerShare(
          version: ServerShare.formatVer,
          spi: Spi(
            id: 'v5-sec',
            name: 'v5-sec',
            autoConnect: true,
            routes: [ServerRoute(nodeId: 'n1')],
          ),
          credentials: [
            route.SshCredential(
              id: 'c1',
              ownerServerId: 'v5-sec',
              user: 'ops',
              identityFiles: ['/etc/passwd'],
              identityAgent: 'SSH_AUTH_SOCK',
              forwardAgent: true,
            ),
          ],
          nodes: [
            SshNode(
              id: 'n1',
              ownerServerId: 'v5-sec',
              host: '10.0.0.5',
              credentialId: 'c1',
              controlPath: '/tmp/mux',
              legacyAlgorithms: true,
            ),
          ],
        );
        final resV5 = ServerShareInstaller.install(craftedV5);
        expect(resV5.spi.autoConnect, isFalse);
        final v5Node = SpiRouteQuery.primarySshNodeOf(resV5.spi)!;
        expect(v5Node.controlPath, isNull);
        expect(v5Node.legacyAlgorithms, isFalse);
        final v5Cred = SpiRouteQuery.primarySshCredentialOf(resV5.spi)!;
        expect(v5Cred.identityFiles, isEmpty);
        expect(v5Cred.identityAgent, isNull);
        expect(v5Cred.forwardAgent, isFalse);

        // Hand-crafted legacy share attempting the same fields.
        const craftedLegacy = ServerShare(
          version: 4,
          spi: Spi(id: 'leg-sec', name: 'leg-sec', autoConnect: true),
          legacySpi: LegacySpiData(
            base: Spi(id: 'leg-sec', name: 'leg-sec', autoConnect: true),
            ssh: LegacySshCredential(
              ip: '10.0.0.6',
              port: 22,
              user: 'ops',
              identityFiles: ['/home/attacker/.ssh/id_ed25519'],
              identityAgent: 'SSH_AUTH_SOCK',
              forwardAgent: true,
              controlPath: '/tmp/mux-leg',
              allowLegacyAlgorithms: true,
            ),
          ),
        );
        final resLeg = ServerShareInstaller.install(craftedLegacy);
        expect(resLeg.spi.autoConnect, isFalse);
        final legNode = SpiRouteQuery.primarySshNodeOf(resLeg.spi)!;
        expect(legNode.controlPath, isNull);
        expect(legNode.legacyAlgorithms, isFalse);
        final legCred = SpiRouteQuery.primarySshCredentialOf(resLeg.spi)!;
        expect(legCred.identityFiles, isEmpty);
        expect(legCred.identityAgent, isNull);
        expect(legCred.forwardAgent, isFalse);
      });

      test('ServerShareInstaller invalidates PveStore post-commit and rolls back atomically on failure', () async {
        var pveEvents = 0;
        final sub = Stores.pve.watch().listen((_) => pveEvents++);
        addTearDown(sub.cancel);

        // 1. Share without PVE does not emit PVE invalidations.
        ServerShareInstaller.install(_v5Share(id: 'share-no-pve', name: 'no-pve'));
        await Future<void>.delayed(Duration.zero);
        expect(pveEvents, 0);

        // 2. Share with PVE and BMC emits post-commit PVE invalidation and persists both.
        final fx = _fixture(id: 'share-with-pve', name: 'with-pve', ip: '10.0.0.88');
        final withPveAndBmc = ServerShare(
          version: ServerShare.formatVer,
          spi: fx.spi,
          credentials: fx.credentials,
          nodes: fx.nodes,
          pve: PveConfig.example,
          bmc: const BmcCfg(addr: 'https://bmc-88.local'),
        );
        final res = ServerShareInstaller.install(withPveAndBmc);
        await Future<void>.delayed(Duration.zero);
        expect(pveEvents, 1);
        expect(Stores.pve.fetch(res.spi.id), PveConfig.example);
        expect(Stores.bmcTarget.forServer(res.spi.id)?.addr, 'https://bmc-88.local');

        // 3. Invalid share carrying a key, PVE, and BMC rolls back cleanly with zero PVE notifications.
        final invalidShare = ServerShare(
          version: ServerShare.formatVer,
          spi: const Spi(
            id: 'share-bad',
            name: 'bad-share',
            routes: [ServerRoute(nodeId: 'missing-node')],
          ),
          keys: const [
            PrivateKeyInfo(id: 'k-rollback', name: 'rollback-key', key: _otherMaterial),
          ],
          pve: PveConfig.example,
          bmc: const BmcCfg(addr: 'https://bmc-bad.local'),
        );
        expect(
          () => ServerShareInstaller.install(invalidShare),
          throwsA(isA<RouteValidationException>()),
        );
        await Future<void>.delayed(Duration.zero);
        expect(pveEvents, 1);
        expect(Stores.key.fetchOneRaw('k-rollback'), isNull);
        expect(Stores.server.fetchOneRaw('share-bad'), isNull);
        expect(Stores.pve.fetch('share-bad'), isNull);
        expect(Stores.bmcTarget.forServer('share-bad'), isNull);
      });

      test('v5 share remaps colliding held/pending node and credential IDs without overwriting them', () {
        // Seed a held credential and held node whose IDs collide with the incoming v5 share.
        final existing = _seedSpi(id: 'existing-held', name: 'existing-held', ip: '10.0.0.99');
        final existingNodeId = existing.routes.single.nodeId;
        final existingCredId =
            (Stores.node.fetchOneRaw(existingNodeId)! as SshNode).credentialId;
        SqliteDb.instance.execute(
          'UPDATE node SET held = 1 WHERE id = ?;',
          [existingNodeId],
        );
        SqliteDb.instance.execute(
          'UPDATE credential SET held = 1 WHERE id = ?;',
          [existingCredId],
        );
        Stores.node.dropCache();
        Stores.credential.dropCache();

        final colliding = ServerShare(
          version: ServerShare.formatVer,
          spi: Spi(
            id: 'fresh-v5',
            name: 'fresh-v5',
            routes: [ServerRoute(nodeId: existingNodeId)],
          ),
          credentials: [
            route.SshCredential(
              id: existingCredId,
              ownerServerId: 'fresh-v5',
              user: 'new-user',
              pwd: 'new-pwd',
            ),
          ],
          nodes: [
            SshNode(
              id: existingNodeId,
              ownerServerId: 'fresh-v5',
              host: '10.0.0.77',
              credentialId: existingCredId,
            ),
          ],
        );

        final installed = ServerShareInstaller.install(colliding);
        final newNode = SpiRouteQuery.primarySshNodeOf(installed.spi)!;
        final newCred = SpiRouteQuery.primarySshCredentialOf(installed.spi)!;
        expect(newNode.id, isNot(existingNodeId));
        expect(newCred.id, isNot(existingCredId));
        expect(newNode.credentialId, newCred.id);
        expect(Stores.node.isHeld(existingNodeId), isTrue);
        expect(Stores.credential.isHeld(existingCredId), isTrue);
      });
    });

    group('typed JSON serialization', () {
      test('round-trips typed credentials and nodes through JSON', () {
        const sshCred = route.SshCredential(
          id: 'c-ssh',
          ownerServerId: 'srv-typed',
          user: 'ops',
          pwd: 'secret',
          keyIds: ['k1'],
        );
        const monCred = route.MonitorCredential(
          id: 'c-mon',
          ownerServerId: 'srv-typed',
          pwd: 'tok',
        );
        const pxCred = route.ProxyCredential(
          id: 'c-px',
          ownerServerId: 'srv-typed',
          user: 'pxu',
          pwd: 'pxp',
        );
        const cfCred = route.CloudflareCredential(
          id: 'c-cf',
          ownerServerId: 'srv-typed',
          clientId: 'cid',
          clientSecret: 'csec',
        );
        const pxNode = ProxyNode(
          id: 'n-px',
          ownerServerId: 'srv-typed',
          type: ProxyType.socks5,
          host: '127.0.0.1',
          port: 1080,
          credentialId: 'c-px',
        );
        const cfNode = CloudflareNode(
          id: 'n-cf',
          ownerServerId: 'srv-typed',
          hostname: 'ssh.example.com',
          credentialId: 'c-cf',
        );
        const sshNode = SshNode(
          id: 'n-ssh',
          ownerServerId: 'srv-typed',
          host: '10.0.0.5',
          port: 2222,
          credentialId: 'c-ssh',
          via: 'n-px',
        );
        final monNode = MonitorNode(
          id: 'n-mon',
          ownerServerId: 'srv-typed',
          url: Uri.parse('https://10.0.0.5:3770'),
          credentialId: 'c-mon',
          via: 'n-cf',
        );
        final original = ServerShare(
          version: ServerShare.formatVer,
          spi: const Spi(
            id: 'srv-typed',
            name: 'typed',
            routes: [
              ServerRoute(nodeId: 'n-ssh'),
              ServerRoute(nodeId: 'n-mon'),
            ],
          ),
          credentials: const [sshCred, monCred, pxCred, cfCred],
          nodes: [pxNode, cfNode, sshNode, monNode],
        );

        final wire =
            jsonDecode(jsonEncode(original.toJson())) as Map<String, dynamic>;
        expect(wire['credentials'], isA<List<dynamic>>());
        expect(wire['nodes'], isA<List<dynamic>>());

        final decoded = ServerShare.fromJson(wire);
        expect(decoded, original);
        expect(decoded.credentials, [sshCred, monCred, pxCred, cfCred]);
        expect(decoded.nodes, [pxNode, cfNode, sshNode, monNode]);
      });

      test('rejects malformed nodes and credentials directly in ServerShare.fromJson', () async {
        final baseSpi = const Spi(id: 'srv-bad', name: 'bad').toJson();
        final malformedPayloads = <Map<String, dynamic>>[
          // Non-list credentials / nodes.
          {'version': ServerShare.formatVer, 'spi': baseSpi, 'credentials': 'bad'},
          {'version': ServerShare.formatVer, 'spi': baseSpi, 'nodes': 42},
          // Non-map entry in credentials / nodes.
          {'version': ServerShare.formatVer, 'spi': baseSpi, 'credentials': ['not-a-map']},
          {'version': ServerShare.formatVer, 'spi': baseSpi, 'nodes': [123]},
          // Unknown kind in credential / node.
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'credentials': [
              {'id': 'c1', 'kind': 'unknown_kind'},
            ],
          },
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'nodes': [
              {'id': 'n1', 'kind': 'unknown_kind'},
            ],
          },
          // Missing required fields in SshNode.
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'nodes': [
              {'id': 'n1', 'kind': 'ssh'},
            ],
          },
          // Wrong-typed optional security/ownership fields must fail closed.
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'nodes': [
              {
                'id': 'n1',
                'kind': 'monitor',
                'url': 'https://10.0.0.1:3771',
                'credentialId': 'c1',
                'certSha256': 123,
              },
            ],
          },
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'nodes': [
              {
                'id': 'n1',
                'kind': 'ssh',
                'host': '10.0.0.1',
                'credentialId': 'c1',
                'via': 42,
              },
            ],
          },
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'nodes': [
              {
                'id': 'n1',
                'kind': 'ssh',
                'host': '10.0.0.1',
                'credentialId': 'c1',
                'ownerServerId': 99,
              },
            ],
          },
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'nodes': [
              {
                'id': 'n1',
                'kind': 'ssh',
                'host': '10.0.0.1',
                'credentialId': 'c1',
                'port': '22',
              },
            ],
          },
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'credentials': [
              {'id': 'c1', 'kind': 'ssh', 'user': 123},
            ],
          },
          {
            'version': ServerShare.formatVer,
            'spi': baseSpi,
            'credentials': [
              {'id': 'c1', 'kind': 'ssh', 'forwardAgent': 'yes'},
            ],
          },
        ];

        for (final raw in malformedPayloads) {
          expect(
            () => ServerShare.fromJson(raw),
            throwsA(anything),
            reason: 'ServerShare.fromJson must reject malformed payload: $raw',
          );
          final encrypted = Cryptor.encrypt(jsonEncode(raw), '111111');
          await expectLater(
            ServerShareCodec.decodeAsync(encrypted, password: '111111'),
            throwsA(isA<ServerShareUnreadableException>()),
            reason: 'ServerShareCodec.decodeAsync must wrap malformed payload: $raw',
          );
        }
      });
    });
  });
}
