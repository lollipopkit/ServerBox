import 'package:fl_lib/fl_lib.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart';
import 'package:server_box/data/provider/plugin/plugins.dart';
import 'package:server_box/src/rust/api/plugin.dart' as ffi;
import 'package:server_box/view/page/plugin/error.dart';
import 'package:server_box/view/widget/local_vault_sheet.dart';

/// [plugin]'s settings form, as its manifest declares it.
Future<void> showPluginSettingsSheet(
  BuildContext context,
  WidgetRef ref, {
  required ffi.PluginInfo plugin,
}) async {
  final notifier = ref.read(pluginsProvider.notifier);
  final ({List<ffi.PluginSetting> fields, Set<String> secrets}) current;
  try {
    current = await ref.read(pluginServiceProvider).settingsOf(plugin.id);
  } on ffi.PluginBridgeError catch (e) {
    return Toast.error(formatPluginBridgeError(e));
  } catch (e, s) {
    // The keychain does not answer: nothing says which secrets are set.
    Loggers.app.warning('Settings of ${plugin.id}', e, s);
    return Toast.error('$e');
  }
  if (!context.mounted) return;
  final expectedSecretKeys = [
    for (final f in current.fields)
      if (f.kind is ffi.PluginSettingKind_Secret) f.key,
  ];
  final form = PluginSettingsForm(
    current.fields,
    secrets: current.secrets,
    save: (values) => notifier.saveSettings(
      plugin.id,
      values,
      expectedGeneration: plugin.generation,
      expectedSecretKeys: expectedSecretKeys,
    ),
    onlyChanged: true,
  );
  VoidCallback? closeSheet;
  var sheetClosed = false;
  var saving = false;
  Future<void> save() async {
    if (saving || sheetClosed) return;
    saving = true;
    try {
      if (!await ensureVaultPersisted(context) || sheetClosed) return;
      if (await form.submit() && !sheetClosed) {
        sheetClosed = true;
        closeSheet?.call();
        closeSheet = null;
      }
    } finally {
      saving = false;
    }
  }

  try {
    await context.showSheet<void>(
      title: '${plugin.title} · ${libL10n.setting}',
      onShown: (close) {
        if (sheetClosed) {
          close();
        } else {
          closeSheet = close;
        }
      },
      child: DisposeWith(
        notifiers: [form],
        child: SingleChildScrollView(
          child: PluginSettingsFields(form: form, onSubmit: save),
        ),
      ),
      actions: [
        Btn.cancel(),
        Btn.text(text: libL10n.save, onTap: save),
      ],
    );
  } finally {
    sheetClosed = true;
    closeSheet = null;
  }
}

/// What is typed into a settings form, and what is wrong with it.
final class PluginSettingsForm extends ChangeNotifier {
  PluginSettingsForm(
    this.fields, {
    required Set<String> secrets,
    required this.save,
    this.onlyChanged = false,
  }) : _set = {...secrets},
       _initiallySet = {...secrets},
       _initial = {for (final f in fields) f.key: _raw(f.value)},
       values = {for (final f in fields) f.key: _raw(f.value)} {
    for (final field in fields) {
      if (field.kind case ffi.PluginSettingKind_Text() ||
          ffi.PluginSettingKind_Number() ||
          ffi.PluginSettingKind_Secret()) {
        controllers[field.key] = TextEditingController(
          text: _text(field.value),
        );
      }
    }
  }

  final List<ffi.PluginSetting> fields;

  /// Keeps the values, or answers what is wrong with them.
  final Future<List<ffi.PluginSettingProblem>> Function(Map<String, Object?>)
  save;

  /// When true (persisted settings), omit fields that stayed at their initial
  /// value unless required and still unset so untouched defaults are not
  /// written as explicit overrides.
  final bool onlyChanged;

  /// The secrets that are set, and not typed again here.
  final Set<String> _set;
  final Set<String> _initiallySet;
  final Map<String, Object?> _initial;

  final controllers = <String, TextEditingController>{};

  /// What each field without a controller is on.
  final Map<String, Object?> values;
  final errors = <String, ffi.PluginSettingError>{};
  bool _busy = false;

  bool isSet(String key) => _set.contains(key);

  void put(String key, Object? value) {
    values[key] = value;
    errors.remove(key);
    notifyListeners();
  }

  void edited(String key) {
    if (errors.remove(key) != null) notifyListeners();
  }

