import 'dart:async';
import 'dart:async' as dart_async show AsyncError;

import 'package:fl_lib/fl_lib.dart';
import 'package:fl_pi_llm_ui/fl_pi_llm_ui.dart' show llmL10n;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/core/monitor/http.dart';
import 'package:server_box/core/route/route_dial_service.dart';
import 'package:server_box/data/model/app/error.dart';
import 'package:server_box/data/model/server/monitor/monitor_api_token.dart';
import 'package:server_box/data/model/server/server_private_info.dart';

const _unset = Object();

/// Narrow Monitor API-token admin client surface consumed by
/// [MonitorApiTokensPage], enabling widget tests to inject a fake client
/// without opening live sockets.
abstract interface class MonitorApiTokensClient {
  String get mcpEndpointUrl;

  Future<List<MonitorApiToken>> apiTokens();

  Future<MonitorMcpPolicy> mcpPolicy();

  Future<MonitorMcpPolicy> saveMcpPolicy({
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  });

  Future<({MonitorApiToken token, String value})> createApiToken({
    required String name,
    required String password,
    List<String>? scopes,
    MonitorMcpCommandPolicy? commands,
    int? days,
  });

  Future<MonitorApiToken> updateApiToken(
    int id, {
    required String name,
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  });

  Future<void> revokeApiToken(int id);
}

/// Holder seam wrapping [RouteMonitorHolder] for `_MonitorApiTokensNotifier`.
abstract interface class MonitorApiTokensHolder {
  Future<T> run<T>(Future<T> Function(MonitorApiTokensClient client) action);

  void release();
}

final class _HttpMonitorApiTokensClient implements MonitorApiTokensClient {
  const _HttpMonitorApiTokensClient(this._client);

  final MonitorHttpClient _client;

  @override
  String get mcpEndpointUrl => _client.mcpEndpointUrl;

  @override
  Future<List<MonitorApiToken>> apiTokens() => _client.apiTokens();

  @override
  Future<MonitorMcpPolicy> mcpPolicy() => _client.mcpPolicy();

  @override
  Future<MonitorMcpPolicy> saveMcpPolicy({
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  }) => _client.saveMcpPolicy(
    scopes: scopes,
    commands: commands,
    password: password,
  );

  @override
  Future<({MonitorApiToken token, String value})> createApiToken({
    required String name,
    required String password,
    List<String>? scopes,
    MonitorMcpCommandPolicy? commands,
    int? days,
  }) => _client.createApiToken(
    name: name,
    password: password,
    scopes: scopes,
    commands: commands,
    days: days,
  );

  @override
  Future<MonitorApiToken> updateApiToken(
    int id, {
    required String name,
    required List<String> scopes,
    required MonitorMcpCommandPolicy commands,
    required String password,
  }) => _client.updateApiToken(
    id,
    name: name,
    scopes: scopes,
    commands: commands,
    password: password,
  );

  @override
  Future<void> revokeApiToken(int id) => _client.revokeApiToken(id);
}

final class _RouteMonitorApiTokensHolder implements MonitorApiTokensHolder {
  _RouteMonitorApiTokensHolder(Spi spi)
    : _holder = RouteMonitorHolder(
        (cancel) => RouteDialService.acquireMonitor(spi, cancel: cancel),
      );

  final RouteMonitorHolder _holder;

  @override
  Future<T> run<T>(Future<T> Function(MonitorApiTokensClient client) action) =>
      _holder.run((client) => action(_HttpMonitorApiTokensClient(client)));

  @override
  void release() => _holder.release();
}

typedef _ApiTokensKey = ({
  Object token,
  Spi spi,
  MonitorApiTokensHolder Function(Spi spi)? createHolder,
});

final class _MonitorApiTokensState {
  final List<MonitorApiToken>? tokens;
  final MonitorMcpPolicy? policy;
  final String? mcpEndpointUrl;
  final String? error;

  const _MonitorApiTokensState({
    this.tokens,
    this.policy,
    this.mcpEndpointUrl,
    this.error,
  });

