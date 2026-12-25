import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/ssh_discovery/parse.dart';
import 'package:server_box/core/ssh_discovery/ssh_discovery.dart';
import 'package:server_box/core/ssh_discovery/ssh_host_draft.dart';

/// Hosts on this device's local networks that answer on port 22: the ARP and
/// NDP neighbours, every address of a /24 to /30 subnet, and mDNS `_ssh._tcp`.
final class LanSshDiscovery implements SshDiscovery {
  const LanSshDiscovery();

  static const _sshPort = 22;
  static const _timeout = Duration(milliseconds: 700);
  static const _maxConcurrency = 128;
  static const _hostEnumerationLimit = 4096;

  /// Linux and macOS read neighbour tables and mDNS; Android and iOS scan
  /// subnets read via [MethodChans.localIpv4Cidrs].
  static bool get isSupported =>
      Platform.isLinux ||
      Platform.isMacOS ||
      Platform.isAndroid ||
      Platform.isIOS;

  @override
  String get id => 'lan';

  @override
  String get label => l10n.lan;

  @override
  IconData get icon => Icons.wifi;

  @override
  bool get auto => false;

  @override
  SshDiscoveryCredential? get credential => null;

  @override
  Future<String?> scope() async {
    final cidrs = (await _localIPv4Cidrs()).where(_enumerated);
    return cidrs.isEmpty ? null : cidrs.join(', ');
  }

  static bool _enumerated(DiscoveryCidr c) => c.prefix >= 24 && c.prefix <= 30;

  @override
  Future<SshDiscoveryRun> discover({String? input}) async {
    // mDNS takes seconds of listening; the tables are read meanwhile.
    final mdns = _mdnsSshCandidates();
    final (v4, v6, cidrs) = await (
      _neighborsIPv4(),
      _neighborsIPv6(),
      _localIPv4Cidrs(),
    ).wait;
    final candidates = <InternetAddress>{...v4, ...v6};
    for (final c in cidrs) {
      if (_enumerated(c)) {
        candidates.addAll(c.hosts(limit: _hostEnumerationLimit));
      }
    }
    candidates.addAll(await mdns);

    final selfIps = {for (final c in cidrs) c.ip};
    // Keep only addresses that may identify another reachable host.
    candidates.removeWhere(
      (a) =>
          selfIps.contains(a) ||
          a.isLoopback ||
          a.isLinkLocal ||
          (a.type == InternetAddressType.IPv4 && a.rawAddress[0] == 0) ||
          _isBroadcastOrMulticast(a),
    );

    final candidateList = candidates.toList(growable: false);
    final scanner = _Scanner(timeout: _timeout, maxConcurrency: _maxConcurrency);
    final scan = await scanner.scan(candidateList);
    if (shouldReportLocalNetworkDenied(
      isIos: Platform.isIOS,
      total: candidateList.length,
      found: scan.found.length,
      denied: scan.denied,
    )) {
      throw SshDiscoveryException(
        l10n.discoveryFailed,
        tip: l10n.discoveryLocalNetworkDenied,
      );
    }
    final results = scan.found;
    results.sort((a, b) => _compareAddr(a.addr, b.addr));
    final hosts = [
      for (final r in results)
        DiscoveredSshHost(
          key: r.addr.address,
          server: SshHostDraft(
            name: r.addr.address,
            host: r.addr.address,
            port: _sshPort,
          ),
          detail: r.banner?.trim(),
        ),
    ];
    final scope = cidrs.where(_enumerated);
    return (hosts: hosts, scope: scope.isEmpty ? null : scope.join(', '));
  }

  /// Darwin `errno` codes raised by `connect()` when iOS Local Network
  /// privacy blocks the probe (or the permission prompt is still pending).
  static const _iosLocalNetworkDeniedErrnos = {
    1, // EPERM
    13, // EACCES
    50, // ENETDOWN
    51, // ENETUNREACH
    65, // EHOSTUNREACH
  };

  @visibleForTesting
  static bool isLocalNetworkError(Object error) =>
      error is SocketException &&
      _iosLocalNetworkDeniedErrnos.contains(error.osError?.errorCode);

  @visibleForTesting
  static bool shouldReportLocalNetworkDenied({
    required bool isIos,
    required int total,
    required int found,
    required int denied,
  }) => isIos && total > 0 && found == 0 && denied == total;