  /// Takes the secret [key] away once saved.
  void clearSecret(String key) {
    _set.remove(key);
    errors.remove(key);
    controllers[key]?.clear();
    notifyListeners();
  }

  /// Whether everything was kept.
  Future<bool> submit() async {
    if (_busy) return false;
    _busy = true;
    try {
      final problems = await save(_entered());
      errors
        ..clear()
        ..addEntries(problems.map((p) => MapEntry(p.key, p.error)));
      return problems.isEmpty;
    } on ffi.PluginBridgeError_Cancelled {
      return false;
    } on ffi.PluginBridgeError catch (e) {
      Toast.error(formatPluginBridgeError(e));
    } catch (e, s) {
      Loggers.app.warning('Save plugin settings', e, s);
      Toast.error(libL10n.saveFailed, body: '$e');
    } finally {
      _busy = false;
      if (hasListeners) notifyListeners();
    }
    return false;
  }

  Map<String, Object?> _entered() {
    final out = <String, Object?>{};
    for (final field in fields) {
      final text = controllers[field.key]?.text;
      switch (field.kind) {
        case ffi.PluginSettingKind_Text():
          final value = text!.isEmpty ? null : text;
          if (!onlyChanged ||
              value != _initial[field.key] ||
              (field.required_ && value == null)) {
            out[field.key] = value;
          }
        case ffi.PluginSettingKind_Number():
          final typed = text!.trim();
          // Not a finite number: left as typed, for the check to refuse.
          final parsed = typed.isEmpty ? null : num.tryParse(typed);
          final Object? value = typed.isEmpty
              ? null
              : (parsed != null && parsed.isFinite ? parsed : typed);
          if (!onlyChanged ||
              value != _initial[field.key] ||
              (field.required_ && value == null)) {
            out[field.key] = value;
          }
        case ffi.PluginSettingKind_Secret():
          // One that is set and not typed again stays.
          if (text!.isNotEmpty) {
            out[field.key] = text;
          } else if (!isSet(field.key) &&
              (!onlyChanged ||
                  _initiallySet.contains(field.key) ||
                  field.required_)) {
            out[field.key] = '';
          }
        case ffi.PluginSettingKind_Flag() || ffi.PluginSettingKind_Select():
          final value = values[field.key];
          if (!onlyChanged ||
              value != _initial[field.key] ||
              (field.required_ && value == null)) {
            out[field.key] = value;
          }
      }
    }
    return out;
  }

  static Object? _raw(ffi.PluginSettingValue? value) => switch (value) {
    ffi.PluginSettingValue_Text(:final value) => value,
    ffi.PluginSettingValue_Number(:final value) => value,
    ffi.PluginSettingValue_Flag(:final value) => value,
    null => null,
  };

  static String _text(ffi.PluginSettingValue? value) => switch (value) {
    ffi.PluginSettingValue_Number(:final value) => formatSettingNumber(value),
    _ => '${_raw(value) ?? ''}',
  };

  @override
  void dispose() {
    for (final controller in controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }
}

/// A whole number without the `.0` a double is written with.
String formatSettingNumber(double n) =>
    n == n.truncateToDouble() && n.abs() < 1e15 ? '${n.toInt()}' : '$n';

/// [form]'s fields, one under another.
final class PluginSettingsFields extends StatelessWidget {
  const PluginSettingsFields({
    super.key,
    required this.form,
    required this.onSubmit,
  });

