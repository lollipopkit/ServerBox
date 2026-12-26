import 'dart:async';

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:icons_plus/icons_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/chan.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/model/app/motion.dart';
import 'package:server_box/data/res/build_data.dart';
import 'package:server_box/data/res/season.dart';
import 'package:server_box/data/res/setting_range.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/widget/app_update_download.dart';

/// Rows shared by Settings and the intro. Each picks from a list (a sheet on a
/// phone) and shows the value it holds.

final class LocaleTile extends StatelessWidget {
  const LocaleTile({super.key});

  @override
  Widget build(BuildContext context) {
    final label = libL10n.language;
    final prop = Stores.setting.locale;
    return ListTile(
      leading: const Icon(IonIcons.language),
      title: Text(label),
      onTap: () async {
        final selected = await context.showPickSingleSheet(
          title: label,
          items: AppLocalizations.supportedLocales,
          display: (p0) => p0.nativeName,
          initial: prop.fetch().toLocale,
        );
        if (selected == null) return;
        prop.put(selected.code);
        // The picker has closed already; `notify` applies the language.
        unawaited(RNodes.app.notify());
      },
      trailing: ListenBuilder(
        listenable: prop.listenable(),
        builder: () => Text(context.localeNativeName, style: UIs.text15),
      ),
    );
  }
}

/// Inline launcher icon picker for iOS and Android.
final class AppIconTile extends StatefulWidget {
  const AppIconTile({
    super.key,
    this.winterOnly = false,
    @visibleForTesting this.loadIcon,
    @visibleForTesting this.saveIcon,
  });

  /// The winter icon beside the one in use, and no title: the intro's page.
  final bool winterOnly;

  final Future<AppIconStyle?> Function()? loadIcon;
  final Future<AppIconSetResult> Function(AppIconStyle style)? saveIcon;

  @visibleForTesting
  static void resetForTest() => _AppIconTileState._beforeSnow = null;

  @override
  State<AppIconTile> createState() => _AppIconTileState();
}

final class _AppIconTileState extends State<AppIconTile> {
  AppIconStyle? _selected;

  /// What was in use when this opened.
  AppIconStyle? _initial;