  _MonitorApiTokensState copyWith({
    Object? tokens = _unset,
    Object? policy = _unset,
    Object? mcpEndpointUrl = _unset,
    Object? error = _unset,
  }) => _MonitorApiTokensState(
    tokens: identical(tokens, _unset)
        ? this.tokens
        : tokens as List<MonitorApiToken>?,
    policy: identical(policy, _unset)
        ? this.policy
        : policy as MonitorMcpPolicy?,
    mcpEndpointUrl: identical(mcpEndpointUrl, _unset)
        ? this.mcpEndpointUrl
        : mcpEndpointUrl as String?,
    error: identical(error, _unset) ? this.error : error as String?,
  );
}

final _apiTokensProvider = NotifierProvider.autoDispose
    .family<_MonitorApiTokensNotifier, _MonitorApiTokensState, _ApiTokensKey>(
      _MonitorApiTokensNotifier.new,
    );

final class _MonitorApiTokensNotifier extends Notifier<_MonitorApiTokensState> {
  _MonitorApiTokensNotifier(this._key);
  final _ApiTokensKey _key;

  late MonitorApiTokensHolder _holder;
  var _loadSeq = 0;

  Future<T> run<T>(Future<T> Function(MonitorApiTokensClient client) action) =>
      _holder.run(action);

  @override
  _MonitorApiTokensState build() {
    final holder = _holder =
        _key.createHolder?.call(_key.spi) ??
        _RouteMonitorApiTokensHolder(_key.spi);
    ref.onDispose(holder.release);
    Future.microtask(load);
    return const _MonitorApiTokensState();
  }

  Future<void> load() async {
    if (!ref.mounted) return;
    final holder = _holder;
    final seq = ++_loadSeq;
    bool current() => ref.mounted && identical(holder, _holder) && seq == _loadSeq;
    try {
      final result = await holder.run((client) async {
        final List<MonitorApiToken> tokens;
        final MonitorMcpPolicy policy;
        try {
          (tokens, policy) = await (
            client.apiTokens(),
            client.mcpPolicy(),
          ).wait;
        } on ParallelWaitError<
          (List<MonitorApiToken>?, MonitorMcpPolicy?),
          (dart_async.AsyncError?, dart_async.AsyncError?)
        > catch (e) {
          final cause = e.errors.$1 ?? e.errors.$2;
          if (cause != null) {
            Error.throwWithStackTrace(cause.error, cause.stackTrace);
          }
          rethrow;
        }
        return (
          tokens: tokens,
          policy: policy,
          endpointUrl: client.mcpEndpointUrl,
        );
      });
      if (!current()) return;
      state = state.copyWith(
        tokens: result.tokens,
        policy: result.policy,
        mcpEndpointUrl: result.endpointUrl,
        error: null,
      );
    } catch (e) {
      if (!current()) return;
      state = state.copyWith(error: monitorTokenErrText(e));
    }
  }

  void setPolicy(MonitorMcpPolicy policy) =>
      state = state.copyWith(policy: policy);
}

final class _PermFieldsKey {
  final Set<String> initialScopes;
  final String initialMode;

  _PermFieldsKey({required this.initialScopes, required this.initialMode});
}

final class _PermFieldsState {
  final Set<String> scopes;
  final String mode;

  const _PermFieldsState({required this.scopes, required this.mode});

  _PermFieldsState copyWith({Set<String>? scopes, String? mode}) =>
      _PermFieldsState(
        scopes: scopes ?? this.scopes,
        mode: mode ?? this.mode,
      );
}

final _permFieldsProvider = NotifierProvider.autoDispose
    .family<_PermFieldsNotifier, _PermFieldsState, _PermFieldsKey>(
      _PermFieldsNotifier.new,
    );

final class _PermFieldsNotifier extends Notifier<_PermFieldsState> {
  _PermFieldsNotifier(this._key);
  final _PermFieldsKey _key;

  @override
  _PermFieldsState build() => _PermFieldsState(
    scopes: {..._key.initialScopes},
    mode: _key.initialMode,
  );

  void setScope(String scope, bool enabled) {
    final next = {...state.scopes};
    if (enabled) {
      next.add(scope);
    } else {
      next.remove(scope);
    }
    state = state.copyWith(scopes: next);
  }

  void setMode(String mode) => state = state.copyWith(mode: mode);
}

/// MCP access (`/api/v1/api-tokens*`, #1681): endpoint URL, global permission
/// ceiling, and per-token scopes and command rules.
final class MonitorApiTokensArgs {
  final Spi spi;

