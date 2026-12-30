import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/route/server_capabilities.dart';
import 'package:server_box/core/route/spi_route_query.dart';
import 'package:server_box/core/utils/app_auth.dart';
import 'package:server_box/data/model/app/tab.dart';
import 'package:server_box/data/model/server/monitor/monitor_access.dart';
import 'package:server_box/data/model/server/remote_desktop.dart';
import 'package:server_box/data/model/server/server_private_info.dart';
import 'package:server_box/data/provider/app/session_requests.dart';
import 'package:server_box/data/provider/remote_desktop.dart';
import 'package:server_box/data/provider/server/all.dart';
import 'package:server_box/data/store/entity_store.dart';
import 'package:server_box/src/rust/api/desktop.dart' as ffi;
import 'package:server_box/view/page/ssh/present_server.dart';
import 'package:server_box/view/widget/edit_guard.dart';
import 'package:server_box/view/widget/group_title.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';
import 'package:server_box/view/widget/server_picker.dart';

/// One profile's form: the fields, and the ways out of it.
///
/// A page rather than the dialog this was. Two things decided it: a form with
/// this many fields wants a bar to save from and a corner to act from, and a
/// dialog has neither; and it takes the place of the profile list it was
/// opened from (`RemoteDesktopProfilesPage`), inside the remote desktop tab.
///
/// Connecting lives in the app bar, not in the list rows: opening a session
/// is what a profile is for, and the action stays visible while the form scrolls.
/// The list rows still offer it, so a profile that is already set up does not
/// have to be opened to be used.
final class RemoteDesktopProfileEditPage extends ConsumerStatefulWidget {
  const RemoteDesktopProfileEditPage({super.key, required this.args});

  final RemoteDesktopProfileEditArgs args;

  @override
  ConsumerState<RemoteDesktopProfileEditPage> createState() =>
      _RemoteDesktopProfileEditPageState();
}

final class RemoteDesktopProfileEditArgs {
  const RemoteDesktopProfileEditArgs({
    this.serverId,
    this.profile,
    required this.onClose,
    this.onTestSessionOpening,
    this.ownRoute = false,
  });

  final String? serverId;

  /// The profile being edited, or null for one being added.
  final RemoteDesktopProfile? profile;

  /// Back to the list.
  final VoidCallback onClose;
  final ValueChanged<String?>? onTestSessionOpening;

  /// Whether this form owns its route's [PopGuard] (false when hosted inline
  /// and closed via [onClose]).
  final bool ownRoute;
}

typedef _ProfileFormKey = ({
  Object id,
  String? serverId,
  RemoteDesktopProtocol protocol,
  bool viewOnly,
  bool shared,
});

final class _ProfileFormState {
  const _ProfileFormState({
    required this.serverId,
    required this.protocol,
    required this.viewOnly,
    required this.shared,
  });

  final String? serverId;
  final RemoteDesktopProtocol protocol;
  final bool viewOnly;
  final bool shared;

  static const _unset = Object();

  _ProfileFormState copyWith({
    Object? serverId = _unset,
    RemoteDesktopProtocol? protocol,
    bool? viewOnly,
    bool? shared,
  }) => _ProfileFormState(
    serverId: identical(serverId, _unset) ? this.serverId : serverId as String?,
    protocol: protocol ?? this.protocol,
    viewOnly: viewOnly ?? this.viewOnly,
    shared: shared ?? this.shared,
  );
}

final class _ProfileFormNotifier extends Notifier<_ProfileFormState> {
  _ProfileFormNotifier(this._key);

  final _ProfileFormKey _key;

  @override
  _ProfileFormState build() => _ProfileFormState(
    serverId: _key.serverId,
    protocol: _key.protocol,
    viewOnly: _key.viewOnly,
    shared: _key.shared,
  );

  void setServerId(String? value) => state = state.copyWith(serverId: value);
  void setProtocol(RemoteDesktopProtocol value) =>
      state = state.copyWith(protocol: value);
  void setViewOnly(bool value) => state = state.copyWith(viewOnly: value);
  void setShared(bool value) => state = state.copyWith(shared: value);
}

