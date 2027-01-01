import 'dart:async';

import 'package:dynamic_color/dynamic_color.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/theme.dart';
import 'package:flutter/services.dart' show PredictiveBackEvent;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/app_navigator.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/extension/context/locale_delegates.dart';
import 'package:server_box/core/local/server.dart';
import 'package:server_box/core/motion.dart';
import 'package:server_box/core/service/diagnostics_upload.dart';
import 'package:server_box/core/service/theme_host.dart';
import 'package:server_box/core/ssh_discovery/sources.dart';
import 'package:server_box/core/ssh_discovery/ssh_discovery.dart';
import 'package:server_box/core/store_hooks.dart';
import 'package:server_box/core/utils/hardware_modifiers.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/provider/server_lifecycle_binders.dart';
import 'package:server_box/data/provider/store_reload.dart';
import 'package:server_box/data/res/app_theme_pair.dart';
import 'package:server_box/data/res/build_data.dart';
import 'package:server_box/data/res/chart_palette.dart';
import 'package:server_box/data/res/season.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/data/terminal/terminal_source.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/agent/screen.dart';
import 'package:server_box/view/page/file/local.dart';
import 'package:server_box/view/page/file/server_file.dart';
import 'package:server_box/view/page/home.dart';
import 'package:server_box/view/page/plugin/run.dart';
import 'package:server_box/view/page/rescue/local_vault_unlock.dart';
import 'package:server_box/view/page/route/credentials_page.dart';
import 'package:server_box/view/page/routes.dart';
import 'package:server_box/view/page/server/detail/view.dart';
import 'package:server_box/view/page/server/edit/edit.dart';
import 'package:server_box/view/page/setting/group.dart';
import 'package:server_box/view/page/setting/platform/platform_pub.dart';
import 'package:server_box/view/page/setting/tiles.dart';
import 'package:server_box/view/page/ssh/page/page.dart';
import 'package:server_box/view/page/ssh/widget/session_keep_alive_notice.dart';
import 'package:server_box/view/widget/column_inset.dart';
import 'package:server_box/view/widget/diagnostics_level_picker.dart';
import 'package:server_box/view/widget/grant_permission_sheet.dart';
import 'package:server_box/view/widget/host_key_sheet.dart';
import 'package:server_box/view/widget/linux_renderer_warmup.dart';
import 'package:server_box/view/widget/local_vault_lock_gate.dart';
import 'package:server_box/view/widget/proxy_command_sheet.dart';
import 'package:server_box/view/widget/shared_credential_tile.dart';
import 'package:server_box/view/widget/snow/view.dart';
import 'package:server_box/view/widget/ssh_discovery/view.dart';
import 'package:server_box/view/widget/surface_widgets.dart';
import 'package:server_box/view/widget/terminal_look_scope.dart';

part 'intro.dart';

/// Registers startup hooks and bridges shared between `main` and tests.
///
/// Leaves `installAppSyncRecords()` to run after `_openStores()` because
/// `SyncCategory.define()` reads `Stores.setting`.
void installAppBindings() {
  initThemeHost();
  installHostKeySheet();
  installProxyCommandSheet();
  installStoreHooks();
  installStoreReload();
  installAppRoutes();
  installPluginBridges();
  installServerLifecycleBinders();
}

/// Registers peer-page route delegates so mutually reachable pages stay acyclic.
void installAppRoutes() {
  AppRoutes.register(
    openSsh: (context, args) => SSHPage.route.go(context, args),
    openLocalFiles: (context, args) =>
        LocalFilePage.route.go(context, args: args),
    openServerFiles: (context, args) => ServerFilePage.route.go(context, args),
    openServerEdit: (context, args) =>
        ServerEditPage.route.go(context, args: args),
    openServerDetail: (context, args) => ServerDetailPage.route.go(context, args),
    openPluginRun: (context, args) =>
        PluginRunPage.route.go(context, args: args),
  );
  SharedCredentialTile.openCreate = (context, kind, {target}) =>
      SharedCredentialEditPage.route.go(
        context,
        args: SharedCredentialEditArgs(initialKind: kind, lockKind: true),
        target: target,
      );
  grantPermissionOpenTerminal = (context, spi, initCmd) => AppRoutes.openSsh(
    context,
    SshPageArgs(
      source: ServerSource(spi),
      initCmd: initCmd,
      notFromTab: true,
    ),
  );
}

Widget _buildHomeWithWindowFrame() {
  return VirtualWindowFrame(title: BuildData.name, child: const HomePage());
}