  /// What was in use before the winter icon was chosen, kept for the launch:
  /// the intro builds its page again on the way back to it.
  static AppIconStyle? _beforeSnow;
  bool _loading = true;
  bool _applying = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadCurrent());
  }

  Future<void> _loadCurrent() async {
    final current = await (widget.loadIcon?.call() ?? MethodChans.getAppIcon());
    if (!mounted) return;
    setState(() {
      _selected = _initial = current;
      if (current != null && current != AppIconStyle.snow) _beforeSnow = current;
      _loading = false;
    });
  }

  Future<void> _select(AppIconStyle style) async {
    if (_loading || _applying || style == _selected) return;
    setState(() => _applying = true);
    final outcome = await (widget.saveIcon?.call(style) ??
        MethodChans.setAppIcon(style));
    if (!mounted) return;
    setState(() {
      _applying = false;
      if (outcome != AppIconSetResult.failed) {
        _selected = style;
      }
    });
    if (outcome == AppIconSetResult.failed) {
      Toast.error(libL10n.fail);
    } else if (outcome == AppIconSetResult.pending) {
      Toast.info(l10n.appIconPending);
    }
  }

  String _label(AppIconStyle style) => switch (style) {
    AppIconStyle.clean => l10n.appIconClean,
    AppIconStyle.pride => 'Pride',
    AppIconStyle.berry => 'Berry',
    AppIconStyle.snow => 'Snow',
  };

  /// Background matches `values*/ic_launcher_background.xml` on Android and
  /// `darkCanvas` in `scripts/icons/clean_dark.svg` on iOS dark mode.
  /// Uses [ThemeData.platform] so widget tests can cover both variants.
  BoxDecoration _cleanDecoration(bool isDark, BorderRadius radius) {
    final isIOSDark =
        isDark && Theme.of(context).platform == TargetPlatform.iOS;
    return BoxDecoration(
      color: isIOSDark
          ? null
          : isDark
          ? const Color(0xFF000000)
          : const Color(0xFFF8F8FC),
      gradient: isIOSDark
          ? const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFF202020), Color(0xFF101010)],
            )
          : null,
      borderRadius: radius,
      border: Border.all(color: Hairline.color(context)),
    );
  }

  Widget _preview(AppIconStyle style, bool isDark) {
    final radius = BorderRadius.circular(14);
    final Widget image = switch (style) {
      AppIconStyle.clean => DecoratedBox(
        decoration: _cleanDecoration(isDark, radius),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Image.asset('assets/app_icon.png', fit: BoxFit.contain),
        ),
      ),
      AppIconStyle.pride => DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          border: Border.all(color: Hairline.color(context)),
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: Image.asset(
            isDark
                ? 'assets/app_icon_pride_dark.png'
                : 'assets/app_icon_pride.png',
            fit: BoxFit.cover,
          ),
        ),
      ),
      AppIconStyle.berry => ClipRRect(
        borderRadius: radius,
        child: Image.asset(
          isDark
              ? 'assets/app_icon_berry_dark.png'
              : 'assets/app_icon_berry.png',
          fit: BoxFit.cover,
        ),
      ),
      AppIconStyle.snow => ClipRRect(
        borderRadius: radius,
        child: Image.asset(_snowAsset(isDark), fit: BoxFit.cover),
      ),
    };
    return SizedBox(width: 56, height: 56, child: image);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = context.isDark;
    final order = widget.winterOnly
        ? [
            _beforeSnow ?? AppIconStyle.clean,
            AppIconStyle.snow,
          ]
        : [
            AppIconStyle.pride,
            AppIconStyle.berry,
            // Out of season only for whoever still has it on.
            if (Season.winter ||
                _selected == AppIconStyle.snow ||
                _initial == AppIconStyle.snow)
              AppIconStyle.snow,
            AppIconStyle.clean,
          ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!widget.winterOnly) ListTile(
          leading: const Icon(Icons.apps_rounded),
          title: Text(l10n.appIcon),
          trailing: (_loading || _applying)
              ? const SizedLoading(
                  18,
                  padding: 0,
                  builder: SizedLoading.circularBuilder,
                )
              : null,
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(16, widget.winterOnly ? 16 : 0, 16, 12),
          child: Row(
            children: [
              for (var i = 0; i < order.length; i++) ...[
                if (i > 0) const SizedBox(width: 8),
                Expanded(
                  // Which icon the first is, is not known until it is read.
                  child: Visibility.maintain(
                    visible: !widget.winterOnly || !_loading,
                    child: _buildOption(order[i], cs, isDark),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildOption(AppIconStyle style, ColorScheme cs, bool isDark) {
    final active = style == _selected;
    final radius = BorderRadius.circular(14);
    return Semantics(
      button: true,
      selected: active,
      enabled: !_loading && !_applying,
      child: InkWell(
        borderRadius: radius,
        onTap: (_loading || _applying) ? null : () => _select(style),
        child: AnimatedContainer(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
          decoration: BoxDecoration(
            borderRadius: radius,
            color: active
                ? cs.primaryContainer.withValues(alpha: 0.45)
                : Colors.transparent,
            border: Border.all(
              color: active ? cs.primary : Hairline.color(context),
              width: active ? 1.8 : 1,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _preview(style, isDark),
              const SizedBox(height: 6),
              Text(
                _label(style),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: active
                    ? UIs.text13.copyWith(
                        color: cs.primary,
                        fontWeight: FontWeight.w600,
                      )
                    : UIs.text13Grey,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The winter icon as the launcher draws it in this theme.
String _snowAsset(bool isDark) =>
    isDark ? 'assets/app_icon_snow_dark.png' : 'assets/app_icon_snow.png';

/// The winter icon at the head of a page.
final class SnowIconMark extends StatelessWidget {
  const SnowIconMark({super.key});

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(15),
    child: Image.asset(_snowAsset(context.isDark), width: 64, height: 64),
  );
}

/// Whether it snows on the home page. Offered in winter ([Season.winter]).
final class SnowEffectTile extends StatelessWidget {
  const SnowEffectTile({super.key});

  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.ac_unit),
    title: Text(l10n.snowEffect),
    trailing: StoreSwitch(prop: Stores.setting.snowEffect),
  );
}

/// Shows the installed version against the newest release and triggers a
/// manual update check.
final class CheckUpdateTile extends StatelessWidget {
  const CheckUpdateTile({super.key, this.onCheck});

  /// Combined listenable for update availability and in-flight check state.
  static final Listenable listenable = Listenable.merge([
    AppUpdateIface.newestBuild,
    AppUpdateIface.checking,
  ]);

  /// Triggers a throttled manual update check (or [onCheck] override).
  static void triggerCheck(BuildContext context, {VoidCallback? onCheck}) {
    if (AppUpdateIface.checking.value) return;
    if (onCheck case final fn?) {
      fn();
      return;
    }
    Fns.throttle(
      () => unawaited(
        AppUpdateIface.doUpdate(
          context: context,
          build: BuildData.build,
          githubReleasesUrl: Urls.githubReleasesApi,
          noticeBuilder: AppUpdateDownload.notice,
          storeUrl: Urls.appStore,
          force: BuildMode.isDebug,
          manual: true,
        ),
      ),
      id: 'check_update',
    );
  }

  /// Optional override for the update check callback (defaults to
  /// [AppUpdateIface.doUpdate] with `manual: true`).
  final VoidCallback? onCheck;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textScale = (MediaQuery.textScalerOf(context).scale(14.0) / 14.0)
        .clamp(1.0, 2.5);
    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final checking = AppUpdateIface.checking.value;
        final newest = AppUpdateIface.newestBuild.value;
        final hasUpdate = !checking && newest != null && newest > BuildData.build;

        final String subtitleText;
        if (checking) {
          subtitleText = l10n.checkingUpdate;
        } else if (newest == null) {
          subtitleText = libL10n.versionUnknownUpdate(BuildData.build);
        } else if (newest > BuildData.build) {
          subtitleText = libL10n.versionHasUpdate(newest);
        } else {
          subtitleText = libL10n.versionUpdated(BuildData.build);
        }

        final subtitleStyle = hasUpdate
            ? TextStyle(color: scheme.primary, fontWeight: FontWeight.w500)
            : UIs.textGrey;

        Widget buildStatusControl({double? maxWidth}) {
          if (checking) {
            return SizedLoading(
              18,
              padding: 0,
              builder: SizedLoading.circularBuilder,
            );
          }
          final label = Padding(
            padding: maxWidth == null
                ? const EdgeInsets.symmetric(vertical: 2)
                : const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Text(
              hasUpdate ? libL10n.update : l10n.checkNow,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: hasUpdate ? FontWeight.w600 : FontWeight.w500,
                color: scheme.primary,
              ),
            ),
          );
          if (maxWidth == null) return label;
          return ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth),
            child: label,
          );
        }

        return LayoutBuilder(
          builder: (context, cons) {
            final compact = cons.maxWidth / textScale < 280;
            return ListTile(
              leading: Icon(
                Icons.update,
                color: hasUpdate ? scheme.primary : null,
              ),
              title: Text(libL10n.checkUpdate),
              subtitle: compact
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(subtitleText, style: subtitleStyle),
                        const SizedBox(height: 6),
                        buildStatusControl(),
                      ],
                    )
                  : Text(subtitleText, style: subtitleStyle),
              trailing: compact
                  ? null
                  : buildStatusControl(maxWidth: cons.maxWidth * 0.4),
              onTap: checking
                  ? null
                  : () => triggerCheck(context, onCheck: onCheck),
            );
          },
        );
      },
    );
  }
}

/// Toggle for automatic update checks on app launch.
final class AutoCheckUpdateTile extends StatelessWidget {
  const AutoCheckUpdateTile({super.key});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: const Icon(Icons.schedule_outlined),
      title: Text(l10n.autoCheckUpdate),
      trailing: StoreSwitch(prop: Stores.setting.autoCheckAppUpdate),
    );
  }
}