final _profileFormProvider = NotifierProvider.autoDispose
    .family<_ProfileFormNotifier, _ProfileFormState, _ProfileFormKey>(
      _ProfileFormNotifier.new,
    );

class _RemoteDesktopProfileEditPageState
    extends ConsumerState<RemoteDesktopProfileEditPage> {
  late final TextEditingController _name;
  late final TextEditingController _host;
  late final TextEditingController _port;
  late final TextEditingController _username;
  late final TextEditingController _domain;
  late final TextEditingController _password;
  late final _ProfileFormKey _formKey;

  /// Opened with a saved password, shown only after [AppAuth.confirm].
  late final bool _storedPassword;

  /// The id this form will be saved under, made once.
  ///
  /// Not per save: connecting from here opens a session keyed by the profile's
  /// id, so an id that changed on save would leave the session pointing at a
  /// record that no longer exists — and a second Test would open a second
  /// session for one profile.
  late final String _id = widget.args.profile?.id ?? ShortId.generate();

  late final _inputs = [_name, _host, _port, _username, _domain, _password];
  late final _fieldChanges = Listenable.merge(_inputs);
  late final _baseline = EditBaseline(() {
    final form = ref.read(_profileFormProvider(_formKey));
    return [
      ...fieldValues(_inputs),
      form.serverId,
      form.protocol,
      form.viewOnly,
      form.shared,
    ];
  });

  @override
  void initState() {
    super.initState();
    final existing = widget.args.profile;
    final initialServerId = existing?.serverId ?? widget.args.serverId;
    final protocol = existing?.protocol ?? RemoteDesktopProtocol.rdp;
    _formKey = (
      id: Object(),
      serverId: initialServerId,
      protocol: protocol,
      viewOnly: existing?.viewOnly ?? false,
      shared: existing?.shared ?? true,
    );
    _name = TextEditingController(text: existing?.name ?? '');
    _host = TextEditingController(
      text: existing?.host ?? (initialServerId != null ? '127.0.0.1' : ''),
    );
    _port = TextEditingController(
      text: (existing?.port ?? protocol.defaultPort).toString(),
    );
    _username = TextEditingController(text: existing?.username ?? '');
    _domain = TextEditingController(text: existing?.domain ?? '');
    _password = TextEditingController(text: existing?.password ?? '');
    _storedPassword = existing?.password?.isNotEmpty ?? false;
    _baseline.mark();
  }

  @override
  void dispose() {
    _name.dispose();
    _host.dispose();
    _port.dispose();
    _username.dispose();
    _domain.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return EditGuard(
      listenable: _fieldChanges,
      isDirty: () => _baseline.isDirty,
      ownRoute: widget.args.ownRoute,
      child: _buildPage(context),
    );
  }

  Widget _buildPage(BuildContext context) {
    return Scaffold(
      appBar: CustomAppBar(
        leading: Btn.icon(
          text: MaterialLocalizations.of(context).backButtonTooltip,
          icon: const Icon(Icons.arrow_back),
          onTap: () async {
            if (await EditGuard.mayReplace(this.context) && mounted) _leave();
          },
        ),
        title: Text(
          widget.args.profile == null
              ? l10n.remoteDesktopAdd
              : l10n.remoteDesktopEdit,
        ),
        actions: _buildActions(),
      ),
      body: GestureDetector(
        onTap: () => FocusScope.of(context).unfocus(),
        child: _buildForm(),
      ),
    );
  }
}

// --- Widgets ---

extension _Widgets on _RemoteDesktopProfileEditPageState {
  static const _rowTheme = ListTileThemeData(
    contentPadding: EdgeInsets.symmetric(horizontal: 14),
    horizontalTitleGap: 11,
    minLeadingWidth: 0,
    minVerticalPadding: 6,
    minTileHeight: 46,
  );