  /// Numeric, so `192.168.1.10` follows `192.168.1.9`.
  static int _compareAddr(InternetAddress a, InternetAddress b) {
    final x = a.rawAddress, y = b.rawAddress;
    if (x.length != y.length) return x.length - y.length;
    for (var i = 0; i < x.length; i++) {
      if (x[i] != y[i]) return x[i] - y[i];
    }
    return 0;
  }

  /// What [exe] prints until it ends, or is ended at [timeout]: `dns-sd`
  /// answers without ever ending by itself.
  @visibleForTesting
  static Future<String?> runTool(
    String exe,
    List<String> args, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      final p = await Process.start(exe, args, runInShell: false);
      p.stderr.drain<void>().ignore();
      final printed = BytesBuilder(copy: false);
      final read = Completer<void>();
      final reading = p.stdout.listen(
        printed.add,
        onDone: read.complete,
        onError: read.completeError,
        cancelOnError: true,
      );
      final timer = Timer(timeout, p.kill);
      int? code;
      try {
        code = await read.future
            .then((_) => p.exitCode)
            .timeout(timeout + const Duration(seconds: 1));
      } on TimeoutException {
        // It ignores the signal, or a child of it holds the pipe.
        p.kill(ProcessSignal.sigkill);
        reading.cancel().ignore();
      } finally {
        timer.cancel();
      }
      final out = utf8.decode(printed.takeBytes(), allowMalformed: true);
      if (code == 0) return out;
      // Discovery tools may return partial output with a non-zero exit code.
      if (out.trim().isNotEmpty) return out;
      return null;
    } catch (e, s) {
      Loggers.app.warning(
        'Failed to run command: $exe ${args.join(' ')}',
        e,
        s,
      );
      return null;
    }
  }

  static bool get _isLinux => Platform.isLinux;
  static bool get _isMac => Platform.isMacOS;

  static Future<Set<InternetAddress>> _neighborsIPv4() async {
    if (_isLinux) {
      final s = await runTool('ip', ['neigh']);
      return s == null ? {} : DiscoveryParse.ipNeigh(s, InternetAddressType.IPv4);
    }
    if (_isMac) {
      final s = await runTool('/usr/sbin/arp', ['-an']);
      if (s == null) return {};
      final found = DiscoveryParse.arp(s);
      if (found.isEmpty) {
        Loggers.app.warning(
          '[ssh_discovery] No ARP entries parsed on macOS; the output may be localized: '
          '${s.length > 100 ? '${s.substring(0, 100)}...' : s}',
        );
      }
      return found;
    }
    return {};
  }

  static Future<Set<InternetAddress>> _neighborsIPv6() async {
    final s = _isLinux
        ? await runTool('ip', ['-6', 'neigh'])
        : _isMac
        ? await runTool('/usr/sbin/ndp', ['-a'])
        : null;
    return s == null ? {} : DiscoveryParse.ndp(s);
  }

  static Future<List<DiscoveryCidr>> _localIPv4Cidrs() async {
    if (Platform.isAndroid || Platform.isIOS) {
      return DiscoveryParse.cidrsFromList(await MethodChans.localIpv4Cidrs());
    }
    if (_isLinux) {
      final s = await runTool('ip', ['-o', '-4', 'addr', 'show', 'scope', 'global']);
      return s == null ? const [] : DiscoveryParse.ipAddr(s);
    }
    if (_isMac) {
      final s = await runTool('/sbin/ifconfig', []);
      return s == null ? const [] : DiscoveryParse.ifconfig(s);
    }
    return const [];
  }

  static bool _isBroadcastOrMulticast(InternetAddress a) {
    // IPv4 broadcast: ends with .255 or is 255.255.255.255
    if (a.type == InternetAddressType.IPv4) {
      if (a.address == '255.255.255.255') return true;
      if (a.address.split('.').last == '255') return true;
      // Multicast: 224.0.0.0 - 239.255.255.255
      final firstOctet = int.tryParse(a.address.split('.').first) ?? 0;
      if (firstOctet >= 224 && firstOctet <= 239) return true;
    } else if (a.type == InternetAddressType.IPv6) {
      // IPv6 multicast: starts with ff
      if (a.address.toLowerCase().startsWith('ff')) return true;
    }
    return false;
  }

  static Future<Set<InternetAddress>> _mdnsSshCandidates() async {
    final set = <InternetAddress>{};
    if (_isMac) {
      try {
        final proc = await Process.start('/usr/bin/dns-sd', [
          '-B',
          '_ssh._tcp',
        ]);
        final lines = <String>[];
        final subscription = proc.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(lines.add);
        await Future<void>.delayed(const Duration(seconds: 2));
        proc.kill();
        await subscription.cancel();

        // At once: `dns-sd -L` never exits on its own, so each lookup lasts
        // its whole timeout.
        final details = await Future.wait([
          for (final name in DiscoveryParse.dnsSdServices(lines))
            runTool('/usr/bin/dns-sd', [
              '-L',
              name,
              '_ssh._tcp',
              'local.',
            ], timeout: const Duration(seconds: 3)),
        ]);
        final hosts = {
          for (final det in details.nonNulls) ...DiscoveryParse.dnsSdHosts(det),
        };
        final found = await Future.wait([
          for (final host in hosts)
            InternetAddress.lookup(host)
                .timeout(const Duration(seconds: 3))
                .onError<Object>((_, _) => const []),
        ]);
        set.addAll(found.expand((addresses) => addresses));
      } catch (e, s) {
        Loggers.app.warning(
          'Failed to discover mDNS SSH candidates on macOS',
          e,
          s,
        );
      }
    } else if (_isLinux) {
      // By name, resolved on PATH, the way `ip` above is. An absolute
      // /usr/bin is a guess about the filesystem rather than about the tool —
      // and it is wrong on NixOS, where nothing but /bin/sh and /usr/bin/env
      // live at an FHS path.
      final s = await runTool('avahi-browse', ['-rat', '_ssh._tcp']);
      if (s != null) set.addAll(DiscoveryParse.avahiAddresses(s));
    }
    return set;
  }
}