  /// Optional holder factory for tests, overriding the default pooled
  /// [RouteMonitorHolder].
  @visibleForTesting
  final MonitorApiTokensHolder Function(Spi spi)? createHolder;

  const MonitorApiTokensArgs(this.spi, {@visibleForTesting this.createHolder});
}

final class MonitorApiTokensPage extends ConsumerStatefulWidget {
  final MonitorApiTokensArgs args;

  const MonitorApiTokensPage({super.key, required this.args});

  static const route = AppRouteArg<void, MonitorApiTokensArgs>(
    page: MonitorApiTokensPage.new,
    path: '/server/monitor_settings/api_tokens',
  );

  @override
  ConsumerState<MonitorApiTokensPage> createState() =>
      _MonitorApiTokensPageState();
}

final class _MonitorApiTokensPageState
    extends ConsumerState<MonitorApiTokensPage> {
  final _stateKey = Object();

  _ApiTokensKey get _key => (
    token: _stateKey,
    spi: widget.args.spi,
    createHolder: widget.args.createHolder,
  );

  @override
  Widget build(BuildContext context) => _buildPage(context);
}

// --- Build ---

extension on _MonitorApiTokensPageState {
  Widget _buildPage(BuildContext context) {
    final key = _key;
    final s = ref.watch(_apiTokensProvider(key));
    final notifier = ref.read(_apiTokensProvider(key).notifier);
    final tokens = s.tokens;
    final policy = s.policy;
    final endpointUrl = s.mcpEndpointUrl;
    return Scaffold(
      appBar: CustomAppBar(
        title: Text(l10n.monitorMcpAccess),
        actions: [
          Btn.icon(
            text: l10n.monitorMcpNewToken,
            icon: Icon(
              Icons.add,
              color: (tokens != null && s.error == null)
                  ? null
                  : Theme.of(context).disabledColor,
            ),
            onTap: (tokens != null && s.error == null) ? _create : null,
          ),
        ],
      ),
      body: s.error != null
          ? PageIssueView(
              title: libL10n.error,
              detail: s.error!,
              onRetry: notifier.load,
            )
          : tokens == null
          ? const Center(
              child: SizedLoading(
                36,
                padding: 0,
                builder: SizedLoading.circularBuilder,
              ),
            )
          : ListView(
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
              children: [
                if (endpointUrl != null)
                  ListTile(
                    leading: const Icon(Icons.link),
                    title: Text(l10n.monitorMcpEndpoint),
                    subtitle: Text(endpointUrl, style: UIs.textGrey),
                    trailing: Btn.icon(
                      icon: const Icon(Icons.copy, size: 18),
                      onTap: () => Pfs.copy(endpointUrl),
                    ),
                  ).cardx,
                if (policy != null)
                  ListTile(
                    leading: const Icon(Icons.tune),
                    title: Text(l10n.monitorMcpGlobalPolicy),
                    subtitle: Text(
                      _scopesSummary(
                        _effectivePolicyScopes(policy),
                        policy.commands,
                      ),
                      style: UIs.textGrey,
                    ),
                    trailing: const Icon(Icons.keyboard_arrow_right),
                    onTap: () => _editGlobalPolicy(policy),
                  ).cardx,
                CenterGreyTitle(l10n.monitorMcpTokens),
                if (tokens.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 27),
                    child: Center(
                      child: Text(l10n.monitorMcpNoTokens, style: UIs.textGrey),
                    ),
                  )
                else
                  for (final token in tokens)
                    ListTile(
                      leading: const Icon(Icons.key_outlined),
                      title: Text(
                        token.expired
                            ? '${token.name} (${l10n.monitorMcpExpired})'
                            : token.name,
                      ),
                      subtitle: Text(
                        _tokenSubtitle(token),
                        style: UIs.textGrey,
                        maxLines: 3,
                      ),
                      onTap: () => _editToken(token),
                      trailing: Btn.icon(
                        icon: const Icon(Icons.delete_outline),
                        onTap: () => _revoke(token),
                      ),
                    ).cardx,
              ],
            ),
    );
  }
}

// --- Actions ---

extension on _MonitorApiTokensPageState {
  bool _isSameKey(_ApiTokensKey key) =>
      mounted &&
      widget.args.spi == key.spi &&
      widget.args.createHolder == key.createHolder;