  static const _stackBreakpoint = 420.0;
  static const _routeInlineBreakpoint = 440.0;
  static const _protocolInlineBreakpoint = 300.0;

  Widget _buildForm() {
    final form = ref.watch(_profileFormProvider(_formKey));
    final notifier = ref.read(_profileFormProvider(_formKey).notifier);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(13, 10, 13, 34),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 580),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final textScale = math.max(
                1.0,
                MediaQuery.textScalerOf(context).scale(1.0),
              );
              final effectiveWidth = constraints.maxWidth / textScale;
              final narrow = effectiveWidth < _stackBreakpoint;
              final compactRoute = effectiveWidth < _routeInlineBreakpoint;
              final compactProtocol =
                  effectiveWidth < _protocolInlineBreakpoint;
              return ListTileTheme.merge(
                contentPadding: _rowTheme.contentPadding,
                horizontalTitleGap: _rowTheme.horizontalTitleGap,
                minLeadingWidth: _rowTheme.minLeadingWidth,
                minVerticalPadding: _rowTheme.minVerticalPadding,
                minTileHeight: _rowTheme.minTileHeight,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildIdentityCard(
                      form.protocol,
                      notifier,
                      narrow: narrow,
                      compactProtocol: compactProtocol,
                    ),
                    _buildConnectionHeading(form.serverId, form.protocol),
                    _buildConnectionCard(
                      form,
                      notifier,
                      compactRoute: compactRoute,
                    ),
                    GroupTitle(context.l10n.authShort),
                    _buildAuthCard(form.protocol, narrow: narrow),
                    GroupTitle(context.l10n.behaviour),
                    _buildBehaviourCard(form, notifier),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildIdentityCard(
    RemoteDesktopProtocol protocol,
    _ProfileFormNotifier notifier, {
    required bool narrow,
    required bool compactProtocol,
  }) {
    final nameField = _fieldPadding(
      Input(controller: _name, label: libL10n.name, noWrap: true),
    );
    final protocolTabs = _buildProtocolTabs(protocol, notifier);
    if (narrow) {
      return _groupedCard([
        nameField,
        if (compactProtocol)
          ListTile(
            title: Text(l10n.remoteDesktopProtocol),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 7, bottom: 2),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: protocolTabs,
              ),
            ),
          )
        else
          ListTile(
            title: Text(l10n.remoteDesktopProtocol),
            trailing: protocolTabs,
          ),
      ]);
    }
    return _groupedCard([
      Row(
        children: [
          Expanded(
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: BorderDirectional(
                  end: BorderSide(
                    width: Hairline.thickness,
                    color: Hairline.color(context),
                  ),
                ),
              ),
              child: nameField,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: protocolTabs,
          ),
        ],
      ),
    ]);
  }

  Widget _buildProtocolTabs(
    RemoteDesktopProtocol protocol,
    _ProfileFormNotifier notifier,
  ) => SegmentedTabs<RemoteDesktopProtocol>(
    trackColor: Theme.of(context).colorScheme.surfaceContainerHigh,
    segments: const [
      SegmentedTab(value: RemoteDesktopProtocol.rdp, label: 'RDP'),
      SegmentedTab(value: RemoteDesktopProtocol.vnc, label: 'VNC'),
    ],
    selected: protocol,
    onSelected: (next) {
      final oldDefault = protocol.defaultPort.toString();
      notifier.setProtocol(next);
      if (_port.text.isEmpty || _port.text == oldDefault) {
        _port.text = next.defaultPort.toString();
      }
    },
  );

  Widget _buildConnectionHeading(
    String? serverId,
    RemoteDesktopProtocol protocol,
  ) {
    if (serverId == null) {
      return GroupTitle(context.l10n.connection);
    }
    final spi = ref.watch(serversProvider.select((s) => s.servers[serverId]));
    final validRelay = spi != null && _canRelayDesktop(spi);
    final transport = validRelay ? _effectiveTransportOf(serverId, spi) : null;
    final prefix = transport == null ? null : _transportLabel(transport);
    final serverName = spi?.name ?? serverId;
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([_host, _port]),
      builder: (_, _) {
        final host = _host.text.trim().isEmpty ? '127.0.0.1' : _host.text.trim();
        final port = _port.text.trim().isEmpty
            ? '${protocol.defaultPort}'
            : _port.text.trim();
        final routeText = prefix == null
            ? '$serverName → $host:$port'
            : '$prefix · $serverName → $host:$port';
        return GroupTitle(
          key: const ValueKey('rd:edit:tunnel'),
          context.l10n.connection,
          right: routeText,
          rightColor: validRelay ? null : scheme.error,
        );
      },
    );
  }

  Widget _buildConnectionCard(
    _ProfileFormState form,
    _ProfileFormNotifier notifier, {
    required bool compactRoute,
  }) {
    final servers = ref.watch(serversProvider);
    final available = [
      for (final id in servers.serverOrder)
        if (servers.servers[id] case final s? when _canRelayDesktop(s)) s,
    ];
    final serverId = form.serverId;
    final viaServer = serverId != null;
    final selectedSpi = serverId == null ? null : servers.servers[serverId];
    final validSelected = selectedSpi != null && _canRelayDesktop(selectedSpi);
    final showRouteMode = available.isNotEmpty || viaServer;

    final rows = <Widget>[
      if (showRouteMode)
        _buildRouteRow(
          viaServer: viaServer,
          selectedId: validSelected ? selectedSpi.id : null,
          available: available,
          notifier: notifier,
          compact: compactRoute,
        ),
      if (viaServer)
        _buildServerRow(
          serverId: serverId,
          spi: selectedSpi,
          validRelay: validSelected,
          hasServers: available.isNotEmpty,
          notifier: notifier,
        ),
      _splitFields(
        first: _fieldPadding(
          Input(
            controller: _host,
            label: libL10n.host,
            hint: viaServer ? '127.0.0.1' : null,
            suggestion: false,
            noWrap: true,
          ),
        ),
        second: _fieldPadding(
          Input(
            controller: _port,
            label: libL10n.port,
            type: TextInputType.number,
            noWrap: true,
          ),
        ),
        secondWidth: 112,
      ),
    ];
    return _groupedCard(rows);
  }

  Widget _buildRouteRow({
    required bool viaServer,
    required String? selectedId,
    required List<Spi> available,
    required _ProfileFormNotifier notifier,
    required bool compact,
  }) {
    final tabs = SegmentedTabs<bool>(
      key: const ValueKey('rd:edit:route-mode'),
      trackColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      segments: [
        SegmentedTab(value: false, label: l10n.remoteDesktopDirect),
        SegmentedTab(value: true, label: l10n.remoteDesktopViaServer),
      ],
      selected: viaServer,
      onSelected: (useTunnel) {
        if (useTunnel) {
          final nextId = selectedId ?? available.firstOrNull?.id;
          if (nextId == null) return;
          notifier.setServerId(nextId);
          if (_host.text.trim().isEmpty) _host.text = '127.0.0.1';
        } else {
          notifier.setServerId(null);
          if (_host.text.trim() == '127.0.0.1') _host.clear();
        }
      },
    );
    if (compact) {
      return ListTile(
        title: Text(l10n.remoteDesktopRoute),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 7, bottom: 2),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: tabs,
          ),
        ),
      );
    }
    return ListTile(
      title: Text(l10n.remoteDesktopRoute),
      trailing: tabs,
    );
  }

  Widget _buildServerRow({
    required String serverId,
    required Spi? spi,
    required bool validRelay,
    required bool hasServers,
    required _ProfileFormNotifier notifier,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final transport = validRelay ? _effectiveTransportOf(serverId, spi) : null;
    final transportLabel = transport == null ? null : _transportLabel(transport);
    final isMonitor = transport == ServerTransport.monitorHttp;
    final name = spi?.name ?? serverId;

    return InkWell(
      key: const ValueKey('rd:edit:server-select'),
      onTap: hasServers
          ? () async {
              final picked = await pickServer(
                context,
                title: libL10n.server,
                where: (_, s) => _canRelayDesktop(s),
                selectedId: validRelay ? spi?.id : null,
              );
              if (picked != null && mounted) {
                notifier.setServerId(picked.id);
              }
            }
          : null,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 46),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Text(libL10n.server, style: theme.textTheme.bodyLarge),
              const SizedBox(width: 12),
              Expanded(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (transportLabel != null) ...[
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: isMonitor
                              ? scheme.primary.withValues(alpha: 0.14)
                              : scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          child: Text(
                            transportLabel,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: isMonitor
                                  ? scheme.primary
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 7),
                    ],
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.end,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: validRelay ? scheme.onSurface : scheme.error,
                        ),
                      ),
                    ),
                    if (hasServers) ...[
                      const SizedBox(width: 4),
                      Icon(
                        Icons.chevron_right,
                        size: 18,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAuthCard(
    RemoteDesktopProtocol protocol, {
    required bool narrow,
  }) {
    final isRdp = protocol == RemoteDesktopProtocol.rdp;
    final rows = <Widget>[
      if (isRdp) ...[
        if (narrow) ...[
          _fieldPadding(
            Input(controller: _username, label: libL10n.user, noWrap: true),
          ),
          _fieldPadding(
            Input(
              controller: _domain,
              label: l10n.remoteDesktopDomain,
              noWrap: true,
            ),
          ),
        ] else
          _splitFields(
            first: _fieldPadding(
              Input(controller: _username, label: libL10n.user, noWrap: true),
            ),
            second: _fieldPadding(
              Input(
                controller: _domain,
                label: l10n.remoteDesktopDomain,
                noWrap: true,
              ),
            ),
          ),
      ],
      _fieldPadding(
        Input(
          controller: _password,
          label: l10n.remoteDesktopPassword,
          hint: protocol == RemoteDesktopProtocol.vnc
              ? l10n.remoteDesktopVncPasswordHint
              : null,
          obscureText: true,
          onReveal: _storedPassword ? AppAuth.confirm : null,
          suggestion: false,
          noWrap: true,
        ),
      ),
    ];
    return _groupedCard(rows);
  }

  Widget _buildBehaviourCard(
    _ProfileFormState form,
    _ProfileFormNotifier notifier,
  ) => _groupedCard([
    _switchRow(
      title: l10n.remoteDesktopViewOnly,
      value: form.viewOnly,
      onChanged: notifier.setViewOnly,
    ),
    if (form.protocol == RemoteDesktopProtocol.vnc)
      _switchRow(
        title: l10n.remoteDesktopShareSession,
        value: form.shared,
        onChanged: notifier.setShared,
      ),
  ]);

  Widget _groupedCard(List<Widget> rows) {
    final sep = Divider(
      height: Hairline.thickness,
      thickness: Hairline.thickness,
      color: Hairline.color(context),
    );
    return CardX(
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) sep,
            rows[i],
          ],
        ],
      ),
    );
  }

  Widget _fieldPadding(Widget child) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
    child: child,
  );

  Widget _splitFields({
    required Widget first,
    required Widget second,
    double? secondWidth,
  }) => Row(
    children: [
      Expanded(
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: BorderDirectional(
              end: BorderSide(
                width: Hairline.thickness,
                color: Hairline.color(context),
              ),
            ),
          ),
          child: first,
        ),
      ),
      if (secondWidth != null)
        SizedBox(width: secondWidth, child: second)
      else
        Expanded(child: second),
    ],
  );

  Widget _switchRow({
    required String title,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) => ListTile(
    title: Text(title),
    trailing: SwitchX(value: value, onChanged: onChanged),
    onTap: () => onChanged(!value),
  );

  ServerTransport? _effectiveTransportOf(String serverId, Spi? spi) =>
      ref.watchPresentEffectiveTransport(serverId) ??
      (spi == null ? null : SpiRouteQuery.primaryTransportOf(spi));

  String _transportLabel(ServerTransport transport) => switch (transport) {
    ServerTransport.monitorHttp => 'Monitor',
    ServerTransport.local => 'Local',
    ServerTransport.ssh => 'SSH',
  };
}