/// How often a server's status is fetched; 0 is by hand.
final class UpdateIntervalTile extends StatelessWidget {
  const UpdateIntervalTile({super.key});

  static const _values = [0, 2, 3, 4, 5, 6, 7, 8, 9, 10];

  static String _display(int val) =>
      val == 0 ? libL10n.manual : '$val ${l10n.second}';

  @override
  Widget build(BuildContext context) {
    return SettingsIntSliderTile(
      icon: Icons.timer_outlined,
      label: l10n.updateServerStatusInterval,
      prop: Stores.setting.serverStatusUpdateInterval,
      values: _values,
      presets: const [0, 3, 5, 10],
      format: _display,
    );
  }
}

/// Over the device's own "reduce motion", in either direction — see
/// `AppMotion`.
final class MotionPrefTile extends StatelessWidget {
  const MotionPrefTile({super.key});

  static String _name(MotionPref pref) => switch (pref) {
    MotionPref.system => libL10n.followSystem,
    MotionPref.reduce => libL10n.enabled,
    MotionPref.full => libL10n.disabled,
  };

  @override
  Widget build(BuildContext context) {
    final label = l10n.reduceMotion;
    final prop = Stores.setting.motionPref;
    return ListTile(
      leading: const Icon(Icons.animation),
      title: Text(label),
      onTap: () async {
        final selected = await context.showPickSingleSheet(
          title: label,
          items: MotionPref.values,
          display: _name,
          initial: prop.fetch(),
        );
        if (selected != null) prop.put(selected);
      },
      trailing: ValBuilder(
        listenable: prop.listenable(),
        builder: (pref) => Text(_name(pref), style: UIs.text15),
      ),
    );
  }
}