  Future<void> _editGlobalPolicy(MonitorMcpPolicy current) async {
    final key = _key;
    final notifier = ref.read(_apiTokensProvider(key).notifier);
    final saved = await _askPolicy(
      context,
      current,
      isActive: () => _isSameKey(key),
      onSubmit: (edited) async {
        final saved = await notifier.run(
          (client) => client.saveMcpPolicy(
            scopes: edited.scopes,
            commands: edited.commands,
            password: edited.password,
          ),
        );
        // Reconciled here rather than from the sheet's result: the save can
        // finish after its sheet was dismissed.
        if (_isSameKey(key)) notifier.setPolicy(saved);
        return saved;
      },
    );
    if (saved == null || !_isSameKey(key)) return;
    Toast.show(libL10n.saved);
  }

  Future<void> _create() async {
    final key = _key;
    final notifier = ref.read(_apiTokensProvider(key).notifier);
    var handled = false;
    Future<void> revealAndReload(String secret) async {
      if (handled || !_isSameKey(key)) return;
      handled = true;
      await _showToken(context, secret);
      if (!_isSameKey(key)) return;
      await notifier.load();
    }

    final secret = await _askAndMintToken(
      context,
      notifier.run,
      isActive: () => _isSameKey(key),
      onLateCreated: (value) => unawaited(revealAndReload(value)),
    );
    if (secret == null) return;
    await revealAndReload(secret);
  }

  Future<void> _editToken(MonitorApiToken token) async {
    final key = _key;
    final notifier = ref.read(_apiTokensProvider(key).notifier);
    final saved = await _askEditToken(
      context,
      token,
      isActive: () => _isSameKey(key),
      onSubmit: (edited) async {
        await notifier.run(
          (client) => client.updateApiToken(
            token.id,
            name: edited.name,
            scopes: edited.scopes,
            commands: edited.commands,
            password: edited.password,
          ),
        );
        // Reconciled here rather than from the sheet's result: the save can
        // finish after its sheet was dismissed.
        if (_isSameKey(key)) await notifier.load();
      },
    );
    if (saved != true || !_isSameKey(key)) return;
    Toast.show(libL10n.saved);
  }

  Future<void> _revoke(MonitorApiToken token) async {
    final key = _key;
    final notifier = ref.read(_apiTokensProvider(key).notifier);
    final ok = await context.showSheet<bool>(
      title: l10n.monitorMcpRevoke,
      child: Text(l10n.monitorMcpRevokeHint(token.name)),
      actions: Btnx.cancelOk,
    );
    if (ok != true || !_isSameKey(key)) return;
    try {
      await notifier.run((client) => client.revokeApiToken(token.id));
      if (!_isSameKey(key)) return;
      await notifier.load();
    } catch (e) {
      if (!_isSameKey(key)) return;
      Toast.show(monitorTokenErrText(e));
    }
  }
}

// --- Utils & Sheets ---

String monitorScopeLabel(String scope) => switch (scope) {
  MonitorApiToken.scopeRead => l10n.monitorMcpScopeRead,
  MonitorApiToken.scopeFsRead => l10n.monitorMcpScopeFsRead,
  MonitorApiToken.scopeFsWrite => l10n.monitorMcpScopeFsWrite,
  MonitorApiToken.scopeExec => l10n.monitorMcpScopeExec,
  MonitorApiToken.scopeContainer => l10n.monitorMcpScopeContainer,
  MonitorApiToken.scopeVirt => l10n.monitorMcpScopeVirt,
  MonitorApiToken.scopeStacks => l10n.monitorMcpScopeStacks,
  MonitorApiToken.scopePower => l10n.monitorMcpScopePower,
  _ => scope,
};

String monitorTokenErrText(Object e) {
  if (e is! MonitorHttpErr) return '$e';
  return switch (e.type) {
    MonitorHttpErrType.reauth => l10n.monitorErrReauth,
    MonitorHttpErrType.forbidden => l10n.monitorNoRemoteAccess,
    _ => e.message ?? '$e',
  };
}

List<String> _effectivePolicyScopes(MonitorMcpPolicy p) => [
  for (final s in p.scopes)
    if (p.configScopes.contains(s)) s,
];

String _formatUtcStamp(String raw) {
  final iso = raw.contains('T') ? raw : '${raw.replaceFirst(' ', 'T')}Z';
  final dt = DateTime.tryParse(iso)?.toLocal();
  if (dt == null) return raw;
  String two(int n) => n.toString().padLeft(2, '0');
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}';
}

