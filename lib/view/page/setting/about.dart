import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:icons_plus/icons_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/res/build_data.dart';
import 'package:server_box/data/res/github_id.dart';
import 'package:server_box/data/res/url.dart';
import 'package:server_box/data/store/history.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/setting/group.dart';
import 'package:server_box/view/page/setting/tiles.dart';

const _sponsorUrl = 'https://lollipopkit.com/donate';
const _kAckSampleCount = 12;

final class _CommunityLink {
  final String name;
  final String url;
  final IconData icon;
  final Color? darkFg;
  final Color? lightFg;

  const _CommunityLink({
    required this.name,
    required this.url,
    required this.icon,
    this.darkFg,
    this.lightFg,
  });
}

const _communityLinks = <_CommunityLink>[
  _CommunityLink(
    name: 'X',
    url: Urls.myX,
    icon: MingCute.social_x_fill,
  ),
  _CommunityLink(
    name: 'Discord',
    url: Urls.discord,
    icon: MingCute.discord_fill,
    darkFg: Color(0xFF8EA1FF),
    lightFg: Color(0xFF5865F2),
  ),
  _CommunityLink(
    name: 'Telegram',
    url: Urls.telegram,
    icon: MingCute.telegram_fill,
    darkFg: Color(0xFF38BDF8),
    lightFg: Color(0xFF0284C7),
  ),
];

final class _OtherApp {
  final String name;
  final String url;
  final String Function() desc;
  final IconData icon;
  final Color darkFg;
  final Color lightFg;

  const _OtherApp({
    required this.name,
    required this.url,
    required this.desc,
    required this.icon,
    required this.darkFg,
    required this.lightFg,
  });
}

final _otherApps = <_OtherApp>[
  _OtherApp(
    name: 'MosaicIt',
    url: 'https://mosaic.lollipopkit.com/',
    desc: () => l10n.aboutMosaicItDesc,
    icon: Icons.grid_view_rounded,
    darkFg: const Color(0xFFC084FC),
    lightFg: const Color(0xFF7E22CE),
  ),
  _OtherApp(
    name: 'LLMBox',
    url: 'https://github.com/lollipopkit/llmbox',
    desc: () => l10n.aboutLlmBoxDesc,
    icon: Icons.auto_awesome,
    darkFg: const Color(0xFF38BDF8),
    lightFg: const Color(0xFF0369A1),
  ),
  _OtherApp(
    name: 'MFuse',
    url: 'https://mfuse.lollipopkit.com',
    desc: () => l10n.aboutMFuseDesc,
    icon: Icons.play_circle_outline_rounded,
    darkFg: const Color(0xFF34D399),
    lightFg: const Color(0xFF047857),
  ),
];

final class AppAboutPage extends StatefulWidget {
  const AppAboutPage({
    super.key,
    @visibleForTesting this.onLaunchUrl,
    @visibleForTesting this.onCheckUpdate,
  });

  /// Test hook overriding external URL launches; defaults to `String.launchUrl`.
  @visibleForTesting
  final void Function(String url)? onLaunchUrl;

  /// Test hook overriding manual update checks; defaults to `AppUpdateIface.doUpdate`.
  @visibleForTesting
  final VoidCallback? onCheckUpdate;

  @override
  State<AppAboutPage> createState() => _AppAboutPageState();
}