bool _canRelayDesktop(Spi spi) =>
    SpiCapabilities.ofSpi(spi, granted: MonitorAccess.granted).tcpRelay;

// --- Actions ---

extension _Actions on _RemoteDesktopProfileEditPageState {
  List<Widget> _buildActions() {
    final existing = widget.args.profile;
    return [
      Btn.text(onTap: _connect, text: libL10n.test),
      if (existing != null)
        Btn.icon(
          onTap: () => _delete(existing),
          text: libL10n.delete,
          icon: const Icon(Icons.delete),
        ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7),
        child: FilledButton(
          onPressed: _save,
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 17),
            visualDensity: VisualDensity.compact,
          ),
          child: Text(libL10n.save),
        ),
      ),
    ];
  }

  Future<void> _save() async {
    if (_draft() == null) return;
    if (!await ensureVaultPersisted(context) || !mounted) return;
    final profile = _draft();
    if (profile == null) return;
    final existing = widget.args.profile;
    final notifier = ref.read(allRemoteDesktopProfilesProvider.notifier);
    try {
      if (existing == null) {
        notifier.add(profile);
      } else {
        notifier.update(existing, profile);
      }
      if (existing?.serverId case final oldSid?) {
        ref.invalidate(remoteDesktopProfilesProvider(oldSid));
      }
      if (profile.serverId case final newSid?) {
        ref.invalidate(remoteDesktopProfilesProvider(newSid));
      }
    } on DuplicateNameException {
      // The name is unique in the schema rather than in whichever dialog last
      // remembered to check, so this is where a collision is found. The page
      // stays open on the name that has to change.
      Toast.show(l10n.remoteDesktopUniqueName);
      return;
    } catch (error, stackTrace) {
      context.showErrSheet(error, stackTrace);
      return;
    }
    _baseline.mark();
    _leave();
  }

  Future<void> _delete(RemoteDesktopProfile profile) async {
    final confirmed = await context.showSheet<bool>(
      title: libL10n.attention,
      child: Text(l10n.remoteDesktopDeleteProfile(profile.name)),
      actions: Btnx.cancelOk,
    );
    if (confirmed != true || !mounted) return;
    ref
        .read(remoteDesktopSessionsProvider.notifier)
        .closeForProfile(profile.id);
    ref.read(allRemoteDesktopProfilesProvider.notifier).delete(profile.id);
    if (profile.serverId case final sid?) {
      ref.invalidate(remoteDesktopProfilesProvider(sid));
    }
    if (!mounted) return;
    _baseline.mark();
    _leave();
  }

  /// Opens a session for what the fields say right now, saved or not.
  ///
  /// The draft rather than the stored record, so a host can be corrected and
  /// tried without committing it first. It carries [_id], so saving afterwards
  /// updates the record the session was opened from.
  Future<void> _connect() async {
    final profile = _draft();
    if (profile == null || !mounted) return;

    // A session for this id may already be open — carrying the host and
    // password as they were when it started. This button is how corrected
    // fields are tried, so the old connection goes rather than being focused:
    // `open` on an existing id only selects it.
    final sessions = ref.read(remoteDesktopSessionsProvider.notifier);
    if (ref
        .read(remoteDesktopSessionsProvider)
        .sessions
        .containsKey(profile.id)) {
      sessions.close(profile.id);
    }

    try {
      await openRemoteDesktop(
        context,
        ref,
        profile,
        sessionPassword: _password.text,
        onOpening: () => widget.args.onTestSessionOpening?.call(profile.id),
        switchToTab: false,
      );
    } finally {
      widget.args.onTestSessionOpening?.call(null);
    }
  }
}

