/// A `monitor` agent's own configuration, as `GET/PUT /api/v1/settings`
/// exposes it.
///
/// The agent writes these to its `config.toml`, so this is the app editing the
/// *server's* settings rather than its own record of that server (which is
/// `Spi`). Deliberately a whitelist on the agent's side: `jwt_secret` and
/// `database_url` are not in it, and neither is `[remote_access]` —
/// a panel password must not be able to widen what an agent exposes. The
/// notification channels have their own endpoint; see `monitor_push.dart`.
library;

/// One alerting rule. The four fields are free-form strings on the wire
/// because the agent parses them itself and answers with a message naming the
/// one it could not read — repeating that parser here would only mean two
/// opinions about what `>=80%` means.
class MonitorRule {
  final String name;
  final String monitorType;
  final String threshold;
  final String matcher;

  const MonitorRule({
    required this.name,
    required this.monitorType,
    required this.threshold,
    required this.matcher,
  });

  factory MonitorRule.fromJson(Map<String, dynamic> json) => MonitorRule(
    name: switch (json['name']) {
      final String s => s,
      _ => '',
    },
    monitorType: switch (json['monitor_type']) {
      final String s => s,
      _ => '',
    },
    threshold: switch (json['threshold']) {
      final String s => s,
      _ => '',
    },
    matcher: switch (json['matcher']) {
      final String s => s,
      _ => '',
    },
  );

  Map<String, dynamic> toJson() => {
    'name': name,
    'monitor_type': monitorType,
    'threshold': threshold,
    'matcher': matcher,
  };
}

/// How long the agent keeps what it has collected.
///
/// Absent on the wire means *no cleanup runs at all* and the database grows
/// without limit — not "the defaults apply". That is why the agent also sends
/// [MonitorSettings.dataRetentionDefaults]: an editor offering to switch this
/// on has to have something to put in it, and copying the agent's defaults
/// into the app would mean two places to change them.
class MonitorDataRetention {
  final int metricsDays;
  final int alertsDays;
  final int cleanupIntervalHours;

  /// Hard cap on the live database, in MiB. 0 disables the cap.
  final int maxDbSizeMb;

  const MonitorDataRetention({
    required this.metricsDays,
    required this.alertsDays,
    required this.cleanupIntervalHours,
    required this.maxDbSizeMb,
  });

  factory MonitorDataRetention.fromJson(Map<String, dynamic> json) {
    return MonitorDataRetention(
      metricsDays: _optInt(json['metrics_days']) ?? 30,
      alertsDays: _optInt(json['alerts_days']) ?? 90,
      cleanupIntervalHours: _optInt(json['cleanup_interval_hours']) ?? 24,
      maxDbSizeMb: _optInt(json['max_db_size_mb']) ?? 256,
    );
  }

  Map<String, dynamic> toJson() => {
    'metrics_days': metricsDays,
    'alerts_days': alertsDays,
    'cleanup_interval_hours': cleanupIntervalHours,
    'max_db_size_mb': maxDbSizeMb,
  };
}

class MonitorSettings {
  static const fieldIntervalSeconds = 'interval_seconds';
  static const fieldExtendedIntervalSecs = 'extended_interval_secs';
  static const fieldIdlePauseEnabled = 'idle_pause_enabled';
  static const fieldIdlePauseThresholdSecs = 'idle_pause_threshold_secs';
  static const fieldRules = 'rules';
  static const fieldDataRetention = 'data_retention';
  static const fieldCorsAllowedOrigins = 'cors_allowed_origins';
  static const fieldDiskCountsNetwork = 'disk_counts_network';

  static const allFieldNames = <String>{
    fieldIntervalSeconds,
    fieldExtendedIntervalSecs,
    fieldIdlePauseEnabled,
    fieldIdlePauseThresholdSecs,
    fieldRules,
    fieldDataRetention,
    fieldCorsAllowedOrigins,
    fieldDiskCountsNetwork,
  };

  final int intervalSeconds;

  /// Null = the agent's own default, a much slower cadence than
  /// [intervalSeconds] rather than the same one.
  final int? extendedIntervalSecs;

  final bool idlePauseEnabled;

  /// Null = `interval_seconds * 4`.
  final int? idlePauseThresholdSecs;

  final List<MonitorRule> rules;

  /// Null = nothing is ever deleted. See [MonitorDataRetention].
  final MonitorDataRetention? dataRetention;

  final List<String> corsAllowedOrigins;

  /// Whether NFS, SMB and the like count in the agent's disk total — the one
  /// its history and disk rules use (#1669). Null where the agent is older
  /// than the setting: then it is neither shown nor sent.
  final bool? diskCountsNetwork;

  /// Which of the fields above take effect on save. Everything else waits for
  /// the agent to restart, and the editor says so per field rather than
  /// guessing — the set has changed before.
  final List<String> liveFields;

