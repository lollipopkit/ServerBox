// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'memory_hardware.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

MemoryModule _$MemoryModuleFromJson(Map<String, dynamic> json) => MemoryModule(
  locator: json['locator'] as String?,
  manufacturer: json['manufacturer'] as String?,
  partNumber: json['part_number'] as String?,
  memType: json['mem_type'] as String?,
  sizeBytes: (json['size_bytes'] as num?)?.toInt() ?? 0,
  speedMts: (json['speed_mts'] as num?)?.toInt(),
);

Map<String, dynamic> _$MemoryModuleToJson(MemoryModule instance) =>
    <String, dynamic>{
      'locator': instance.locator,
      'manufacturer': instance.manufacturer,
      'part_number': instance.partNumber,
      'mem_type': instance.memType,
      'size_bytes': instance.sizeBytes,
      'speed_mts': instance.speedMts,
    };

MemoryHardware _$MemoryHardwareFromJson(Map<String, dynamic> json) =>
    MemoryHardware(
      totalSlots: (json['total_slots'] as num?)?.toInt(),
      modules:
          (json['modules'] as List<dynamic>?)
              ?.map((e) => MemoryModule.fromJson(e as Map<String, dynamic>))
              .toList() ??
          const [],
    );

Map<String, dynamic> _$MemoryHardwareToJson(MemoryHardware instance) =>
    <String, dynamic>{
      'total_slots': instance.totalSlots,
      'modules': instance.modules,
    };