String _scopesSummary(List<String> scopes, MonitorMcpCommandPolicy cmds) {
  final all = MonitorApiToken.allScopes.every(scopes.contains);
  final scopePart = all
      ? l10n.monitorMcpAllScopes
      : scopes.isEmpty
      ? '—'
      : scopes.map(monitorScopeLabel).join(' · ');
  final cmdPart = cmds.mode == MonitorMcpCommandPolicy.modeAllowlist
      ? l10n.monitorMcpAllowlist
      : cmds.deny.isNotEmpty
      ? '${llmL10n.permModeBypass} (-${cmds.deny.length})'
      : null;
  return cmdPart == null ? scopePart : '$scopePart · $cmdPart';
}

String _tokenSubtitle(MonitorApiToken token) {
  final used = token.lastUsedAt == null
      ? l10n.monitorMcpNeverUsed
      : '${l10n.monitorMcpLastUsed}: ${_formatUtcStamp(token.lastUsedAt!)}';
  final exp = '${l10n.monitorMcpExpires}: ${_formatUtcStamp(token.expiresAt)}';
  return '${_scopesSummary(token.scopes, token.commands)} · $used · $exp';
}

List<String> _orderedScopes(Set<String> picked) => [
  for (final s in MonitorApiToken.allScopes)
    if (picked.contains(s)) s,
];

List<String> _parseLines(String raw) => raw
    .split('\n')
    .map((l) => l.trim())
    .where((l) => l.isNotEmpty)
    .toList();

Widget _buildPermissionFields({
  required Set<String> scopes,
  Set<String>? configScopes,
  required String mode,
  required void Function(String scope, bool enabled) onScopeChanged,
  required ValueChanged<String> onModeChanged,
  required TextEditingController denyCtrl,
  required TextEditingController allowCtrl,
}) {
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: 7,
        runSpacing: 5,
        children: [
          for (final scope in MonitorApiToken.allScopes)
            FilterChip(
              label: Text(monitorScopeLabel(scope)),
              selected:
                  scopes.contains(scope) &&
                  (configScopes?.contains(scope) ?? true),
              onSelected:
                  (configScopes != null && !configScopes.contains(scope))
                  ? null
                  : (on) => onScopeChanged(scope, on),
            ),
        ],
      ),
      if (scopes.contains(MonitorApiToken.scopeExec)) ...[
        UIs.height13,
        SegmentedTabs<String>(
          expand: true,
          segments: [
            SegmentedTab(
              value: MonitorMcpCommandPolicy.modeAllowAll,
              label: llmL10n.permModeBypass,
            ),
            SegmentedTab(
              value: MonitorMcpCommandPolicy.modeAllowlist,
              label: l10n.monitorMcpAllowlist,
            ),
          ],
          selected: mode,
          onSelected: onModeChanged,
        ),
        UIs.height7,
        Input(
          controller: denyCtrl,
          label: llmL10n.permDeny,
          hint: 'rm -rf *',
          maxLines: 3,
          minLines: 1,
          suggestion: false,
        ),
        if (mode == MonitorMcpCommandPolicy.modeAllowlist)
          Input(
            controller: allowCtrl,
            label: llmL10n.permAllow,
            hint: 'df *',
            maxLines: 3,
            minLines: 1,
            suggestion: false,
          ),
      ],
    ],
  );
}

final class _EditedPolicy {
  final List<String> scopes;
  final MonitorMcpCommandPolicy commands;
  final String password;

  const _EditedPolicy(this.scopes, this.commands, this.password);
}

/// Whether the sheet owning [ctx] is still open and current (not dismissing).
///
/// Checking `isCurrent` in addition to `mounted` prevents popping the
/// underlying page if the user dismissed the sheet while a request was in
/// flight (during the exit animation `mounted` stays true).
bool _isSheetOpen(BuildContext? ctx) =>
    ctx != null && ctx.mounted && (ModalRoute.of(ctx)?.isCurrent ?? false);

/// An error shown inside the sheet that owns the form it belongs to: the
/// fields and what was typed stay where they are for another try.
final class _SheetErrorText extends StatelessWidget {
  const _SheetErrorText(this.error);

  final ValueNotifier<String?> error;