  final PluginSettingsForm form;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: form,
    builder: (context, _) {
      final knownKeys = {for (final f in form.fields) f.key};
      final orphanErrors = [
        for (final entry in form.errors.entries)
          if (!knownKeys.contains(entry.key))
            '${entry.key}: ${_describeUnmatched(entry.value)}',
      ];
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final field in form.fields) ...[
            _field(field),
            if (field.description case final description?)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                child: Text(description, style: UIs.text12Grey),
              ),
          ],
          if (orphanErrors.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
              child: Text(orphanErrors.join('\n'), style: UIs.textRed),
            ),
        ],
      );
    },
  );

  Widget _field(ffi.PluginSetting field) {
    final key = field.key;
    final error = form.errors[key];
    final errorText = error == null ? null : _describe(field, error);
    final controller = form.controllers[key];
    return switch (field.kind) {
      ffi.PluginSettingKind_Text(:final maxLength) => Input(
        controller: controller,
        label: field.title,
        errorText: errorText,
        maxLength: maxLength,
        counterBuilder: _noCounter,
        onChanged: (_) => form.edited(key),
        onSubmitted: (_) => onSubmit(),
      ),
      ffi.PluginSettingKind_Number(:final integer, :final min) => Input(
        controller: controller,
        label: field.title,
        errorText: errorText,
        type: TextInputType.numberWithOptions(
          decimal: !integer,
          signed: min == null || min < 0,
        ),
        onChanged: (_) => form.edited(key),
        onSubmitted: (_) => onSubmit(),
      ),
      ffi.PluginSettingKind_Secret(:final maxLength) => Row(
        children: [
          Expanded(
            child: Input(
              controller: controller,
              label: field.title,
              hint: form.isSet(key) ? libL10n.configured : null,
              errorText: errorText,
              obscureText: true,
              maxLength: maxLength,
              counterBuilder: _noCounter,
              suggestion: false,
              onChanged: (_) => form.edited(key),
              onSubmitted: (_) => onSubmit(),
            ),
          ),
          if (form.isSet(key))
            Btn.icon(
              icon: const Icon(Icons.delete_outline),
              text: libL10n.delete,
              onTap: () => form.clearSecret(key),
            ),
        ],
      ),
      ffi.PluginSettingKind_Flag() => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CardX(
            child: ListTile(
              title: Text(field.title),
              trailing: SwitchX(
                value: form.values[key] == true,
                onChanged: (v) => form.put(key, v),
              ),
              onTap: () => form.put(key, form.values[key] != true),
            ),
          ),
          if (errorText != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
              child: Text(errorText, style: UIs.textRed),
            ),
        ],
      ),
      ffi.PluginSettingKind_Select(:final options) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InputDropdown<String?>(
            value: form.values[key] as String?,
            items: [for (final option in options) option.value],
            itemText: (value) => options
                .firstWhere(
                  (option) => option.value == value,
                  orElse: () =>
                      const ffi.PluginSettingOption(value: '', title: '-'),
                )
                .title,
            label: field.title,
            onChanged: (value) => form.put(key, value),
          ),
          if (errorText != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
              child: Text(errorText, style: UIs.textRed),
            ),
        ],
      ),
    };
  }

  static Widget? _noCounter(
    BuildContext context, {
    required int currentLength,
    required bool isFocused,
    required int? maxLength,
  }) => null;

  static String _describeUnmatched(ffi.PluginSettingError error) =>
      switch (error) {
        ffi.PluginSettingError.required_ => l10n.pluginSettingRequired,
        ffi.PluginSettingError.wrongType => l10n.pluginSettingNumber,
        ffi.PluginSettingError.notWhole => l10n.pluginSettingWhole,
        ffi.PluginSettingError.outOfRange ||
        ffi.PluginSettingError.tooLong ||
        ffi.PluginSettingError.notAnOption ||
        ffi.PluginSettingError.unknown => libL10n.invalid,
      };

  static String _describe(ffi.PluginSetting field, ffi.PluginSettingError error) =>
      switch (error) {
        ffi.PluginSettingError.required_ => l10n.pluginSettingRequired,
        ffi.PluginSettingError.wrongType => l10n.pluginSettingNumber,
        ffi.PluginSettingError.notWhole => l10n.pluginSettingWhole,
        ffi.PluginSettingError.outOfRange => switch (field.kind) {
          ffi.PluginSettingKind_Number(:final min?, :final max?) =>
            l10n.pluginSettingRange(
              formatSettingNumber(min),
              formatSettingNumber(max),
            ),
          ffi.PluginSettingKind_Number(:final min?) => l10n.pluginSettingMin(
            formatSettingNumber(min),
          ),
          ffi.PluginSettingKind_Number(:final max?) => l10n.pluginSettingMax(
            formatSettingNumber(max),
          ),
          _ => libL10n.invalid,
        },
        ffi.PluginSettingError.tooLong => switch (field.kind) {
          ffi.PluginSettingKind_Text(:final maxLength) ||
          ffi.PluginSettingKind_Secret(
            :final maxLength,
          ) => libL10n.tooLargeFmt('$maxLength'),
          _ => libL10n.invalid,
        },
        ffi.PluginSettingError.notAnOption ||
        ffi.PluginSettingError.unknown => libL10n.invalid,
      };
}
