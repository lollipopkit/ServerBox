import 'package:fl_lib/fl_lib.dart';
import 'package:json_annotation/json_annotation.dart';

part 'memory_hardware.g.dart';

/// One populated physical memory module (DIMM or unified memory package).
/// Mirrors `sbm_parser::types::MemoryModule`.
@JsonSerializable(fieldRename: FieldRename.snake)
class MemoryModule {
  /// Slot / locator label, e.g. `DIMM_A2`, `BANK 0/DIMM0`.
  final String? locator;

  /// Normalized vendor name, e.g. `Samsung`, `SK Hynix`, `Micron`.
  final String? manufacturer;

  /// Model / part number, e.g. `M323R4GA3BB0-CQKOL`.
  final String? partNumber;

  /// Memory generation / type, e.g. `DDR5`, `DDR4`, `LPDDR5`.
  final String? memType;

  /// Capacity in bytes (> 0 for populated modules).
  final int sizeBytes;

  /// Operating/configured speed in MT/s (falling back to rated speed).
  final int? speedMts;

  const MemoryModule({
    this.locator,
    this.manufacturer,
    this.partNumber,
    this.memType,
    this.sizeBytes = 0,
    this.speedMts,
  });

  /// Primary display label and which field supplied it, so [displaySubtitle]
  /// never repeats the same value when vendor/part are absent (e.g. VM DIMMs).
  (String, _TitleSource) get _resolvedTitle {
    final parts = [
      if (manufacturer != null && manufacturer!.isNotEmpty) manufacturer!,
      if (partNumber != null && partNumber!.isNotEmpty) partNumber!,
    ];
    if (parts.isNotEmpty) return (parts.join(' · '), _TitleSource.vendorPart);
    if (locator != null && locator!.isNotEmpty) {
      return (locator!, _TitleSource.locator);
    }
    if (memType != null && memType!.isNotEmpty) {
      return (memType!, _TitleSource.memType);
    }
    if (sizeBytes > 0) return (sizeBytes.bytes2Str, _TitleSource.size);
    return ('--', _TitleSource.none);
  }

  /// Primary display label for a module row.
  String get displayTitle => _resolvedTitle.$1;

  /// Secondary line: capacity, type, operating speed, and slot locator,
  /// omitting whichever field was promoted to [displayTitle].
  String get displaySubtitle {
    final (_, source) = _resolvedTitle;
    return [
      if (source != _TitleSource.size && sizeBytes > 0) sizeBytes.bytes2Str,
      if (source != _TitleSource.memType &&
          memType != null &&
          memType!.isNotEmpty)
        memType!,
      if (speedMts != null && speedMts! > 0) '$speedMts MT/s',
      if (source != _TitleSource.locator &&
          locator != null &&
          locator!.isNotEmpty)
        locator!,
    ].join(' · ');
  }

  factory MemoryModule.fromJson(Map<String, dynamic> json) =>
      _$MemoryModuleFromJson(json);

  Map<String, dynamic> toJson() => _$MemoryModuleToJson(this);
}

/// Physical memory inventory for a host (slots + populated modules).
/// Mirrors `sbm_parser::types::MemoryHardware`.
@JsonSerializable(fieldRename: FieldRename.snake)
class MemoryHardware {
  /// Total physical DIMM slots reported by the host, when available.
  final int? totalSlots;

  /// Populated memory modules.
  final List<MemoryModule> modules;

  const MemoryHardware({
    this.totalSlots,
    this.modules = const [],
  });

  bool get hasData => modules.isNotEmpty;

  int get populatedSlots => modules.length;

  /// Total slot count normalized to never be smaller than [populatedSlots].
  int? get effectiveTotalSlots {
    final t = totalSlots;
    if (t == null || t <= 0) return null;
    return t < modules.length ? modules.length : t;
  }

  int get emptySlots {
    final t = effectiveTotalSlots;
    if (t == null) return 0;
    return t - modules.length;
  }

  /// Compact hardware tag for the Info Card (e.g. `2/4 · DDR5 4800 MT/s`, `LPDDR5`).
  String? get compactSummary {
    if (!hasData) return null;
    final types = {
      for (final m in modules)
        if (m.memType != null && m.memType!.isNotEmpty) m.memType!,
    };
    final speeds = {
      for (final m in modules)
        if (m.speedMts != null && m.speedMts! > 0) m.speedMts!,
    };
    final typeSpeed = [
      if (types.length == 1) types.first,
      if (speeds.length == 1) '${speeds.first} MT/s',
    ].join(' ');
    final parts = [
      if (effectiveTotalSlots case final total?) '${modules.length}/$total',
      if (typeSpeed.isNotEmpty) typeSpeed,
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  factory MemoryHardware.fromJson(Map<String, dynamic> json) =>
      _$MemoryHardwareFromJson(json);

  Map<String, dynamic> toJson() => _$MemoryHardwareToJson(this);
}

enum _TitleSource { vendorPart, locator, memType, size, none }
