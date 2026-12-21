import 'dart:convert';

/// Semantic tone matching `sbm_plugin_sdk::UiTone`.
enum PluginUiTone {
  neutral,
  primary,
  success,
  warning,
  danger,
  info;

  static PluginUiTone? tryParse(Object? raw) => switch (raw) {
    'neutral' => PluginUiTone.neutral,
    'primary' => PluginUiTone.primary,
    'success' => PluginUiTone.success,
    'warning' => PluginUiTone.warning,
    'danger' => PluginUiTone.danger,
    'info' => PluginUiTone.info,
    _ => null,
  };
}

/// Content scaling mode matching `sbm_plugin_sdk::UiImageFit`.
enum PluginUiImageFit {
  contain,
  cover,
  fill,
  scaleDown;

  static PluginUiImageFit? tryParse(Object? raw) => switch (raw) {
    'contain' => PluginUiImageFit.contain,
    'cover' => PluginUiImageFit.cover,
    'fill' => PluginUiImageFit.fill,
    'scaleDown' => PluginUiImageFit.scaleDown,
    _ => null,
  };
}

/// Option item shared by [PluginUiTabs], [PluginUiSelect], and [PluginUiChipGroup].
final class PluginUiOption {
  final String value;
  final String label;

  const PluginUiOption({required this.value, required this.label});

  static PluginUiOption fromMap(Map<String, Object?> map) => PluginUiOption(
    value: _str(map, 'value'),
    label: _str(map, 'label'),
  );
}

/// Sort option item used by [PluginUiSort].
final class PluginUiSortOption {
  final String value;
  final String label;
  final String? icon;
  final bool? defaultDesc;

  const PluginUiSortOption({
    required this.value,
    required this.label,
    this.icon,
    this.defaultDesc,
  });

  static PluginUiSortOption fromMap(Map<String, Object?> map) =>
      PluginUiSortOption(
        value: _str(map, 'value'),
        label: _str(map, 'label'),
        icon: _optStr(map, 'icon'),
        defaultDesc: _optBool(map, 'defaultDesc'),
      );
}

/// Native confirmation prompt displayed before executing a remote action.
final class PluginUiConfirmSpec {
  final String title;
  final String message;
  final String? confirmLabel;
  final bool destructive;

  const PluginUiConfirmSpec({
    required this.title,
    required this.message,
    this.confirmLabel,
    this.destructive = false,
  });

  static PluginUiConfirmSpec fromMap(Map<String, Object?> map) =>
      PluginUiConfirmSpec(
        title: _str(map, 'title'),
        message: _str(map, 'message'),
        confirmLabel: _optStr(map, 'confirmLabel'),
        destructive: _bool(map, 'destructive'),
      );
}

/// Declarative action executed locally (0ms in Riverpod) or remotely (`ui.action`).
sealed class PluginUiActionSpec {
  const PluginUiActionSpec();

  static PluginUiActionSpec? tryParse(Object? raw) {
    if (raw is! Map<String, Object?>) return null;
    return fromMap(raw);
  }

  static PluginUiActionSpec fromMap(Map<String, Object?> map) {
    return switch (map['kind']) {
      'set' => PluginUiActionSet(
        key: _str(map, 'key'),
        value: map['value'],
      ),
      'toggle' => PluginUiActionToggle(key: _str(map, 'key')),
      'openSheet' => PluginUiActionOpenSheet(
        sheet: _str(map, 'sheet'),
        set: _objectMap(map['set']),
        fromRow: _stringMap(map['fromRow']),
      ),
      'closeSheet' => const PluginUiActionCloseSheet(),
      'pushPage' => PluginUiActionPushPage(
        page: _str(map, 'page'),
        set: _objectMap(map['set']),
        fromRow: _stringMap(map['fromRow']),
      ),
      'popPage' => const PluginUiActionPopPage(),
      'copy' => PluginUiActionCopy(text: _str(map, 'text')),
      'remote' => PluginUiActionRemote(
        action: _str(map, 'action'),
        sendKeys: _stringList(map['sendKeys']),
        args: _objectMap(map['args']),
        fromRow: _stringMap(map['fromRow']),
        confirm: switch (_optMap(map, 'confirm')) {
          final c? => PluginUiConfirmSpec.fromMap(c),
          null => null,
        },
      ),
      final kind => throw FormatException('Unsupported UI action kind: $kind'),
    };
  }
}

final class PluginUiActionSet extends PluginUiActionSpec {
  final String key;
  final Object? value;
  const PluginUiActionSet({required this.key, required this.value});
}

final class PluginUiActionToggle extends PluginUiActionSpec {
  final String key;
  const PluginUiActionToggle({required this.key});
}

final class PluginUiActionOpenSheet extends PluginUiActionSpec {
  final String sheet;
  final Map<String, Object?> set;
  final Map<String, String> fromRow;
  const PluginUiActionOpenSheet({
    required this.sheet,
    this.set = const {},
    this.fromRow = const {},
  });
}

final class PluginUiActionCloseSheet extends PluginUiActionSpec {
  const PluginUiActionCloseSheet();
}

final class PluginUiActionPushPage extends PluginUiActionSpec {
  final String page;
  final Map<String, Object?> set;
  final Map<String, String> fromRow;
  const PluginUiActionPushPage({
    required this.page,
    this.set = const {},
    this.fromRow = const {},
  });
}

final class PluginUiActionPopPage extends PluginUiActionSpec {
  const PluginUiActionPopPage();
}

final class PluginUiActionCopy extends PluginUiActionSpec {
  final String text;
  const PluginUiActionCopy({required this.text});
}

final class PluginUiActionRemote extends PluginUiActionSpec {
  final String action;
  final List<String> sendKeys;
  final Map<String, Object?> args;
  final Map<String, String> fromRow;
  final PluginUiConfirmSpec? confirm;
  const PluginUiActionRemote({
    required this.action,
    this.sendKeys = const [],
    this.args = const {},
    this.fromRow = const {},
    this.confirm,
  });
}