final _sliderDragProvider = NotifierProvider.autoDispose
    .family<_SliderDragNotifier, double?, String>(_SliderDragNotifier.new);

final class _SliderDragNotifier extends Notifier<double?> {
  _SliderDragNotifier(this.propKey);

  final String propKey;

  @override
  double? build() => null;

  void setDragging(double? value) => state = value;
}

final _intSliderDragProvider = NotifierProvider.autoDispose
    .family<_IntSliderDragNotifier, int?, String>(_IntSliderDragNotifier.new);

final class _IntSliderDragNotifier extends Notifier<int?> {
  _IntSliderDragNotifier(this.propKey);

  final String propKey;

  @override
  int? build() => null;

  void setDragging(int? value) => state = value;
}

Future<void> _showExactNumberSheet<T extends num>(
  BuildContext context, {
  required String title,
  required IconData icon,
  required T current,
  required ({num min, num max}) range,
  required bool decimal,
  required T? Function(String raw) parse,
  required ValueChanged<T> onCommit,
}) async {
  final ctrl = TextEditingController(text: current.toString());
  var closed = false;
  void onSave() {
    if (closed) return;
    final trimmed = ctrl.text.trim();
    final parsed = parse(trimmed);
    if (parsed == null || !SettingRange.contains(range, parsed)) {
      Toast.error('${libL10n.invalid}: $trimmed');
      return;
    }
    closed = true;
    onCommit(parsed);
    context.popSheet();
  }

  await context.showSheet<void>(
    title: title,
    child: DisposeWith(
      notifiers: [ctrl],
      child: Input(
        controller: ctrl,
        autoFocus: true,
        type: TextInputType.numberWithOptions(
          decimal: decimal,
          signed: range.min < 0,
        ),
        hint: '${range.min} – ${range.max}',
        icon: icon,
        suggestion: false,
        onSubmitted: (_) => onSave(),
      ),
    ),
    actions: Btn.ok(onTap: onSave).toList,
  );
}

