import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dio/dio.dart';
import 'package:fl_lib/fl_lib.dart' show Paths;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_bundled.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/utils/blake3.dart';
import 'package:server_box/data/provider/plugin/catalog.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

import '../../helpers/test_db.dart';

ffi.PluginInfo _info({
  required String id,
  required String version,
  String? signer = 'serverbox-plugin-mldsa87-2026',
  bool isDev = false,
  List<String> permissions = const ['status'],
  List<String> approvedPermissions = const ['status'],
  List<String> pendingPermissions = const [],
  List<String> execAllow = const [],
  List<String> httpAllow = const [],
  String? rolledBackFrom,
  ffi.PluginTripped? tripped,
  String? revoked,
  String? previousVersion,
  String? publisherKey,
}) => ffi.PluginInfo(
  id: id,
  version: version,
  title: id,
  glyph: 'extension',
  tone: 'sky',
  os: const ['linux'],
  permissions: permissions,
  approvedPermissions: approvedPermissions,
  pendingPermissions: pendingPermissions,
  execAllow: execAllow,
  httpAllow: httpAllow,
  methods: const [],
  generation: BigInt.one,
  enabled: true,
  tripped: tripped,
  revoked: revoked,
  previousVersion: previousVersion,
  publisherKey: publisherKey,
  isDev: isDev,
  rolledBackFrom: rolledBackFrom,
  hasNativeUi: false,
  hasServerCard: false,
  hasProbes: false,
  hasHooks: false,
  subscribedHooks: const [],
  hasWebUi: false,
  hasSettings: false,
  commands: const [],
  hasDependencies: false,
  signer: signer,
  wasmDigest: '0' * 64,
  sourcePath: '',
);

final class _MapHttpAdapter implements HttpClientAdapter {
  final Map<String, Uint8List> responses;
  final Future<ResponseBody> Function(RequestOptions options)? onFetch;
  int fetchCalls = 0;

  _MapHttpAdapter(this.responses, {this.onFetch});

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    fetchCalls++;
    final hook = onFetch;
    if (hook != null) return hook(options);
    final url = options.uri.toString();
    final bytes = responses[url];
    if (bytes == null) {
      return ResponseBody.fromString('not found', 404);
    }
    return ResponseBody.fromBytes(
      bytes,
      200,
      headers: {
        Headers.contentTypeHeader: ['application/octet-stream'],
      },
    );
  }
}

final class _StubFfiAdapter implements PluginFfiAdapter {
  final Map<String, ffi.PluginPreview> previews;
  final List<String> installedIds = [];
  final List<bool> approvePermissionsArgs = [];
  final List<String> revocations = [];

  @override
  Future<void> init(String rootDir) async {}

  @override
  Future<List<String>> setRevocations(String raw) async {
    revocations.add(raw);
    return const [];
  }
  final List<ffi.PluginExpectedInstall?> expectedStateArgs = [];
  final Set<String> supersedeIds;
  List<ffi.PluginInfo> livePlugins;
  void Function()? onAfterInspect;
  void Function()? onAfterList;

  _StubFfiAdapter(
    this.previews, {
    this.livePlugins = const [],
    this.supersedeIds = const {},
    this.onAfterInspect,
    this.onAfterList,
  });

  @override
  Future<List<ffi.PluginInfo>> list(String locale) async {
    onAfterList?.call();
    return livePlugins;
  }

  @override
  Future<ffi.PluginPreview> inspectFsba(List<int> bytes, String locale) async {
    final key = utf8.decode(bytes);
    final preview = previews[key];
    if (preview == null) throw Exception('missing preview for $key');
    onAfterInspect?.call();
    return preview;
  }