// --- Utils ---

extension _Utils on _RemoteDesktopProfileEditPageState {
  /// What the fields say, or null after saying why they say nothing usable.
  RemoteDesktopProfile? _draft() {
    final form = ref.read(_profileFormProvider(_formKey));
    final port = int.tryParse(_port.text.trim());
    final rawHost = _host.text.trim();
    final host = rawHost.isEmpty && form.serverId != null
        ? '127.0.0.1'
        : rawHost;
    final error = validateRemoteDesktopProfileInput(
      name: _name.text,
      host: host,
      port: port,
      protocol: form.protocol,
      username: _username.text,
      domain: _domain.text,
      password: _password.text,
    );
    if (error != null) {
      Toast.show(error);
      return null;
    }
    final servers = ref.read(serversProvider);
    if (form.serverId != null) {
      final target = servers.servers[form.serverId];
      if (target == null || !_canRelayDesktop(target)) {
        Toast.show(libL10n.server);
        return null;
      }
    }
    final existing = widget.args.profile;
    return RemoteDesktopProfile(
      id: _id,
      serverId: form.serverId,
      name: _name.text.trim(),
      protocol: form.protocol,
      host: host,
      port: port!,
      username: form.protocol == RemoteDesktopProtocol.rdp
          ? _emptyToNull(_username.text)
          : null,
      domain: form.protocol == RemoteDesktopProtocol.rdp
          ? _emptyToNull(_domain.text)
          : null,
      password: _password.text.isEmpty ? null : _password.text,
      viewOnly: form.viewOnly,
      shared: form.protocol == RemoteDesktopProtocol.vnc ? form.shared : true,
      trustedCertSha256: existing?.trustedCertSha256,
    ).clearTrustWhenEndpointChanged(existing);
  }