/// Inline slider setting with live formatted value, optional quick presets,
/// and tap-to-type exact value fallback.
final class SettingsSliderTile extends ConsumerWidget {
  const SettingsSliderTile({
    super.key,
    required this.icon,
    required this.label,
    required this.prop,
    required this.min,
    required this.max,
    required this.format,
    this.tip,
    this.step,
    this.presets = const [],
    this.exactRange,
    this.onCommitted,
  });

  final IconData icon;
  final String label;
  final String? tip;
  final SqlitePropDefault<double> prop;
  final double min;
  final double max;
  final double? step;
  final String Function(double value) format;
  final List<double> presets;
  final ({num min, num max})? exactRange;
  final ValueChanged<double>? onCommitted;

  double _snap(double value) {
    final clamped = value.clamp(min, max);
    final s = step;
    if (s == null || s <= 0) return clamped;
    final steps = ((clamped - min) / s).round();
    final snapped = min + steps * s;
    return double.parse(snapped.toStringAsFixed(4)).clamp(min, max);
  }

  void _commit(double value) {
    prop.put(value);
    onCommitted?.call(value);
  }

  Future<void> _openExactDialog(BuildContext context, double current) =>
      _showExactNumberSheet<double>(
        context,
        title: label,
        icon: icon,
        current: current,
        range: exactRange ?? (min: min, max: max),
        decimal: true,
        parse: double.tryParse,
        onCommit: _commit,
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dragging = ref.watch(_sliderDragProvider(prop.key));
    final notifier = ref.read(_sliderDragProvider(prop.key).notifier);
    final rawDivisions = step == null || step! <= 0
        ? null
        : ((max - min) / step!).round();
    final divisions = rawDivisions != null && rawDivisions > 0
        ? rawDivisions
        : null;

    return ValBuilder(
      listenable: prop.listenable(),
      builder: (stored) {
        final shown = dragging ?? stored;
        final sliderVal = shown.clamp(min, max);
        return _SliderTileChrome(
          icon: icon,
          label: label,
          tip: tip,
          valueText: format(shown),
          onTapValue: () => _openExactDialog(context, stored),
          sliderValue: sliderVal,
          min: min,
          max: max,
          divisions: divisions,
          onChanged: (v) => notifier.setDragging(_snap(v)),
          onChangeEnd: (v) {
            final next = _snap(v);
            notifier.setDragging(null);
            _commit(next);
          },
          presets: [
            for (final preset in presets)
              (
                label: format(preset),
                selected: (shown - preset).abs() < 0.001,
                onTap: () {
                  notifier.setDragging(null);
                  _commit(preset);
                },
              ),
          ],
        );
      },
    );
  }
}

/// Inline discrete integer slider with live formatted value, quick presets,
/// and tap-to-pick sheet (or exact integer input when [exactRange] is set).
final class SettingsIntSliderTile extends ConsumerWidget {
  const SettingsIntSliderTile({
    super.key,
    required this.icon,
    required this.label,
    required this.prop,
    required this.values,
    required this.format,
    this.tip,
    this.presets = const [],
    this.exactRange,
    this.onCommitted,
  }) : assert(values.length >= 2);

  final IconData icon;
  final String label;
  final String? tip;
  final SqlitePropDefault<int> prop;
  final List<int> values;
  final String Function(int value) format;
  final List<int> presets;
  final ({int min, int max})? exactRange;
  final ValueChanged<int>? onCommitted;