/// Overflow menu action inside [PluginUiItemList].
final class PluginUiItemMenuAction {
  final String label;
  final String? icon;
  final bool destructive;
  final PluginUiActionSpec action;

  const PluginUiItemMenuAction({
    required this.label,
    this.icon,
    this.destructive = false,
    required this.action,
  });

  static PluginUiItemMenuAction fromMap(Map<String, Object?> map) =>
      PluginUiItemMenuAction(
        label: _str(map, 'label'),
        icon: _optStr(map, 'icon'),
        destructive: _bool(map, 'destructive'),
        action: PluginUiActionSpec.fromMap(_map(map, 'action')),
      );
}

/// AppBar action button declared on [PluginUiSpec].
final class PluginUiHeaderAction {
  final String id;
  final String label;
  final String icon;
  final PluginUiActionSpec action;

  const PluginUiHeaderAction({
    required this.id,
    required this.label,
    required this.icon,
    required this.action,
  });

  static PluginUiHeaderAction fromMap(Map<String, Object?> map) =>
      PluginUiHeaderAction(
        id: _str(map, 'id'),
        label: _str(map, 'label'),
        icon: _str(map, 'icon'),
        action: PluginUiActionSpec.fromMap(_map(map, 'action')),
      );
}

/// Floating action button (narrow) / primary toolbar button (wide) on [PluginUiSpec].
final class PluginUiFabSpec {
  final String label;
  final String icon;
  final PluginUiActionSpec action;

  const PluginUiFabSpec({
    required this.label,
    required this.icon,
    required this.action,
  });

  static PluginUiFabSpec fromMap(Map<String, Object?> map) => PluginUiFabSpec(
    label: _str(map, 'label'),
    icon: _str(map, 'icon'),
    action: PluginUiActionSpec.fromMap(_map(map, 'action')),
  );
}

/// Column definition for a virtualized, sortable, responsive [PluginUiDataTable].
final class PluginUiDataColumn {
  final String key;
  final String label;
  final int flex;
  final bool numeric;
  final bool monospace;
  final bool badge;
  final bool progress;
  final bool sortable;
  final bool hideOnNarrow;

  const PluginUiDataColumn({
    required this.key,
    required this.label,
    this.flex = 1,
    this.numeric = false,
    this.monospace = false,
    this.badge = false,
    this.progress = false,
    this.sortable = false,
    this.hideOnNarrow = false,
  });

  static PluginUiDataColumn fromMap(Map<String, Object?> map) =>
      PluginUiDataColumn(
        key: _str(map, 'key'),
        label: _str(map, 'label'),
        flex: (_optInt(map, 'flex') ?? 1).clamp(1, 255),
        numeric: _bool(map, 'numeric'),
        monospace: _bool(map, 'monospace'),
        badge: _bool(map, 'badge'),
        progress: _bool(map, 'progress'),
        sortable: _bool(map, 'sortable'),
        hideOnNarrow: _bool(map, 'hideOnNarrow'),
      );
}

/// Declarative native UI node mirroring `sbm_plugin_sdk::UiNode`.
sealed class PluginUiNode {
  const PluginUiNode();

