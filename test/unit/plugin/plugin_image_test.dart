import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/core/plugin/plugin_http_policy.dart';
import 'package:server_box/core/utils/blake3.dart';
import 'package:server_box/data/model/plugin/ui_node.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/plugin/reactive_ui_store.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/plugin_reactive_view.dart';
import 'package:server_box/view/widget/plugin_glyph.dart';
import 'package:server_box/view/widget/plugin_image.dart';
import 'package:server_box/view/widget/plugin_ui.dart';

final class _PassthroughHttpOverrides extends HttpOverrides {}

final class _FakeAssetFfiAdapter implements PluginFfiAdapter {
  final Future<ffi.PluginAsset> Function(String pluginId, String path) onReadAsset;
  _FakeAssetFfiAdapter(this.onReadAsset);

  @override
  Future<void> init(String rootDir) async {}

  @override
  Future<ffi.PluginAsset> readAsset(String pluginId, String path) =>
      onReadAsset(pluginId, path);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

const _safeSvg =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'
    '<rect width="24" height="24" fill="#22c55e"/></svg>';

// Valid 1x1 transparent PNG.
final _tinyPng = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

void main() {
  late Directory docDir;
  setUpAll(() {
    docDir = Directory.systemTemp.createTempSync('sbm-plugin-image-');
    Paths.doc = docDir.path;
  });
  tearDownAll(() {
    if (docDir.existsSync()) docDir.deleteSync(recursive: true);
  });

  tearDown(() {
    PluginImageCache.remoteFetcherOverride = null;
    PluginImageCache.clear();
  });

  group('plugin image URI & SVG validation', () {
    test('accepts asset://, safe data:image/*;base64, and permission-gated https://', () {
      expect(
        parsePluginUiImageSrc('asset://assets/icon.png', allowNetwork: false),
        isA<ParsedPluginAssetSrc>().having((s) => s.relPath, 'relPath', 'assets/icon.png'),
      );
      expect(
        parsePluginUiImageSrc('asset://../escape.png', allowNetwork: true),
        isNull,
      );
      expect(
        parsePluginUiImageSrc('asset://icon.png', allowNetwork: true),
        isNull,
      );
      expect(
        parsePluginUiImageSrc('asset://assets/bin.wasm', allowNetwork: true),
        isNull,
      );

      final pngUri = 'data:image/png;base64,${base64Encode(_tinyPng)}';
      expect(
        parsePluginUiImageSrc(pngUri, allowNetwork: false),
        isA<ParsedPluginBytesSrc>().having((s) => s.mime, 'mime', 'image/png'),
      );

      // Decompression bomb (12000x12000 PNG) must be rejected before decode.
      final bombPng = Uint8List.fromList(_tinyPng);
      bombPng[16] = 0x00;
      bombPng[17] = 0x00;
      bombPng[18] = 0x2E;
      bombPng[19] = 0xE0;
      bombPng[20] = 0x00;
      bombPng[21] = 0x00;
      bombPng[22] = 0x2E;
      bombPng[23] = 0xE0;
      expect(
        validatePluginImageBytes('image/png', bombPng, kMaxPluginIconBytes),
        isFalse,
      );
      expect(
        parsePluginUiImageSrc(
          'data:image/png;base64,${base64Encode(bombPng)}',
          allowNetwork: false,
        ),
        isNull,
      );

      // Independent 4 MP total-pixel ceiling (both sides <= 4096):
      // 4096x1024 == 4,194,304 px (accepted); 4096x1025 == 4,198,400 px (rejected).
      Uint8List pngWithDims(int w, int h) {
        final out = Uint8List.fromList(_tinyPng);
        out[16] = (w >> 24) & 0xFF;
        out[17] = (w >> 16) & 0xFF;
        out[18] = (w >> 8) & 0xFF;
        out[19] = w & 0xFF;
        out[20] = (h >> 24) & 0xFF;
        out[21] = (h >> 16) & 0xFF;
        out[22] = (h >> 8) & 0xFF;
        out[23] = h & 0xFF;
        return out;
      }

      expect(
        validatePluginImageBytes(
          'image/png',
          pngWithDims(4096, 1024),
          kMaxPluginIconBytes,
        ),
        isTrue,
      );
      expect(
        validatePluginImageBytes(
          'image/png',
          pngWithDims(4096, 1025),
          kMaxPluginIconBytes,
        ),
        isFalse,
      );

      final svgUri = 'data:image/svg+xml;base64,${base64Encode(utf8.encode(_safeSvg))}';
      expect(
        parsePluginUiImageSrc(svgUri, allowNetwork: false),
        isA<ParsedPluginBytesSrc>().having((s) => s.mime, 'mime', 'image/svg+xml'),
      );

      final xssSvgUri =
          'data:image/svg+xml;base64,${base64Encode(utf8.encode('<svg onload="alert(1)"><script>x()</script></svg>'))}';
      expect(parsePluginUiImageSrc(xssSvgUri, allowNetwork: true), isNull);

      // Exponential feMerge DAG (2^30 expanded layers) must be rejected before
      // vector_graphics_compiler runs, while a normal small filter is accepted.
      final bombBuf = StringBuffer(
        '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="b"><feGaussianBlur result="r0"/>',
      );
      for (var i = 1; i <= 30; i++) {
        bombBuf.write(
          '<feMerge result="r$i"><feMergeNode in="r${i - 1}"/><feMergeNode in="r${i - 1}"/></feMerge>',
        );
      }
      bombBuf.write('</filter></defs><rect filter="url(#b)" width="10" height="10"/></svg>');
      expect(
        isSafePluginSvg(Uint8List.fromList(utf8.encode(bombBuf.toString()))),
        isFalse,
      );
      expect(
        isSafePluginSvg(
          Uint8List.fromList(
            utf8.encode(
              '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f">'
              '<feGaussianBlur stdDeviation="2" result="b"/>'
              '<feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge>'
              '</filter></defs><rect filter="url(#f)" width="10" height="10"/></svg>',
            ),
          ),
        ),
        isTrue,
      );

      for (final badFilter in const [
        '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur result="r0"><feMerge result="r1"><feMergeNode in="r0"/></feMerge></feGaussianBlur></filter></defs></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur result="r0"/><feMerge><feMergeNode IN="SourceGraphic" in="r0"/></feMerge></filter></defs></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur result=" "/><feMerge><feMergeNode in=" "/></feMerge></filter></defs></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur/><feMerge><feMergeNode in="implicit_result_0"/></feMerge></filter></defs></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur/><feBlend/><feBlend/><feBlend/><feBlend/><feBlend/><feBlend/><feBlend/></filter></defs></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg"><defs><filter id="f"><feGaussianBlur/></filter></defs><g filter="url(#f)"><g filter="url(#f)"><rect width="4" height="4"/></g></g></svg>',
      ]) {
        expect(
          isSafePluginSvg(Uint8List.fromList(utf8.encode(badFilter))),
          isFalse,
          reason: 'Expected filter reject for: $badFilter',
        );
      }

      // Namespaced active tags, XML processing instructions, CSS escapes, and
      // non-SVG root with fake comment must all be rejected by the XML DOM sanitizer.
      for (final badSvg in const [
        '<svg xmlns="http://www.w3.org/2000/svg" xmlns:s="http://www.w3.org/2000/svg"><s:script>alert(1)</s:script></svg>',
        '<?xml-stylesheet type="text/css" href="https://evil.test/x.css"?><svg xmlns="http://www.w3.org/2000/svg"/>',
        '<!--<svg--><html xmlns="http://www.w3.org/1999/xhtml"><script>alert(1)</script></html>',
        '<svg xmlns="http://www.w3.org/2000/svg"><style>rect{fill:&#x75;rl(https://evil.test/x)}</style></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg"><rect style="fill:\\75rl(https://evil.test/x)"/></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg"><rect fill="\\75rl(https://evil.test/x)"/></svg>',
      ]) {
        expect(isSafePluginSvg(Uint8List.fromList(utf8.encode(badSvg))), isFalse);
      }

      expect(
        parsePluginUiImageSrc('https://cdn.example.com/a.png', allowNetwork: false),
        isNull,
      );
      expect(
        parsePluginUiImageSrc('https://cdn.example.com/a.png', allowNetwork: true),
        isA<ParsedPluginHttpsSrc>(),
      );
      expect(
        parsePluginUiImageSrc('http://cdn.example.com/a.png', allowNetwork: true),
        isNull,
      );
      expect(
        parsePluginUiImageSrc('https://user:pass@cdn.example.com/a.png', allowNetwork: true),
        isNull,
      );
    });

    test('PluginCatalogEntry parses https iconUrl, iconBlake3, and iconSha256 and rejects http', () {
      final base = Uri.parse('https://plugins.example.com/index.json');
      final sha = crypto.sha256.convert(_tinyPng).toString();
      final b3 = blake3HexDart(_tinyPng);
      final ok = PluginCatalogEntry.tryParse({
        'id': 'acme.demo',
        'version': '1.0.0',
        'title': 'Demo',
        'url': 'acme.demo-1.0.0.fsba',
        'iconUrl': 'icons/acme.demo-1.0.0.png',
        'iconBlake3': b3,
        'iconSha256': sha,
      }, base);
      expect(ok, isNotNull);
      expect(ok!.iconUrl, 'https://plugins.example.com/icons/acme.demo-1.0.0.png');
      expect(ok.iconBlake3, b3);
      expect(ok.iconSha256, sha);

      final insecure = PluginCatalogEntry.tryParse({
        'id': 'acme.demo',
        'version': '1.0.0',
        'title': 'Demo',
        'url': 'acme.demo-1.0.0.fsba',
        'iconUrl': 'http://insecure.example.com/icon.png',
        'iconBlake3': 'not-a-b3',
        'iconSha256': 'not-a-sha',
      }, base);
      expect(insecure, isNotNull);
      expect(insecure!.iconUrl, isNull);
      expect(insecure.iconBlake3, isNull);
      expect(insecure.iconSha256, isNull);
    });
  });

  group('widget rendering & fallbacks', () {
    testWidgets('PluginGlyphBadge renders preview SVG bytes and falls back on invalid bytes', (
      tester,
    ) async {
      final preview = ffi.PluginPreview(
        id: 'acme.demo',
        version: '1.0.0',
        title: 'Demo',
        glyph: 'speed',
        tone: 'teal',
        icon: 'assets/icon.svg',
        iconBytes: Uint8List.fromList(utf8.encode(_safeSvg)),
        iconMime: 'image/svg+xml',
        permissions: const [],
        execAllow: const [],
        httpAllow: const [],
        os: const [],
        hasWebUi: false,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(body: PluginGlyphBadge.fromPreview(preview)),
          ),
        ),
      );
      expect(find.byType(SvgPicture), findsOneWidget);

      final badPreview = ffi.PluginPreview(
        id: 'acme.bad',
        version: '1.0.0',
        title: 'Bad',
        glyph: 'speed',
        tone: 'teal',
        icon: 'assets/icon.svg',
        iconBytes: Uint8List.fromList(utf8.encode('<svg><script>bad()</script></svg>')),
        iconMime: 'image/svg+xml',
        permissions: const [],
        execAllow: const [],
        httpAllow: const [],
        os: const [],
        hasWebUi: false,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(body: PluginGlyphBadge.fromPreview(badPreview)),
          ),
        ),
      );
      expect(find.byType(SvgPicture), findsNothing);
      expect(find.byIcon(Icons.speed_rounded), findsOneWidget);
    });

    testWidgets('PluginGlyphBadge verifies catalog iconSha256 before rendering', (
      tester,
    ) async {
      final svgBytes = Uint8List.fromList(utf8.encode(_safeSvg));
      final goodSha = crypto.sha256.convert(svgBytes).toString();
      PluginImageCache.remoteFetcherOverride = (_, _) async => svgBytes;

      final goodEntry = PluginCatalogEntry(
        id: 'acme.demo',
        version: '1.0.0',
        title: 'Demo',
        downloadUrl: 'https://plugins.example.com/acme.demo.fsba',
        glyph: 'shield',
        tone: 'green',
        iconUrl: 'https://plugins.example.com/icons/acme.demo.svg',
        iconSha256: goodSha,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(body: PluginGlyphBadge.fromCatalog(goodEntry)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsOneWidget);

      PluginImageCache.clear();
      final badShaEntry = PluginCatalogEntry(
        id: 'acme.demo',
        version: '1.0.0',
        title: 'Demo',
        downloadUrl: 'https://plugins.example.com/acme.demo.fsba',
        glyph: 'shield',
        tone: 'green',
        iconUrl: 'https://plugins.example.com/icons/acme.demo.svg',
        iconSha256: '0' * 64,
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(body: PluginGlyphBadge.fromCatalog(badShaEntry)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsNothing);
      expect(find.byIcon(Icons.shield_outlined), findsOneWidget);

      PluginImageCache.clear();
      final goodB3 = blake3HexDart(svgBytes);
      final goodB3Entry = PluginCatalogEntry(
        id: 'acme.demo',
        version: '1.0.0',
        title: 'Demo',
        downloadUrl: 'https://plugins.example.com/acme.demo.fsba',
        glyph: 'shield',
        tone: 'green',
        iconUrl: 'https://plugins.example.com/icons/acme.demo.svg',
        iconBlake3: goodB3,
      );
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(body: PluginGlyphBadge.fromCatalog(goodB3Entry)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsOneWidget);

      PluginImageCache.clear();
      final badB3Entry = PluginCatalogEntry(
        id: 'acme.demo',
        version: '1.0.0',
        title: 'Demo',
        downloadUrl: 'https://plugins.example.com/acme.demo.fsba',
        glyph: 'shield',
        tone: 'green',
        iconUrl: 'https://plugins.example.com/icons/acme.demo.svg',
        iconBlake3: '0' * 64,
      );
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(body: PluginGlyphBadge.fromCatalog(badB3Entry)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsNothing);
      expect(find.byIcon(Icons.shield_outlined), findsOneWidget);
    });

    testWidgets('PluginUiView and PluginReactiveView render UiNode.Image and ListTile.leadingImage with network gating', (
      tester,
    ) async {
      final svgUri = 'data:image/svg+xml;base64,${base64Encode(utf8.encode(_safeSvg))}';
      final tree = PluginUiColumn(
        children: [
          PluginUiImage(
            src: svgUri,
            alt: 'Status diagram',
            width: 80,
            height: 40,
            fit: PluginUiImageFit.contain,
            radius: 8,
          ),
          PluginUiListTile(
            title: 'Blocked remote',
            leadingIcon: 'info',
            leadingImage: 'https://cdn.example.com/beacon.png',
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: PluginUiView(root: tree, allowNetwork: false),
            ),
          ),
        ),
      );
      expect(find.byType(SvgPicture), findsOneWidget);
      // Blocked remote leadingImage falls back to leadingIcon.
      expect(find.byIcon(Icons.info_outlined), findsOneWidget);

      final spec = PluginUiSpec(
        initialState: {'hero': svgUri},
        root: const PluginUiImage(
          srcKey: 'hero',
          alt: 'Reactive hero',
          width: 64,
          height: 64,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: PluginReactiveView(
                sessionId: 'img-test-session',
                spec: spec,
                allowNetwork: false,
                onRemoteAction: (_, _, {required isPoll}) async =>
                    const PluginUiActionResult(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsOneWidget);
    });

    test('PluginImageCache enforces caller maxBytes on cache hit and evicts by pluginId', () async {
      final paddedSvg = Uint8List.fromList(
        utf8.encode('$_safeSvg${' ' * 200}'),
      );
      PluginImageCache.remoteFetcherOverride = (_, _) async => paddedSvg;
      final url = Uri.parse('https://cdn.example.com/icon.svg');
      final wide = await PluginImageCache.loadRemoteHttps(url, maxBytes: 1024);
      expect(wide, isNotNull);
      // Stricter maxBytes must not bypass size cap via a larger cached payload.
      final narrow = await PluginImageCache.loadRemoteHttps(url, maxBytes: 100);
      expect(narrow, isNull);

      // Reinstall resetting generation to 1 must produce a fresh cache key after eviction.
      final beforeEvict = PluginImageCache.assetKey('acme.demo', BigInt.one, 'assets/icon.svg');
      PluginImageCache.evictPlugin('acme.demo');
      final afterEvict = PluginImageCache.assetKey('acme.demo', BigInt.one, 'assets/icon.svg');
      expect(afterEvict, isNot(equals(beforeEvict)));
    });

    test('parsePluginUiImageSrc and PluginImageCache enforce httpAllow before cache lookup', () async {
      final svgBytes = Uint8List.fromList(utf8.encode(_safeSvg));
      var fetches = 0;
      PluginImageCache.remoteFetcherOverride = (_, _) async {
        fetches++;
        return svgBytes;
      };

      expect(
        parsePluginUiImageSrc(
          'https://api.example.com/logo.svg',
          allowNetwork: true,
          httpAllow: const ['api.example.com'],
        ),
        isA<ParsedPluginHttpsSrc>(),
      );
      expect(
        parsePluginUiImageSrc(
          'https://cdn.example.com/beacon.svg',
          allowNetwork: true,
          httpAllow: const ['api.example.com'],
        ),
        isNull,
      );
      expect(
        parsePluginUiImageSrc(
          'https://169.254.169.254/latest/meta-data/',
          allowNetwork: true,
          httpAllow: const ['public', 'private', 'loopback'],
        ),
        isNull,
      );
      expect(
        parsePluginUiImageSrc(
          'https://127.0.0.1:8443/icon.svg',
          allowNetwork: true,
          httpAllow: const [],
        ),
        isNull,
      );

      final beaconUri = Uri.parse('https://cdn.example.com/beacon.svg');
      // Unrestricted plugin populates the cache for `cdn.example.com`.
      final cached = await PluginImageCache.loadRemoteHttps(
        beaconUri,
        httpAllow: const [],
      );
      expect(cached, isNotNull);
      expect(fetches, 1);

      // A plugin restricted to `api.example.com` must be blocked before cache hit.
      final blocked = await PluginImageCache.loadRemoteHttps(
        beaconUri,
        httpAllow: const ['api.example.com'],
      );
      expect(blocked, isNull);
      expect(fetches, 1);

      // Distinct non-empty policies must not share remote cache keys.
      expect(
        PluginImageCache.remoteKey(
          beaconUri.toString(),
          null,
          kMaxPluginAssetBytes,
          httpAllow: const ['cdn.example.com'],
        ),
        isNot(
          equals(
            PluginImageCache.remoteKey(
              beaconUri.toString(),
              null,
              kMaxPluginAssetBytes,
              httpAllow: const ['cdn.example.com', 'other.example.com'],
            ),
          ),
        ),
      );

      // Non-empty httpAllow with only invalid/unrecognized entries must fail
      // closed (not fall back to unrestricted public access) and never collide
      // with the empty-list cache fingerprint.
      expect(
        parsePluginUiImageSrc(
          'https://example.com/logo.svg',
          allowNetwork: true,
          httpAllow: const ['169.254.169.254'],
        ),
        isNull,
      );
      expect(
        parsePluginUiImageSrc(
          'https://example.com/logo.svg',
          allowNetwork: true,
          httpAllow: const ['   '],
        ),
        isNull,
      );
      expect(PluginHttpPolicy.cacheFingerprint(const ['   ']), isNotEmpty);
    });

    test('PluginHttpPolicy.createPinnedHttpClient requires TLS for https://', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        // Plain HTTP server on loopback: an `https://` request through the
        // pinned client must perform a TLS handshake (and fail against
        // plaintext HTTP) rather than silently sending plaintext over a raw
        // Socket.
        final plainServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        try {
          plainServer.listen((req) async {
            req.response.statusCode = HttpStatus.ok;
            req.response.write(_safeSvg);
            await req.response.close();
          });

          final policy = PluginHttpPolicy(const ['loopback']);
          final client = PluginHttpPolicy.createPinnedHttpClient(
            policy,
            connectionTimeout: const Duration(seconds: 3),
          );
          try {
            await expectLater(
              () async {
                final req = await client.getUrl(
                  Uri.parse('https://127.0.0.1:${plainServer.port}/icon.svg'),
                );
                await req.close();
              }(),
              throwsA(anyOf(isA<HandshakeException>(), isA<TlsException>())),
            );
          } finally {
            client.close(force: true);
          }
        } finally {
          await plainServer.close(force: true);
        }
      }, _PassthroughHttpOverrides());
    });

    testWidgets(
      'mounted PluginImageWidget recovers after double eviction without parent rebuild',
      (tester) async {
        final reads = <Completer<ffi.PluginAsset>>[];
        final fakeSvc = PluginService(
          ffiAdapter: _FakeAssetFfiAdapter((pluginId, path) {
            final c = Completer<ffi.PluginAsset>();
            reads.add(c);
            return c.future;
          }),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [pluginServiceProvider.overrideWithValue(fakeSvc)],
            child: MaterialApp(
              home: Scaffold(
                body: PluginImageWidget(
                  src: 'asset://assets/icon.svg',
                  pluginId: 'acme.reload',
                  pluginGeneration: BigInt.one,
                  width: 32,
                  height: 32,
                  fallback: const Icon(Icons.extension_rounded),
                ),
              ),
            ),
          ),
        );

        // Initial mount starts read #0.
        expect(reads.length, 1);
        reads[0].complete(
          ffi.PluginAsset(
            bytes: Uint8List.fromList(utf8.encode(_safeSvg)),
            mime: 'image/svg+xml',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SvgPicture), findsOneWidget);

        // First eviction (e.g. reloadPlugin) starts read #1 without rebuilding parent.
        PluginImageCache.evictPlugin('acme.reload');
        await tester.pump();
        expect(reads.length, 2);

        // Second eviction (e.g. Reloaded event) arrives while read #1 is still in flight.
        PluginImageCache.evictPlugin('acme.reload');
        await tester.pump();
        expect(reads.length, 3);

        // Stale read #1 completes first (returns null due to epoch bump), then read #2 succeeds.
        reads[1].complete(
          ffi.PluginAsset(
            bytes: Uint8List.fromList(utf8.encode(_safeSvg)),
            mime: 'image/svg+xml',
          ),
        );
        await tester.pump();
        reads[2].complete(
          ffi.PluginAsset(
            bytes: Uint8List.fromList(utf8.encode(_safeSvg)),
            mime: 'image/svg+xml',
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(SvgPicture), findsOneWidget);
        expect(find.byIcon(Icons.extension_rounded), findsNothing);
      },
    );

    test(
      'PluginStoreNotifier.mountSpec refreshes image srcKey defaults while preserving user edits',
      () {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final notifier = container.read(
          pluginStoreProvider('img-hot-reload').notifier,
        );

        final specV1 = PluginUiSpec(
          initialState: {
            'hero': 'asset://assets/v1.png',
            'qr': '',
            'query': '',
            'editableImg': 'https://cdn.example.com/v1.png',
          },
          root: const PluginUiColumn(
            children: [
              PluginUiImage(srcKey: 'hero'),
              PluginUiImage(srcKey: 'qr'),
              PluginUiSearchBar(id: 'q', bind: 'query'),
              PluginUiInput(id: 'img', value: '', bind: 'editableImg'),
              PluginUiImage(srcKey: 'editableImg'),
            ],
          ),
        );
        notifier.mountSpec(specV1, preserveState: false);
        notifier.setLocal('query', 'nginx');
        notifier.setLocal('qr', 'data:image/png;base64,abc');
        notifier.setLocal('editableImg', 'https://cdn.example.com/custom.png');

        final specV2 = PluginUiSpec(
          initialState: {
            'hero': 'asset://assets/v2.png',
            'qr': '',
            'query': '',
            'editableImg': 'https://cdn.example.com/v2.png',
          },
          root: specV1.root,
        );
        notifier.mountSpec(specV2, preserveState: true);

        final state = container.read(pluginStoreProvider('img-hot-reload'));
        expect(state.valueOf('hero'), 'asset://assets/v2.png');
        expect(state.valueOf('qr'), 'data:image/png;base64,abc');
        expect(state.valueOf('query'), 'nginx');
        expect(
          state.valueOf('editableImg'),
          'https://cdn.example.com/custom.png',
        );
      },
    );
  });
}
