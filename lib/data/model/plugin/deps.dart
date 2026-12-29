import 'dart:convert';

/// Probed target host environment from `sbm_app_runtime::deps::HostEnv`.
final class PluginDepHostEnv {
  final String os;
  final String osRaw;
  final String? distroId;
  final String distroName;
  final String? packageManager;
  final bool isRoot;
  final bool canAutoInstall;

  const PluginDepHostEnv({
    required this.os,
    required this.osRaw,
    this.distroId,
    required this.distroName,
    this.packageManager,
    required this.isRoot,
    required this.canAutoInstall,
  });

  factory PluginDepHostEnv.fromMap(Map<String, Object?> map) => PluginDepHostEnv(
    os: map['os'] as String? ?? 'other',
    osRaw: map['osRaw'] as String? ?? '',
    distroId: map['distroId'] as String?,
    distroName: map['distroName'] as String? ?? 'Unknown',
    packageManager: map['packageManager'] as String?,
    isRoot: map['isRoot'] as bool? ?? false,
    canAutoInstall: map['canAutoInstall'] as bool? ?? false,
  );
}

/// Availability status of a declared plugin dependency.
sealed class PluginDepStatus {
  const PluginDepStatus();

  factory PluginDepStatus.fromMap(Map<String, Object?> map) =>
      switch (map['kind']) {
        'installed' => const PluginDepInstalled(),
        'missing' => const PluginDepMissing(),
        'outdated' => PluginDepOutdated(
          reason: map['reason'] as String? ?? '',
        ),
        final other => throw FormatException('Unknown dependency status: $other'),
      };
}

final class PluginDepInstalled extends PluginDepStatus {
  const PluginDepInstalled();
}

final class PluginDepMissing extends PluginDepStatus {
  const PluginDepMissing();
}

final class PluginDepOutdated extends PluginDepStatus {
  final String reason;
  const PluginDepOutdated({required this.reason});
}

/// Probed status and package resolution for a single declared tool.
final class PluginDepItem {
  final String tool;
  final bool required;
  final String? group;
  final bool groupSatisfied;
  final bool recommended;
  final String? purpose;
  final PluginDepStatus status;
  final List<String> packages;
  final bool manualOnly;
  final String? manualCommand;
  final String? note;

  const PluginDepItem({
    required this.tool,
    required this.required,
    this.group,
    required this.groupSatisfied,
    required this.recommended,
    this.purpose,
    required this.status,
    required this.packages,
    required this.manualOnly,
    this.manualCommand,
    this.note,
  });

  bool get isInstalled => status is PluginDepInstalled;
  bool get isMissing => status is PluginDepMissing;
  bool get isOutdated => status is PluginDepOutdated;

  factory PluginDepItem.fromMap(Map<String, Object?> map) => PluginDepItem(
    tool: map['tool'] as String? ?? '',
    required: map['required'] as bool? ?? false,
    group: map['group'] as String?,
    groupSatisfied: map['groupSatisfied'] as bool? ?? false,
    recommended: map['recommended'] as bool? ?? false,
    purpose: map['purpose'] as String?,
    status: PluginDepStatus.fromMap(
      (map['status'] as Map<String, Object?>?) ?? const {'kind': 'missing'},
    ),
    packages: [
      for (final p in (map['packages'] as List<Object?>?) ?? const [])
        if (p is String) p,
    ],
    manualOnly: map['manualOnly'] as bool? ?? false,
    manualCommand: map['manualCommand'] as String?,
    note: map['note'] as String?,
  );
}

/// Full dependency check report for a plugin on a specific target server.
final class PluginDepCheckReport {
  final PluginDepHostEnv host;
  final List<PluginDepItem> items;
  final int missingRequiredCount;
  final int outdatedRequiredCount;
  final int missingOptionalCount;
  final String rawJson;

  /// Canonical destination topology identity of the server at probe time,
  /// checked again before running any root install command derived from this
  /// report so editing a server's route cannot redirect an approved plan.
  final String? targetIdentity;

  const PluginDepCheckReport({
    required this.host,
    required this.items,
    required this.missingRequiredCount,
    required this.outdatedRequiredCount,
    required this.missingOptionalCount,
    required this.rawJson,
    this.targetIdentity,
  });

  int get actionableCount =>
      missingRequiredCount + outdatedRequiredCount + missingOptionalCount;

  bool get hasRequiredIssue =>
      missingRequiredCount > 0 || outdatedRequiredCount > 0;

  bool get hasAnyBanner =>
      hasRequiredIssue || missingOptionalCount > 0;

  factory PluginDepCheckReport.parseJson(
    String raw, {
    String? targetIdentity,
  }) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('DepCheckReport must be a JSON object');
    }
    return PluginDepCheckReport(
      host: PluginDepHostEnv.fromMap(
        (decoded['host'] as Map<String, Object?>?) ?? const {},
      ),
      items: [
        for (final entry in (decoded['items'] as List<Object?>?) ?? const [])
          if (entry is Map<String, Object?>) PluginDepItem.fromMap(entry),
      ],
      missingRequiredCount: (decoded['missingRequiredCount'] as num?)?.toInt() ?? 0,
      outdatedRequiredCount:
          (decoded['outdatedRequiredCount'] as num?)?.toInt() ?? 0,
      missingOptionalCount: (decoded['missingOptionalCount'] as num?)?.toInt() ?? 0,
      rawJson: raw,
      targetIdentity: targetIdentity,
    );
  }
}

/// Validated installation plan built by `sbm_app_runtime::deps`.
final class PluginDepInstallPlan {
  final List<String> packages;
  final String displayCommand;
  final String? rootScript;
  final bool canAutoInstall;

  const PluginDepInstallPlan({
    required this.packages,
    required this.displayCommand,
    this.rootScript,
    required this.canAutoInstall,
  });

  factory PluginDepInstallPlan.parseJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('DepInstallPlan must be a JSON object');
    }
    return PluginDepInstallPlan(
      packages: [
        for (final p in (decoded['packages'] as List<Object?>?) ?? const [])
          if (p is String) p,
      ],
      displayCommand: decoded['displayCommand'] as String? ?? '',
      rootScript: decoded['rootScript'] as String?,
      canAutoInstall: decoded['canAutoInstall'] as bool? ?? false,
    );
  }
}