  /// Leaves the editor, back to the list.
  void _leave() => widget.args.onClose();
}

/// Opens [profile], switching to the remote desktop tab for list actions.
///
/// Shared by the list's rows and the editor's Test action: both have the same
/// question to answer — a profile with no stored password needs one before
/// there is anything to connect with — and answering it twice is how the two
/// would come to disagree.
Future<bool> openRemoteDesktop(
  BuildContext context,
  WidgetRef ref,
  RemoteDesktopProfile profile, {
  String? sessionPassword,
  VoidCallback? onOpening,
  bool switchToTab = true,
}) async {
  final sessions = ref.read(remoteDesktopSessionsProvider.notifier);
  final existing = ref.read(remoteDesktopSessionsProvider).byId(profile.id);
  if (existing != null) {
    if (existing.profile.sameEndpointAs(profile)) {
      sessions.select(profile.id);
      if (switchToTab) {
        ref.read(homeTabRequestProvider.notifier).go(AppTab.remoteDesktop);
      }
      return true;
    }
    final replace = await showRowsSheet<bool>(
      context,
      title: profile.name,
      rows: (sheetContext) => [
        SheetChoiceTile(
          key: const ValueKey('rd:connect:replace'),
          icon: Icons.refresh,
          title: l10n.remoteDesktopReconnect,
          subtitle: '${profile.host}:${profile.port}',
          selected: false,
          onTap: () => Navigator.of(sheetContext).pop(true),
        ),
        SheetChoiceTile(
          key: const ValueKey('rd:connect:resume'),
          icon: Icons.play_arrow,
          title: libL10n.running,
          subtitle: '${existing.profile.host}:${existing.profile.port}',
          selected: false,
          onTap: () => Navigator.of(sheetContext).pop(false),
        ),
      ],
    );
    if (replace == null || !context.mounted) return false;
    if (!replace) {
      sessions.select(profile.id);
      if (switchToTab) {
        ref.read(homeTabRequestProvider.notifier).go(AppTab.remoteDesktop);
      }
      return true;
    }
    sessions.close(profile.id);
  }
  var password = sessionPassword?.isNotEmpty == true
      ? sessionPassword
      : profile.password;
  if (password == null) {
    password = await _askPassword(context, profile);
    if (password == null) return false;
  }
  onOpening?.call();
  sessions.open(profile, sessionPassword: password);
  if (switchToTab) {
    ref.read(homeTabRequestProvider.notifier).go(AppTab.remoteDesktop);
  }
  return true;
}