final class _AppAboutPageState extends State<AppAboutPage>
    with AutomaticKeepAliveClientMixin {
  void _launch(String url) {
    final override = widget.onLaunchUrl;
    if (override != null) {
      override(url);
      return;
    }
    url.launchUrl();
  }

  late final TapGestureRecognizer _authorTap = TapGestureRecognizer()
    ..onTap = () => _launch(Urls.myGithub);
  late final List<GhId> _contributors =
      GithubIds.contributors.toList(growable: false);
  late final List<GhId> _participants =
      GithubIds.participants.toList(growable: false);
  late final List<GhId> _sampledContributors = _sampleIds(_contributors);
  late final List<GhId> _sampledParticipants = _sampleIds(_participants);
  late bool _xClicked = getIt.isRegistered<HistoryStore>()
      ? Stores.history.aboutXClicked.fetch()
      : false;
  bool _updateInteracted = false;

  void _triggerUpdateCheck() {
    if (!_updateInteracted) {
      setState(() => _updateInteracted = true);
    }
    CheckUpdateTile.triggerCheck(context, onCheck: widget.onCheckUpdate);
  }

  static List<GhId> _sampleIds(List<GhId> source) {
    if (source.length <= _kAckSampleCount) return source;
    final copy = source.toList();
    copy.shuffle(math.Random());
    return List.unmodifiable(copy.take(_kAckSampleCount));
  }

  void _openCommunityLink(_CommunityLink link) {
    if (link.url == Urls.myX && !_xClicked) {
      setState(() => _xClicked = true);
      if (getIt.isRegistered<HistoryStore>()) {
        Stores.history.aboutXClicked.put(true);
      }
    }
    _launch(link.url);
  }

  @override
  void dispose() {
    _authorTap.dispose();
    super.dispose();
  }

  void _copyVersion() {
    const text = '${BuildData.name} v${BuildData.build}';
    Pfs.copy(text);
    Toast.success('${libL10n.copy}: $text', tag: 'about_copy_ver');
  }

  void _openLicenses() {
    showLicensePage(
      context: context,
      applicationName: BuildData.name,
      applicationVersion: 'v${BuildData.build}',
      applicationIcon: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(width: 48, height: 48, child: UIs.appIcon),
        ),
      ),
      // Not an `AppRoute`, so [NavTargetScope] is read by hand.
      useRootNavigator: NavTargetScope.maybeOf(context) == NavTarget.root,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final maxWidth = PageColumns.widthFor(
      2,
      padding: kSettingsGridPadding,
      spacing: kSettingsGridSpacing,
    );
    return SafeArea(
      top: false,
      bottom: false,
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: SizedBox.expand(
            child: LayoutBuilder(
              builder: (context, cons) {
                final columns = PageColumns.columnsFor(
                  cons.maxWidth,
                  padding: kSettingsGridPadding,
                  spacing: kSettingsGridSpacing,
                );
                final twoCols = columns >= 2;
                final otherApps = _buildOtherAppsGroup(context);
                final acknowledgements = _buildAcknowledgementsGroup(context);
                final mapData = _buildMapDataGroup(context);

                return SingleChildScrollView(
                  padding: kSettingsGridPadding.copyWith(
                    bottom: kSettingsGridPadding.bottom + bottomInset,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: kSettingsGridSpacing,
                    children: [
                      _buildHeroCard(context),
                      _buildCommunityCard(context),
                      if (twoCols)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: kSettingsGridSpacing,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                spacing: kSettingsGridSpacing,
                                children: [otherApps, mapData],
                              ),
                            ),
                            Expanded(child: acknowledgements),
                          ],
                        )
                      else ...[
                        otherApps,
                        acknowledgements,
                        mapData,
                      ],
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeroCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textScale = (MediaQuery.textScalerOf(context).scale(14.0) / 14.0)
        .clamp(1.0, 2.5);

    return CardX(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, cons) {
              final wide = cons.maxWidth / textScale >= 480;
              final appIcon = ClipRRect(
                borderRadius: BorderRadius.circular(13),
                child: SizedBox(width: 50, height: 50, child: UIs.appIcon),
              );
              final nameLine = Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: wide ? WrapAlignment.start : WrapAlignment.center,
                spacing: 8,
                runSpacing: 6,
                children: [
                  const Text(
                    BuildData.name,
                    style: TextStyle(
                      fontSize: 19,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.25,
                    ),
                  ),
                  _buildVersionPill(scheme),
                ],
              );
              final madeBy = _buildMadeByLine(
                scheme,
                textAlign: wide ? TextAlign.start : TextAlign.center,
              );

              if (wide) {
                return Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 18,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    spacing: 16,
                    children: [
                      appIcon,
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 4,
                          children: [nameLine, madeBy],
                        ),
                      ),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: cons.maxWidth * 0.42,
                        ),
                        child: _buildHeroUpdateCta(context, alignEnd: true),
                      ),
                    ],
                  ),
                );
              }

              return Padding(
                padding: const EdgeInsets.fromLTRB(18, 20, 18, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 12,
                  children: [
                    appIcon,
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      spacing: 4,
                      children: [nameLine, madeBy],
                    ),
                    _buildHeroUpdateCta(context, alignEnd: false),
                  ],
                ),
              );
            },
          ),
          Divider(
            height: Hairline.thickness,
            thickness: Hairline.thickness,
            color: Hairline.color(context),
          ),
          _buildHeroActionsStrip(
            context,
            scheme,
            isDark: isDark,
            textScale: textScale,
          ),
        ],
      ),
    );
  }

  Widget _buildHeroUpdateCta(BuildContext context, {required bool alignEnd}) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return ListenableBuilder(
      listenable: CheckUpdateTile.listenable,
      builder: (context, _) {
        final checking = AppUpdateIface.checking.value;
        final newest = AppUpdateIface.newestBuild.value;
        final hasUpdate = !checking && newest != null && newest > BuildData.build;

        final String label;
        if (checking) {
          label = l10n.checkingUpdate;
        } else if (hasUpdate) {
          label = '${libL10n.update} v$newest';
        } else {
          label = libL10n.checkUpdate;
        }

        final fg = hasUpdate ? scheme.onPrimary : scheme.primary;
        final bg = hasUpdate
            ? scheme.primary
            : scheme.primary.withValues(alpha: isDark ? 0.14 : 0.10);
        final labelStyle = TextStyle(
          fontSize: 13,
          fontWeight: hasUpdate ? FontWeight.w600 : FontWeight.w500,
          color: fg,
        );

        final Widget buttonContent = checking
            ? Semantics(
                button: true,
                enabled: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 13,
                    vertical: 9,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6,
                    children: [
                      const SizedLoading(
                        15,
                        padding: 0,
                        builder: SizedLoading.circularBuilder,
                      ),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: labelStyle,
                        ),
                      ),
                    ],
                  ),
                ),
              )
            : Btn.row(
                onTap: _triggerUpdateCheck,
                icon: Icon(Icons.update, size: 16, color: fg),
                text: label,
                textStyle: labelStyle,
                gap: 6,
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 9,
                ),
                mainAxisSize: MainAxisSize.min,
                borderRadius: BorderRadius.circular(10),
              );

        final theme = Theme.of(context);
        final button = Material(
          color: bg,
          borderRadius: BorderRadius.circular(10),
          clipBehavior: Clip.antiAlias,
          child: hasUpdate
              ? Theme(
                  data: theme.copyWith(
                    splashColor: scheme.onPrimary.withValues(alpha: 0.16),
                    highlightColor: scheme.onPrimary.withValues(alpha: 0.10),
                    hoverColor: scheme.onPrimary.withValues(alpha: 0.08),
                  ),
                  child: buttonContent,
                )
              : buttonContent,
        );

        if (!_updateInteracted || checking || newest == null) return button;

        final statusText = hasUpdate
            ? libL10n.versionHasUpdate(newest)
            : libL10n.versionUpdated(BuildData.build);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: alignEnd
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.center,
          spacing: 4,
          children: [
            button,
            Text(
              statusText,
              textAlign: alignEnd ? TextAlign.end : TextAlign.center,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: hasUpdate ? FontWeight.w500 : FontWeight.w400,
                color: hasUpdate ? scheme.primary : UIs.textGrey.color,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildHeroActionsStrip(
    BuildContext context,
    ColorScheme scheme, {
    required bool isDark,
    required double textScale,
  }) {
    final baseStyle = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w500,
      color: scheme.onSurface,
    );
    final items = <Widget>[
      Btn.row(
        onTap: () => _launch(_sponsorUrl),
        icon: Icon(MingCute.heart_fill, size: 15, color: scheme.primary),
        text: l10n.sponsor,
        textStyle: baseStyle.copyWith(color: scheme.primary),
        gap: 6,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 11),
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.max,
        borderRadius: BorderRadius.zero,
      ),
      Btn.row(
        onTap: () => _launch(Urls.appHelp),
        icon: Icon(
          Icons.chat_bubble_outline_rounded,
          size: 15,
          color: scheme.onSurfaceVariant,
        ),
        text: libL10n.feedback,
        textStyle: baseStyle,
        gap: 6,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 11),
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.max,
        borderRadius: BorderRadius.zero,
      ),
      Btn.row(
        onTap: _openLicenses,
        icon: Icon(
          Icons.description_outlined,
          size: 15,
          color: scheme.onSurfaceVariant,
        ),
        text: libL10n.license,
        textStyle: baseStyle,
        gap: 6,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 11),
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.max,
        borderRadius: BorderRadius.zero,
      ),
    ];

    return Material(
      color: scheme.surfaceContainerHigh.withValues(alpha: isDark ? 0.45 : 0.55),
      child: _buildSegmentedStrip(
        context,
        items,
        textScale: textScale,
        stackThreshold: 340,
      ),
    );
  }

  Widget _buildCommunityCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textScale = (MediaQuery.textScalerOf(context).scale(14.0) / 14.0)
        .clamp(1.0, 2.5);
    final labelStyle = TextStyle(
      fontSize: 12.5,
      fontWeight: FontWeight.w500,
      color: scheme.onSurface,
    );

    Widget buildButton(_CommunityLink link) {
      final fg = (isDark ? link.darkFg : link.lightFg) ?? scheme.onSurface;
      final icon = Icon(link.icon, size: 15, color: fg);
      Widget button(bool showBadge) => Btn.row(
        onTap: () => _openCommunityLink(link),
        icon: showBadge
            ? Badge(
                key: const ValueKey('about_x_badge'),
                smallSize: 7,
                child: icon,
              )
            : icon,
        text: link.name,
        textStyle: labelStyle,
        gap: 6,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 11),
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.max,
        borderRadius: BorderRadius.zero,
      );
      if (link.url == Urls.myX && getIt.isRegistered<HistoryStore>()) {
        return ValueListenableBuilder<bool>(
          valueListenable: Stores.history.aboutXClicked.listenable(),
          builder: (_, clicked, _) => button(!clicked),
        );
      }
      return button(link.url == Urls.myX && !_xClicked);
    }

    return CardX(
      child: _buildSegmentedStrip(
        context,
        [for (final link in _communityLinks) buildButton(link)],
        textScale: textScale,
      ),
    );
  }

  Widget _buildSegmentedStrip(
    BuildContext context,
    List<Widget> items, {
    required double textScale,
    double stackThreshold = 300,
  }) {
    return LayoutBuilder(
      builder: (context, cons) {
        final stacked = cons.maxWidth / textScale < stackThreshold;
        if (stacked) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: Hairline.thickness,
                    thickness: Hairline.thickness,
                    color: Hairline.color(context),
                  ),
                items[i],
              ],
            ],
          );
        }

        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0)
                  VerticalDivider(
                    width: Hairline.thickness,
                    thickness: Hairline.thickness,
                    indent: 10,
                    endIndent: 10,
                    color: Hairline.color(context),
                  ),
                Expanded(child: items[i]),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildVersionPill(ColorScheme scheme) {
    return Semantics(
      button: true,
      label: '${libL10n.copy} ${BuildData.name} v${BuildData.build}',
      child: Tooltip(
        message: libL10n.copy,
        excludeFromSemantics: true,
        child: Material(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(999),
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: _copyVersion,
            child: ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    Text(
                      'v${BuildData.build}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: scheme.primary,
                        fontFamily: 'monospace',
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    Icon(Icons.copy_rounded, size: 12, color: scheme.primary),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMadeByLine(
    ColorScheme scheme, {
    TextAlign textAlign = TextAlign.center,
  }) {
    const token = '\u0000';
    final parts = l10n.madeWithLove(token).split(token);
    final baseStyle = TextStyle(
      fontSize: 12.5,
      color: UIs.textGrey.color,
    );
    final linkStyle = baseStyle.copyWith(
      color: scheme.primary,
      fontWeight: FontWeight.w500,
    );

    return Text.rich(
      TextSpan(
        style: baseStyle,
        children: [
          for (var i = 0; i < parts.length; i++) ...[
            if (parts[i].isNotEmpty) TextSpan(text: parts[i]),
            if (i + 1 < parts.length)
              TextSpan(
                text: 'lollipopkit',
                style: linkStyle,
                mouseCursor: SystemMouseCursors.click,
                recognizer: _authorTap,
              ),
          ],
        ],
      ),
      textAlign: textAlign,
    );
  }

  Widget _buildOtherAppsGroup(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return SettingsGroupView(
      SettingsGroup(l10n.aboutOtherApps, [
        for (final app in _otherApps)
          SettingsRow(
            app.name,
            () => ListTile(
              leading: Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: (isDark ? app.darkFg : app.lightFg).withValues(
                    alpha: isDark ? 0.16 : 0.12,
                  ),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(
                  app.icon,
                  size: 18,
                  color: isDark ? app.darkFg : app.lightFg,
                ),
              ),
              title: Text(
                app.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                app.desc(),
                style: UIs.text12Grey,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Icon(
                Icons.open_in_new_rounded,
                size: 16,
                color: UIs.textGrey.color,
              ),
              onTap: () => _launch(app.url),
            ),
          ),
      ]),
    );
  }

  Widget _buildAcknowledgementsGroup(BuildContext context) {
    final total = _contributors.length + _participants.length;
    return SettingsGroupView(
      SettingsGroup(
        l10n.aboutAcknowledgements,
        [
          SettingsRow(
            l10n.aboutContributors,
            () => _AcknowledgementChipSection(
              key: const ValueKey('about_contributors_section'),
              title: l10n.aboutContributors,
              ids: _contributors,
              sampledIds: _sampledContributors,
              urlFor: (id) => id.prsUrl,
              onLaunch: _launch,
            ),
          ),
          SettingsRow(
            l10n.aboutParticipants,
            () => _AcknowledgementChipSection(
              key: const ValueKey('about_participants_section'),
              title: l10n.aboutParticipants,
              ids: _participants,
              sampledIds: _sampledParticipants,
              urlFor: (id) => id.issuesUrl,
              onLaunch: _launch,
            ),
          ),
        ],
        right: '$total',
      ),
    );
  }

  Widget _buildMapDataGroup(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mdStyle = MarkdownStyleSheet(
      p: TextStyle(
        fontSize: 12.5,
        height: 1.5,
        color: scheme.onSurfaceVariant,
      ),
    );
    // The DB-IP line is required, not courteous: the city data is a CC BY
    // 4.0 derivative and attribution has to travel with it. Nothing is
    // bundled any more — the download is the whole of it — so this page
    // is not where the licence condition is discharged; the consent
    // dialog carries the manifest's own attribution line, which is the
    // copy that arrives with the data. It is repeated here because that
    // dialog is seen once, and somebody looking for what this app is
    // built on looks at About.
    return SettingsGroupView(
      SettingsGroup(l10n.aboutMapData, [
        SettingsRow(
          'db-ip',
          () => Padding(
            padding: const EdgeInsets.all(13),
            child: SimpleMarkdown(
              styleSheet: mdStyle,
              data:
                  'IP geolocation by [DB-IP](https://db-ip.com), used under '
                  '[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). '
                  'Built into [ipgeo-shards](${Urls.geoDataRepo}), which is where the recipe is.',
            ),
          ),
        ),
        SettingsRow(
          'natural-earth',
          () => Padding(
            padding: const EdgeInsets.all(13),
            child: SimpleMarkdown(
              styleSheet: mdStyle,
              data:
                  'Coastlines from [Natural Earth](https://www.naturalearthdata.com/), '
                  'which is in the public domain. Named as a source, not as an endorsement — '
                  'the project asks that none be implied.',
            ),
          ),
        ),
      ]),
    );
  }

  @override
  bool get wantKeepAlive => true;
}

final class _AcknowledgementChipSection extends StatelessWidget {
  const _AcknowledgementChipSection({
    super.key,
    required this.title,
    required this.ids,
    required this.sampledIds,
    required this.urlFor,
    required this.onLaunch,
  });

  final String title;
  final List<GhId> ids;
  final List<GhId> sampledIds;
  final String Function(GhId) urlFor;
  final void Function(String url) onLaunch;

  void _showAll(BuildContext context) {
    final maxHeight = context.mediaQuery.size.height * 0.65;
    context.showSheet<void>(
      title: '$title (${ids.length})',
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: SingleChildScrollView(
          child: SizedBox(
            width: double.infinity,
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final id in ids)
                  _GhChip(
                    label: '@$id',
                    onTap: () => onLaunch(urlFor(id)),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasMore = ids.length > sampledIds.length;

    return Padding(
      padding: const EdgeInsets.fromLTRB(13, 11, 13, 11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: scheme.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                '${ids.length}',
                style: TextStyle(
                  fontSize: 11.5,
                  color: UIs.textGrey.color,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final id in sampledIds)
                _GhChip(
                  label: '@$id',
                  onTap: () => onLaunch(urlFor(id)),
                ),
            ],
          ),
          if (hasMore) ...[
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Btn.row(
                onTap: () => _showAll(context),
                text: l10n.showAllFmt(ids.length),
                textStyle: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: scheme.primary,
                ),
                icon: Icon(
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: scheme.primary,
                ),
                gap: 2,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                mainAxisSize: MainAxisSize.min,
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

final class _GhChip extends StatelessWidget {
  const _GhChip({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(999);
    return Semantics(
      button: true,
      child: Material(
        color: scheme.surfaceContainerHigh,
        borderRadius: radius,
        child: InkWell(
          borderRadius: radius,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