  /// What [dataRetention] should become when it is switched on. GET-only.
  final MonitorDataRetention dataRetentionDefaults;

  const MonitorSettings({
    required this.intervalSeconds,
    this.extendedIntervalSecs,
    this.idlePauseEnabled = true,
    this.idlePauseThresholdSecs,
    this.rules = const [],
    this.dataRetention,
    this.corsAllowedOrigins = const [],
    this.diskCountsNetwork,
    this.liveFields = const [],
    this.dataRetentionDefaults = const MonitorDataRetention(
      metricsDays: 30,
      alertsDays: 90,
      cleanupIntervalHours: 24,
      maxDbSizeMb: 256,
    ),
  });

  factory MonitorSettings.fromJson(Map<String, dynamic> json) {
    final retention = json[fieldDataRetention];
    final defaults = json['data_retention_defaults'];
    return MonitorSettings(
      intervalSeconds: _optInt(json[fieldIntervalSeconds]) ?? 7,
      extendedIntervalSecs: _optInt(json[fieldExtendedIntervalSecs]),
      idlePauseEnabled: json[fieldIdlePauseEnabled] != false,
      idlePauseThresholdSecs: _optInt(json[fieldIdlePauseThresholdSecs]),
      rules: switch (json[fieldRules]) {
        final List<Object?> list => [
          for (final rule in list)
            if (rule is Map<String, dynamic>) MonitorRule.fromJson(rule),
        ],
        _ => const [],
      },
      dataRetention: retention is Map<String, dynamic>
          ? MonitorDataRetention.fromJson(retention)
          : null,
      corsAllowedOrigins: switch (json[fieldCorsAllowedOrigins]) {
        final List<Object?> list => list.whereType<String>().toList(),
        _ => const [],
      },
      diskCountsNetwork: switch (json[fieldDiskCountsNetwork]) {
        final bool b => b,
        _ => null,
      },
      liveFields: switch (json['live_fields']) {
        final List<Object?> list => list.whereType<String>().toList(),
        _ => const [],
      },
      // An agent older than this field answers without it. Its own defaults
      // are what this falls back to, which is the same answer it would give.
      dataRetentionDefaults: defaults is Map<String, dynamic>
          ? MonitorDataRetention.fromJson(defaults)
          : const MonitorDataRetention(
              metricsDays: 30,
              alertsDays: 90,
              cleanupIntervalHours: 24,
              maxDbSizeMb: 256,
            ),
    );
  }

  /// Exactly the agent's `SettingsPayload`, and nothing else: a PUT replaces
  /// every field it names, so sending one the agent does not expect is a 400
  /// and *omitting* one it does expect clears it.
  Map<String, dynamic> toPayload() => {
    fieldIntervalSeconds: intervalSeconds,
    fieldExtendedIntervalSecs: extendedIntervalSecs,
    fieldIdlePauseEnabled: idlePauseEnabled,
    fieldIdlePauseThresholdSecs: idlePauseThresholdSecs,
    fieldRules: [for (final rule in rules) rule.toJson()],
    fieldDataRetention: dataRetention?.toJson(),
    fieldCorsAllowedOrigins: corsAllowedOrigins,
    // Only to an agent that reported it; absent, the agent keeps its value.
    fieldDiskCountsNetwork: ?diskCountsNetwork,
  };

  bool isLive(String field) => liveFields.contains(field);

  MonitorSettings copyWith({
    int? intervalSeconds,
    int? Function()? extendedIntervalSecs,
    bool? idlePauseEnabled,
    int? Function()? idlePauseThresholdSecs,
    List<MonitorRule>? rules,
    MonitorDataRetention? Function()? dataRetention,
    List<String>? corsAllowedOrigins,
    bool? diskCountsNetwork,
  }) => MonitorSettings(
    intervalSeconds: intervalSeconds ?? this.intervalSeconds,
    extendedIntervalSecs: extendedIntervalSecs == null
        ? this.extendedIntervalSecs
        : extendedIntervalSecs(),
    idlePauseEnabled: idlePauseEnabled ?? this.idlePauseEnabled,
    idlePauseThresholdSecs: idlePauseThresholdSecs == null
        ? this.idlePauseThresholdSecs
        : idlePauseThresholdSecs(),
    rules: rules ?? this.rules,
    dataRetention: dataRetention == null ? this.dataRetention : dataRetention(),
    corsAllowedOrigins: corsAllowedOrigins ?? this.corsAllowedOrigins,
    diskCountsNetwork: diskCountsNetwork ?? this.diskCountsNetwork,
    liveFields: liveFields,
    dataRetentionDefaults: dataRetentionDefaults,
  );
}

int? _optInt(Object? v) => v is num && v.isFinite ? v.toInt() : null;