  @override
  Widget build(BuildContext context) => ValBuilder<String?>(
    listenable: error,
    builder: (value) => value == null
        ? const SizedBox.shrink()
        : Padding(
            padding: const EdgeInsets.only(top: 7),
            child: Text(
              value,
              style: TextStyle(
                fontSize: 13,
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ),
  );
}

Future<MonitorMcpPolicy?> _askPolicy(
  BuildContext context,
  MonitorMcpPolicy initial, {
  required bool Function() isActive,
  required Future<MonitorMcpPolicy> Function(_EditedPolicy edited) onSubmit,
}) async {
  final configScopes = {...initial.configScopes};
  final permKey = _PermFieldsKey(
    initialScopes: {
      for (final s in initial.scopes)
        if (configScopes.contains(s)) s,
    },
    initialMode: initial.commands.mode,
  );
  final denyCtrl = TextEditingController(text: initial.commands.deny.join('\n'));
  final allowCtrl = TextEditingController(
    text: initial.commands.allow.join('\n'),
  );
  final passwordCtrl = TextEditingController();
  final error = ValueNotifier<String?>(null);
  final submitting = ValueNotifier<bool>(false);
  BuildContext? sheetContext;
  WidgetRef? sheetWidgetRef;

  return context.showSheet<MonitorMcpPolicy>(
    title: l10n.monitorMcpGlobalPolicy,
    child: DisposeWith(
      notifiers: [denyCtrl, allowCtrl, passwordCtrl, error, submitting],
      child: Consumer(
        builder: (innerContext, sheetRef, _) {
          sheetContext = innerContext;
          sheetWidgetRef = sheetRef;
          final perm = sheetRef.watch(_permFieldsProvider(permKey));
          final permNotifier = sheetRef.read(
            _permFieldsProvider(permKey).notifier,
          );
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildPermissionFields(
                  scopes: perm.scopes,
                  configScopes: configScopes,
                  mode: perm.mode,
                  onScopeChanged: permNotifier.setScope,
                  onModeChanged: permNotifier.setMode,
                  denyCtrl: denyCtrl,
                  allowCtrl: allowCtrl,
                ),
                UIs.height7,
                Input(
                  controller: passwordCtrl,
                  label: l10n.monitorCurrentPassword,
                  icon: Icons.password,
                  obscureText: true,
                  suggestion: false,
                ),
                _SheetErrorText(error),
              ],
            ),
          );
        },
      ),
    ),
    actions: [
      Btn.cancel(),
      ValBuilder<bool>(
        listenable: submitting,
        builder: (busy) => Btn.ok(
          onTap: busy
              ? null
              : () async {
                  final sRef = sheetWidgetRef;
                  if (submitting.value || sRef == null || !isActive()) return;
                  if (passwordCtrl.text.isEmpty) {
                    error.value = l10n.monitorMcpPasswordRequired;
                    return;
                  }
                  final perm = sRef.read(_permFieldsProvider(permKey));
                  final edited = _EditedPolicy(
                    _orderedScopes(perm.scopes),
                    MonitorMcpCommandPolicy(
                      mode: perm.mode,
                      allow: _parseLines(allowCtrl.text),
                      deny: _parseLines(denyCtrl.text),
                    ),
                    passwordCtrl.text,
                  );
                  submitting.value = true;
                  error.value = null;
                  try {
                    final saved = await onSubmit(edited);
                    if (_isSheetOpen(sheetContext)) {
                      sheetContext!.popSheet(saved);
                    }
                  } catch (e) {
                    final msg = monitorTokenErrText(e);
                    if (_isSheetOpen(sheetContext)) {
                      error.value = msg;
                    } else if (isActive()) {
                      Toast.show(msg);
                    }
                  } finally {
                    final ctx = sheetContext;
                    if (ctx != null && ctx.mounted) submitting.value = false;
                  }
                },
        ),
      ),
    ],
  );
}

