/// Real macOS debug E2E verification for host-mediated plugin dependency
/// detection, planning, sudo escalation, streaming installation, and auto-refresh
/// (#2415) against live Alpine (`apk`) and Debian (`apt-get`) SSH targets.
///
/// Runs inside the real macOS debug app (`flutter test -d macos`) using:
/// - Real Rust FFI (`RustLib.init`) & Wasmtime runtime
/// - Real ML-DSA-87-signed bundled `.fsba` plugins from `assets/plugins/`
/// - Isolated in-memory SQLite (`openTestDb`) & temp plugin dir (never touches
///   user data or cloud sync)
/// - Real `dartssh2` SSH connections + `PrivilegedExec` sudo escalation
/// - Real `PluginRunPage`, `PluginDepsBanner`, `showPluginDepsSheet`, and
///   interactive `SudoPassword` sheet UI
@Timeout(Duration(minutes: 6))
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/app_navigator.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/route/host_key_probe.dart';
import 'package:server_box/core/ssh/host_keys.dart';
import 'package:server_box/core/utils/sudo_password.dart';
import 'package:server_box/data/model/route/node.dart';
import 'package:server_box/data/provider/plugin/plugin_service.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server/connections.dart';
import 'package:server_box/data/provider/server/single.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/src/rust/frb_generated.dart';
import 'package:server_box/view/page/plugin/plugin_deps_sheet.dart';
import 'package:server_box/view/page/plugin/run.dart';

import '../test/helpers/route_fixture.dart';
import '../test/helpers/test_db.dart';

const _alpinePort = int.fromEnvironment('E2E_ALPINE_PORT', defaultValue: 0);
const _debianPort = int.fromEnvironment('E2E_DEBIAN_PORT', defaultValue: 0);
const _shotDir = String.fromEnvironment('E2E_SHOT_DIR');
const _userPass = 'e2e-pass-2026';
const _rootPass = 'e2e-root-2026';

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 25),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      final texts = [
        for (final el in find.byType(Text).evaluate())
          (el.widget as Text).data ?? (el.widget as Text).textSpan?.toPlainText() ?? '',
      ];
      fail(
        'Timed out waiting for condition${reason != null ? ': $reason' : ''}\n'
        'Visible texts: $texts',
      );
    }
    tester.binding.scheduleFrame();
    await tester.pump(const Duration(milliseconds: 150));
  }
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> _captureShot(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  if (_shotDir.isEmpty) return;
  await tester.pump(const Duration(milliseconds: 250));
  final boundary =
      boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
  if (boundary == null) return;
  final image = await boundary.toImage(pixelRatio: 2.0);
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  if (byteData == null) return;
  final dir = Directory(_shotDir);
  if (!dir.existsSync()) dir.createSync(recursive: true);
  final file = File('${dir.path}/$filename');
  await file.writeAsBytes(byteData.buffer.asUint8List());
  debugPrint('[E2E] saved screenshot: $filename');
}

Future<void> _trustHostKey(String nodeId, int port) async {
  final node = SshNode(
    id: nodeId,
    ownerServerId: nodeId.split(':').first,
    host: '127.0.0.1',
    port: port,
    credentialId: '${nodeId.split(':').first}:ssh_cred',
  );
  final probed = await probeHostKey(
    node,
    nodesById: {nodeId: node},
    timeout: const Duration(seconds: 15),
  );
  expect(
    probed,
    isNotNull,
    reason: 'Failed to probe host key on 127.0.0.1:$port',
  );
  final map = Map<String, String>.from(
    Stores.setting.sshKnownHostFingerprints.fetch(),
  );
  map[hostKeyStorageKeyForNode(nodeId, probed!.type)] = probed.fingerprint;
  Stores.setting.sshKnownHostFingerprints.put(map);
}

