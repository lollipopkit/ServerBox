import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/route/hop_pool.dart';
import 'package:server_box/core/route/node_dialers.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/ssh/agent.dart';
import 'package:server_box/core/ssh/config.dart';
import 'package:server_box/core/ssh/identities.dart';
import 'package:server_box/core/ssh_discovery/ssh_host_draft.dart';
import 'package:server_box/core/transport/dial_cancel.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/route/credential.dart' as route;
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

void main() {
  group('SSHConfig Tests', () {
    late Directory tempDir;
    late File configFile;

    setUp(() async {
      // Create temporary directory for test SSH config files
      tempDir = await Directory.systemTemp.createTemp('ssh_config_test');
      configFile = File('${tempDir.path}/config');
    });

    tearDown(() async {
      // Clean up temporary files
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('configExists returns false for non-existent file', () async {
      final (_, exists) = SSHConfig.configExists('/non/existent/path');
      expect(exists, false);
    });

    test('configExists returns true for existing file', () async {
      await configFile.writeAsString('Host example\n  HostName example.com\n');
      final (_, exists) = SSHConfig.configExists(configFile.path);
      expect(exists, true);
    });

    test('parseConfig handles empty file', () async {
      await configFile.writeAsString('');
      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, isEmpty);
    });

    test('parseConfig handles file with only comments', () async {
      await configFile.writeAsString('''
# This is a comment
# Another comment
''');
      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, isEmpty);
    });

    test('a Match block ends the host above it', () async {
      await configFile.writeAsString('''
Host web
  HostName 10.0.0.5
Match host internal exec "true"
  User admin
  ProxyJump bastion
Match all
  Port 2200
Host db
  HostName 10.0.0.6
''');
      final hosts = await SSHConfig.parseConfig(configFile.path);
      expect(hosts.map((h) => (h.spi.name, h.node.host, h.node.port)), [
        ('web', '10.0.0.5', 2200),
        ('db', '10.0.0.6', 2200),
      ]);
      expect(hosts.first.credential.user, isNot('admin'));
      expect(hosts.first.jumpServerIds, isEmpty);
    });

    test('a keyword and its value may have a = between them', () async {
      await configFile.writeAsString('''
Host=web
  HostName = 10.0.0.5
  Port=2222
  User =root
  SetEnv A=b
''');
      final host = (await SSHConfig.parseConfig(configFile.path)).single;
      expect((host.spi.name, host.node.host, host.node.port, host.credential.user), ('web', '10.0.0.5', 2222, 'root'));
    });

    test('parseConfig parses single host correctly', () async {
      await configFile.writeAsString('''
Host myserver
  HostName 192.168.1.100
  User admin
  Port 2222
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(1));

      final server = servers.first;
      expect(server.name, 'myserver');
      expect(server.host, '192.168.1.100');
      expect(server.user, 'admin');
      expect(server.port, 2222);
    });

    test('parseConfig handles missing HostName', () async {
      await configFile.writeAsString('''
Host myserver
  User admin
  Port 2222
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, isEmpty); // Should skip hosts without HostName
    });

    test('parseConfig uses defaults for missing optional fields', () async {
      await configFile.writeAsString('''
Host simple
  HostName example.com
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(1));

      final server = servers.first;
      expect(server.name, 'simple');
      expect(server.host, 'example.com');
      expect(server.user, 'root'); // default user
      expect(server.port, 22); // default port
    });

    test('parseConfig handles multiple hosts', () async {
      await configFile.writeAsString('''
Host server1
  HostName 192.168.1.100
  User alice
  Port 22

Host server2
  HostName 192.168.1.200
  User bob
  Port 2222

Host server3
  HostName example.com
  User charlie
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(3));

      expect(servers[0].name, 'server1');
      expect(servers[0].host, '192.168.1.100');
      expect(servers[0].user, 'alice');
      expect(servers[0].port, 22);

      expect(servers[1].name, 'server2');
      expect(servers[1].host, '192.168.1.200');
      expect(servers[1].user, 'bob');
      expect(servers[1].port, 2222);

      expect(servers[2].name, 'server3');
      expect(servers[2].host, 'example.com');
      expect(servers[2].user, 'charlie');
      expect(servers[2].port, 22);
    });

    test('parseConfig handles case insensitive keywords', () async {
      await configFile.writeAsString('''
host myserver
  hostname 192.168.1.100
  user admin
  port 2222
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(1));

      final server = servers.first;
      expect(server.name, 'myserver');
      expect(server.host, '192.168.1.100');
      expect(server.user, 'admin');
      expect(server.port, 2222);
    });

    test('parseConfig handles comments and empty lines', () async {
      await configFile.writeAsString('''
# Global settings
Host *
  ServerAliveInterval 60

# My development server
Host devserver
  HostName 192.168.1.50
  User developer  # development user
  Port 22

# Empty line below

Host prodserver
  HostName 10.0.0.100
  User production
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(2));

      expect(servers[0].name, 'devserver');
      expect(servers[0].host, '192.168.1.50');
      expect(servers[0].user, 'developer');

      expect(servers[1].name, 'prodserver');
      expect(servers[1].host, '10.0.0.100');
      expect(servers[1].user, 'production');
    });

    test('parseConfig handles wildcard hosts', () async {
      await configFile.writeAsString('''
Host *
  User defaultuser
  Port 2222

Host myserver
  HostName 192.168.1.100
  User admin
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(1)); // Only named hosts, not wildcards

      final server = servers.first;
      expect(server.name, 'myserver');
      expect(server.host, '192.168.1.100');
      expect(server.user, 'defaultuser');
      expect(server.port, 2222);
    });

    test('parseConfig handles IdentityFile', () async {
      await configFile.writeAsString('''
Host keyserver
  HostName 192.168.1.100
  User admin
  IdentityFile ~/.ssh/special_key
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(1));

      final server = servers.first;
      // A path, never a key-store id — asserting `keyId` here is what let the
      // bug ship: every reader looks that field up in `Stores.key`.
      expect(server.credential.identityFiles.firstOrNull, '~/.ssh/special_key');
      expect(server.credential.keyIds, isEmpty);
    });

    test('IdentityAgent is the first one that applies, SSH_AUTH_SOCK unless '
        'set; none offers none',
        () async {
      await configFile.writeAsString('''
Host op
  HostName 10.0.0.1
  IdentityAgent "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"

Host plain
  HostName 10.0.0.2
  IdentityAgent none

Host env
  HostName 10.0.0.3
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final agents = {for (final s in servers) s.name: s.credential.identityAgent};
      // None of them asks for it.
      expect(servers.where((s) => s.credential.forwardAgent), isEmpty);

      expect(agents, {
        'op': '~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock',
        'plain': null,
        'env': 'SSH_AUTH_SOCK',
      });
    });

    test('ControlPath is the first one that applies; none is none', () async {
      await configFile.writeAsString('''
Host jump
  HostName 10.0.0.1
  ControlPath ~/.ssh/cm-%C

Host off
  HostName 10.0.0.2
  ControlPath none

Host plain
  HostName 10.0.0.3

Host *
  ControlMaster auto
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final paths = {for (final s in servers) s.name: s.node.controlPath};

      expect(paths, {'jump': '~/.ssh/cm-%C', 'off': null, 'plain': null});
    });

    test('ForwardAgent yes, or the agent signed in with, forwards', () async {
      await configFile.writeAsString('''
Host fwd
  HostName 10.0.0.1
  ForwardAgent yes

Host no
  HostName 10.0.0.2
  ForwardAgent no

Host sock
  HostName 10.0.0.3
  ForwardAgent ~/.other/agent.sock

Host same
  HostName 10.0.0.4
  IdentityAgent ~/.1password/agent.sock
  ForwardAgent ~/.1password/agent.sock

Host env
  HostName 10.0.0.5
  ForwardAgent \$SSH_AUTH_SOCK

Host spelled
  HostName 10.0.0.6
  IdentityAgent ~/.1password/agent.sock
  ForwardAgent %d/.1password/agent.sock

Host *
  ForwardAgent yes
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final forwards = {for (final s in servers) s.name: s.credential.forwardAgent};

      expect(forwards, {
        'fwd': true,
        'no': false,
        // Another agent than the one it signs in with.
        'sock': false,
        // The same one, named.
        'same': true,
        'env': true,
        // The same socket, spelled another way.
        'spelled': true,
      });
    });

    test('a Windows path keeps its backslashes, as OpenSSH reads it', () async {
      // OpenSSH's `argv_split` escapes only a quote, a backslash, or a space
      // outside quotes. Every backslash used to be an escape, and this path
      // arrived as `C:Usersme.sshid_ed25519` — a key file that is not there.
      await configFile.writeAsString(r'''
Host win
  HostName 10.0.0.1
  IdentityFile C:\Users\me\.ssh\id_ed25519
Host quoted
  HostName 10.0.0.2
  IdentityFile "C:\Program Files\keys\a b"
Host escaped
  HostName 10.0.0.3
  IdentityFile ~/keys/with\ space\\and\"quote
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final paths = {for (final s in servers) s.name: s.credential.identityFiles.firstOrNull};

      expect(paths['win'], r'C:\Users\me\.ssh\id_ed25519');
      expect(paths['quoted'], r'C:\Program Files\keys\a b');
      expect(paths['escaped'], r'~/keys/with space\and"quote');
    });

    test('expands supported IdentityFile tokens', () {
      final localUser =
          Platform.environment['USER'] ??
          Platform.environment['USERNAME'] ??
          '';
      expect(
        SSHConfig.expandIdentityFile(
          r'keys/%h-%n-%p-%r-%u-%%',
          hostname: 'prod.example.com',
          originalHost: 'prod',
          port: 2200,
          remoteUser: 'deploy',
        ),
        'keys/prod.example.com-prod-2200-deploy-$localUser-%',
      );
    });

    test('preserves escaped spaces and repeated IdentityFile values', () async {
      await configFile.writeAsString(r'''
Host keyserver
  HostName 192.168.1.100
  IdentityFile ~/.ssh/key\ with\ spaces
  IdentityFile ~/.ssh/fallback
''');

      final server = (await SSHConfig.parseConfig(configFile.path)).single;
      expect(server.credential.identityFiles.firstOrNull, '~/.ssh/key with spaces');
      expect(server.credential.identityFiles, [
        '~/.ssh/key with spaces',
        '~/.ssh/fallback',
      ]);
    });

    test('parseConfig handles quoted values', () async {
      await configFile.writeAsString('''
Host "server with spaces"
  HostName "192.168.1.100"
  User "admin user"
  IdentityFile "~/.ssh/key with spaces"
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(1));

      final server = servers.first;
      expect(server.name, 'server with spaces');
      expect(server.host, '192.168.1.100');
      expect(server.user, 'admin user');
      expect(server.credential.identityFiles.firstOrNull, '~/.ssh/key with spaces');
      expect(server.credential.keyIds, isEmpty);
    });

    test('parseConfig handles invalid port values', () async {
      await configFile.writeAsString('''
Host badport
  HostName 192.168.1.100
  Port notanumber

Host goodserver
  HostName 192.168.1.200
  Port 2222

Host zero
  HostName 192.168.1.201
  Port 0

Host high
  HostName 192.168.1.202
  Port 65536
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(4));

      // First server should use default port due to invalid port
      expect(servers[0].name, 'badport');
      expect(servers[0].port, 22); // default port

      // Second server should use specified port
      expect(servers[1].name, 'goodserver');
      expect(servers[1].port, 2222);
      expect(servers[2].port, 22);
      expect(servers[3].port, 22);
    });

    test('parseConfig imports each concrete host pattern', () async {
      await configFile.writeAsString('''
Host server1 server2
  HostName 192.168.1.100

Host singleserver
  HostName 192.168.1.200
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers.map((e) => e.name), [
        'server1',
        'server2',
        'singleserver',
      ]);
    });

    test('parseConfig resolves ProxyJump aliases', () async {
      await configFile.writeAsString('''
Host bastion
  HostName bastion.example.com

Host jumpserver
  HostName 192.168.1.100
  User admin
  ProxyJump bastion
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(2));

      final server = servers.firstWhere((e) => e.name == 'jumpserver');
      final bastion = servers.firstWhere((e) => e.name == 'bastion');
      expect(server.name, 'jumpserver');
      expect(server.host, '192.168.1.100');
      expect(server.user, 'admin');
      expect(server.jumpServerIds, [bastion.id]);
    });

    test('preserves ProxyJump lists and user/port overrides', () async {
      await configFile.writeAsString('''
Host first
  HostName first.example.com
  User old
  Port 22

Host second
  HostName second.example.com

Host target
  HostName target.example.com
  ProxyJump jumpuser@first:2200,second
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final target = servers.firstWhere((e) => e.name == 'target');
      final second = servers.firstWhere((e) => e.name == 'second');
      final override = servers.firstWhere(
        (e) => e.id == target.jumpServerIds.first,
      );
      expect(target.jumpServerIds, [override.id, second.id]);
      expect(override.user, 'jumpuser');
      expect(override.port, 2200);
    });

    test('a user or port override of a jump keeps that jump\'s own jumps', () async {
      await configFile.writeAsString('''
Host edge
  HostName edge.example.com

Host bastion
  HostName bastion.internal
  ProxyJump edge

Host target
  HostName target.internal
  ProxyJump ops@bastion:2200
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final target = servers.firstWhere((e) => e.name == 'target');
      final edge = servers.firstWhere((e) => e.name == 'edge');
      final override = servers.firstWhere(
        (e) => e.id == target.jumpServerIds.single,
      );
      expect((override.host, override.user, override.port), (
        'bastion.internal',
        'ops',
        2200,
      ));
      expect(override.jumpServerIds, [edge.id]);
    });

    test('a host whose only jump is dropped is dropped, not dialed directly', () async {
      await configFile.writeAsString('''
Host bad
  HostName bad.internal
  ProxyJump bad

Host leaf
  HostName leaf.internal
  ProxyJump admin@bad:2200

Host beyond
  HostName beyond.internal
  ProxyJump leaf
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, isEmpty);
    });

    test('imports a direct ProxyJump host specification', () async {
      await configFile.writeAsString('''
Host target
  HostName target.example.com
  ProxyJump deploy@bastion.example.com:2200
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final target = servers.firstWhere((e) => e.name == 'target');
      final jump = servers.firstWhere(
        (e) => e.id == target.jumpServerIds.single,
      );
      expect(jump.host, 'bastion.example.com');
      expect(jump.user, 'deploy');
      expect(jump.port, 2200);
      expect(
        servers.where((e) => e.host == 'bastion.example.com'),
        hasLength(1),
      );
    });

    test('imports a ProxyJump URI specification', () async {
      await configFile.writeAsString('''
Host target
  HostName target.example.com
  ProxyJump ssh://deploy@bastion.example.com:2200
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final target = servers.firstWhere((e) => e.name == 'target');
      final jump = servers.firstWhere(
        (e) => e.id == target.jumpServerIds.single,
      );
      expect(jump.host, 'bastion.example.com');
      expect(jump.user, 'deploy');
      expect(jump.port, 2200);
    });

    test('imports host-only, alias, IPv6, and percent-encoded ProxyJump URIs', () async {
      await configFile.writeAsString('''
Host bastion
  HostName 10.0.0.1
  User root
  Port 22

Host target-host-only
  HostName target1.example.com
  ProxyJump ssh://jump.example.com/

Host target-alias-exact
  HostName target2a.example.com
  ProxyJump ssh://bastion

Host target-alias
  HostName target2.example.com
  ProxyJump ssh://ops@bastion:2200

Host target-multi
  HostName target3.example.com
  ProxyJump ssh://deploy%40corp@hop1.example.com:2200,ssh://[2001:db8::1]:2222/,ssh://[2001:db8::2]

Host target-dedup-a
  HostName target4a.example.com
  ProxyJump ssh://deploy@shared.example.com:2200

Host target-dedup-b
  HostName target4b.example.com
  ProxyJump deploy@shared.example.com:2200
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final byId = {for (final s in servers) s.id: s};
      final bastion = servers.firstWhere((e) => e.name == 'bastion');

      final hostOnly = servers.firstWhere((e) => e.name == 'target-host-only');
      final hostOnlyJump = byId[hostOnly.jumpServerIds.single]!;
      expect(hostOnlyJump.host, 'jump.example.com');
      expect(hostOnlyJump.user, 'root');
      expect(hostOnlyJump.port, 22);

      final aliasExact = servers.firstWhere(
        (e) => e.name == 'target-alias-exact',
      );
      expect(aliasExact.jumpServerIds, [bastion.id]);

      final alias = servers.firstWhere((e) => e.name == 'target-alias');
      final aliasJump = byId[alias.jumpServerIds.single]!;
      expect(aliasJump.host, '10.0.0.1');
      expect(aliasJump.user, 'ops');
      expect(aliasJump.port, 2200);

      final multi = servers.firstWhere((e) => e.name == 'target-multi');
      expect(multi.jumpServerIds, hasLength(3));
      final hop1 = byId[multi.jumpServerIds[0]]!;
      final hop2 = byId[multi.jumpServerIds[1]]!;
      final hop3 = byId[multi.jumpServerIds[2]]!;
      expect(hop1.user, 'deploy@corp');
      expect(hop1.host, 'hop1.example.com');
      expect(hop1.port, 2200);
      expect(hop2.host, '2001:db8::1');
      expect(hop2.port, 2222);
      expect(hop3.host, '2001:db8::2');
      expect(hop3.port, 22);

      final dedupA = servers.firstWhere((e) => e.name == 'target-dedup-a');
      final dedupB = servers.firstWhere((e) => e.name == 'target-dedup-b');
      expect(dedupA.jumpServerIds, dedupB.jumpServerIds);
    });

    test('matches OpenSSH ProxyJump URI params, service/signed/empty ports, and slash/query users', () async {
      await configFile.writeAsString('''
Host bastion
  HostName 10.0.0.1
  Port 2222

Host target-params
  HostName 10.1.0.1
  ProxyJump ssh://deploy;fingerprint=abc@bastion.example.com:2200

Host target-encoded-semi
  HostName 10.1.0.2
  ProxyJump ssh://deploy%3Bsemi@bastion.example.com:2200

Host target-encoded-hash
  HostName 10.1.0.9
  ProxyJump ssh://deploy%23ops@bastion.example.com:2200

Host target-service-port
  HostName 10.1.0.3
  ProxyJump ssh://deploy@bastion.example.com:ssh

Host target-signed-port
  HostName 10.1.0.4
  ProxyJump ssh://deploy@bastion.example.com:+2200

Host target-empty-port
  HostName 10.1.0.5
  ProxyJump ssh://bastion:

Host target-slash-user-plain
  HostName 10.1.0.6
  ProxyJump deploy/ops@bastion.example.com:2200

Host target-slash-user-uri
  HostName 10.1.0.7
  ProxyJump ssh://deploy/ops@bastion.example.com:2200

Host target-query-user-uri
  HostName 10.1.0.8
  ProxyJump ssh://deploy?tag@bastion.example.com:2200
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      final byId = {for (final s in servers) s.id: s};
      SshHostDraft jumpOf(String name) =>
          byId[servers.firstWhere((e) => e.name == name).jumpServerIds.single]!;

      expect(jumpOf('target-params').user, 'deploy');
      expect(jumpOf('target-params').port, 2200);

      expect(jumpOf('target-encoded-semi').user, 'deploy;semi');
      expect(jumpOf('target-encoded-hash').user, 'deploy#ops');

      expect(jumpOf('target-service-port').port, 22);
      expect(jumpOf('target-signed-port').port, 2200);

      expect(jumpOf('target-empty-port').host, '10.0.0.1');
      expect(jumpOf('target-empty-port').port, 2222);

      expect(jumpOf('target-slash-user-plain').user, 'deploy/ops');
      expect(jumpOf('target-slash-user-uri').user, 'deploy/ops');
      expect(jumpOf('target-query-user-uri').user, 'deploy?tag');
    });

    test('rejects malformed ProxyJump URIs and invalid multi-hop chains', () async {
      await configFile.writeAsString('''
Host bad-path
  HostName 10.0.0.1
  ProxyJump ssh://bastion.example.com:2200/extra

Host bad-double-slash
  HostName 10.0.0.10
  ProxyJump ssh://bastion.example.com//

Host bad-query
  HostName 10.0.0.2
  ProxyJump ssh://bastion.example.com:2200?foo=1

Host bad-fragment
  HostName 10.0.0.11
  ProxyJump "ssh://bastion.example.com:2200#frag"

Host bad-user-hash
  HostName 10.0.0.31
  ProxyJump ssh://deploy#ops@bastion.example.com:2200

Host bad-empty-user
  HostName 10.0.0.3
  ProxyJump ssh://@bastion.example.com

Host bad-multi-at
  HostName 10.0.0.12
  ProxyJump ssh://a@b@bastion.example.com

Host bad-empty-host
  HostName 10.0.0.4
  ProxyJump ssh://:2200

Host bad-port
  HostName 10.0.0.5
  ProxyJump ssh://bastion.example.com:abc

Host bad-port-zero
  HostName 10.0.0.13
  ProxyJump ssh://bastion.example.com:0

Host bad-port-hex
  HostName 10.0.0.14
  ProxyJump ssh://bastion.example.com:0x16

Host bad-port-space
  HostName 10.0.0.16
  ProxyJump "ssh://bastion.example.com: 22"

Host bad-port-range
  HostName 10.0.0.6
  ProxyJump ssh://bastion.example.com:99999

Host bad-plain-port-range
  HostName 10.0.0.28
  ProxyJump bastion.example.com:99999

Host bad-bracket-empty-port
  HostName 10.0.0.29
  ProxyJump ssh://[::1]:

Host bad-params-only-user
  HostName 10.0.0.30
  ProxyJump ssh://;fp=1@bastion.example.com:2200

Host bad-multi-colon
  HostName 10.0.0.17
  ProxyJump ssh://bastion.example.com:2200:extra

Host bad-unbracketed-ipv6
  HostName 10.0.0.18
  ProxyJump ssh://2001:db8::1

Host bad-brackets
  HostName 10.0.0.19
  ProxyJump ssh://[[2001:db8::1]

Host bad-empty-brackets
  HostName 10.0.0.20
  ProxyJump ssh://[   ]:2222

Host bad-scheme-upper
  HostName 10.0.0.21
  ProxyJump SSH://bastion.example.com:2200

Host bad-scheme-http
  HostName 10.0.0.22
  ProxyJump http://bastion.example.com:8080

Host bad-percent
  HostName 10.0.0.7
  ProxyJump ssh://user%ZZ@bastion.example.com

Host bad-utf8-percent
  HostName 10.0.0.23
  ProxyJump ssh://user%FF@bastion.example.com

Host bad-control
  HostName 10.0.0.8
  ProxyJump ssh://user%0A@bastion.example.com

Host bad-nul-user
  HostName 10.0.0.24
  ProxyJump ssh://user%00@bastion.example.com

Host bad-space-host
  HostName 10.0.0.25
  ProxyJump "ssh://bad host"

Host bad-empty
  HostName 10.0.0.9
  ProxyJump ssh:///

Host bad-self
  HostName 10.0.0.26
  ProxyJump ssh://bad-self

Host bad-multi-chain
  HostName 10.0.0.27
  ProxyJump good.example.com,ssh://second.example.com:99999
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, isEmpty);
    });

    test('removes references to an invalid ProxyJump owner', () async {
      await configFile.writeAsString('''
Host broken
  HostName broken.example.com
  ProxyJump broken

Host target
  HostName target.example.com
  ProxyJump broken,direct.example.com
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers.where((e) => e.name == 'broken'), isEmpty);
      final target = servers.firstWhere((e) => e.name == 'target');
      final jumps = target.jumpServerIds;
      expect(jumps, hasLength(1));
      expect(
        servers.firstWhere((e) => e.id == jumps.single).host,
        'direct.example.com',
      );
    });

    test('parseConfig returns empty list for non-existent file', () async {
      final servers = await SSHConfig.parseConfig('/non/existent/path');
      expect(servers, isEmpty);
    });

    test('parseConfig handles real-world SSH config example', () async {
      await configFile.writeAsString('''
# Default settings for all hosts
Host *
    ServerAliveInterval 60
    ServerAliveCountMax 3
    TCPKeepAlive yes

# Production servers
Host prod-web-01
    HostName 10.0.1.100
    User deploy
    Port 22
    IdentityFile ~/.ssh/production.pem

Host prod-db-01
    HostName 10.0.1.200
    User ubuntu
    Port 2222
    IdentityFile ~/.ssh/production.pem

# Development environment
Host dev
    HostName dev.example.com
    User developer
    Port 22

# Jump host configuration
Host bastion
    HostName bastion.example.com
    User ec2-user
    IdentityFile ~/.ssh/bastion.pem

Host internal-server
    HostName 172.16.0.50
    User admin
    ProxyJump bastion
''');

      final servers = await SSHConfig.parseConfig(configFile.path);
      expect(servers, hasLength(5));

      // Check specific servers
      final prodWeb = servers.firstWhere((s) => s.name == 'prod-web-01');
      expect(prodWeb.host, '10.0.1.100');
      expect(prodWeb.user, 'deploy');
      expect(prodWeb.port, 22);
      expect(prodWeb.credential.identityFiles.firstOrNull, '~/.ssh/production.pem');
      expect(prodWeb.credential.keyIds, isEmpty);

      final prodDb = servers.firstWhere((s) => s.name == 'prod-db-01');
      expect(prodDb.host, '10.0.1.200');
      expect(prodDb.user, 'ubuntu');
      expect(prodDb.port, 2222);

      final dev = servers.firstWhere((s) => s.name == 'dev');
      expect(dev.host, 'dev.example.com');
      expect(dev.user, 'developer');
      expect(dev.port, 22);
      expect(dev.credential.identityFiles.firstOrNull, isNull);
      expect(dev.credential.keyIds, isEmpty);
    });

    group('_stripInlineComment', () {
      test('preserves hash characters inside quotes', () {
        expect(
          SSHConfig.stripInlineComment("ProxyCommand echo '#'"),
          "ProxyCommand echo '#'",
        );
        expect(
          SSHConfig.stripInlineComment('ProxyCommand echo "#"'),
          'ProxyCommand echo "#"',
        );
      });

      test('preserves escaped hash characters', () {
        expect(
          SSHConfig.stripInlineComment(r'ProxyCommand echo \#'),
          r'ProxyCommand echo \#',
        );
      });

      test('removes whitespace-prefixed inline comments', () {
        expect(SSHConfig.stripInlineComment('value  # comment'), 'value');
      });

      test('preserves hash without preceding whitespace', () {
        expect(SSHConfig.stripInlineComment('foo#bar'), 'foo#bar');
      });

      test('handles combined escapes and quotes', () {
        expect(
          SSHConfig.stripInlineComment(
            r'''ProxyCommand sh -c "echo \# '#'"  # comment''',
          ),
          r'''ProxyCommand sh -c "echo \# '#'"''',
        );
      });
    });

    group('ProxyJump alias preservation and %n expansion (#2145)', () {
      test(
        'ProxyJump user/port copy keeps original alias for %n across IdentityFile, IdentityAgent, and ProxyCommand',
        () async {
          final aliasTempDir = await Directory.systemTemp.createTemp(
            'ssh_config_alias_test_',
          );
          addTearDown(() async {
            if (await aliasTempDir.exists()) {
              await aliasTempDir.delete(recursive: true);
            }
          });

          // Create key file named after the OpenSSH alias (`bastion`), NOT the
          // copy's display name (`bastion (ops@2200)`).
          final expectedKey = File('${aliasTempDir.path}/bastion-ops-2200');
          await expectedKey.writeAsString('FAKE-OPENSSH-KEY');

          final aliasConfigFile = File('${aliasTempDir.path}/config');
          await aliasConfigFile.writeAsString('''
Host bastion
  HostName 10.0.0.10
  User admin
  Port 22
  IdentityFile ${aliasTempDir.path}/%n-%r-%p
  IdentityAgent ${aliasTempDir.path}/agent-%n
  ControlPath ${aliasTempDir.path}/cm-%n-%r-%p

Host app
  HostName 10.0.1.20
  User deploy
  ProxyJump ops@bastion:2200

Host via-raw
  HostName 10.0.2.30
  User deploy
  ProxyJump ops@192.0.2.9:2222
''');

          final drafts = await SSHConfig.parseConfig(aliasConfigFile.path);
          final jumpCopy = drafts.singleWhere(
            (d) => d.name == 'bastion (ops@2200)',
          );
          final directRaw = drafts.singleWhere(
            (d) => d.name == 'ops@192.0.2.9:2222',
          );
          expect(jumpCopy.node.alias, 'bastion');
          expect(directRaw.node.alias, '192.0.2.9');

          // Persisted SshNode retains `alias` through `toServer`.
          final saved = jumpCopy.toServer(
            jumpNodeIds: (_) => const [],
            tailscaleAccountName: (_) => null,
          );
          final sshNode = saved.nodes.whereType<SshNode>().single;
          final sshCred = saved.credentials
              .whereType<route.SshCredential>()
              .single;
          expect(sshNode.alias, 'bastion');

          // IdentityFile expands `%n` to `bastion`, locating `bastion-ops-2200`.
          final resolvedKeys = resolvePrivateKeys(
            sshNode,
            sshCred,
            via: null,
            originalHost: saved.spi.name,
          );
          expect(resolvedKeys.values, contains('FAKE-OPENSSH-KEY'));
          final resolvedKeysAsync = await resolvePrivateKeysAsync(
            sshNode,
            sshCred,
            via: null,
            originalHost: saved.spi.name,
          );
          expect(resolvedKeysAsync.values, contains('FAKE-OPENSSH-KEY'));

          // DialTarget, RouteDialContext.resolveChainIdentityFiles,
          // ControlPath, and ProxyCommand expand `%n` to `bastion`.
          final dialCtx = RouteDialContext(
            spi: saved.spi,
            serverNamesById: {saved.spi.id: saved.spi.name},
            nodesById: {sshNode.id: sshNode},
            credentialsById: {sshCred.id: sshCred},
            tailscaleAccountsById: const {},
          );
          final chainKeys = await dialCtx.resolveChainIdentityFiles(
            sshNode,
            cancel: DialCancel(),
          );
          expect(chainKeys.values, contains('FAKE-OPENSSH-KEY'));
          expect(
            SSHConfig.expandControlPath(
              sshNode.controlPath!,
              hostname: sshNode.host,
              remoteUser: sshCred.user,
              originalHost: sshNode.tokenOriginalHost(saved.spi.name),
              port: sshNode.port,
            ),
            '${aliasTempDir.path}/cm-bastion-ops-2200',
          );

          final target = DialTarget.forNode(sshNode, context: dialCtx);
          expect(target.originalHost, 'bastion');
          expect(
            CommandNodeDialer.expandCommand(
              const CommandNode(
                id: 'cmd',
                ownerServerId: 's',
                command: 'nc -X connect %n %p',
              ),
              next: target,
              context: dialCtx,
            ),
            'nc -X connect bastion 2200',
          );

          // IdentityAgent expands `%n` to `bastion` (not display name) across
          // all platforms.
          expect(
            SSHConfig.expandIdentityAgent(
              sshCred.identityAgent!,
              hostname: sshNode.host,
              remoteUser: sshCred.user,
              originalHost: sshNode.tokenOriginalHost(saved.spi.name),
              port: sshNode.port,
            ),
            '${aliasTempDir.path}/agent-bastion',
          );

          // Live agent dial assertions use a Unix socket path on POSIX and a
          // named pipe fixture on Windows, where non-pipe paths are rejected.
          if (sshAgentSupported && !Platform.isWindows) {
            await expectLater(
              openSshAgent(
                sshNode,
                sshCred,
                via: null,
                hasOtherAuth: false,
                originalHost: saved.spi.name,
              ),
              throwsA(
                predicate<Object>(
                  (e) =>
                      e.toString().contains(
                        '${aliasTempDir.path}/agent-bastion',
                      ) &&
                      !e.toString().contains('bastion (ops@2200)'),
                ),
              ),
            );
            final connector = sshAgentConnector(
              sshNode,
              sshCred,
              via: null,
              originalHost: saved.spi.name,
            );
            expect(connector, isNotNull);
            await expectLater(
              connector!(),
              throwsA(
                predicate<Object>(
                  (e) =>
                      e.toString().contains(
                        '${aliasTempDir.path}/agent-bastion',
                      ) &&
                      !e.toString().contains('bastion (ops@2200)'),
                ),
              ),
            );
          } else if (sshAgentSupported && Platform.isWindows) {
            final pipeCred = sshCred.copyWith(
              identityAgent: () => '//./pipe/sb-test-agent-%n',
            );
            await expectLater(
              openSshAgent(
                sshNode,
                pipeCred,
                via: null,
                hasOtherAuth: false,
                originalHost: saved.spi.name,
              ),
              throwsA(
                predicate<Object>(
                  (e) =>
                      e.toString().contains('//./pipe/sb-test-agent-bastion') &&
                      !e.toString().contains('bastion (ops@2200)'),
                ),
              ),
            );
            final connector = sshAgentConnector(
              sshNode,
              pipeCred,
              via: null,
              originalHost: saved.spi.name,
            );
            expect(connector, isNotNull);
            await expectLater(
              connector!(),
              throwsA(
                predicate<Object>(
                  (e) =>
                      e.toString().contains('//./pipe/sb-test-agent-bastion') &&
                      !e.toString().contains('bastion (ops@2200)'),
                ),
              ),
            );
          }

          // HopPoolKey and SpiRouteQuery.routeSignatureOf track alias changes
          // and treat whitespace-only aliases identically to null.
          final withoutAlias = sshNode.copyWith(alias: () => null);
          final blankAlias = sshNode.copyWith(alias: () => '   ');
          final poolWithAlias = HopPoolKey.forNode(
            sshNode,
            nodesById: {sshNode.id: sshNode},
            credentialsById: {sshCred.id: sshCred},
            tailscaleAccountsById: const {},
          );
          final poolWithoutAlias = HopPoolKey.forNode(
            withoutAlias,
            nodesById: {withoutAlias.id: withoutAlias},
            credentialsById: {sshCred.id: sshCred},
            tailscaleAccountsById: const {},
          );
          final poolBlankAlias = HopPoolKey.forNode(
            blankAlias,
            nodesById: {blankAlias.id: blankAlias},
            credentialsById: {sshCred.id: sshCred},
            tailscaleAccountsById: const {},
          );
          expect(
            poolWithAlias.configDigest,
            isNot(poolWithoutAlias.configDigest),
          );
          expect(poolBlankAlias.configDigest, poolWithoutAlias.configDigest);

          final sigWithAlias = SpiRouteQuery.routeSignatureOf(
            saved.spi,
            nodesById: {sshNode.id: sshNode},
            credentialsById: {sshCred.id: sshCred},
          );
          final sigWithoutAlias = SpiRouteQuery.routeSignatureOf(
            saved.spi,
            nodesById: {withoutAlias.id: withoutAlias},
            credentialsById: {sshCred.id: sshCred},
          );
          final sigBlankAlias = SpiRouteQuery.routeSignatureOf(
            saved.spi,
            nodesById: {blankAlias.id: blankAlias},
            credentialsById: {sshCred.id: sshCred},
          );
          expect(sigWithAlias, isNot(sigWithoutAlias));
          expect(sigBlankAlias, sigWithoutAlias);

          // Without an alias (or with whitespace-only alias), `%n` falls back
          // to the owning server's name.
          final fallbackTarget = DialTarget.forNode(
            withoutAlias,
            context: RouteDialContext(
              spi: saved.spi,
              serverNamesById: {saved.spi.id: saved.spi.name},
              nodesById: {withoutAlias.id: withoutAlias},
              credentialsById: {sshCred.id: sshCred},
              tailscaleAccountsById: const {},
            ),
          );
          expect(fallbackTarget.originalHost, 'bastion (ops@2200)');
          expect(
            DialTarget.forNode(
              blankAlias,
              context: RouteDialContext(
                spi: saved.spi,
                serverNamesById: {saved.spi.id: saved.spi.name},
                nodesById: {blankAlias.id: blankAlias},
                credentialsById: {sshCred.id: sshCred},
                tailscaleAccountsById: const {},
              ),
            ).originalHost,
            'bastion (ops@2200)',
          );
        },
      );

      test(
        'expandIdentityFile expands tokens in a single pass without double-expanding %n',
        () {
          expect(
            SSHConfig.expandIdentityFile(
              '/tmp/%n-%p-%r-%%p',
              hostname: '10.0.0.10',
              remoteUser: 'ops',
              originalHost: 'box-%p-%r',
              port: 2200,
            ),
            '/tmp/box-%p-%r-2200-ops-%p',
          );
        },
      );

      test(
        'ProxyCommand rejects unsafe characters in SshNode.alias when substituting %n',
        () {
          const cred = route.SshCredential(
            id: 'c-bad',
            ownerServerId: 's-bad',
            user: 'ops',
          );
          const unsafeAliasNode = SshNode(
            id: 'n-bad',
            ownerServerId: 's-bad',
            host: '10.0.0.10',
            port: 22,
            credentialId: 'c-bad',
            alias: 'bastion;id',
          );
          final ctx = RouteDialContext(
            spi: const Spi(id: 's-bad', name: 'bastion'),
            serverNamesById: const {'s-bad': 'bastion'},
            nodesById: const {'n-bad': unsafeAliasNode},
            credentialsById: const {'c-bad': cred},
            tailscaleAccountsById: const {},
          );
          final target = DialTarget.forNode(unsafeAliasNode, context: ctx);
          expect(
            () => CommandNodeDialer.expandCommand(
              const CommandNode(
                id: 'cmd',
                ownerServerId: 's-bad',
                command: 'nc %n %p',
              ),
              next: target,
              context: ctx,
            ),
            throwsA(isA<SSHErr>()),
          );
        },
      );
    });
  });
}