final _themeCache = <Object, ThemeData>{};
const _kThemeCacheLimit = 4;

ThemeData _theme({Color? seed, Brightness? brightness}) {
  final source = AppThemeSource.current();
  final palette = brightness == Brightness.dark
      ? source.paletteDark
      : source.paletteLight;
  final key = (
    source.seed,
    source.cardRadius,
    source.tileRadius,
    source.buttonRadius,
    source.hasBackground,
    palette,
    source.components,
    AppFont.families.join('\x00'),
    seed?.toARGB32(),
    brightness,
  );
  if (_themeCache[key] case final cached?) return cached;
  final built = buildAppTheme(source, seed: seed, brightness: brightness);
  if (_themeCache.length >= _kThemeCacheLimit) {
    _themeCache.remove(_themeCache.keys.first);
  }
  return _themeCache[key] = built;
}

class MyApp extends ConsumerStatefulWidget {
  const MyApp({super.key});

  @override
  ConsumerState<MyApp> createState() => _MyAppState();
}

class _MyAppState extends ConsumerState<MyApp> with WidgetsBindingObserver {
  late final bool _needsIntro = _IntroPage.needsIntroSync;
  late final Future<List<IntroPageBuilder>>? _introFuture = _needsIntro
      ? _IntroPage.builders
      : null;
  bool _transparentNavBarConfigured = false;
  String? _lastPluginLocale;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // TODO(#2423): remove once flutter/flutter#99330 is fixed upstream.
    releaseStaleModifiersForLifecycle(state);
  }

  @override
  Future<bool> didPopRoute() {
    // Registered ahead of [MaterialApp]'s internal observer so system back
    // presses on Android never pop underlying routes or inject ESC into an
    // active SSH terminal while Mode 1A is locked.
    if (LocalVault.isLocked) return Future<bool>.value(true);
    return super.didPopRoute();
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    if (LocalVault.isLocked) return true;
    return super.handleStartBackGesture(backEvent);
  }

  void _syncLocale(AppLocalizations? appL10n) {
    if (appL10n == null) return;
    l10n = appL10n;
    final next = appL10n.localeName;
    if (_lastPluginLocale != null && _lastPluginLocale != next) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !ref.read(pluginsProvider.exists)) return;
        unawaited(ref.read(pluginsProvider.notifier).refresh());
      });
    }
    _lastPluginLocale = next;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_transparentNavBarConfigured) return;
    _transparentNavBarConfigured = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      SystemUIs.setTransparentNavigationBar(context);
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        RNodes.app,
        ThemePackages.preview,
        Stores.setting.locale.listenable(),
      ]),
      builder: (context, _) {
        if (!(ThemePackages.preview.value?.systemColor ??
            Stores.setting.useSystemPrimaryColor.fetch())) {
          return _build(context);
        }

        return _buildDynamicColor(context);
      },
    );
  }

  Widget _build(BuildContext context) {
    final colorSeed = Color(
      ThemePackages.preview.value?.seed ?? Stores.setting.colorSeed.fetch(),
    );

    UIs.colorSeed = colorSeed;
    UIs.primaryColor = colorSeed;

    return _buildApp(
      context,
      light: _theme(seed: UIs.colorSeed),
      dark: _theme(seed: UIs.colorSeed, brightness: Brightness.dark),
    );
  }

  Widget _buildDynamicColor(BuildContext context) {
    return DynamicColorBuilder(
      builder: (light, dark) {
        final lightSeed = light?.primary;
        final darkSeed = dark?.primary;

        final lightTheme = _theme(seed: lightSeed);
        final darkTheme = _theme(seed: darkSeed, brightness: Brightness.dark);
        final fallbackColor = Color(
          ThemePackages.preview.value?.seed ?? Stores.setting.colorSeed.fetch(),
        );

        return _buildApp(
          context,
          light: lightTheme,
          dark: darkTheme,
          lightSeed: lightSeed ?? fallbackColor,
          darkSeed: darkSeed ?? fallbackColor,
        );
      },
    );
  }

  /// Hand the theme to the app name drawn behind the Dynamic Island, which is
  /// a native view and cannot read it. Deduplicated in [MethodChans].
  void _syncIslandBrandColors(BuildContext ctx) {
    if (!isIOS) return;
    final scheme = Theme.of(ctx).colorScheme;
    unawaited(
      MethodChans.setIslandBrandColors(
        scheme.primary.toARGB32(),
        scheme.onPrimary.toARGB32(),
      ),
    );
  }

  Widget _buildApp(
    BuildContext ctx, {
    required ThemeData light,
    required ThemeData dark,
    Color? lightSeed,
    Color? darkSeed,
  }) {
    final themeMode = ThemePackages.effectiveMode;
    final locale = Stores.setting.locale.fetch().toLocale;

    return MaterialApp(
      key: ValueKey(locale),
      restorationScopeId: 'serverbox',
      navigatorKey: AppNavigator.key,
      // It sits over the top-right corner, which is where every page's app bar
      // keeps its actions — and it says nothing a debug build does not already
      // say everywhere else.
      debugShowCheckedModeBanner: false,
      // Outside the breakpoints builder: a toast is sized against the window,
      // not against the scaled layout the breakpoints hand to the pages.
      builder: (ctx, child) {
        // Below [MaterialApp] so `ctx.isDark` reflects the resolved ThemeMode
        // and system platform brightness (which has no MediaQuery ancestor above).
        if (lightSeed != null && darkSeed != null) {
          final seed = ctx.isDark ? darkSeed : lightSeed;
          UIs.primaryColor = seed;
          UIs.colorSeed = seed;
        }
        // Here rather than at launch: this `ctx` is below the theme, so it
        // rebuilds when the seed color, the brightness or the system's dynamic
        // color changes — each of which the native badge has to follow.
        _syncIslandBrandColors(ctx);
        // The same three changes the chart colours are worked out from, and
        // this runs before any page builds — see [ChartPalette.resolve].
        // `UIs.colorSeed` rather than the scheme's primary: it is the colour
        // that was picked, which the two builders above keep current whether
        // it came from the setting or from the system.
        ChartPalette.resolve(UIs.colorSeed, dark: ctx.isDark);
        // Above everything that reads the padding, toasts included — see
        // [WindowCornerInsets]. [LocalVaultLockGate] wraps [ToastHost] so
        // background notifications never leak over the Mode 1A lock screen.
        final content = WindowCornerInsets(
          child: LocalVaultLockGate(
            unlockBuilder: (_) => LocalVaultUnlockPage(
              onUnlock: LocalVault.unlockWithPassphrase,
            ),
            child: ToastHost(
              // Under the host, whose toasts it raises, and over every page:
              // a remote session closes as idle whichever page is showing.
              child: SessionKeepAliveNotices(
                child: TerminalColorSchemeSync(
                  child: ResponsivePoints.builder(ctx, child),
                ),
              ),
            ),
          ),
        );
        // The one background the whole app stands on. A page takes a copy of
        // it while it moves, so that it covers the page below — see
        // [AppPageTransitions].
        //
        // Under [MotionScope], which says for everything below whether the
        // app moves less — see [AppMotion].
        // TODO: remove once the dependencies below that still import
        // package:flutter/material.dart migrate to material_ui (#1591). It
        // hands them the theme and localizations, which they look up by the
        // legacy types.
        return AppThemePair(
          light: light,
          dark: dark,
          // ignore: deprecated_member_use
          child: MaterialUiCompatibilityBridge(
            child: MotionScope(
              child: ThemeSplashGate(
                child: AppBackground(
                  child: isLinux ? LinuxRendererWarmup(child: content) : content,
                ),
              ),
            ),
          ),
        );
      },
      locale: locale,
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      localeListResolutionCallback: LocaleUtil.resolve,
      navigatorObservers: [AppRouteObserver.instance, AgentScreen.rootObserver],
      title: BuildData.name,
      themeMode: themeMode,
      theme: light,
      darkTheme: dark,
      home: _introFuture == null
          ? Builder(
              builder: (context) {
                syncAppL10n(context, onAppL10n: _syncLocale);
                return _buildHomeWithWindowFrame();
              },
            )
          : FutureBuilder<List<IntroPageBuilder>>(
              future: _introFuture,
              builder: (context, snapshot) {
                syncAppL10n(context, onAppL10n: _syncLocale);

                Widget child;
                var hasWindowFrame = false;
                if (snapshot.connectionState == ConnectionState.waiting) {
                  child = const Scaffold(
                    body: Center(child: LoadingRing.medium),
                  );
                } else {
                  final intros = snapshot.data ?? [];
                  if (intros.isNotEmpty) {
                    child = _IntroPage(intros);
                  } else {
                    child = _buildHomeWithWindowFrame();
                    hasWindowFrame = true;
                  }
                }

                if (hasWindowFrame) return child;
                return VirtualWindowFrame(title: BuildData.name, child: child);
              },
            ),
    );
  }
}