  int _indexFor(int value) {
    final exact = values.indexOf(value);
    if (exact != -1) return exact;
    var bestIdx = 0;
    var bestDist = (values.first - value).abs();
    for (var i = 1; i < values.length; i++) {
      final dist = (values[i] - value).abs();
      if (dist < bestDist) {
        bestDist = dist;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  int _valueAt(double sliderPos) {
    final idx = sliderPos.round().clamp(0, values.length - 1);
    return values[idx];
  }

  void _commit(int value) {
    prop.put(value);
    onCommitted?.call(value);
  }

  Future<void> _openExactDialog(BuildContext context, int current) =>
      _showExactNumberSheet<int>(
        context,
        title: label,
        icon: icon,
        current: current,
        range: exactRange!,
        decimal: false,
        parse: int.tryParse,
        onCommit: _commit,
      );

  Future<void> _openPicker(BuildContext context, int current) async {
    if (exactRange != null) {
      await _openExactDialog(context, current);
      return;
    }
    final selected = await context.showPickSingleSheet(
      title: label,
      items: values,
      initial: current,
      display: format,
    );
    if (selected != null) _commit(selected);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final dragging = ref.watch(_intSliderDragProvider(prop.key));
    final notifier = ref.read(_intSliderDragProvider(prop.key).notifier);
    final maxIdx = (values.length - 1).toDouble();
    return ValBuilder(
      listenable: prop.listenable(),
      builder: (stored) {
        final shown = dragging ?? stored;
        final sliderIdx = _indexFor(shown).toDouble();
        return _SliderTileChrome(
          icon: icon,
          label: label,
          tip: tip,
          valueText: format(shown),
          onTapValue: () => _openPicker(context, stored),
          sliderValue: sliderIdx,
          min: 0,
          max: maxIdx,
          divisions: values.length - 1,
          onChanged: (v) => notifier.setDragging(_valueAt(v)),
          onChangeEnd: (v) {
            final next = _valueAt(v);
            notifier.setDragging(null);
            _commit(next);
          },
          presets: [
            for (final preset in presets)
              (
                label: format(preset),
                selected: shown == preset,
                onTap: () {
                  notifier.setDragging(null);
                  _commit(preset);
                },
              ),
          ],
        );
      },
    );
  }
}

final class _SliderTileChrome extends StatelessWidget {
  const _SliderTileChrome({
    required this.icon,
    required this.label,
    required this.tip,
    required this.valueText,
    required this.onTapValue,
    required this.sliderValue,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
    required this.onChangeEnd,
    required this.presets,
  });

  final IconData icon;
  final String label;
  final String? tip;
  final String valueText;
  final VoidCallback onTapValue;
  final double sliderValue;
  final double min;
  final double max;
  final int? divisions;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;
  final List<({String label, bool selected, VoidCallback onTap})> presets;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(13, 9, 13, 9),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 22),
              const SizedBox(width: 11),
              Expanded(
                child: tip == null
                    ? Text(label, style: UIs.text15)
                    : TipText(label, tip!),
              ),
              Semantics(
                button: true,
                label: '$label: $valueText',
                child: InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: onTapValue,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Text(
                      valueText,
                      style: UIs.text15.copyWith(
                        color: scheme.primary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 26),
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 15),
              ),
              child: Slider(
                value: sliderValue,
                min: min,
                max: max,
                divisions: divisions,
                onChanged: onChanged,
                onChangeEnd: onChangeEnd,
              ),
            ),
          ),
          if (presets.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 33, top: 2),
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final preset in presets)
                    _PresetChip(
                      label: preset.label,
                      selected: preset.selected,
                      onTap: preset.onTap,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

final class _PresetChip extends StatelessWidget {
  const _PresetChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            color: selected ? scheme.secondaryContainer : Colors.transparent,
            border: Border.all(
              color: selected
                  ? Colors.transparent
                  : scheme.outlineVariant.withValues(alpha: 0.7),
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
              color: selected
                  ? scheme.onSecondaryContainer
                  : scheme.onSurfaceVariant,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }
}
