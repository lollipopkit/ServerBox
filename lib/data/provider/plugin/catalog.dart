import 'dart:async';

import 'package:fl_lib/fl_lib.dart' show Loggers;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:server_box/core/plugin/plugin_backup.dart';
import 'package:server_box/core/plugin/plugin_catalog.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;

/// Snapshot of fetched plugin catalog entries, configured sources, per-source
/// errors, auto-update toggle, and pending updates matched against installed
/// plugins.
@immutable
final class PluginCatalogState {
  final List<PluginCatalogEntry> entries;
  final List<String> customUrls;
  final bool autoUpdate;
  final String activeOfficialUrl;
  final Map<String, String> sourceErrors;
  final Map<String, PluginCatalogEntry> updates;
  final bool loading;
  final int lastCheckedAtMs;

  const PluginCatalogState({
    this.entries = const [],
    this.customUrls = const [],
    this.autoUpdate = false,
    this.activeOfficialUrl = Urls.pluginCatalog,
    this.sourceErrors = const {},
    this.updates = const {},
    this.loading = false,
    this.lastCheckedAtMs = 0,
  });

  int get updateCount => updates.length;

  PluginCatalogState copyWith({
    List<PluginCatalogEntry>? entries,
    List<String>? customUrls,
    bool? autoUpdate,
    String? activeOfficialUrl,
    Map<String, String>? sourceErrors,
    Map<String, PluginCatalogEntry>? updates,
    bool? loading,
    int? lastCheckedAtMs,
  }) => PluginCatalogState(
    entries: entries ?? this.entries,
    customUrls: customUrls ?? this.customUrls,
    autoUpdate: autoUpdate ?? this.autoUpdate,
    activeOfficialUrl: activeOfficialUrl ?? this.activeOfficialUrl,
    sourceErrors: sourceErrors ?? this.sourceErrors,
    updates: updates ?? this.updates,
    loading: loading ?? this.loading,
    lastCheckedAtMs: lastCheckedAtMs ?? this.lastCheckedAtMs,
  );
}

/// Outcome of attempting to add a custom plugin catalog source.
enum PluginSourceAddResult {
  added,
  duplicate,
  invalid,
  official,
  limitReached,
  cancelled,
}

/// Manages multi-source plugin catalog fetching, throttled background update
/// checks, badge counts, and opt-in first-party auto-updates.
final class PluginCatalogNotifier extends Notifier<PluginCatalogState> {
  static const checkInterval = Duration(hours: 6);
  int _reqSeq = 0;
  int _pendingMutations = 0;
  bool _refreshInFlight = false;
  String? _lastOfficialLocale;
  String _lastLocale = 'en';
  Future<void> _mutationQueue = Future<void>.value();

  void _handleCatalogSettingsRestored() {
    if (!ref.mounted) return;
    unawaited(refresh(force: true, locale: _lastLocale));
  }

  Future<T> _serializeMutation<T>(Future<T> Function() action) {
    _pendingMutations++;
    state = state.copyWith(loading: true);
    final result = _mutationQueue.then((_) => action());
    _mutationQueue = result.then<void>((_) {}, onError: (_, _) {});
    return result.whenComplete(() {
      _pendingMutations--;
      if (ref.mounted) {
        state = state.copyWith(
          loading: _pendingMutations > 0 || _refreshInFlight,
        );
      }
    });
  }

  @override
  PluginCatalogState build() {
    ref.listen<AsyncValue<PluginsState>>(pluginsProvider, (prev, next) {
      final nextState = next.asData?.value;
      if (nextState == null) return;
      final installed = nextState.plugins;
      if (state.entries.isNotEmpty) {
        final nextUpdates = PluginCatalog.computeAvailableUpdates(
          installed,
          state.entries,
        );
        if (!_sameUpdateVersions(state.updates, nextUpdates)) {
          state = state.copyWith(updates: nextUpdates);
        }
      }
      final prevSeeded = prev?.asData?.value.bundledSeededLocale;
      final seededLocale = nextState.bundledSeededLocale;
      if (seededLocale != null && seededLocale != prevSeeded) {
        unawaited(checkIfDue(locale: seededLocale));
      }
    });
    final alreadySeeded = ref
        .read(pluginsProvider)
        .asData
        ?.value
        .bundledSeededLocale;
    if (alreadySeeded != null) {
      scheduleMicrotask(() {
        if (ref.mounted) {
          unawaited(checkIfDue(locale: alreadySeeded));
        }
      });
    }
    PluginBackup.catalogSettingsVersion.addListener(
      _handleCatalogSettingsRestored,
    );
    ref.onDispose(
      () => PluginBackup.catalogSettingsVersion.removeListener(
        _handleCatalogSettingsRestored,
      ),
    );
    final hasStore = getIt.isRegistered<SettingStore>();
    return PluginCatalogState(
      customUrls: hasStore
          ? PluginBackup.normalizeCatalogUrls(
              Stores.setting.pluginCustomCatalogUrls.fetch(),
            )
          : const [],
      autoUpdate: hasStore && Stores.setting.pluginAutoUpdate.fetch(),
      lastCheckedAtMs: hasStore
          ? Stores.setting.pluginCatalogLastCheckedAtMs.fetch()
          : 0,
    );
  }