  static PluginUiNode parseJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('UI root must be a JSON object');
    }
    return fromMap(decoded);
  }

  static PluginUiNode fromMap(Map<String, Object?> map) {
    final type = map['type'];
    return switch (type) {
      'column' => PluginUiColumn(
        spacing: _optDouble(map, 'spacing'),
        children: _children(map['children']),
      ),
      'row' => PluginUiRow(
        spacing: _optDouble(map, 'spacing'),
        justify: _optStr(map, 'justify'),
        children: _children(map['children']),
      ),
      'grid' => PluginUiGrid(
        columns: _optInt(map, 'columns') ?? 2,
        spacing: _optDouble(map, 'spacing'),
        children: _children(map['children']),
      ),
      'card' => PluginUiCard(
        title: _optStr(map, 'title'),
        subtitle: _optStr(map, 'subtitle'),
        children: _children(map['children']),
      ),
      'settingsGroup' => PluginUiSettingsGroup(
        title: _optStr(map, 'title'),
        children: _children(map['children']),
      ),
      'listTile' => PluginUiListTile(
        title: _str(map, 'title'),
        subtitle: _optStr(map, 'subtitle'),
        // TODO: remove legacy snake_case fallback once old external plugins are retired.
        leadingIcon: _optStr(map, 'leading_icon') ?? _optStr(map, 'leadingIcon'),
        leadingImage:
            _optStr(map, 'leadingImage') ?? _optStr(map, 'leading_image'),
        trailingText:
            _optStr(map, 'trailing_text') ?? _optStr(map, 'trailingText'),
        actionId: _optStr(map, 'action_id') ?? _optStr(map, 'actionId'),
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      'kvRow' => PluginUiKvRow(
        label: _str(map, 'label'),
        value: _str(map, 'value'),
        valueKey: _optStr(map, 'valueKey'),
        monospace: _bool(map, 'monospace'),
      ),
      'stat' => PluginUiStat(
        label: _str(map, 'label'),
        value: _str(map, 'value'),
        valueKey: _optStr(map, 'valueKey'),
        delta: _optStr(map, 'delta'),
        deltaKey: _optStr(map, 'deltaKey'),
        tone: PluginUiTone.tryParse(map['tone']),
      ),
      'badge' => PluginUiBadge(
        text: _str(map, 'text'),
        textKey: _optStr(map, 'textKey'),
        icon: _optStr(map, 'icon'),
        tone: PluginUiTone.tryParse(map['tone']),
      ),
      'text' => PluginUiText(
        text: _str(map, 'text'),
        textKey: _optStr(map, 'textKey'),
        style: _optStr(map, 'style'),
        monospace: _bool(map, 'monospace'),
        tone: PluginUiTone.tryParse(map['tone']),
      ),
      'markdown' => PluginUiMarkdown(data: _str(map, 'data')),
      'logView' => PluginUiLogView(
        lines: _stringList(map['lines']),
        linesKey: _optStr(map, 'linesKey'),
      ),
      'progress' => PluginUiProgress(
        value: _optDouble(map, 'value'),
        valueKey: _optStr(map, 'valueKey'),
        label: _optStr(map, 'label'),
      ),
      'button' => PluginUiButton(
        id: _str(map, 'id'),
        label: _str(map, 'label'),
        icon: _optStr(map, 'icon'),
        primary: _bool(map, 'primary'),
        destructive: _bool(map, 'destructive'),
        disabled: _bool(map, 'disabled'),
        disabledKey: _optStr(map, 'disabledKey'),
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      'input' => PluginUiInput(
        id: _str(map, 'id'),
        label: _optStr(map, 'label'),
        placeholder: _optStr(map, 'placeholder'),
        value: _str(map, 'value'),
        bind: _optStr(map, 'bind'),
        obscure: _bool(map, 'obscure'),
      ),
      'switch' => PluginUiSwitch(
        id: _str(map, 'id'),
        label: _str(map, 'label'),
        subtitle: _optStr(map, 'subtitle'),
        value: _bool(map, 'value'),
        bind: _optStr(map, 'bind'),
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      'table' => PluginUiTable(
        columns: _stringList(map['columns']),
        rows: _list(map, 'rows')
            .whereType<List<Object?>>()
            .map(
              (r) => r.map((e) => e?.toString() ?? '').toList(growable: false),
            )
            .toList(growable: false),
      ),
      'tabs' => PluginUiTabs(
        id: _str(map, 'id'),
        selected: _str(map, 'selected'),
        bind: _optStr(map, 'bind'),
        options: _options(map['options']),
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      'select' => PluginUiSelect(
        id: _str(map, 'id'),
        label: _optStr(map, 'label'),
        value: _str(map, 'value'),
        bind: _optStr(map, 'bind'),
        options: _options(map['options']),
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      'chipGroup' => PluginUiChipGroup(
        id: _str(map, 'id'),
        selected: _stringList(map['selected']),
        bind: _optStr(map, 'bind'),
        multi: _bool(map, 'multi'),
        options: _options(map['options']),
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      'searchBar' => PluginUiSearchBar(
        id: _str(map, 'id'),
        bind: _str(map, 'bind'),
        placeholder: _optStr(map, 'placeholder'),
      ),
      'sort' => PluginUiSort(
        id: _str(map, 'id'),
        bind: _optStr(map, 'bind'),
        descBind: _optStr(map, 'descBind'),
        value: _optStr(map, 'value'),
        descending: _bool(map, 'descending'),
        options: [
          for (final raw in _list(map, 'options'))
            if (raw is Map<String, Object?>) PluginUiSortOption.fromMap(raw),
        ],
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      'dataTable' => PluginUiDataTable(
        id: _str(map, 'id'),
        itemsKey: _str(map, 'itemsKey'),
        itemKey: _str(map, 'itemKey', fallback: 'id'),
        columns: [
          for (final c in _list(map, 'columns'))
            if (c is Map<String, Object?>) PluginUiDataColumn.fromMap(c),
        ],
        sortKeyBind: _optStr(map, 'sortKeyBind'),
        sortDescBind: _optStr(map, 'sortDescBind'),
        rowAction: PluginUiActionSpec.tryParse(map['rowAction']),
        emptyText: _optStr(map, 'emptyText'),
        dense: _bool(map, 'dense'),
      ),
      'cond' => PluginUiCond(
        key: _str(map, 'key'),
        hasEquals: map.containsKey('equals'),
        equals: map['equals'],
        truthy: _optBool(map, 'truthy'),
        then: _children(map['then']),
        otherwise: _children(map['otherwise']),
      ),
      'sectionHeader' => PluginUiSectionHeader(
        label: _str(map, 'label'),
        countKey: _optStr(map, 'countKey'),
      ),
      'banner' => PluginUiBanner(
        icon: _optStr(map, 'icon'),
        label: _str(map, 'label'),
        title: _str(map, 'title'),
        titleKey: _optStr(map, 'titleKey'),
        trailing: _optStr(map, 'trailing'),
        trailingKey: _optStr(map, 'trailingKey'),
        monospace: _bool(map, 'monospace'),
        tone: PluginUiTone.tryParse(map['tone']),
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      'expand' => PluginUiExpand(
        title: _str(map, 'title'),
        subtitle: _optStr(map, 'subtitle'),
        subtitleKey: _optStr(map, 'subtitleKey'),
        icon: _optStr(map, 'icon'),
        children: _children(map['children']),
      ),
      'itemList' => PluginUiItemList(
        id: _str(map, 'id'),
        itemsKey: _str(map, 'itemsKey'),
        itemKey: _str(map, 'itemKey', fallback: 'id'),
        titleField: _str(map, 'titleField', fallback: 'title'),
        subtitleField: _optStr(map, 'subtitleField'),
        subtitlePrefix: _optStr(map, 'subtitlePrefix'),
        subtitleMonospace: _bool(map, 'subtitleMonospace'),
        badgeField: _optStr(map, 'badgeField'),
        tagField: _optStr(map, 'tagField'),
        metaField: _optStr(map, 'metaField'),
        enabledField: _optStr(map, 'enabledField'),
        toggleAction: PluginUiActionSpec.tryParse(map['toggleAction']),
        rowAction: PluginUiActionSpec.tryParse(map['rowAction']),
        menuActions: [
          for (final a in _list(map, 'menuActions'))
            if (a is Map<String, Object?>) PluginUiItemMenuAction.fromMap(a),
        ],
        emptyText: _optStr(map, 'emptyText'),
        emptyIcon: _optStr(map, 'emptyIcon'),
      ),
      'sparkline' => PluginUiSparkline(
        metricKey: _optStr(map, 'metricKey'),
        labels: _labelPairs(map['labels']),
        windowSecs: _optInt(map, 'windowSecs'),
        values: _doubleList(map['values']),
        valuesKey: _optStr(map, 'valuesKey'),
        tone: PluginUiTone.tryParse(map['tone']),
        height: _optDouble(map, 'height'),
        label: _optStr(map, 'label'),
      ),
      'timeSeriesChart' => PluginUiTimeSeriesChart(
        title: _optStr(map, 'title'),
        series: [
          for (final s in _list(map, 'series'))
            if (s is Map<String, Object?>) PluginUiChartSeries.fromMap(s),
        ],
        windowSecs: _optInt(map, 'windowSecs'),
        unit: _optStr(map, 'unit'),
        yMax: _optDouble(map, 'yMax'),
        height: _optDouble(map, 'height'),
        areaFill: _bool(map, 'areaFill', fallback: true),
      ),
      'heatGrid' => () {
        final rawCells = _list(map, 'cells');
        if (rawCells.length > _kMaxHeatCells) {
          throw const FormatException(
            'heatGrid cells exceed max $_kMaxHeatCells',
          );
        }
        final columns = _optInt(map, 'columns');
        if (columns != null && (columns < 1 || columns > _kMaxHeatGridCols)) {
          throw const FormatException(
            'heatGrid columns must be 1..=$_kMaxHeatGridCols',
          );
        }
        return PluginUiHeatGrid(
          title: _optStr(map, 'title'),
          cells: [
            for (final c in rawCells)
              if (c is Map<String, Object?>) PluginUiHeatCell.fromMap(c),
          ],
          cellsKey: _optStr(map, 'cellsKey'),
          metricPrefix: _optStr(map, 'metricPrefix'),
          maxValue: _optDouble(map, 'maxValue'),
          columns: columns,
        );
      }(),
      'image' => PluginUiImage(
        src: _optStr(map, 'src'),
        srcKey: _optStr(map, 'srcKey'),
        alt: _optStr(map, 'alt'),
        width: _optDouble(map, 'width'),
        height: _optDouble(map, 'height'),
        fit: PluginUiImageFit.tryParse(map['fit']),
        radius: _optDouble(map, 'radius'),
      ),
      'divider' => const PluginUiDivider(),
      'hidden' => const PluginUiHidden(),
      'empty' => PluginUiEmpty(
        title: _str(map, 'title'),
        subtitle: _optStr(map, 'subtitle'),
        subtitleKey: _optStr(map, 'subtitleKey'),
        icon: _optStr(map, 'icon'),
        actionLabel: _optStr(map, 'actionLabel'),
        action: PluginUiActionSpec.tryParse(map['action']),
      ),
      _ => throw FormatException('Unsupported UI node type: $type'),
    };
  }

  static List<PluginUiOption> _options(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List<Object?>) {
      throw const FormatException('Expected list for "options"');
    }
    return [
      for (final item in raw)
        if (item is Map<String, Object?>) PluginUiOption.fromMap(item),
    ];
  }

  static List<PluginUiNode> _children(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List<Object?>) {
      throw const FormatException('Expected list for node children');
    }
    return [
      for (final item in raw)
        if (item is Map<String, Object?>) fromMap(item),
    ];
  }

  static List<(String, String)> _labelPairs(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List<Object?>) {
      throw const FormatException('Expected list for "labels"');
    }
    if (raw.length > _kMaxChartLabels) {
      throw const FormatException(
        'metric labels exceed max $_kMaxChartLabels',
      );
    }
    final seen = <String>{};
    final out = <(String, String)>[];
    for (final item in raw) {
      if (item is! List<Object?> || item.length != 2) {
        throw const FormatException('Each metric label must be a 2-item list');
      }
      final k = item[0];
      final v = item[1];
      if (k is! String || v is! String) {
        throw const FormatException('Metric label key and value must be strings');
      }
      if (!_labelKeyRe.hasMatch(k) || utf8.encode(v).length > 64) {
        throw FormatException('Invalid metric label: $k=$v');
      }
      if (!seen.add(k)) {
        throw FormatException('Duplicate metric label key: $k');
      }
      out.add((k, v));
    }
    return out;
  }

  static List<double> _doubleList(Object? raw) {
    if (raw == null) return const [];
    if (raw is! List<Object?>) {
      throw const FormatException('Expected list of numbers');
    }
    return [
      for (final item in raw)
        if (item is num && item.toDouble().isFinite) item.toDouble(),
    ];
  }
}

final class PluginUiColumn extends PluginUiNode {
  final double? spacing;
  final List<PluginUiNode> children;
  const PluginUiColumn({this.spacing, required this.children});
}

final class PluginUiRow extends PluginUiNode {
  final double? spacing;
  final String? justify;
  final List<PluginUiNode> children;
  const PluginUiRow({this.spacing, this.justify, required this.children});
}

final class PluginUiGrid extends PluginUiNode {
  final int columns;
  final double? spacing;
  final List<PluginUiNode> children;
  const PluginUiGrid({
    required this.columns,
    this.spacing,
    required this.children,
  });
}

final class PluginUiCard extends PluginUiNode {
  final String? title;
  final String? subtitle;
  final List<PluginUiNode> children;
  const PluginUiCard({this.title, this.subtitle, required this.children});
}

final class PluginUiSettingsGroup extends PluginUiNode {
  final String? title;
  final List<PluginUiNode> children;
  const PluginUiSettingsGroup({this.title, required this.children});
}

final class PluginUiListTile extends PluginUiNode {
  final String title;
  final String? subtitle;
  final String? leadingIcon;
  final String? leadingImage;
  final String? trailingText;
  final String? actionId;
  final PluginUiActionSpec? action;
  const PluginUiListTile({
    required this.title,
    this.subtitle,
    this.leadingIcon,
    this.leadingImage,
    this.trailingText,
    this.actionId,
    this.action,
  });
}

final class PluginUiKvRow extends PluginUiNode {
  final String label;
  final String value;
  final String? valueKey;
  final bool monospace;
  const PluginUiKvRow({
    required this.label,
    required this.value,
    this.valueKey,
    this.monospace = false,
  });
}

final class PluginUiStat extends PluginUiNode {
  final String label;
  final String value;
  final String? valueKey;
  final String? delta;
  final String? deltaKey;
  final PluginUiTone? tone;
  const PluginUiStat({
    required this.label,
    required this.value,
    this.valueKey,
    this.delta,
    this.deltaKey,
    this.tone,
  });
}

final class PluginUiBadge extends PluginUiNode {
  final String text;
  final String? textKey;
  final String? icon;
  final PluginUiTone? tone;
  const PluginUiBadge({
    required this.text,
    this.textKey,
    this.icon,
    this.tone,
  });
}

final class PluginUiText extends PluginUiNode {
  final String text;
  final String? textKey;
  final String? style;
  final bool monospace;
  final PluginUiTone? tone;
  const PluginUiText({
    required this.text,
    this.textKey,
    this.style,
    this.monospace = false,
    this.tone,
  });
}

final class PluginUiMarkdown extends PluginUiNode {
  final String data;
  const PluginUiMarkdown({required this.data});
}

final class PluginUiLogView extends PluginUiNode {
  final List<String> lines;
  final String? linesKey;
  const PluginUiLogView({required this.lines, this.linesKey});
}

final class PluginUiProgress extends PluginUiNode {
  final double? value;
  final String? valueKey;
  final String? label;
  const PluginUiProgress({this.value, this.valueKey, this.label});
}

final class PluginUiButton extends PluginUiNode {
  final String id;
  final String label;
  final String? icon;
  final bool primary;
  final bool destructive;
  final bool disabled;
  final String? disabledKey;
  final PluginUiActionSpec? action;
  const PluginUiButton({
    required this.id,
    required this.label,
    this.icon,
    this.primary = false,
    this.destructive = false,
    this.disabled = false,
    this.disabledKey,
    this.action,
  });
}

final class PluginUiInput extends PluginUiNode {
  final String id;
  final String? label;
  final String? placeholder;
  final String value;
  final String? bind;
  final bool obscure;
  const PluginUiInput({
    required this.id,
    this.label,
    this.placeholder,
    required this.value,
    this.bind,
    this.obscure = false,
  });
}

final class PluginUiSwitch extends PluginUiNode {
  final String id;
  final String label;
  final String? subtitle;
  final bool value;
  final String? bind;
  final PluginUiActionSpec? action;
  const PluginUiSwitch({
    required this.id,
    required this.label,
    this.subtitle,
    required this.value,
    this.bind,
    this.action,
  });
}

final class PluginUiTable extends PluginUiNode {
  final List<String> columns;
  final List<List<String>> rows;
  const PluginUiTable({required this.columns, required this.rows});
}

final class PluginUiTabs extends PluginUiNode {
  final String id;
  final String selected;
  final String? bind;
  final List<PluginUiOption> options;
  final PluginUiActionSpec? action;
  const PluginUiTabs({
    required this.id,
    required this.selected,
    this.bind,
    required this.options,
    this.action,
  });
}

final class PluginUiSelect extends PluginUiNode {
  final String id;
  final String? label;
  final String value;
  final String? bind;
  final List<PluginUiOption> options;
  final PluginUiActionSpec? action;
  const PluginUiSelect({
    required this.id,
    this.label,
    required this.value,
    this.bind,
    required this.options,
    this.action,
  });
}

final class PluginUiChipGroup extends PluginUiNode {
  final String id;
  final List<String> selected;
  final String? bind;
  final bool multi;
  final List<PluginUiOption> options;
  final PluginUiActionSpec? action;
  const PluginUiChipGroup({
    required this.id,
    required this.selected,
    this.bind,
    this.multi = false,
    required this.options,
    this.action,
  });
}

final class PluginUiSearchBar extends PluginUiNode {
  final String id;
  final String bind;
  final String? placeholder;
  const PluginUiSearchBar({
    required this.id,
    required this.bind,
    this.placeholder,
  });
}

final class PluginUiSort extends PluginUiNode {
  final String id;
  final String? bind;
  final String? descBind;
  final String? value;
  final bool descending;
  final List<PluginUiSortOption> options;
  final PluginUiActionSpec? action;
  const PluginUiSort({
    required this.id,
    this.bind,
    this.descBind,
    this.value,
    this.descending = false,
    required this.options,
    this.action,
  });
}

final class PluginUiDataTable extends PluginUiNode {
  final String id;
  final String itemsKey;
  final String itemKey;
  final List<PluginUiDataColumn> columns;
  final String? sortKeyBind;
  final String? sortDescBind;
  final PluginUiActionSpec? rowAction;
  final String? emptyText;
  final bool dense;

  const PluginUiDataTable({
    required this.id,
    required this.itemsKey,
    required this.itemKey,
    required this.columns,
    this.sortKeyBind,
    this.sortDescBind,
    this.rowAction,
    this.emptyText,
    this.dense = false,
  });
}

final class PluginUiCond extends PluginUiNode {
  final String key;
  final bool hasEquals;
  final Object? equals;
  final bool? truthy;
  final List<PluginUiNode> then;
  final List<PluginUiNode> otherwise;
  const PluginUiCond({
    required this.key,
    this.hasEquals = false,
    this.equals,
    this.truthy,
    required this.then,
    this.otherwise = const [],
  });
}

final class PluginUiSectionHeader extends PluginUiNode {
  final String label;
  final String? countKey;
  const PluginUiSectionHeader({required this.label, this.countKey});
}

final class PluginUiBanner extends PluginUiNode {
  final String? icon;
  final String label;
  final String title;
  final String? titleKey;
  final String? trailing;
  final String? trailingKey;
  final bool monospace;
  final PluginUiTone? tone;
  final PluginUiActionSpec? action;

  const PluginUiBanner({
    this.icon,
    required this.label,
    required this.title,
    this.titleKey,
    this.trailing,
    this.trailingKey,
    this.monospace = false,
    this.tone,
    this.action,
  });
}

final class PluginUiExpand extends PluginUiNode {
  final String title;
  final String? subtitle;
  final String? subtitleKey;
  final String? icon;
  final List<PluginUiNode> children;

  const PluginUiExpand({
    required this.title,
    this.subtitle,
    this.subtitleKey,
    this.icon,
    required this.children,
  });
}

final class PluginUiItemList extends PluginUiNode {
  final String id;
  final String itemsKey;
  final String itemKey;
  final String titleField;
  final String? subtitleField;
  final String? subtitlePrefix;
  final bool subtitleMonospace;
  final String? badgeField;
  final String? tagField;
  final String? metaField;
  final String? enabledField;
  final PluginUiActionSpec? toggleAction;
  final PluginUiActionSpec? rowAction;
  final List<PluginUiItemMenuAction> menuActions;
  final String? emptyText;
  final String? emptyIcon;

  const PluginUiItemList({
    required this.id,
    required this.itemsKey,
    required this.itemKey,
    required this.titleField,
    this.subtitleField,
    this.subtitlePrefix,
    this.subtitleMonospace = false,
    this.badgeField,
    this.tagField,
    this.metaField,
    this.enabledField,
    this.toggleAction,
    this.rowAction,
    this.menuActions = const [],
    this.emptyText,
    this.emptyIcon,
  });
}

/// Single series inside [PluginUiTimeSeriesChart].
final class PluginUiChartSeries {
  final String label;
  final String? metricKey;
  final List<(String, String)> labels;
  final List<double> values;
  final String? valuesKey;
  final PluginUiTone? tone;

  const PluginUiChartSeries({
    required this.label,
    this.metricKey,
    this.labels = const [],
    this.values = const [],
    this.valuesKey,
    this.tone,
  });

  static PluginUiChartSeries fromMap(Map<String, Object?> map) =>
      PluginUiChartSeries(
        label: _str(map, 'label'),
        metricKey: _optStr(map, 'metricKey'),
        labels: PluginUiNode._labelPairs(map['labels']),
        values: PluginUiNode._doubleList(map['values']),
        valuesKey: _optStr(map, 'valuesKey'),
        tone: PluginUiTone.tryParse(map['tone']),
      );
}

/// One cell in [PluginUiHeatGrid].
final class PluginUiHeatCell {
  final String label;
  final double value;
  final String? display;
  final PluginUiTone? tone;

  const PluginUiHeatCell({
    required this.label,
    required this.value,
    this.display,
    this.tone,
  });

  static PluginUiHeatCell fromMap(Map<String, Object?> map) {
    final rawVal = map['value'];
    if (rawVal is! num) {
      throw const FormatException('heatGrid cell value must be a finite number');
    }
    final val = rawVal.toDouble();
    if (!val.isFinite || val < 0.0 || val > 1.0) {
      throw const FormatException(
        'heatGrid cell value must be finite and within 0.0..=1.0',
      );
    }
    return PluginUiHeatCell(
      label: _str(map, 'label'),
      value: val,
      display: _optStr(map, 'display'),
      tone: PluginUiTone.tryParse(map['tone']),
    );
  }
}

final class PluginUiSparkline extends PluginUiNode {
  final String? metricKey;
  final List<(String, String)> labels;
  final int? windowSecs;
  final List<double> values;
  final String? valuesKey;
  final PluginUiTone? tone;
  final double? height;
  final String? label;

  const PluginUiSparkline({
    this.metricKey,
    this.labels = const [],
    this.windowSecs,
    this.values = const [],
    this.valuesKey,
    this.tone,
    this.height,
    this.label,
  });
}

final class PluginUiTimeSeriesChart extends PluginUiNode {
  final String? title;
  final List<PluginUiChartSeries> series;
  final int? windowSecs;
  final String? unit;
  final double? yMax;
  final double? height;
  final bool areaFill;

  const PluginUiTimeSeriesChart({
    this.title,
    required this.series,
    this.windowSecs,
    this.unit,
    this.yMax,
    this.height,
    this.areaFill = true,
  });
}

final class PluginUiHeatGrid extends PluginUiNode {
  final String? title;
  final List<PluginUiHeatCell> cells;
  final String? cellsKey;
  final String? metricPrefix;
  final double? maxValue;
  final int? columns;

  const PluginUiHeatGrid({
    this.title,
    this.cells = const [],
    this.cellsKey,
    this.metricPrefix,
    this.maxValue,
    this.columns,
  });
}

final class PluginUiImage extends PluginUiNode {
  final String? src;
  final String? srcKey;
  final String? alt;
  final double? width;
  final double? height;
  final PluginUiImageFit? fit;
  final double? radius;

  const PluginUiImage({
    this.src,
    this.srcKey,
    this.alt,
    this.width,
    this.height,
    this.fit,
    this.radius,
  });
}

final class PluginUiDivider extends PluginUiNode {
  const PluginUiDivider();
}

final class PluginUiHidden extends PluginUiNode {
  const PluginUiHidden();
}

final class PluginUiEmpty extends PluginUiNode {
  final String title;
  final String? subtitle;
  final String? subtitleKey;
  final String? icon;
  final String? actionLabel;
  final PluginUiActionSpec? action;
  const PluginUiEmpty({
    required this.title,
    this.subtitle,
    this.subtitleKey,
    this.icon,
    this.actionLabel,
    this.action,
  });
}

/// Pure host-evaluated pipeline step inside [PluginUiDerived].
sealed class PluginUiDerivedOp {
  const PluginUiDerivedOp();

  static PluginUiDerivedOp fromMap(Map<String, Object?> map) =>
      switch (map['op']) {
        'search' => PluginUiDerivedSearch(
          queryKey: _str(map, 'queryKey'),
          fields: _stringList(map['fields']),
        ),
        'filterEq' => PluginUiDerivedFilterEq(
          field: _str(map, 'field'),
          value: _optStr(map, 'value'),
          valueKey: _optStr(map, 'valueKey'),
          ignoreValues: _stringList(map['ignoreValues']),
        ),
        'sort' => PluginUiDerivedSort(
          field: _optStr(map, 'field'),
          fieldKey: _optStr(map, 'fieldKey'),
          desc: _optBool(map, 'desc'),
          descKey: _optStr(map, 'descKey'),
          numeric: _bool(map, 'numeric'),
        ),
        'count' => const PluginUiDerivedCount(),
        'sum' => PluginUiDerivedSum(field: _str(map, 'field')),
        'findBy' => PluginUiDerivedFindBy(
          field: _str(map, 'field'),
          valueKey: _str(map, 'valueKey'),
        ),
        final op => throw FormatException('Unsupported derived op: $op'),
      };
}

final class PluginUiDerivedSearch extends PluginUiDerivedOp {
  final String queryKey;
  final List<String> fields;
  const PluginUiDerivedSearch({required this.queryKey, required this.fields});
}

final class PluginUiDerivedFilterEq extends PluginUiDerivedOp {
  final String field;
  final String? value;
  final String? valueKey;
  final List<String> ignoreValues;
  const PluginUiDerivedFilterEq({
    required this.field,
    this.value,
    this.valueKey,
    this.ignoreValues = const [],
  });
}

final class PluginUiDerivedSort extends PluginUiDerivedOp {
  final String? field;
  final String? fieldKey;
  final bool? desc;
  final String? descKey;
  final bool numeric;
  const PluginUiDerivedSort({
    this.field,
    this.fieldKey,
    this.desc,
    this.descKey,
    this.numeric = false,
  });
}

final class PluginUiDerivedCount extends PluginUiDerivedOp {
  const PluginUiDerivedCount();
}

final class PluginUiDerivedSum extends PluginUiDerivedOp {
  final String field;
  const PluginUiDerivedSum({required this.field});
}

final class PluginUiDerivedFindBy extends PluginUiDerivedOp {
  final String field;
  final String valueKey;
  const PluginUiDerivedFindBy({required this.field, required this.valueKey});
}

/// Reactive derived state node evaluated in the Riverpod dependency DAG.
final class PluginUiDerived {
  final String id;
  final String source;
  final List<PluginUiDerivedOp> ops;

  const PluginUiDerived({
    required this.id,
    required this.source,
    required this.ops,
  });

  static PluginUiDerived fromMap(Map<String, Object?> map) => PluginUiDerived(
    id: _str(map, 'id'),
    source: _str(map, 'source'),
    ops: [
      for (final op in _list(map, 'ops'))
        if (op is Map<String, Object?>) PluginUiDerivedOp.fromMap(op),
    ],
  );
}

final class PluginUiSheetSpec {
  final String title;
  final PluginUiNode body;
  final String? submitLabel;
  final PluginUiActionSpec? submitAction;
  final bool destructive;

  const PluginUiSheetSpec({
    required this.title,
    required this.body,
    this.submitLabel,
    this.submitAction,
    this.destructive = false,
  });

  static PluginUiSheetSpec fromMap(Map<String, Object?> map) =>
      PluginUiSheetSpec(
        title: _str(map, 'title'),
        body: PluginUiNode.fromMap(_map(map, 'body')),
        submitLabel: _optStr(map, 'submitLabel'),
        submitAction: PluginUiActionSpec.tryParse(map['submitAction']),
        destructive: _bool(map, 'destructive'),
      );
}

final class PluginUiPageSpec {
  final String title;
  final PluginUiNode body;

  const PluginUiPageSpec({required this.title, required this.body});

  static PluginUiPageSpec fromMap(Map<String, Object?> map) => PluginUiPageSpec(
    title: _str(map, 'title'),
    body: PluginUiNode.fromMap(_map(map, 'body')),
  );
}

final class PluginUiPollSpec {
  final int intervalMs;
  final String action;

  const PluginUiPollSpec({required this.intervalMs, required this.action});

  static PluginUiPollSpec fromMap(Map<String, Object?> map) => PluginUiPollSpec(
    intervalMs: _optInt(map, 'intervalMs') ?? 5000,
    action: _str(map, 'action'),
  );
}

/// Top-level reactive specification returned once per mount / hot reload by `ui.spec`.
final class PluginUiSpec {
  final int version;
  final Map<String, Object?> initialState;
  final List<PluginUiDerived> derived;
  final Map<String, PluginUiDerived> derivedById;
  final PluginUiNode root;
  final Map<String, PluginUiSheetSpec> sheets;
  final Map<String, PluginUiPageSpec> pages;
  final String? initAction;
  final PluginUiPollSpec? poll;
  final String? refreshAction;
  final List<PluginUiHeaderAction> headerActions;
  final PluginUiFabSpec? fab;

  PluginUiSpec({
    this.version = 1,
    this.initialState = const {},
    this.derived = const [],
    required this.root,
    this.sheets = const {},
    this.pages = const {},
    this.initAction,
    this.poll,
    this.refreshAction,
    this.headerActions = const [],
    this.fab,
  }) : derivedById = {for (final d in derived) d.id: d};

  static PluginUiSpec parseJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('UI spec must be a JSON object');
    }
    return fromMap(decoded);
  }

  static PluginUiSpec fromMap(Map<String, Object?> map) {
    final sheetsRaw = _optMap(map, 'sheets');
    final sheets = <String, PluginUiSheetSpec>{};
    if (sheetsRaw != null) {
      for (final e in sheetsRaw.entries) {
        if (e.value is Map<String, Object?>) {
          sheets[e.key] = PluginUiSheetSpec.fromMap(
            e.value! as Map<String, Object?>,
          );
        }
      }
    }
    final pagesRaw = _optMap(map, 'pages');
    final pages = <String, PluginUiPageSpec>{};
    if (pagesRaw != null) {
      for (final e in pagesRaw.entries) {
        if (e.value is Map<String, Object?>) {
          pages[e.key] = PluginUiPageSpec.fromMap(
            e.value! as Map<String, Object?>,
          );
        }
      }
    }
    return PluginUiSpec(
      version: _optInt(map, 'version') ?? 1,
      initialState: _objectMap(map['initialState']),
      derived: [
        for (final d in _list(map, 'derived'))
          if (d is Map<String, Object?>) PluginUiDerived.fromMap(d),
      ],
      root: PluginUiNode.fromMap(_map(map, 'root')),
      sheets: sheets,
      pages: pages,
      initAction: _optStr(map, 'initAction'),
      poll: switch (_optMap(map, 'poll')) {
        final p? => PluginUiPollSpec.fromMap(p),
        null => null,
      },
      refreshAction: _optStr(map, 'refreshAction'),
      headerActions: [
        for (final a in _list(map, 'headerActions'))
          if (a is Map<String, Object?>) PluginUiHeaderAction.fromMap(a),
      ],
      fab: switch (_optMap(map, 'fab')) {
        final f? => PluginUiFabSpec.fromMap(f),
        null => null,
      },
    );
  }
}

/// Host-side UI effect emitted alongside a state patch by `ui.action`.
sealed class PluginUiEffect {
  const PluginUiEffect();

  static PluginUiEffect fromMap(Map<String, Object?> map) =>
      switch (map['type']) {
        'toast' => PluginUiEffectToast(
          message: _str(map, 'message'),
          tone: PluginUiTone.tryParse(map['tone']) ?? PluginUiTone.neutral,
        ),
        'openSheet' => PluginUiEffectOpenSheet(sheet: _str(map, 'sheet')),
        'closeSheet' => const PluginUiEffectCloseSheet(),
        'pushPage' => PluginUiEffectPushPage(page: _str(map, 'page')),
        'popPage' => const PluginUiEffectPopPage(),
        'copy' => PluginUiEffectCopy(text: _str(map, 'text')),
        'trigger' => PluginUiEffectTrigger(action: _str(map, 'action')),
        'runJob' => PluginUiEffectRunJob(
          method: _str(map, 'method'),
          args: _objectMap(map['args']),
          title: _optStr(map, 'title'),
        ),
        final type => throw FormatException('Unsupported UI effect: $type'),
      };
}

final class PluginUiEffectToast extends PluginUiEffect {
  final String message;
  final PluginUiTone tone;
  const PluginUiEffectToast({required this.message, required this.tone});
}

final class PluginUiEffectOpenSheet extends PluginUiEffect {
  final String sheet;
  const PluginUiEffectOpenSheet({required this.sheet});
}

final class PluginUiEffectCloseSheet extends PluginUiEffect {
  const PluginUiEffectCloseSheet();
}

final class PluginUiEffectPushPage extends PluginUiEffect {
  final String page;
  const PluginUiEffectPushPage({required this.page});
}

final class PluginUiEffectPopPage extends PluginUiEffect {
  const PluginUiEffectPopPage();
}

final class PluginUiEffectCopy extends PluginUiEffect {
  final String text;
  const PluginUiEffectCopy({required this.text});
}

final class PluginUiEffectTrigger extends PluginUiEffect {
  final String action;
  const PluginUiEffectTrigger({required this.action});
}

final class PluginUiEffectRunJob extends PluginUiEffect {
  final String method;
  final Map<String, Object?> args;
  final String? title;
  const PluginUiEffectRunJob({
    required this.method,
    this.args = const {},
    this.title,
  });
}

/// Sparse state patch + host side effects returned by `ui.action`.
final class PluginUiActionResult {
  final Map<String, Object?> patch;
  final List<PluginUiEffect> effects;

  const PluginUiActionResult({
    this.patch = const {},
    this.effects = const [],
  });

  static PluginUiActionResult parseJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('UI action result must be a JSON object');
    }
    return fromMap(decoded);
  }

  static PluginUiActionResult fromMap(Map<String, Object?> map) =>
      PluginUiActionResult(
        patch: _objectMap(map['patch']),
        effects: [
          for (final e in _list(map, 'effects'))
            if (e is Map<String, Object?>) PluginUiEffect.fromMap(e),
        ],
      );
}