Future<String?> _askAndMintToken(
  BuildContext context,
  Future<T> Function<T>(Future<T> Function(MonitorApiTokensClient client)) run, {
  required bool Function() isActive,
  required ValueChanged<String> onLateCreated,
}) async {
  final nameCtrl = TextEditingController();
  final daysCtrl = TextEditingController(text: '90');
  final passwordCtrl = TextEditingController();
  final denyCtrl = TextEditingController();
  final allowCtrl = TextEditingController();
  final error = ValueNotifier<String?>(null);
  final submitting = ValueNotifier<bool>(false);
  final permKey = _PermFieldsKey(
    initialScopes: {...MonitorApiToken.allScopes},
    initialMode: MonitorMcpCommandPolicy.modeAllowAll,
  );
  BuildContext? sheetContext;
  WidgetRef? sheetWidgetRef;

  return context.showSheet<String>(
    title: l10n.monitorMcpNewToken,
    child: DisposeWith(
      notifiers: [
        nameCtrl,
        daysCtrl,
        passwordCtrl,
        denyCtrl,
        allowCtrl,
        error,
        submitting,
      ],
      child: Consumer(
        builder: (innerContext, sheetRef, _) {
          sheetContext = innerContext;
          sheetWidgetRef = sheetRef;
          final perm = sheetRef.watch(_permFieldsProvider(permKey));
          final permNotifier = sheetRef.read(
            _permFieldsProvider(permKey).notifier,
          );
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Input(
                  controller: nameCtrl,
                  label: libL10n.name,
                  icon: Icons.label_outline,
                  autoFocus: true,
                ),
                Input(
                  controller: daysCtrl,
                  label: l10n.monitorMcpDays,
                  icon: Icons.timer_outlined,
                  type: TextInputType.number,
                  suggestion: false,
                ),
                Input(
                  controller: passwordCtrl,
                  label: l10n.monitorCurrentPassword,
                  icon: Icons.password,
                  obscureText: true,
                  suggestion: false,
                ),
                UIs.height7,
                _buildPermissionFields(
                  scopes: perm.scopes,
                  mode: perm.mode,
                  onScopeChanged: permNotifier.setScope,
                  onModeChanged: permNotifier.setMode,
                  denyCtrl: denyCtrl,
                  allowCtrl: allowCtrl,
                ),
                _SheetErrorText(error),
              ],
            ),
          );
        },
      ),
    ),
    actions: [
      Btn.cancel(),
      ValBuilder<bool>(
        listenable: submitting,
        builder: (busy) => Btn.ok(
          onTap: busy
              ? null
              : () async {
                  final sRef = sheetWidgetRef;
                  if (submitting.value || sRef == null || !isActive()) return;
                  final perm = sRef.read(_permFieldsProvider(permKey));
                  final trimmed = nameCtrl.text.trim();
                  final life = int.tryParse(daysCtrl.text.trim());
                  if (trimmed.isEmpty) {
                    error.value = l10n.monitorMcpNameRequired;
                    return;
                  }
                  if (perm.scopes.isEmpty) {
                    error.value = l10n.monitorMcpScopesRequired;
                    return;
                  }
                  if (life == null || life < 1 || life > 3650) {
                    error.value = '${libL10n.invalid}: ${l10n.monitorMcpDays}';
                    return;
                  }
                  if (passwordCtrl.text.isEmpty) {
                    error.value = l10n.monitorMcpPasswordRequired;
                    return;
                  }
                  submitting.value = true;
                  error.value = null;
                  try {
                    final created = await run(
                      (client) => client.createApiToken(
                        name: trimmed,
                        password: passwordCtrl.text,
                        scopes: _orderedScopes(perm.scopes),
                        commands: MonitorMcpCommandPolicy(
                          mode: perm.mode,
                          allow: _parseLines(allowCtrl.text),
                          deny: _parseLines(denyCtrl.text),
                        ),
                        days: life,
                      ),
                    );
                    if (_isSheetOpen(sheetContext)) {
                      sheetContext!.popSheet(created.value);
                    } else {
                      // Sheet was dismissed before the mint finished: still
                      // reveal the one-time token and reload the list.
                      onLateCreated(created.value);
                    }
                  } catch (e) {
                    final msg = monitorTokenErrText(e);
                    if (_isSheetOpen(sheetContext)) {
                      error.value = msg;
                    } else if (isActive()) {
                      Toast.show(msg);
                    }
                  } finally {
                    final ctx = sheetContext;
                    if (ctx != null && ctx.mounted) submitting.value = false;
                  }
                },
        ),
      ),
    ],
  );
}

final class _EditedToken {
  final String name;
  final List<String> scopes;
  final MonitorMcpCommandPolicy commands;
  final String password;

  const _EditedToken(this.name, this.scopes, this.commands, this.password);
}