/// The password a profile without a stored one cannot connect without.
///
/// Used once for the session being opened; never persisted to the profile.
Future<String?> _askPassword(
  BuildContext context,
  RemoteDesktopProfile profile,
) {
  final controller = TextEditingController();
  return context.showSheet<String>(
    title: '${profile.protocol.name.toUpperCase()} ${libL10n.pwd}',
    childBuilder: (dialogContext) => DisposeWith(
      notifiers: [controller],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (profile.username case final username?) ...[
            Text(username, style: UIs.text13Grey),
            const SizedBox(height: 8),
          ],
          Input(
            controller: controller,
            hint: libL10n.pwd,
            obscureText: true,
            autoFocus: true,
            onSubmitted: (value) =>
                _answerPassword(dialogContext, profile, value),
          ),
        ],
      ),
    ),
    actionsBuilder: (dialogContext) => [
      Btn.cancel(),
      Btn.text(
        onTap: () =>
            _answerPassword(dialogContext, profile, controller.text),
        text: profile.protocol == RemoteDesktopProtocol.vnc
            ? l10n.connect
            : libL10n.ok,
      ),
    ],
  );
}

/// Answers the password dialog, or refuses the answer and leaves it open.
///
/// The dialog itself is closed here — the button that was pressed carries an
/// `onTap` of its own, so it is this that has to hand the value over.
void _answerPassword(
  BuildContext dialogContext,
  RemoteDesktopProfile profile,
  String password,
) {
  // The form's own rule, from Rust: any length, ASCII only (#1637).
  if (profile.protocol == RemoteDesktopProtocol.vnc &&
      ffi.desktopValidateVncPassword(password: password) != null) {
    Toast.show(l10n.remoteDesktopVncPasswordAscii);
    return;
  }
  dialogContext.popSheet(password);
}