const _kMaxChartLabels = 8;
const _kMaxHeatCells = 256;
const _kMaxHeatGridCols = 8;
final _labelKeyRe = RegExp(r'^[a-z0-9_-]{1,64}$');

String? _optStr(Map<String, Object?> map, String key) {
  final v = map[key];
  if (v == null) return null;
  if (v is String) return v;
  throw FormatException('Expected string for "$key"');
}

String _str(Map<String, Object?> map, String key, {String fallback = ''}) =>
    _optStr(map, key) ?? fallback;

bool? _optBool(Map<String, Object?> map, String key) {
  final v = map[key];
  if (v == null) return null;
  if (v is bool) return v;
  throw FormatException('Expected bool for "$key"');
}

bool _bool(Map<String, Object?> map, String key, {bool fallback = false}) =>
    _optBool(map, key) ?? fallback;

num? _optNum(Map<String, Object?> map, String key) {
  final v = map[key];
  if (v == null) return null;
  if (v is num && v.toDouble().isFinite) return v;
  throw FormatException('Expected finite number for "$key"');
}

double? _optDouble(Map<String, Object?> map, String key) =>
    _optNum(map, key)?.toDouble();

int? _optInt(Map<String, Object?> map, String key) {
  final n = _optNum(map, key);
  if (n == null) return null;
  if (n is double && n != n.truncateToDouble()) {
    throw FormatException('Expected integer for "$key"');
  }
  return n.toInt();
}

List<Object?> _list(Map<String, Object?> map, String key) {
  final v = map[key];
  if (v == null) return const [];
  if (v is List<Object?>) return v;
  throw FormatException('Expected list for "$key"');
}

Map<String, Object?>? _optMap(Map<String, Object?> map, String key) {
  final v = map[key];
  if (v == null) return null;
  if (v is Map<String, Object?>) return v;
  throw FormatException('Expected object for "$key"');
}

Map<String, Object?> _map(Map<String, Object?> map, String key) =>
    _optMap(map, key) ?? const {};

List<String> _stringList(Object? raw) {
  if (raw is! List<Object?>) return const [];
  return [for (final e in raw) e?.toString() ?? ''];
}

Map<String, Object?> _objectMap(Object? raw) {
  if (raw is! Map<String, Object?>) return const {};
  return Map<String, Object?>.unmodifiable(raw);
}

Map<String, String> _stringMap(Object? raw) {
  if (raw is! Map<String, Object?>) return const {};
  return Map<String, String>.unmodifiable({
    for (final e in raw.entries)
      if (e.value is String) e.key: e.value! as String,
  });
}