  static bool _sameUpdateVersions(
    Map<String, PluginCatalogEntry> a,
    Map<String, PluginCatalogEntry> b,
  ) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      final other = b[e.key];
      if (other == null ||
          other.version != e.value.version ||
          other.sourceUrl != e.value.sourceUrl) {
        return false;
      }
    }
    return true;
  }

  Future<PluginSourceAddResult> addCustomSource(
    String raw, {
    required String locale,
  }) async {
    final normalized = PluginBackup.normalizeCatalogUrl(raw);
    if (normalized == null) return PluginSourceAddResult.invalid;
    final officialNorms = {
      for (final u in Urls.officialPluginCatalogUrls)
        ?PluginBackup.normalizeCatalogUrl(u),
    };
    if (officialNorms.contains(normalized)) {
      return PluginSourceAddResult.official;
    }
    final result = await _serializeMutation(() async {
      if (!ref.mounted) {
        return (status: PluginSourceAddResult.cancelled, changed: false);
      }
      final hasStore = getIt.isRegistered<SettingStore>();
      final current = hasStore
          ? PluginBackup.normalizeCatalogUrls(
              Stores.setting.pluginCustomCatalogUrls.fetch(),
            )
          : state.customUrls;
      if (current.contains(normalized)) {
        return (status: PluginSourceAddResult.duplicate, changed: false);
      }
      if (current.length >= PluginCatalog.maxCustomSources) {
        return (status: PluginSourceAddResult.limitReached, changed: false);
      }
      final next = PluginBackup.normalizeCatalogUrls([...current, normalized]);
      if (hasStore) {
        await Stores.setting.pluginCustomCatalogUrls.set(next);
        PluginBackup.touchUpdatedAt();
      }
      if (!ref.mounted) {
        return (status: PluginSourceAddResult.added, changed: false);
      }
      state = state.copyWith(customUrls: next);
      return (status: PluginSourceAddResult.added, changed: true);
    });
    if (result.changed && ref.mounted) {
      await refresh(force: true, locale: locale);
    }
    return result.status;
  }

  Future<void> removeCustomSource(String url, {required String locale}) async {
    final target = PluginBackup.normalizeCatalogUrl(url) ?? url;
    final changed = await _serializeMutation(() async {
      if (!ref.mounted) return false;
      final hasStore = getIt.isRegistered<SettingStore>();
      final current = hasStore
          ? PluginBackup.normalizeCatalogUrls(
              Stores.setting.pluginCustomCatalogUrls.fetch(),
            )
          : state.customUrls;
      final next = [
        for (final u in current)
          if (u != target) u,
      ];
      if (next.length == current.length) return false;
      if (hasStore) {
        await Stores.setting.pluginCustomCatalogUrls.set(next);
        PluginBackup.touchUpdatedAt();
      }
      if (!ref.mounted) return false;
      state = state.copyWith(customUrls: next);
      return true;
    });
    if (changed && ref.mounted) {
      await refresh(force: true, locale: locale);
    }
  }

  Future<void> setAutoUpdate(bool enabled, {required String locale}) async {
    await _serializeMutation(() async {
      if (!ref.mounted) return;
      if (getIt.isRegistered<SettingStore>()) {
        await Stores.setting.pluginAutoUpdate.set(enabled);
        PluginBackup.touchUpdatedAt();
      }
      if (!ref.mounted) return;
      state = state.copyWith(autoUpdate: enabled);
    });
    if (enabled && ref.mounted) {
      await refresh(force: true, locale: locale);
    }
  }

  /// Triggers a catalog check only when [checkInterval] has elapsed since the
  /// last successful official check for [locale] (or before the first official
  /// fetch in this session) and no request is currently in flight.
  Future<void> checkIfDue({String locale = 'en'}) async {
    _lastLocale = locale;
    if (state.loading) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastMs = getIt.isRegistered<SettingStore>()
        ? Stores.setting.pluginCatalogLastCheckedAtMs.fetch()
        : state.lastCheckedAtMs;
    if (lastMs > 0 &&
        _lastOfficialLocale == locale &&
        nowMs - lastMs < checkInterval.inMilliseconds) {
      return;
    }
    await refresh(locale: locale);
  }

  /// Fetches the official catalog mirror chain and all configured third-party
  /// sources, recomputes [PluginCatalogState.updates], and runs opt-in
  /// first-party auto-updates when enabled.
  Future<void> refresh({bool force = false, String locale = 'en'}) async {
    _lastLocale = locale;
    if (state.loading && !force) return;
    final seq = ++_reqSeq;
    _refreshInFlight = true;
    try {
      final hasStore = getIt.isRegistered<SettingStore>();
      final customUrls = hasStore
          ? PluginBackup.normalizeCatalogUrls(
              Stores.setting.pluginCustomCatalogUrls.fetch(),
            )
          : state.customUrls;
      final autoUpdateEnabled = hasStore
          ? Stores.setting.pluginAutoUpdate.fetch()
          : state.autoUpdate;

      state = state.copyWith(
        loading: true,
        customUrls: customUrls,
        autoUpdate: autoUpdateEnabled,
      );
      final svc = ref.read(pluginServiceProvider);
      List<ffi.PluginInfo> installed;
      try {
        installed = (await ref.read(pluginsProvider.future)).plugins;
      } catch (_) {
        installed = const [];
      }
      if (!ref.mounted || seq != _reqSeq) return;

      final res = await PluginCatalog.fetchAll(
        svc,
        officialUrls: Urls.officialPluginCatalogUrls,
        customUrls: customUrls,
        locale: locale,
        onRevocations: svc.applyRevocations,
      );
      if (!ref.mounted || seq != _reqSeq) return;

      final checkedAtMs = DateTime.now().millisecondsSinceEpoch;
      final officialFailed =
          Urls.officialPluginCatalogUrls.isEmpty ||
          res.sourceErrors.containsKey(Urls.officialPluginCatalogUrls.first);
      if (!officialFailed) {
        _lastOfficialLocale = locale;
        if (hasStore) {
          Stores.setting.pluginCatalogLastCheckedAtMs.put(checkedAtMs);
        }
      } else {
        _lastOfficialLocale = null;
      }
      final latestInstalled =
          ref.read(pluginsProvider).asData?.value.plugins ?? installed;
      final updates = PluginCatalog.computeAvailableUpdates(
        latestInstalled,
        res.entries,
      );

      state = state.copyWith(
        entries: res.entries,
        activeOfficialUrl: res.activeOfficialUrl,
        sourceErrors: res.sourceErrors,
        updates: updates,
        lastCheckedAtMs: officialFailed ? state.lastCheckedAtMs : checkedAtMs,
      );

      if (autoUpdateEnabled) {
        final autoUpdateCandidates = PluginCatalog.computeAvailableUpdates(
          latestInstalled,
          res.entries,
          includeSameVersionTrustUpgrades: true,
        );
        if (autoUpdateCandidates.isNotEmpty) {
          await _applyAutoUpdates(
            installed: latestInstalled,
            updates: autoUpdateCandidates,
            locale: locale,
            seq: seq,
          );
        }
      }
    } catch (e, s) {
      Loggers.app.warning('Refresh plugin catalog failed', e, s);
    } finally {
      if (seq == _reqSeq) {
        _refreshInFlight = false;
        if (ref.mounted) {
          state = state.copyWith(loading: _pendingMutations > 0);
        }
      }
    }
  }

  Future<void> _applyAutoUpdates({
    required List<ffi.PluginInfo> installed,
    required Map<String, PluginCatalogEntry> updates,
    required String locale,
    required int seq,
  }) async {
    final svc = ref.read(pluginServiceProvider);
    final byId = {for (final p in installed) p.id: p};
    var updatedAny = false;

    for (final entry in updates.values) {
      if (!ref.mounted || seq != _reqSeq) return;
      final stillEnabled = getIt.isRegistered<SettingStore>()
          ? Stores.setting.pluginAutoUpdate.fetch()
          : state.autoUpdate;
      if (!stillEnabled) return;

      final cur = byId[entry.id];
      if (cur == null || !PluginCatalog.canAutoUpdate(cur, entry)) continue;
      try {
        final bytes = await PluginCatalog.downloadAndVerify(svc, entry);
        if (!ref.mounted || seq != _reqSeq) return;
        final preview = await svc.inspectFsba(bytes, locale: locale);
        if (!ref.mounted || seq != _reqSeq) return;

        // Re-check the live installed plugin and toggle right before
        // installing so a concurrent disable, uninstall, or permission change
        // wins. Passing `approvePermissions: false` lets Rust retain only
        // permissions still approved under `commit_lock`, preventing a
        // concurrent revocation from being re-granted.
        final liveList = await svc.list(locale: locale);
        if (!ref.mounted || seq != _reqSeq) return;
        final enabledNow = getIt.isRegistered<SettingStore>()
            ? Stores.setting.pluginAutoUpdate.fetch()
            : state.autoUpdate;
        if (!enabledNow) return;
        final latest = liveList.where((p) => p.id == entry.id).firstOrNull;
        if (latest == null ||
            !PluginCatalog.canAutoUpdatePreview(latest, preview)) {
          continue;
        }
        await svc.installFsba(
          bytes,
          locale: locale,
          approvePermissions: false,
          expectedState: ffi.PluginExpectedInstall(
            generation: latest.generation,
            version: latest.version,
            wasmDigest: latest.wasmDigest,
          ),
        );
        updatedAny = true;
      } on ffi.PluginBridgeError_Superseded {
        Loggers.app.info('Skipped superseded auto-update for ${entry.id}');
      } catch (e, s) {
        Loggers.app.warning('Auto-update plugin ${entry.id} failed', e, s);
      }
    }

    if (updatedAny && ref.mounted && seq == _reqSeq) {
      await ref.read(pluginsProvider.notifier).refresh();
    }
  }
}

final pluginCatalogProvider =
    NotifierProvider<PluginCatalogNotifier, PluginCatalogState>(
      PluginCatalogNotifier.new,
    );