class _ScanResult {
  final InternetAddress addr;
  final String? banner;
  _ScanResult(this.addr, this.banner);
}

class _Scanner {
  final Duration timeout;
  final int maxConcurrency;
  _Scanner({required this.timeout, required this.maxConcurrency});

  Future<({List<_ScanResult> found, int denied})> scan(
    List<InternetAddress> addrs,
  ) async {
    final sem = _Semaphore(maxConcurrency);
    final futures = <Future<({_ScanResult? result, bool denied})>>[];
    for (final a in addrs) {
      futures.add(_guarded(sem, () => _probeSsh(a)));
    }
    final out = await Future.wait(futures);
    final found = <_ScanResult>[];
    var denied = 0;
    for (final item in out) {
      if (item.result case final r?) {
        found.add(r);
      } else if (item.denied) {
        denied++;
      }
    }
    return (found: found, denied: denied);
  }

  Future<({_ScanResult? result, bool denied})> _probeSsh(
    InternetAddress ip,
  ) async {
    Socket? socket;
    StreamSubscription<List<int>>? sub;
    try {
      socket = await Socket.connect(
        ip,
        LanSshDiscovery._sshPort,
        timeout: timeout,
      );
      socket.timeout(timeout);
      final c = Completer<String?>();
      sub = socket.listen(
        (data) {
          final s = utf8.decode(data, allowMalformed: true);
          final line = s.split('\n').firstWhere((_) => true, orElse: () => s);
          if (!c.isCompleted) {
            c.complete(line.trim());
            sub?.cancel();
          }
        },
        onDone: () {
          if (!c.isCompleted) c.complete(null);
        },
        onError: (_) {
          if (!c.isCompleted) c.complete(null);
        },
      );
      final banner = await c.future.timeout(timeout, onTimeout: () => null);
      return (result: _ScanResult(ip, banner), denied: false);
    } catch (e) {
      // Most addresses of a subnet refuse or time out; track policy errors so
      // an iOS Local Network block does not look like an empty subnet.
      return (
        result: null,
        denied: LanSshDiscovery.isLocalNetworkError(e),
      );
    } finally {
      await sub?.cancel();
      socket?.destroy();
    }
  }
}

class _Semaphore {
  int _permits;
  final Queue<Completer<void>> _q = Queue();
  _Semaphore(this._permits);

  Future<T> withPermit<T>(Future<T> Function() fn) async {
    if (_permits > 0) {
      _permits--;
      try {
        return await fn();
      } finally {
        _permits++;
        if (_q.isNotEmpty) _q.removeFirst().complete();
      }
    } else {
      final c = Completer<void>();
      _q.add(c);
      await c.future;
      return withPermit(fn);
    }
  }
}

Future<T> _guarded<T>(_Semaphore sem, Future<T> Function() fn) =>
    sem.withPermit(fn);