Future<bool?> _askEditToken(
  BuildContext context,
  MonitorApiToken token, {
  required bool Function() isActive,
  required Future<void> Function(_EditedToken edited) onSubmit,
}) async {
  final nameCtrl = TextEditingController(text: token.name);
  final denyCtrl = TextEditingController(text: token.commands.deny.join('\n'));
  final allowCtrl = TextEditingController(
    text: token.commands.allow.join('\n'),
  );
  final passwordCtrl = TextEditingController();
  final error = ValueNotifier<String?>(null);
  final submitting = ValueNotifier<bool>(false);
  final permKey = _PermFieldsKey(
    initialScopes: {...token.scopes},
    initialMode: token.commands.mode,
  );
  BuildContext? sheetContext;
  WidgetRef? sheetWidgetRef;

  return context.showSheet<bool>(
    title: token.name,
    child: DisposeWith(
      notifiers: [
        nameCtrl,
        denyCtrl,
        allowCtrl,
        passwordCtrl,
        error,
        submitting,
      ],
      child: Consumer(
        builder: (innerContext, sheetRef, _) {
          sheetContext = innerContext;
          sheetWidgetRef = sheetRef;
          final perm = sheetRef.watch(_permFieldsProvider(permKey));
          final permNotifier = sheetRef.read(
            _permFieldsProvider(permKey).notifier,
          );
          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Input(
                  controller: nameCtrl,
                  label: libL10n.name,
                  icon: Icons.label_outline,
                ),
                UIs.height7,
                _buildPermissionFields(
                  scopes: perm.scopes,
                  mode: perm.mode,
                  onScopeChanged: permNotifier.setScope,
                  onModeChanged: permNotifier.setMode,
                  denyCtrl: denyCtrl,
                  allowCtrl: allowCtrl,
                ),
                UIs.height7,
                Input(
                  controller: passwordCtrl,
                  label: l10n.monitorCurrentPassword,
                  icon: Icons.password,
                  obscureText: true,
                  suggestion: false,
                ),
                _SheetErrorText(error),
              ],
            ),
          );
        },
      ),
    ),
    actions: [
      Btn.cancel(),
      ValBuilder<bool>(
        listenable: submitting,
        builder: (busy) => Btn.ok(
          onTap: busy
              ? null
              : () async {
                  final sRef = sheetWidgetRef;
                  if (submitting.value || sRef == null || !isActive()) return;
                  final perm = sRef.read(_permFieldsProvider(permKey));
                  final trimmed = nameCtrl.text.trim();
                  if (trimmed.isEmpty) {
                    error.value = l10n.monitorMcpNameRequired;
                    return;
                  }
                  if (perm.scopes.isEmpty) {
                    error.value = l10n.monitorMcpScopesRequired;
                    return;
                  }
                  if (passwordCtrl.text.isEmpty) {
                    error.value = l10n.monitorMcpPasswordRequired;
                    return;
                  }
                  final edited = _EditedToken(
                    trimmed,
                    _orderedScopes(perm.scopes),
                    MonitorMcpCommandPolicy(
                      mode: perm.mode,
                      allow: _parseLines(allowCtrl.text),
                      deny: _parseLines(denyCtrl.text),
                    ),
                    passwordCtrl.text,
                  );
                  submitting.value = true;
                  error.value = null;
                  try {
                    await onSubmit(edited);
                    if (_isSheetOpen(sheetContext)) {
                      sheetContext!.popSheet(true);
                    }
                  } catch (e) {
                    final msg = monitorTokenErrText(e);
                    if (_isSheetOpen(sheetContext)) {
                      error.value = msg;
                    } else if (isActive()) {
                      Toast.show(msg);
                    }
                  } finally {
                    final ctx = sheetContext;
                    if (ctx != null && ctx.mounted) submitting.value = false;
                  }
                },
        ),
      ),
    ],
  );
}

Future<void> _showToken(BuildContext context, String value) async {
  await context.showSheet<void>(
    title: l10n.monitorMcpCreated,
    child: SelectableText(
      value,
      style: const TextStyle(fontFamily: 'monospace', height: 1.5),
    ),
    actions: [
      Btn.text(text: libL10n.copy, onTap: () => Pfs.copy(value)),
      Btn.ok(onTap: () => context.popSheet()),
    ],
  );
}