String? _emptyToNull(String value) {
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// What the form refuses to save, in the words the toast shows. The rules are
/// `sbm_parser::desktop`'s — the ones the monitor agent applies to the web
/// panel's routes — so this only says what was typed and phrases the answer.
String? validateRemoteDesktopProfileInput({
  required String name,
  required String host,
  required int? port,
  required RemoteDesktopProtocol protocol,
  required String username,
  required String password,
  String domain = '',
}) {
  final rdp = protocol == RemoteDesktopProtocol.rdp;
  final refused = ffi.desktopValidateProfile(
    input: ffi.ProfileInput(
      // What the profile will carry: the rules refuse untrimmed values.
      name: name.trim(),
      protocol: protocol.name,
      host: host.trim(),
      port: port,
      // A VNC profile keeps neither.
      username: rdp ? username.trim() : null,
      domain: rdp ? domain.trim() : null,
    ),
  );
  if (refused != null) {
    return switch (refused) {
      ffi.ProfileError.nameRequired => l10n.remoteDesktopNameRequired,
      ffi.ProfileError.invalidName => l10n.remoteDesktopNameInvalid,
      ffi.ProfileError.invalidProtocol => l10n.remoteDesktopProtocolInvalid,
      ffi.ProfileError.hostRequired => l10n.remoteDesktopHostRequired,
      ffi.ProfileError.invalidHost => l10n.remoteDesktopHostInvalid,
      ffi.ProfileError.invalidPort => l10n.remoteDesktopPortRequired,
      ffi.ProfileError.usernameRequired => l10n.remoteDesktopUsernameRequired,
      ffi.ProfileError.invalidCredential => l10n.remoteDesktopCredentialInvalid,
    };
  }
  if (rdp) return null;
  return switch (ffi.desktopValidateVncPassword(password: password)) {
    null => null,
    ffi.VncPasswordError.notAscii => l10n.remoteDesktopVncPasswordAscii,
  };
}