  @override
  Future<ffi.PluginInfo> installFsba(
    List<int> bytes,
    String locale, {
    required bool approvePermissions,
    List<String>? reviewedPermissions,
    List<String>? reviewedExecAllow,
    List<String>? reviewedHttpAllow,
    ffi.PluginGuardInfo? reviewedGuards,
    List<String>? preApprovedPermissions,
    bool? initialEnabled,
    ffi.PluginExpectedInstall? expectedState,
  }) async {
    final key = utf8.decode(bytes);
    final p = previews[key]!;
    if (supersedeIds.contains(p.id)) {
      throw ffi.PluginBridgeError.superseded(id: p.id);
    }
    installedIds.add(p.id);
    approvePermissionsArgs.add(approvePermissions);
    expectedStateArgs.add(expectedState);
    final next = _info(
      id: p.id,
      version: p.version,
      signer: p.signer,
      permissions: p.permissions,
      approvedPermissions: p.permissions,
      execAllow: p.execAllow,
      httpAllow: p.httpAllow,
    );
    livePlugins = [
      for (final cur in livePlugins)
        if (cur.id == next.id) next else cur,
    ];
    return next;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final class _FakePluginsNotifier extends PluginsNotifier {
  final List<ffi.PluginInfo> Function() readLive;
  final void Function()? onRefresh;

  _FakePluginsNotifier(this.readLive, {this.onRefresh});

  @override
  Future<PluginsState> build() async => PluginsState(plugins: readLive());

  @override
  Future<void> refresh() async {
    onRefresh?.call();
    state = AsyncData(PluginsState(plugins: readLive()));
  }
}

Uint8List _jsonBytes(Object obj) => Uint8List.fromList(utf8.encode(jsonEncode(obj)));

void main() {
  late Directory docDir;
  setUpAll(() {
    docDir = Directory.systemTemp.createTempSync('sbm-plugin-catalog-');
    Paths.doc = docDir.path;
  });
  tearDownAll(() {
    if (docDir.existsSync()) docDir.deleteSync(recursive: true);
  });

  test('PluginCatalog.fetchAll prioritizes official entries and isolates source errors', () async {
    const officialUrl = 'https://official.example/index.json';
    const thirdPartyOk = 'https://community.example/index.json';
    const thirdPartyBad = 'https://broken.example/index.json';
    final http = _MapHttpAdapter({
      officialUrl: _jsonBytes({
        'plugins': [
          {
            'id': 'serverbox.gpu',
            'version': '0.3.0',
            'url': 'serverbox.gpu-0.3.0.fsba',
            'sha256': 'a' * 64,
            'signedBy': 'serverbox-plugin-mldsa87-2026',
          },
          {
            // Unsigned entry must be filtered out of official catalog.
            'id': 'serverbox.bad',
            'version': '1.0.0',
            'url': 'bad.fsba',
          },
        ],
      }),
      thirdPartyOk: _jsonBytes({
        'plugins': [
          {
            // Attempts to shadow official plugin ID.
            'id': 'serverbox.gpu',
            'version': '9.9.9',
            'url': 'shadow.fsba',
          },
          {
            'id': 'acme.hello',
            'version': '1.2.0',
            'url': 'acme.hello-1.2.0.fsba',
          },
        ],
      }),
    });
    final dio = Dio()..httpClientAdapter = http;
    final svc = PluginService(dio: dio, ffiAdapter: _StubFfiAdapter(const {}));
    addTearDown(svc.dispose);

    final res = await PluginCatalog.fetchAll(
      svc,
      officialUrls: const [officialUrl],
      customUrls: const [thirdPartyOk, thirdPartyBad],
      onRevocations: (_) async {},
    );
    expect(res.activeOfficialUrl, officialUrl);
    expect(res.sourceErrors.keys, [thirdPartyBad]);
    expect(res.entries.map((e) => '${e.id}@${e.version}:${e.isOfficial}'), [
      'serverbox.gpu@0.3.0:true',
      'acme.hello@1.2.0:false',
    ]);
  });

  test('PluginCatalog auto-update guards enforce official, signer, permissions, and execAllow', () {
    final installed = _info(
      id: 'serverbox.gpu',
      version: '0.2.0',
      permissions: const ['status', 'exec-argv'],
      approvedPermissions: const ['status', 'exec-argv'],
      execAllow: const ['nvidia-smi'],
      httpAllow: [],
    );
    const officialEntry = PluginCatalogEntry(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      downloadUrl: 'https://official.example/gpu.fsba',
      sha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      signedBy: 'serverbox-plugin-mldsa87-2026',
      sourceUrl: 'https://official.example/index.json',
      isOfficial: true,
    );
    const thirdPartyEntry = PluginCatalogEntry(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      downloadUrl: 'https://community.example/gpu.fsba',
      sha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      signedBy: 'serverbox-plugin-mldsa87-2026',
      sourceUrl: 'https://community.example/index.json',
      isOfficial: false,
    );
    expect(PluginCatalog.canAutoUpdate(installed, officialEntry), isTrue);
    expect(PluginCatalog.canAutoUpdate(installed, thirdPartyEntry), isFalse);
    expect(
      PluginCatalog.canAutoUpdate(
        _info(id: 'serverbox.gpu', version: '0.2.0', pendingPermissions: const ['root']),
        officialEntry,
      ),
      isFalse,
    );

    const samePreview = ffi.PluginPreview(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      glyph: 'memory',
      tone: 'teal',
      permissions: ['status', 'exec-argv'],
      execAllow: ['nvidia-smi'],
      httpAllow: [],
      os: ['linux'],
      signer: 'serverbox-plugin-mldsa87-2026',
      hasWebUi: false,
    );
    const widenedPerm = ffi.PluginPreview(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      glyph: 'memory',
      tone: 'teal',
      permissions: ['status', 'exec-argv', 'root'],
      execAllow: ['nvidia-smi'],
      httpAllow: [],
      os: ['linux'],
      signer: 'serverbox-plugin-mldsa87-2026',
      hasWebUi: false,
    );
    const widenedExec = ffi.PluginPreview(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      glyph: 'memory',
      tone: 'teal',
      permissions: ['status', 'exec-argv'],
      execAllow: ['nvidia-smi', 'lspci'],
      httpAllow: [],
      os: ['linux'],
      signer: 'serverbox-plugin-mldsa87-2026',
      hasWebUi: false,
    );
    const widenedHttp = ffi.PluginPreview(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      glyph: 'memory',
      tone: 'teal',
      permissions: ['status', 'exec-argv'],
      execAllow: ['nvidia-smi'],
      httpAllow: ['loopback'],
      os: ['linux'],
      signer: 'serverbox-plugin-mldsa87-2026',
      hasWebUi: false,
    );
    const otherSigner = ffi.PluginPreview(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      glyph: 'memory',
      tone: 'teal',
      permissions: ['status', 'exec-argv'],
      execAllow: ['nvidia-smi'],
      httpAllow: [],
      os: ['linux'],
      signer: 'other-key',
      hasWebUi: false,
    );
    expect(PluginCatalog.canAutoUpdatePreview(installed, samePreview), isTrue);
    final rolledBack = _info(
      id: 'serverbox.gpu',
      version: '0.2.0',
      permissions: const ['status', 'exec-argv'],
      approvedPermissions: const ['status', 'exec-argv'],
      execAllow: const ['nvidia-smi'],
      rolledBackFrom: '0.3.0',
    );
    expect(PluginCatalog.canAutoUpdatePreview(rolledBack, samePreview), isFalse);
    expect(PluginCatalog.canAutoUpdatePreview(installed, widenedPerm), isFalse);
    expect(PluginCatalog.canAutoUpdatePreview(installed, widenedExec), isFalse);
    expect(PluginCatalog.canAutoUpdatePreview(installed, widenedHttp), isFalse);
    expect(PluginCatalog.canAutoUpdatePreview(installed, otherSigner), isFalse);

    final scopedInstalled = _info(
      id: 'serverbox.gpu',
      version: '0.2.0',
      permissions: const ['status', 'network'],
      approvedPermissions: const ['status', 'network'],
      httpAllow: const ['api.example.com'],
    );
    const narrowedPreview = ffi.PluginPreview(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      glyph: 'memory',
      tone: 'teal',
      permissions: ['status', 'network'],
      execAllow: [],
      httpAllow: ['API.EXAMPLE.COM'],
      os: ['linux'],
      signer: 'serverbox-plugin-mldsa87-2026',
      hasWebUi: false,
    );
    const widenedToUnrestrictedPublic = ffi.PluginPreview(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      glyph: 'memory',
      tone: 'teal',
      permissions: ['status', 'network'],
      execAllow: [],
      httpAllow: [],
      os: ['linux'],
      signer: 'serverbox-plugin-mldsa87-2026',
      hasWebUi: false,
    );
    expect(
      PluginCatalog.canAutoUpdatePreview(scopedInstalled, narrowedPreview),
      isTrue,
    );
    expect(
      PluginCatalog.canAutoUpdatePreview(
        scopedInstalled,
        widenedToUnrestrictedPublic,
      ),
      isFalse,
    );
  });

  test('PluginCatalogNotifier throttles checks and auto-updates only unchanged first-party plugins', () async {
    await openTestDb();
    addTearDown(closeTestDb);

    final okBytes = Uint8List.fromList(utf8.encode('pkg-ok'));
    final wideBytes = Uint8List.fromList(utf8.encode('pkg-wide'));
    final okSha = crypto.sha256.convert(okBytes).toString();
    final wideSha = crypto.sha256.convert(wideBytes).toString();

    final http = _MapHttpAdapter({
      Urls.pluginCatalog: _jsonBytes({
        'plugins': [
          {
            'id': 'serverbox.gpu',
            'version': '0.3.0',
            'url': 'https://cdn.example/gpu.fsba',
            'sha256': okSha,
            'signedBy': 'serverbox-plugin-mldsa87-2026',
          },
          {
            'id': 'serverbox.cron',
            'version': '0.3.0',
            'url': 'https://cdn.example/cron.fsba',
            'sha256': wideSha,
            'signedBy': 'serverbox-plugin-mldsa87-2026',
          },
        ],
      }),
      'https://cdn.example/gpu.fsba': okBytes,
      'https://cdn.example/cron.fsba': wideBytes,
    });
    final ffiAdapter = _StubFfiAdapter(
      const {
        'pkg-ok': ffi.PluginPreview(
          id: 'serverbox.gpu',
          version: '0.3.0',
          title: 'GPU',
          glyph: 'memory',
          tone: 'teal',
          permissions: ['status'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
        'pkg-wide': ffi.PluginPreview(
          id: 'serverbox.cron',
          version: '0.3.0',
          title: 'Cron',
          glyph: 'timer',
          tone: 'teal',
          permissions: ['status', 'root'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
      },
      livePlugins: [
        _info(id: 'serverbox.gpu', version: '0.2.0'),
        _info(id: 'serverbox.cron', version: '0.2.0'),
      ],
    );
    final dio = Dio()..httpClientAdapter = http;
    final svc = PluginService(dio: dio, ffiAdapter: ffiAdapter);
    addTearDown(svc.dispose);

    var refreshed = false;
    final container = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(svc),
        pluginsProvider.overrideWith(
          () => _FakePluginsNotifier(
            () => ffiAdapter.livePlugins,
            onRefresh: () => refreshed = true,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(pluginsProvider.future);

    Stores.setting.pluginAutoUpdate.put(true);
    // Recent timestamp must NOT skip fetching while in-memory entries are empty
    // (e.g. immediately after app restart).
    Stores.setting.pluginCatalogLastCheckedAtMs.put(
      DateTime.now().millisecondsSinceEpoch,
    );
    await container.read(pluginCatalogProvider.notifier).checkIfDue();
    expect(ffiAdapter.installedIds, ['serverbox.gpu']);
    expect(ffiAdapter.approvePermissionsArgs, [false]);
    expect(
      ffiAdapter.expectedStateArgs,
      [
        ffi.PluginExpectedInstall(
          generation: BigInt.one,
          version: '0.2.0',
          wasmDigest: '0' * 64,
        ),
      ],
    );
    expect(refreshed, isTrue);
    expect(container.read(pluginCatalogProvider).updateCount, 1);
    expect(
      container.read(pluginCatalogProvider).updates.keys,
      ['serverbox.cron'],
    );

    // Second checkIfDue inside throttle window with populated entries must not hit the network.
    final hitsBefore = http.fetchCalls;
    await container.read(pluginCatalogProvider.notifier).checkIfDue();
    expect(http.fetchCalls, hitsBefore);
  });

  test('PluginCatalogNotifier stops auto-update when disabled mid-loop and keeps throttle unset on official failure', () async {
    await openTestDb();
    addTearDown(closeTestDb);

    final aBytes = Uint8List.fromList(utf8.encode('pkg-a'));
    final bBytes = Uint8List.fromList(utf8.encode('pkg-b'));
    final aSha = crypto.sha256.convert(aBytes).toString();
    final bSha = crypto.sha256.convert(bBytes).toString();

    final failSvc = PluginService(
      dio: Dio()..httpClientAdapter = _MapHttpAdapter(const {}),
      ffiAdapter: _StubFfiAdapter(const {}),
    );
    addTearDown(failSvc.dispose);
    final failContainer = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(failSvc),
        pluginsProvider.overrideWith(() => _FakePluginsNotifier(() => const [])),
      ],
    );
    addTearDown(failContainer.dispose);
    await failContainer.read(pluginsProvider.future);
    await failContainer.read(pluginCatalogProvider.notifier).checkIfDue();
    expect(Stores.setting.pluginCatalogLastCheckedAtMs.fetch(), 0);

    final http = _MapHttpAdapter({
      Urls.pluginCatalog: _jsonBytes({
        'plugins': [
          {
            'id': 'serverbox.gpu',
            'version': '0.3.0',
            'url': 'https://cdn.example/a.fsba',
            'sha256': aSha,
            'signedBy': 'serverbox-plugin-mldsa87-2026',
          },
          {
            'id': 'serverbox.cron',
            'version': '0.3.0',
            'url': 'https://cdn.example/b.fsba',
            'sha256': bSha,
            'signedBy': 'serverbox-plugin-mldsa87-2026',
          },
        ],
      }),
      'https://cdn.example/a.fsba': aBytes,
      'https://cdn.example/b.fsba': bBytes,
    });
    final ffiAdapter = _StubFfiAdapter(
      const {
        'pkg-a': ffi.PluginPreview(
          id: 'serverbox.gpu',
          version: '0.3.0',
          title: 'GPU',
          glyph: 'memory',
          tone: 'teal',
          permissions: ['status'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
        'pkg-b': ffi.PluginPreview(
          id: 'serverbox.cron',
          version: '0.3.0',
          title: 'Cron',
          glyph: 'timer',
          tone: 'teal',
          permissions: ['status'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
      },
      livePlugins: [
        _info(id: 'serverbox.gpu', version: '0.2.0'),
        _info(id: 'serverbox.cron', version: '0.2.0'),
      ],
      onAfterList: () => Stores.setting.pluginAutoUpdate.put(false),
    );
    final svc = PluginService(
      dio: Dio()..httpClientAdapter = http,
      ffiAdapter: ffiAdapter,
    );
    addTearDown(svc.dispose);
    final container = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(svc),
        pluginsProvider.overrideWith(
          () => _FakePluginsNotifier(() => ffiAdapter.livePlugins),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(pluginsProvider.future);
    Stores.setting.pluginAutoUpdate.put(true);
    await container.read(pluginCatalogProvider.notifier).refresh(force: true);
    expect(ffiAdapter.installedIds, isEmpty);
  });

  test('PluginCatalogNotifier serializes overlapping custom source removals', () async {
    await openTestDb();
    addTearDown(closeTestDb);

    const urlA = 'https://a.example/index.json';
    const urlB = 'https://b.example/index.json';
    Stores.setting.pluginCustomCatalogUrls.put(const [urlA, urlB]);

    final svc = PluginService(
      dio: Dio()
        ..httpClientAdapter = _MapHttpAdapter({
          Urls.pluginCatalog: _jsonBytes({'plugins': const []}),
        }),
      ffiAdapter: _StubFfiAdapter(const {}),
    );
    addTearDown(svc.dispose);
    final container = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(svc),
        pluginsProvider.overrideWith(() => _FakePluginsNotifier(() => const [])),
      ],
    );
    addTearDown(container.dispose);
    await container.read(pluginsProvider.future);

    final notifier = container.read(pluginCatalogProvider.notifier);
    final loadingSnapshots = <bool>[];
    final sub = container.listen(
      pluginCatalogProvider.select((s) => s.loading),
      (_, next) => loadingSnapshots.add(next),
    );
    addTearDown(sub.close);
    await Future.wait([
      notifier.removeCustomSource(urlA, locale: 'en'),
      notifier.removeCustomSource('HTTPS://B.EXAMPLE:443/index.json', locale: 'en'),
    ]);
    expect(loadingSnapshots, contains(true));
    expect(container.read(pluginCatalogProvider).loading, isFalse);
    expect(container.read(pluginCatalogProvider).customUrls, isEmpty);
    expect(Stores.setting.pluginCustomCatalogUrls.fetch(), isEmpty);

    // Adding beyond PluginCatalog.maxCustomSources rejects cleanly without truncating.
    final full = [
      for (var i = 0; i < PluginCatalog.maxCustomSources; i++)
        'https://s$i.example/index.json',
    ];
    Stores.setting.pluginCustomCatalogUrls.put(full);
    final addedOverLimit = await notifier.addCustomSource(
      'https://overflow.example/index.json',
      locale: 'en',
    );
    expect(addedOverLimit, PluginSourceAddResult.limitReached);
    expect(Stores.setting.pluginCustomCatalogUrls.fetch(), full);

    final officialUri = Uri.parse(Urls.pluginCatalog);
    final addedOfficial = await notifier.addCustomSource(
      '${officialUri.scheme.toUpperCase()}://${officialUri.host.toUpperCase()}:443${officialUri.path}',
      locale: 'en',
    );
    expect(addedOfficial, PluginSourceAddResult.official);

    final addedDuplicate = await notifier.addCustomSource(
      full.first,
      locale: 'en',
    );
    expect(addedDuplicate, PluginSourceAddResult.duplicate);

    // Also verify disabling auto-update during inspectFsba aborts installation.
    final pkgBytes = Uint8List.fromList(utf8.encode('pkg-inspect'));
    final pkgSha = crypto.sha256.convert(pkgBytes).toString();
    final inspectAdapter = _StubFfiAdapter(
      const {
        'pkg-inspect': ffi.PluginPreview(
          id: 'serverbox.gpu',
          version: '0.3.0',
          title: 'GPU',
          glyph: 'memory',
          tone: 'teal',
          permissions: ['status'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
      },
      livePlugins: [_info(id: 'serverbox.gpu', version: '0.2.0')],
      onAfterInspect: () => Stores.setting.pluginAutoUpdate.put(false),
    );
    final inspectSvc = PluginService(
      dio: Dio()
        ..httpClientAdapter = _MapHttpAdapter({
          Urls.pluginCatalog: _jsonBytes({
            'plugins': [
              {
                'id': 'serverbox.gpu',
                'version': '0.3.0',
                'url': 'https://cdn.example/inspect.fsba',
                'sha256': pkgSha,
                'signedBy': 'serverbox-plugin-mldsa87-2026',
              },
            ],
          }),
          'https://cdn.example/inspect.fsba': pkgBytes,
        }),
      ffiAdapter: inspectAdapter,
    );
    addTearDown(inspectSvc.dispose);
    final inspectContainer = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(inspectSvc),
        pluginsProvider.overrideWith(
          () => _FakePluginsNotifier(() => inspectAdapter.livePlugins),
        ),
      ],
    );
    addTearDown(inspectContainer.dispose);
    await inspectContainer.read(pluginsProvider.future);
    Stores.setting.pluginAutoUpdate.put(true);
    await inspectContainer.read(pluginCatalogProvider.notifier).refresh(force: true);
    expect(inspectAdapter.installedIds, isEmpty);
  });

  test('PluginCatalog.computeAvailableUpdates uses first-write-wins precedence', () {
    const first = PluginCatalogEntry(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      downloadUrl: 'https://official.example/gpu.fsba',
      isOfficial: true,
    );
    const second = PluginCatalogEntry(
      id: 'serverbox.gpu',
      version: '9.9.9',
      title: 'GPU',
      downloadUrl: 'https://third.example/gpu.fsba',
      isOfficial: false,
    );
    final updates = PluginCatalog.computeAvailableUpdates(
      [_info(id: 'serverbox.gpu', version: '0.2.0')],
      const [first, second],
    );
    expect(updates['serverbox.gpu']?.version, '0.3.0');
    expect(updates['serverbox.gpu']?.isOfficial, isTrue);
  });

  test('an update this app is too old or too new for is not offered', () {
    PluginCatalogEntry entry(Map<String, Object?> range) =>
        PluginCatalogEntry.tryParse({
          'id': 'acme.notes',
          'version': '2.0.0',
          'manifest': range,
        }, Uri.parse('https://example.com/index.json'))!;
    Iterable<String> updates(PluginCatalogEntry entry, String app) =>
        PluginCatalog.computeAvailableUpdates(
          [_info(id: 'acme.notes', version: '1.0.0')],
          [entry],
          appVersion: app,
        ).keys;

    final ranged = entry({
      'minHostVersion': {'app': '1.0.2206', 'monitor': '9.0.0'},
      'maxHostVersion': {'app': '1.0.2300'},
    });
    expect(updates(ranged, '1.0.2205'), isEmpty);
    expect(updates(ranged, '1.0.2206'), ['acme.notes']);
    expect(updates(ranged, '1.0.2300'), ['acme.notes']);
    expect(updates(ranged, '1.0.2301'), isEmpty);
    expect(updates(entry(const {}), '1.0.1'), ['acme.notes']);
  });

  test('a version someone went back from is offered, not installed unasked', () {
    const signer = 'serverbox-plugin-mldsa87-2026';
    PluginCatalogEntry entry(String version) => PluginCatalogEntry(
      id: 'serverbox.gpu',
      version: version,
      title: 'GPU',
      downloadUrl: 'https://official.example/gpu.fsba',
      sha256: '0' * 64,
      signedBy: signer,
      isOfficial: true,
    );
    final back = _info(
      id: 'serverbox.gpu',
      version: '1.0.0',
      rolledBackFrom: '2.0.0',
    );
    expect(PluginCatalog.canAutoUpdate(back, entry('2.0.0')), isFalse);
    expect(PluginCatalog.canAutoUpdate(back, entry('2.0.1')), isTrue);
    expect(
      PluginCatalog.computeAvailableUpdates([back], [entry('2.0.0')]),
      isNotEmpty,
    );
    // A withdrawn plugin with pending permissions still gets replacement updates,
    // while a non-withdrawn plugin with pending permissions waits for review.
    final pendingNormal = _info(
      id: 'serverbox.gpu',
      version: '1.0.0',
      permissions: const ['status', 'metrics'],
      approvedPermissions: const ['status'],
      pendingPermissions: const ['metrics'],
    );
    final pendingRevoked = _info(
      id: 'serverbox.gpu',
      version: '1.0.0',
      permissions: const ['status', 'metrics'],
      approvedPermissions: const ['status'],
      pendingPermissions: const ['metrics'],
      revoked: 'Leaks keys',
    );
    expect(
      PluginCatalog.computeAvailableUpdates([pendingNormal], [entry('2.0.0')]),
      isEmpty,
    );
    expect(
      PluginCatalog.computeAvailableUpdates([pendingRevoked], [entry('2.0.0')]),
      isNotEmpty,
    );

    const def = BundledPluginDef(
      id: 'serverbox.gpu',
      version: '2.0.0',
      assetPath: 'gpu.fsba',
    );
    bool seeds(String? rolledBackFrom) => BundledPluginTracker.shouldSeed(
      def: def,
      dismissed: const {},
      installedVersion: '1.0.0',
      installedIsDev: false,
      installedSigner: signer,
      bundledSigner: signer,
      rolledBackFrom: rolledBackFrom,
    );
    expect(seeds('2.0.0'), isFalse);
    expect(seeds(null), isTrue);
  });

  test('only the official catalog withdraws plugins', () async {
    final index = utf8.encode(
      jsonEncode({
        'plugins': <Object?>[],
        'revocations': {'list': '{}', 'key': 'k', 'signature': 's'},
      }),
    );
    final adapter = _StubFfiAdapter(const {});
    final service = PluginService(
      ffiAdapter: adapter,
      dio: Dio()
        ..httpClientAdapter = _MapHttpAdapter({
          'https://official.example/index.json': index,
          'https://custom.example/index.json': index,
        }),
    );
    final tmp = await Directory.systemTemp.createTemp('sbm_revocations_');
    addTearDown(() => tmp.delete(recursive: true));
    await service.init(rootDir: tmp);
    await PluginCatalog.fetchAll(
      service,
      officialUrls: const [],
      customUrls: const ['https://custom.example/index.json'],
      onRevocations: service.applyRevocations,
    );
    expect(adapter.revocations, isEmpty);
    await PluginCatalog.fetchAll(
      service,
      officialUrls: const ['https://official.example/index.json'],
      onRevocations: service.applyRevocations,
    );
    expect(adapter.revocations, [
      '{"list":"{}","key":"k","signature":"s"}',
    ]);
    expect(
      () => PluginCatalog.fetchAll(
        service,
        officialUrls: const ['https://official.example/index.json'],
      ),
      throwsArgumentError,
    );
    expect(PluginCatalog.revocationsIn(utf8.encode('[]')), isNull);
    expect(PluginCatalog.revocationsIn(utf8.encode('not json')), isNull);
  });

  test('the catalog offers only what this app can run', () {
    final index = utf8.encode(
      jsonEncode([
        for (final (id, range) in const [
          ('acme.any', <String, Object?>{}),
          ('acme.fits', {
            'minHostVersion': {'app': '1.0.100'},
            'maxHostVersion': {'app': '1.0.300'},
          }),
          ('acme.elsewhere', {
            'minHostVersion': {'monitor': '99.0.0'},
          }),
          ('acme.newer', {
            'minHostVersion': {'app': '1.0.201'},
          }),
          ('acme.older', {
            'maxHostVersion': {'app': '1.0.199'},
          }),
          // As Rust refuses them (`validate_host_versions`).
          ('acme.short', {
            'minHostVersion': {'app': '1.0'},
          }),
          ('acme.beta', {
            'maxHostVersion': {'app': '1.0.300-beta.1'},
          }),
          ('acme.unknown', {
            'minHostVersion': {'desk': '1.0.0'},
          }),
          ('acme.empty', {
            'minHostVersion': {'app': '1.0.300'},
            'maxHostVersion': {'app': '1.0.100'},
          }),
          ('acme.text', {'minHostVersion': '1.0.100'}),
        ])
          {'id': id, 'version': '2.0.0', ...range},
      ]),
    );
    final entries = PluginCatalog.parseBytes(
      index,
      Uri.parse('https://example.com/index.json'),
      appVersion: '1.0.200',
    );
    expect([for (final e in entries) e.id], [
      'acme.any',
      'acme.fits',
      'acme.elsewhere',
    ]);
  });

  test('a version this app cannot run is not updated to on its own', () {
    PluginCatalogEntry entry(PluginHostVersion? min) => PluginCatalogEntry(
      id: 'serverbox.gpu',
      version: '0.3.0',
      title: 'GPU',
      downloadUrl: 'https://official.example/gpu.fsba',
      sha256: 'a' * 64,
      signedBy: 'serverbox-plugin-mldsa87-2026',
      minAppVersion: min,
      isOfficial: true,
    );
    final installed = _info(id: 'serverbox.gpu', version: '0.2.0');
    expect(PluginCatalog.canAutoUpdate(installed, entry(null)), isTrue);
    expect(
      PluginCatalog.canAutoUpdate(
        installed,
        entry(const PluginHostVersion(999, 0, 0)),
      ),
      isFalse,
    );
  });

  test('what is shown of a plugin is another state once it changes', () {
    const why = ffi.PluginTripped(
      entry: ffi.PluginExportKind.ui,
      fault: ffi.PluginFaultKind.trap,
    );
    RunnableUiPlugins bar({
      ffi.PluginTripped? tripped,
      String? revoked,
      String? previousVersion,
      String? rolledBackFrom,
      String? publisherKey,
    }) => RunnableUiPlugins([
      _info(
        id: 'acme.notes',
        version: '1.0.0',
        tripped: tripped,
        revoked: revoked,
        previousVersion: previousVersion,
        rolledBackFrom: rolledBackFrom,
        publisherKey: publisherKey,
      ),
    ]);
    expect(bar(), bar());
    for (final other in [
      bar(tripped: why),
      bar(revoked: 'Leaks keys'),
      bar(previousVersion: '0.9.0'),
      bar(rolledBackFrom: '1.1.0'),
      bar(publisherKey: 'mldsa87:aa'),
    ]) {
      expect(other, isNot(bar()));
      expect(other.hashCode, isNot(bar().hashCode));
    }
  });

  test('this app names the version pubspec.yaml does', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(pubspec, contains('\nversion: ${PluginCatalog.hostVersion}+'));
  });

  test('PluginCatalog ignores oversized SemVer components without aborting update checks', () {
    final huge = '${'9' * 40}.0.0';
    final hugePre = '1.0.0-${'9' * 40}';
    expect(PluginCatalog.isUpdateAvailable(huge, '0.1.0'), isFalse);
    expect(PluginCatalog.isUpdateAvailable('1.0.0', huge), isFalse);
    expect(PluginCatalog.isUpdateAvailable(hugePre, '1.0.0-1'), isFalse);
    expect(PluginCatalog.isUpdateAvailable('1.0.0-2', hugePre), isFalse);
    expect(PluginCatalog.isUpdateAvailable('01.0.0', '0.1.0'), isFalse);
    expect(PluginCatalog.isUpdateAvailable('1.0.0-01', '1.0.0-0'), isFalse);

    final updates = PluginCatalog.computeAvailableUpdates(
      [
        _info(id: 'serverbox.huge', version: '0.1.0'),
        _info(id: 'serverbox.gpu', version: '0.2.0'),
      ],
      [
        PluginCatalogEntry(
          id: 'serverbox.huge',
          version: huge,
          title: 'Huge',
          downloadUrl: 'https://official.example/huge.fsba',
          isOfficial: true,
        ),
        const PluginCatalogEntry(
          id: 'serverbox.gpu',
          version: '0.3.0',
          title: 'GPU',
          downloadUrl: 'https://official.example/gpu.fsba',
          isOfficial: true,
        ),
      ],
    );
    expect(updates.keys, ['serverbox.gpu']);
  });

  test('PluginCatalogNotifier bypasses throttle on locale change unless fetch fails', () async {
    await openTestDb();
    addTearDown(closeTestDb);

    var failOfficial = false;
    final http = _MapHttpAdapter(
      const {},
      onFetch: (options) async {
        if (options.uri.toString() == Urls.pluginCatalog && !failOfficial) {
          return ResponseBody.fromBytes(
            _jsonBytes({'plugins': const []}),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        return ResponseBody.fromString('error', 500);
      },
    );
    final svc = PluginService(
      dio: Dio()..httpClientAdapter = http,
      ffiAdapter: _StubFfiAdapter(const {}),
    );
    addTearDown(svc.dispose);
    final container = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(svc),
        pluginsProvider.overrideWith(() => _FakePluginsNotifier(() => const [])),
      ],
    );
    addTearDown(container.dispose);
    await container.read(pluginsProvider.future);

    final notifier = container.read(pluginCatalogProvider.notifier);
    await notifier.checkIfDue(locale: 'en');
    final afterEn = http.fetchCalls;
    await notifier.checkIfDue(locale: 'en');
    expect(http.fetchCalls, afterEn);

    await notifier.checkIfDue(locale: 'zh-CN');
    final afterZh = http.fetchCalls;
    expect(afterZh, greaterThan(afterEn));

    failOfficial = true;
    await notifier.checkIfDue(locale: 'ja');
    final afterFailedJa = http.fetchCalls;
    expect(afterFailedJa, greaterThan(afterZh));

    failOfficial = false;
    await notifier.checkIfDue(locale: 'ja');
    final afterRecoveredJa = http.fetchCalls;
    expect(afterRecoveredJa, greaterThan(afterFailedJa));

    // A failed forced refresh for the same locale must clear the throttle so
    // the next checkIfDue retries immediately.
    failOfficial = true;
    await notifier.refresh(force: true, locale: 'ja');
    final afterForcedFailJa = http.fetchCalls;
    expect(afterForcedFailJa, greaterThan(afterRecoveredJa));

    failOfficial = false;
    await notifier.checkIfDue(locale: 'ja');
    expect(http.fetchCalls, greaterThan(afterForcedFailJa));
  });

  test('PluginBackup.restoreSnapshot supersedes an in-flight catalog refresh', () async {
    await openTestDb();
    addTearDown(closeTestDb);

    const oldUrl = 'https://old.example/index.json';
    const restoredUrl = 'https://restored.example/index.json';
    Stores.setting.pluginCustomCatalogUrls.put(const [oldUrl]);

    final staleStarted = Completer<void>();
    final releaseStale = Completer<void>();
    var releasedOnce = false;
    final http = _MapHttpAdapter(
      const {},
      onFetch: (options) async {
        final url = options.uri.toString();
        if (url == Urls.pluginCatalog) {
          return ResponseBody.fromBytes(
            _jsonBytes({'plugins': const []}),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        if (url == oldUrl && !releasedOnce) {
          releasedOnce = true;
          staleStarted.complete();
          await releaseStale.future;
          return ResponseBody.fromBytes(
            _jsonBytes({
              'plugins': [
                {
                  'id': 'acme.stale',
                  'version': '1.0.0',
                  'url': 'https://old.example/stale.fsba',
                },
              ],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        if (url == restoredUrl) {
          return ResponseBody.fromBytes(
            _jsonBytes({
              'plugins': [
                {
                  'id': 'acme.restored',
                  'version': '2.0.0',
                  'url': 'https://restored.example/restored.fsba',
                },
              ],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        return ResponseBody.fromString('not found', 404);
      },
    );
    final svc = PluginService(
      dio: Dio()..httpClientAdapter = http,
      ffiAdapter: _StubFfiAdapter(const {}),
    );
    addTearDown(svc.dispose);
    final container = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(svc),
        pluginsProvider.overrideWith(() => _FakePluginsNotifier(() => const [])),
      ],
    );
    addTearDown(container.dispose);
    await container.read(pluginsProvider.future);

    final firstRefresh = container
        .read(pluginCatalogProvider.notifier)
        .refresh(force: true, locale: 'en');
    await staleStarted.future;

    final tmpDir = Directory.systemTemp.createTempSync('sb_catalog_restore_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));
    await PluginBackup.restoreSnapshot(
      const {
        'schema': 1,
        'updatedAtMs': 9999999999999,
        'customCatalogUrls': [restoredUrl],
        'autoUpdate': true,
      },
      force: true,
      rootDir: tmpDir,
    );
    releaseStale.complete();
    await firstRefresh;
    while (container.read(pluginCatalogProvider).loading) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    final finalState = container.read(pluginCatalogProvider);
    expect(finalState.customUrls, [restoredUrl]);
    expect(finalState.autoUpdate, isTrue);
    expect(finalState.entries.map((e) => e.id), ['acme.restored']);
  });

  test('PluginCatalogNotifier skips superseded auto-update and continues remaining entries', () async {
    await openTestDb();
    addTearDown(closeTestDb);

    final aBytes = Uint8List.fromList(utf8.encode('sup-a'));
    final bBytes = Uint8List.fromList(utf8.encode('sup-b'));
    final aSha = crypto.sha256.convert(aBytes).toString();
    final bSha = crypto.sha256.convert(bBytes).toString();

    final ffiAdapter = _StubFfiAdapter(
      const {
        'sup-a': ffi.PluginPreview(
          id: 'serverbox.gpu',
          version: '0.3.0',
          title: 'GPU',
          glyph: 'memory',
          tone: 'teal',
          permissions: ['status'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
        'sup-b': ffi.PluginPreview(
          id: 'serverbox.cron',
          version: '0.3.0',
          title: 'Cron',
          glyph: 'timer',
          tone: 'teal',
          permissions: ['status'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
      },
      livePlugins: [
        _info(id: 'serverbox.gpu', version: '0.2.0'),
        _info(id: 'serverbox.cron', version: '0.2.0'),
      ],
      supersedeIds: {'serverbox.gpu'},
    );
    final svc = PluginService(
      dio: Dio()
        ..httpClientAdapter = _MapHttpAdapter({
          Urls.pluginCatalog: _jsonBytes({
            'plugins': [
              {
                'id': 'serverbox.gpu',
                'version': '0.3.0',
                'url': 'https://cdn.example/sup-a.fsba',
                'sha256': aSha,
                'signedBy': 'serverbox-plugin-mldsa87-2026',
              },
              {
                'id': 'serverbox.cron',
                'version': '0.3.0',
                'url': 'https://cdn.example/sup-b.fsba',
                'sha256': bSha,
                'signedBy': 'serverbox-plugin-mldsa87-2026',
              },
            ],
          }),
          'https://cdn.example/sup-a.fsba': aBytes,
          'https://cdn.example/sup-b.fsba': bBytes,
        }),
      ffiAdapter: ffiAdapter,
    );
    addTearDown(svc.dispose);
    var refreshCount = 0;
    final container = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(svc),
        pluginsProvider.overrideWith(
          () => _FakePluginsNotifier(
            () => ffiAdapter.livePlugins,
            onRefresh: () => refreshCount++,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(pluginsProvider.future);
    Stores.setting.pluginAutoUpdate.put(true);
    await container.read(pluginCatalogProvider.notifier).refresh(force: true);
    expect(ffiAdapter.installedIds, ['serverbox.cron']);
    expect(refreshCount, 1);

    // When every auto-update candidate is superseded, pluginsProvider.refresh is skipped.
    final onlySuperseded = _StubFfiAdapter(
      const {
        'sup-a': ffi.PluginPreview(
          id: 'serverbox.gpu',
          version: '0.3.0',
          title: 'GPU',
          glyph: 'memory',
          tone: 'teal',
          permissions: ['status'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
      },
      livePlugins: [_info(id: 'serverbox.gpu', version: '0.2.0')],
      supersedeIds: {'serverbox.gpu'},
    );
    final svc2 = PluginService(
      dio: Dio()
        ..httpClientAdapter = _MapHttpAdapter({
          Urls.pluginCatalog: _jsonBytes({
            'plugins': [
              {
                'id': 'serverbox.gpu',
                'version': '0.3.0',
                'url': 'https://cdn.example/sup-a.fsba',
                'sha256': aSha,
                'signedBy': 'serverbox-plugin-mldsa87-2026',
              },
            ],
          }),
          'https://cdn.example/sup-a.fsba': aBytes,
        }),
      ffiAdapter: onlySuperseded,
    );
    addTearDown(svc2.dispose);
    var refreshCount2 = 0;
    final container2 = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(svc2),
        pluginsProvider.overrideWith(
          () => _FakePluginsNotifier(
            () => onlySuperseded.livePlugins,
            onRefresh: () => refreshCount2++,
          ),
        ),
      ],
    );
    addTearDown(container2.dispose);
    await container2.read(pluginsProvider.future);
    await container2.read(pluginCatalogProvider.notifier).refresh(force: true);
    expect(onlySuperseded.installedIds, isEmpty);
    expect(refreshCount2, 0);
  });

  group('BLAKE3 catalog digest verification', () {
    test('parseBytes accepts blake3-only official entries and rejects malformed blake3', () {
      final base = Uri.parse('https://serverbox.lollipopkit.com/plugins/index.json');
      final goodB3 = 'b' * 64;
      final raw = _jsonBytes({
        'plugins': [
          {
            'id': 'serverbox.battery',
            'version': '0.3.0',
            'url': 'serverbox.battery-0.3.0.fsba',
            'blake3': goodB3,
            'signedBy': 'serverbox-plugin-mldsa87-2026',
          },
          {
            'id': 'serverbox.gpu',
            'version': '0.3.0',
            'url': 'serverbox.gpu-0.3.0.fsba',
            'blake3': 'not-hex',
            'signedBy': 'serverbox-plugin-mldsa87-2026',
          },
        ],
      });
      final entries = PluginCatalog.parseBytes(
        raw,
        base,
        requireOfficialSignature: true,
        isOfficial: true,
      );
      expect(entries, hasLength(1));
      expect(entries.single.id, 'serverbox.battery');
      expect(entries.single.blake3, goodB3);
      expect(entries.single.sha256, isNull);
      expect(entries.single.hasIntegrityDigest, isTrue);
      expect(
        PluginCatalog.canAutoUpdate(
          _info(id: 'serverbox.battery', version: '0.2.0'),
          entries.single,
        ),
        isTrue,
      );

      const blankDigestEntry = PluginCatalogEntry(
        id: 'serverbox.battery',
        version: '0.3.0',
        title: 'Battery',
        downloadUrl: 'https://serverbox.lollipopkit.com/plugins/a.fsba',
        blake3: '   ',
        sha256: '',
      );
      expect(blankDigestEntry.hasIntegrityDigest, isFalse);
    });

    test('downloadAndVerify checks blake3 and rejects tampered bytes', () async {
      final payload = Uint8List.fromList(utf8.encode('fake-fsba-payload'));
      final goodB3 = blake3HexDart(payload);
      final svc = PluginService(
        dio: Dio()
          ..httpClientAdapter = _MapHttpAdapter({
            'https://cdn.example/pkg.fsba': payload,
          }),
        ffiAdapter: _StubFfiAdapter(const {}),
      );
      addTearDown(svc.dispose);

      final good = PluginCatalogEntry(
        id: 'serverbox.battery',
        version: '0.3.0',
        title: 'Battery',
        downloadUrl: 'https://cdn.example/pkg.fsba',
        blake3: goodB3,
      );
      expect(await PluginCatalog.downloadAndVerify(svc, good), payload);

      final bad = PluginCatalogEntry(
        id: 'serverbox.battery',
        version: '0.3.0',
        title: 'Battery',
        downloadUrl: 'https://cdn.example/pkg.fsba',
        blake3: '0' * 64,
      );
      await expectLater(
        () => PluginCatalog.downloadAndVerify(svc, bad),
        throwsA(isA<PluginCatalogDigestMismatchException>()),
      );

      // Uppercase BLAKE3 hex is normalized; dual-digest rejects when either mismatches.
      final upperGood = PluginCatalogEntry(
        id: 'serverbox.battery',
        version: '0.3.0',
        title: 'Battery',
        downloadUrl: 'https://cdn.example/pkg.fsba',
        blake3: goodB3.toUpperCase(),
        sha256: crypto.sha256.convert(payload).toString().toUpperCase(),
      );
      expect(await PluginCatalog.downloadAndVerify(svc, upperGood), payload);

      final mismatchSha = PluginCatalogEntry(
        id: 'serverbox.battery',
        version: '0.3.0',
        title: 'Battery',
        downloadUrl: 'https://cdn.example/pkg.fsba',
        blake3: goodB3,
        sha256: '0' * 64,
      );
      await expectLater(
        () => PluginCatalog.downloadAndVerify(svc, mismatchSha),
        throwsA(isA<PluginCatalogDigestMismatchException>()),
      );
    });
  });

  test('canAutoUpdate and canAutoUpdatePreview allow one-way retired first-party key migration', () {
    final retiredInstalled = _info(
      id: 'serverbox.cron',
      version: '0.2.3',
      signer: 'serverbox-2026',
      approvedPermissions: const ['status'],
    );
    final mldsaEntrySameVer = PluginCatalogEntry(
      id: 'serverbox.cron',
      title: 'Cron',
      version: '0.2.3',
      downloadUrl: 'https://example.com/serverbox.cron.fsba',
      sha256: 'a' * 64,
      signedBy: 'serverbox-plugin-mldsa87-2026',
      isOfficial: true,
    );
    final retiredEntryNewVer = PluginCatalogEntry(
      id: 'serverbox.cron',
      title: 'Cron',
      version: '0.3.0',
      downloadUrl: 'https://example.com/serverbox.cron.fsba',
      sha256: 'a' * 64,
      signedBy: 'serverbox-2026',
      isOfficial: true,
    );
    expect(
      PluginCatalog.canAutoUpdate(retiredInstalled, mldsaEntrySameVer),
      isTrue,
    );
    expect(
      PluginCatalog.canAutoUpdate(retiredInstalled, retiredEntryNewVer),
      isFalse,
    );
    const mldsaPreviewSameVer = ffi.PluginPreview(
      id: 'serverbox.cron',
      version: '0.2.3',
      title: 'Cron',
      glyph: 'schedule',
      tone: 'sky',
      permissions: ['status'],
      execAllow: [],
      httpAllow: [],
      os: ['linux'],
      signer: 'serverbox-plugin-mldsa87-2026',
      hasWebUi: false,
    );
    const retiredPreviewNewVer = ffi.PluginPreview(
      id: 'serverbox.cron',
      version: '0.3.0',
      title: 'Cron',
      glyph: 'schedule',
      tone: 'sky',
      permissions: ['status'],
      execAllow: [],
      httpAllow: [],
      os: ['linux'],
      signer: 'serverbox-2026',
      hasWebUi: false,
    );
    expect(
      PluginCatalog.canAutoUpdatePreview(retiredInstalled, mldsaPreviewSameVer),
      isTrue,
    );
    expect(
      PluginCatalog.canAutoUpdatePreview(retiredInstalled, retiredPreviewNewVer),
      isFalse,
    );
  });

  test('PluginCatalogNotifier.refresh reaches same-version retired-key trust migration without polluting UI updates', () async {
    await openTestDb();
    addTearDown(closeTestDb);

    final pkgBytes = Uint8List.fromList(utf8.encode('migrated-same-version'));
    final pkgSha = crypto.sha256.convert(pkgBytes).toString();
    final adapter = _StubFfiAdapter(
      const {
        'migrated-same-version': ffi.PluginPreview(
          id: 'serverbox.cron',
          version: '0.2.3',
          title: 'Cron',
          glyph: 'schedule',
          tone: 'sky',
          permissions: ['status'],
          execAllow: [],
          httpAllow: [],
          os: ['linux'],
          signer: 'serverbox-plugin-mldsa87-2026',
          hasWebUi: false,
        ),
      },
      livePlugins: [
        _info(
          id: 'serverbox.cron',
          version: '0.2.3',
          signer: 'serverbox-2026',
        ),
      ],
    );
    final svc = PluginService(
      dio: Dio()
        ..httpClientAdapter = _MapHttpAdapter({
          Urls.pluginCatalog: _jsonBytes({
            'plugins': [
              {
                'id': 'serverbox.cron',
                'version': '0.2.3',
                'url': 'https://cdn.example/cron-0.2.3.fsba',
                'sha256': pkgSha,
                'signedBy': 'serverbox-plugin-mldsa87-2026',
              },
            ],
          }),
          'https://cdn.example/cron-0.2.3.fsba': pkgBytes,
        }),
      ffiAdapter: adapter,
    );
    addTearDown(svc.dispose);

    var refreshCount = 0;
    final container = ProviderContainer(
      overrides: [
        pluginServiceProvider.overrideWithValue(svc),
        pluginsProvider.overrideWith(
          () => _FakePluginsNotifier(
            () => adapter.livePlugins,
            onRefresh: () => refreshCount++,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(pluginsProvider.future);
    Stores.setting.pluginAutoUpdate.put(true);
    await container.read(pluginCatalogProvider.notifier).refresh(force: true);

    expect(
      container.read(pluginCatalogProvider).updates,
      isEmpty,
      reason: 'same-version trust migration must not appear as a UI version update',
    );
    expect(adapter.installedIds, ['serverbox.cron']);
    expect(refreshCount, 1);
  });

  test('PluginCatalog throws typed PluginCatalogInvalidException for empty URLs and malformed JSON', () async {
    final svc = PluginService(ffiAdapter: _StubFfiAdapter(const {}));
    addTearDown(svc.dispose);
    await expectLater(
      () => PluginCatalog.fetchWithFallback(svc, const []),
      throwsA(isA<PluginCatalogInvalidException>()),
    );
    final base = Uri.parse('https://plugins.example.com/index.json');
    expect(
      () => PluginCatalog.parseBytes(utf8.encode('{bad json'), base),
      throwsA(isA<PluginCatalogInvalidException>()),
    );
    expect(
      () => PluginCatalog.parseBytes(utf8.encode('{"unexpected": 1}'), base),
      throwsA(isA<PluginCatalogInvalidException>()),
    );
  });
}