Future<String> _runRemoteCheck(
  ProviderContainer container,
  String serverId,
  String cmd,
) async {
  final exec = await container
      .read(serverProvider(serverId).notifier)
      .ensureUnattendedExec();
  final res = await exec.run(cmd);
  expect(res.exitCode, 0, reason: 'Remote check failed ($cmd): ${res.stderr}');
  return res.stdout.trim();
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // `benchmarkLive` runs real frames without blocking `pump()` on macOS when
  // the test window is occluded by another app or Space.
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.benchmarkLive;

  final skipReason = (_alpinePort == 0 || _debianPort == 0)
      ? 'Pass --dart-define=E2E_ALPINE_PORT=... --dart-define=E2E_DEBIAN_PORT=...'
      : null;

  group('Plugin dependencies macOS real E2E', skip: skipReason, () {
    Directory? pluginTempDir;
    PluginService? pluginService;
    ProviderContainer? container;
    final shotKey = GlobalKey();

    setUpAll(() async {
      await RustLib.init();
      await openTestDb();
      await Stores.setting.init();
      Stores.setting.timeout.put(15);
      Stores.setting.rememberPwdInMem.put(true);

      seedSshServer(
        id: 'alpine-user',
        name: 'Alpine Non-Root',
        host: '127.0.0.1',
        port: _alpinePort,
        user: 'e2e',
        pwd: _userPass,
        autoConnect: false,
      );
      seedSshServer(
        id: 'alpine-root',
        name: 'Alpine Root',
        host: '127.0.0.1',
        port: _alpinePort,
        user: 'root',
        pwd: _rootPass,
        autoConnect: false,
      );
      seedSshServer(
        id: 'debian-user',
        name: 'Debian 13 Non-Root',
        host: '127.0.0.1',
        port: _debianPort,
        user: 'e2e',
        pwd: _userPass,
        autoConnect: false,
      );

      await _trustHostKey('alpine-user:ssh', _alpinePort);
      await _trustHostKey('alpine-root:ssh', _alpinePort);
      await _trustHostKey('debian-user:ssh', _debianPort);

      pluginTempDir = Directory.systemTemp.createTempSync('sb_deps_e2e_');
      final svc = PluginService();
      pluginService = svc;
      await svc.init(rootDir: pluginTempDir);
      await svc.ensureBundledPlugins(locale: 'en');

      final c = ProviderContainer(
        overrides: [pluginServiceProvider.overrideWithValue(svc)],
      );
      container = c;
      c.read(serverConnectionsProvider);
      final plugins = await c.read(pluginsProvider.future);
      expect(plugins.plugins.length, greaterThanOrEqualTo(8));
      expect(plugins.byId('serverbox.iperf')?.hasDependencies, isTrue);
      expect(plugins.byId('serverbox.storage')?.hasDependencies, isTrue);
      expect(plugins.byId('serverbox.firewall')?.hasDependencies, isTrue);
      expect(plugins.byId('serverbox.benchmark')?.hasDependencies, isTrue);
      expect(plugins.byId('serverbox.gpu')?.hasDependencies, isTrue);
      expect(plugins.byId('serverbox.sensors')?.hasDependencies, isTrue);
    });

    tearDownAll(() async {
      try {
        SudoPassword.forgetAll();
        container?.dispose();
        pluginService?.dispose();
        if (pluginTempDir != null && pluginTempDir!.existsSync()) {
          pluginTempDir!.deleteSync(recursive: true);
        }
      } finally {
        await closeTestDb();
      }
    });

    Future<void> mountPluginPage(
      WidgetTester tester, {
      required String pluginId,
      required String serverId,
    }) async {
      await tester.pumpWidget(
        RepaintBoundary(
          key: shotKey,
          child: UncontrolledProviderScope(
            container: container!,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              navigatorKey: AppNavigator.key,
              theme: ThemeData(
                colorSchemeSeed: Colors.teal,
                brightness: Brightness.dark,
                useMaterial3: true,
              ),
              localizationsDelegates: const [
                ...appLocalizationsDelegates,
              ],
              supportedLocales: AppLocalizations.supportedLocales,
              locale: const Locale('en'),
              builder: ResponsivePoints.builder,
              home: Builder(
                builder: (context) {
                  app_locale.l10n = AppLocalizations.of(context)!;
                  context.setLibL10n();
                  return PluginRunPage(
                    key: ValueKey('$pluginId@$serverId'),
                    args: PluginRunArgs(pluginId, initialServerId: serverId),
                  );
                },
              ),
            ),
          ),
        ),
      );
      tester.binding.scheduleForcedFrame();
      await tester.pump(const Duration(milliseconds: 200));
    }

    testWidgets(
      '1. Alpine non-root iPerf: contextual OpenDeps -> preview -> sudo prompt -> real apk install -> banner gone',
      (tester) async {
        SudoPassword.forgetAll();
        debugPrint('[E2E 1] mounting serverbox.iperf on alpine-user');
        await mountPluginPage(
          tester,
          pluginId: 'serverbox.iperf',
          serverId: 'alpine-user',
        );

        await _pumpUntil(
          tester,
          () =>
              find.byType(PluginDepsBanner).evaluate().isNotEmpty &&
              find.text('Install').evaluate().isNotEmpty,
          reason: 'iPerf banner + contextual Install CTA should appear on Alpine',
        );
        expect(find.textContaining('Alpine'), findsWidgets);
        await _captureShot(tester, shotKey, '01_alpine_iperf_banner.png');

        // Tap the WASM plugin's own contextual OpenDeps `Install` button!
        debugPrint('[E2E 1] tapping iPerf contextual OpenDeps Install button');
        await tester.tap(find.text('Install'));
        await _pumpUntil(
          tester,
          () => find
              .textContaining('sudo apk add --update -- iperf3')
              .evaluate()
              .isNotEmpty,
          reason: 'Sheet should preview exact sudo apk add command',
        );
        await _captureShot(tester, shotKey, '02_alpine_iperf_sheet_preview.png');

        // Start install -> interactive sudo password sheet should appear.
        debugPrint('[E2E 1] starting install');
        await tester.tap(find.byType(FilledButton).last);
        await _pumpUntil(
          tester,
          () => find.text(libL10n.sudoPassword).evaluate().isNotEmpty,
          reason: 'Interactive sudo password sheet should appear',
        );
        debugPrint('[E2E 1] entering sudo password');
        await tester.enterText(find.byType(TextField).last, _userPass);
        await tester.pump();
        await tester.tap(find.text(libL10n.ok).last);

        // Wait for streaming apk install to finish with Exit 0.
        await _pumpUntil(
          tester,
          () => find
              .text(app_locale.l10n.pluginExitCode(0))
              .evaluate()
              .isNotEmpty,
          timeout: const Duration(seconds: 90),
          reason: 'apk add iperf3 should succeed with exit code 0',
        );
        await _captureShot(tester, shotKey, '03_alpine_iperf_installed.png');

        // Close sheet -> PluginRunPage auto-reprobes and hides banner.
        debugPrint('[E2E 1] closing sheet and verifying banner clears');
        await tester.tap(find.text(libL10n.ok).last);
        await _pumpUntil(
          tester,
          () => find.byType(PluginDepsBanner).evaluate().isEmpty,
          reason: 'Banner should disappear after iperf3 is installed',
        );

        final where = await _runRemoteCheck(
          container!,
          'alpine-user',
          'command -v iperf3 && iperf3 --version | head -n 1',
        );
        debugPrint('[E2E 1] verified remote binary: $where');
        expect(where, contains('iperf3'));
      },
    );

    testWidgets(
      '2. Alpine non-root Storage: installs util-linux lsblk (reusing sudo) -> Option A optional strip & manualOnly zpool',
      (tester) async {
        expect(
          SudoPassword.typed('alpine-user'),
          _userPass,
          reason:
              'Test 2 verifies session sudo reuse from Test 1; fail fast if Test 1 did not cache it',
        );
        debugPrint('[E2E 2] mounting serverbox.storage on alpine-user');
        await mountPluginPage(
          tester,
          pluginId: 'serverbox.storage',
          serverId: 'alpine-user',
        );

        await _pumpUntil(
          tester,
          () =>
              find.byType(PluginDepsBanner).evaluate().isNotEmpty &&
              find.textContaining('lsblk').evaluate().isNotEmpty,
          reason: 'Storage missing-required lsblk banner should appear on Alpine',
        );

        final beforeReport = await pluginService!.checkDependencies(
          container: container!,
          pluginId: 'serverbox.storage',
          serverId: 'alpine-user',
          locale: 'en',
        );
        expect(beforeReport, isNotNull);
        expect(beforeReport!.missingRequiredCount, 1);
        final zpoolItem = beforeReport.items.firstWhere(
          (i) => i.tool == 'zpool',
        );
        expect(zpoolItem.manualOnly, isTrue);

        // Open sheet via banner -> installs all auto-installable missing tools in one click
        // (deduplicating lsblk/sfdisk/wipefs into util-linux, while excluding manualOnly zpool).
        debugPrint('[E2E 2] opening sheet via PluginDepsBanner');
        await tester.tap(find.byType(PluginDepsBanner));
        await _pumpUntil(
          tester,
          () => find
              .textContaining('sudo apk add --update -- util-linux')
              .evaluate()
              .isNotEmpty,
          reason:
              'Storage sheet should plan util-linux (and optional tools) on Alpine',
        );
        expect(find.textContaining('BusyBox'), findsWidgets);
        await _captureShot(
          tester,
          shotKey,
          '04_alpine_storage_busybox_sheet.png',
        );
        await tester.tap(find.byType(FilledButton).last);

        await _pumpUntil(
          tester,
          () => find
              .text(app_locale.l10n.pluginExitCode(0))
              .evaluate()
              .isNotEmpty,
          timeout: const Duration(seconds: 120),
          reason: 'apk add storage tools should succeed with exit code 0',
        );
        await tester.tap(find.text(libL10n.ok).last);

        // Re-probe must confirm real util-linux lsblk passes -J/-P capability check,
        // Storage renders live disks, and Option A hides top banner even though manualOnly zpool is missing.
        await _pumpUntil(
          tester,
          () =>
              find.byType(PluginDepsBanner).evaluate().isEmpty &&
              find.text('Physical Disks').evaluate().isNotEmpty,
          reason:
              'Banner should hide once all auto-installable tools are installed (manualOnly zpool stays silent) and live disks should render',
        );
        await _captureShot(
          tester,
          shotKey,
          '04b_alpine_storage_done_disks.png',
        );

        final afterReport = await pluginService!.checkDependencies(
          container: container!,
          pluginId: 'serverbox.storage',
          serverId: 'alpine-user',
          locale: 'en',
        );
        expect(afterReport, isNotNull);
        final lsblkItem = afterReport!.items.firstWhere(
          (i) => i.tool == 'lsblk',
        );
        debugPrint('[E2E 2] lsblk status after util-linux: ${lsblkItem.status}');
        expect(
          lsblkItem.isInstalled,
          isTrue,
          reason:
              'lsblk on Alpine after util-linux install must pass capability probe (got ${lsblkItem.status})',
        );
        expect(afterReport.missingRequiredCount, 0);
        expect(afterReport.outdatedRequiredCount, 0);
        expect(afterReport.missingOptionalCount, 0);
        expect(
          afterReport.items.firstWhere((i) => i.tool == 'zpool').isMissing,
          isTrue,
        );
      },
    );

    testWidgets(
      '3. Alpine root Benchmark (no sudo prefix) & GPU (manualOnly intel_gpu_top stays silent)',
      (tester) async {
        debugPrint('[E2E 3] mounting serverbox.benchmark on alpine-root');
        await mountPluginPage(
          tester,
          pluginId: 'serverbox.benchmark',
          serverId: 'alpine-root',
        );

        await _pumpUntil(
          tester,
          () =>
              find.byType(PluginDepsBanner).evaluate().isNotEmpty &&
              find.textContaining('bash').evaluate().isNotEmpty,
          reason:
              'Benchmark missing-required bash banner should appear on Alpine root',
        );

        await tester.tap(find.byType(PluginDepsBanner));
        await _pumpUntil(
          tester,
          () => find.text('apk add --update -- bash').evaluate().isNotEmpty,
          reason: 'Root command preview must NOT include sudo prefix',
        );
        expect(find.textContaining('sudo apk'), findsNothing);

        await tester.tap(find.byType(FilledButton).last);
        await _pumpUntil(
          tester,
          () => find
              .text(app_locale.l10n.pluginExitCode(0))
              .evaluate()
              .isNotEmpty,
          timeout: const Duration(seconds: 90),
          reason: 'Root apk add bash should succeed without sudo prompt',
        );
        await tester.tap(find.text(libL10n.ok).last);
        await _pumpUntil(
          tester,
          () => find.byType(PluginDepsBanner).evaluate().isEmpty,
          reason: 'Benchmark banner should disappear once bash is installed',
        );

        // GPU plugin: `lspci` (optional, auto-installable) and `intel_gpu_top` (manualOnly)
        // are both missing on minimal Alpine -> Option A counts ONLY `lspci` (1), never `intel_gpu_top`.
        debugPrint('[E2E 3] verifying serverbox.gpu Option A excludes manualOnly intel_gpu_top');
        await mountPluginPage(
          tester,
          pluginId: 'serverbox.gpu',
          serverId: 'alpine-root',
        );
        final gpuReport = await pluginService!.checkDependencies(
          container: container!,
          pluginId: 'serverbox.gpu',
          serverId: 'alpine-root',
          locale: 'en',
          forceRefresh: true,
        );
        expect(gpuReport, isNotNull);
        final intel = gpuReport!.items.firstWhere((i) => i.tool == 'intel_gpu_top');
        expect(intel.manualOnly, isTrue);
        expect(gpuReport.missingOptionalCount, 1);
        expect(gpuReport.missingRequiredCount, 0);
      },
    );

    testWidgets(
      '4. Debian 13 non-root Firewall: apt-get + ufw/firewalld radio mutual exclusion + real install',
      (tester) async {
        SudoPassword.forgetAll();
        debugPrint('[E2E 4] mounting serverbox.firewall on debian-user');
        await mountPluginPage(
          tester,
          pluginId: 'serverbox.firewall',
          serverId: 'debian-user',
        );

        await _pumpUntil(
          tester,
          () =>
              find.byType(PluginDepsBanner).evaluate().isNotEmpty &&
              find.textContaining('ufw').evaluate().isNotEmpty,
          reason: 'Firewall missing-required banner should appear on Debian 13',
        );

        await tester.tap(find.byType(PluginDepsBanner));
        await _pumpUntil(
          tester,
          () => find
              .textContaining(
                'sudo apt-get update && sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -- ufw',
              )
              .evaluate()
              .isNotEmpty,
          reason: 'Debian firewall sheet should preselect recommended ufw',
        );
        await _captureShot(
          tester,
          shotKey,
          '05_debian_firewall_radio_group.png',
        );

        // Toggle to firewalld -> radio exclusivity must replace ufw with firewalld.
        debugPrint('[E2E 4] toggling radio to firewalld');
        await tester.tap(find.text('firewalld').last);
        await _pumpUntil(
          tester,
          () => find
              .textContaining('apt-get install -y -- firewalld')
              .evaluate()
              .isNotEmpty,
          reason: 'Selecting firewalld must switch group radio exclusively',
        );
        expect(find.textContaining('apt-get install -y -- ufw'), findsNothing);

        // Switch back to ufw and run real apt-get install.
        debugPrint('[E2E 4] toggling radio back to ufw and installing');
        await tester.tap(find.text('ufw').last);
        await _pumpUntil(
          tester,
          () => find
              .textContaining('apt-get install -y -- ufw')
              .evaluate()
              .isNotEmpty,
          reason: 'Selecting ufw back must update command preview',
        );

        await tester.tap(find.byType(FilledButton).last);
        await _pumpUntil(
          tester,
          () => find.text(libL10n.sudoPassword).evaluate().isNotEmpty,
          reason: 'Debian non-root install should prompt for sudo password',
        );
        await tester.enterText(find.byType(TextField).last, _userPass);
        await tester.pump();
        await tester.tap(find.text(libL10n.ok).last);

        await _pumpUntil(
          tester,
          () => find
              .text(app_locale.l10n.pluginExitCode(0))
              .evaluate()
              .isNotEmpty,
          timeout: const Duration(seconds: 120),
          reason: 'Debian apt-get install ufw should succeed with exit code 0',
        );
        await _captureShot(tester, shotKey, '06_debian_firewall_done.png');

        await tester.tap(find.text(libL10n.ok).last);
        await _pumpUntil(
          tester,
          () => find.byType(PluginDepsBanner).evaluate().isEmpty,
          reason: 'Firewall group should be satisfied and banner hidden',
        );

        final where = await _runRemoteCheck(
          container!,
          'debian-user',
          'command -v ufw || (test -x /usr/sbin/ufw && echo /usr/sbin/ufw)',
        );
        debugPrint('[E2E 4] verified remote ufw: $where');
        expect(where, isNotEmpty);
      },
    );

    testWidgets(
      '5. Debian 13 non-root Sensors: wrong sudo password rejected cleanly -> retries with right password -> installs lm-sensors',
      (tester) async {
        SudoPassword.forgetAll();
        debugPrint('[E2E 5] mounting serverbox.sensors on debian-user');
        await mountPluginPage(
          tester,
          pluginId: 'serverbox.sensors',
          serverId: 'debian-user',
        );

        await _pumpUntil(
          tester,
          () =>
              find.byType(PluginDepsBanner).evaluate().isNotEmpty &&
              find.textContaining('optional').evaluate().isNotEmpty,
          reason:
              'Sensors Option A compact optional banner should appear on Debian 13',
        );
        await _captureShot(
          tester,
          shotKey,
          '07_debian_sensors_optional_strip.png',
        );

        await tester.tap(find.byType(PluginDepsBanner));
        await _pumpUntil(
          tester,
          () => find
              .textContaining('apt-get install -y -- lm-sensors')
              .evaluate()
              .isNotEmpty,
          reason: 'Sensors sheet should plan lm-sensors on Debian',
        );

        // Attempt 1: submit wrong sudo password -> sudo refuses cleanly and forgets it.
        debugPrint('[E2E 5] submitting wrong sudo password');
        await tester.tap(find.byType(FilledButton).last);
        await _pumpUntil(
          tester,
          () => find.text(libL10n.sudoPassword).evaluate().isNotEmpty,
          reason: 'First sudo prompt should appear',
        );
        await tester.enterText(
          find.byType(TextField).last,
          'wrong-password-123',
        );
        await tester.pump();
        await tester.tap(find.text(libL10n.ok).last);

        // Wait for the password sheet to dismiss first, then wait for the clean failure state.
        await _pumpUntil(
          tester,
          () => find.text(libL10n.sudoPassword).evaluate().isEmpty,
          reason: 'Password sheet should dismiss after submit',
        );
        await _pumpUntil(
          tester,
          () =>
              find.textContaining('Sudo authentication').evaluate().isNotEmpty &&
              find.text(libL10n.ok).evaluate().isNotEmpty,
          timeout: const Duration(seconds: 30),
          reason:
              'Wrong sudo password should surface clean failure with Okay button',
        );
        expect(SudoPassword.typed('debian-user'), isNull);
        await _captureShot(
          tester,
          shotKey,
          '08_debian_sensors_wrong_sudo.png',
        );

        // Close failed sheet, reopen, and retry with the valid password.
        debugPrint(
          '[E2E 5] failed state shown cleanly -> retrying with right password',
        );
        await tester.tap(find.text(libL10n.ok).last);
        await _pumpUntil(
          tester,
          () => find.text(libL10n.ok).evaluate().isEmpty,
          reason: 'Failed sheet should close',
        );
        await tester.tap(find.byType(PluginDepsBanner));
        await _pumpUntil(
          tester,
          () => find
              .textContaining('apt-get install -y -- lm-sensors')
              .evaluate()
              .isNotEmpty,
        );
        await tester.tap(find.byType(FilledButton).last);
        await _pumpUntil(
          tester,
          () => find.text(libL10n.sudoPassword).evaluate().isNotEmpty,
          reason:
              'Second sudo prompt should appear since wrong password was forgotten',
        );
        await tester.enterText(find.byType(TextField).last, _userPass);
        await tester.pump();
        await tester.tap(find.text(libL10n.ok).last);

        await _pumpUntil(
          tester,
          () => find
              .text(app_locale.l10n.pluginExitCode(0))
              .evaluate()
              .isNotEmpty,
          timeout: const Duration(seconds: 120),
          reason: 'lm-sensors install should succeed after valid sudo password',
        );
        await tester.tap(find.text(libL10n.ok).last);
        await _pumpUntil(
          tester,
          () => find.byType(PluginDepsBanner).evaluate().isEmpty,
          reason: 'Sensors banner should disappear after lm-sensors install',
        );

        final where = await _runRemoteCheck(
          container!,
          'debian-user',
          'command -v sensors',
        );
        debugPrint('[E2E 5] verified remote sensors: $where');
        expect(where, contains('sensors'));
      },
    );
  });
}
